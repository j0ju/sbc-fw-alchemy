-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Who may use the API (api.lua asks auth:check per request):
--  * the unix socket: everyone who can open it (its file mode is the auth;
--    luaposix has no SO_PEERCRED), user "unix"
--  * Basic auth: user and password checked by a checkpassword program
--    (DJB interface: "user\0password\0timestamp\0" on fd 3, exit 0 ok, 1
--    refused, else a temporary error), by default our PAM helper with the
--    service bmcli-api; full access
--  * sessions: POST /api/v1/login {"user","password"} (checked the same way)
--    gives a token, as cookie bmcli_session (HttpOnly, SameSite=Strict,
--    Secure with cookie_secure) and in the answer; sent back as the cookie
--    or "Authorization: Bearer TOKEN"; full access. A file per session in
--    sessions_dir (0700): idle expiry by its mtime (touched on use),
--    absolute by its creation time; POST /api/v1/logout removes it
--  * static tokens: "Authorization: Bearer TOKEN" from tokens_file (0600,
--    edited by hand), lines "user:token:scopes", scopes comma separated
--    path prefixes: metrics -> /metrics, node -> /api/v1/node..., board,
--    images, ...; "*" all. GET /api/v1 is allowed with every valid token.
--  * the local token: "Authorization: Bearer TOKEN" with the token in
--    local_token_file (/var/run/bmcli/local-token, 0600 root), new at every
--    start of the server (api start, SIGUSR1 included); taken only from a
--    loopback peer (127.0.0.0/8, ::1, ::ffff:127.x), user "local", full
--    access. From anywhere else it is a wrong token. So a script on the
--    board can use TCP without a password: curl -H "Authorization: Bearer
--    $(cat /var/run/bmcli/local-token)" http://127.0.0.1/api/v1/node
--    (turingpi.xyz known faults, "Anything on the board was trusted
--    without a login", bmcd 2.48.0). A loopback peer is never trusted
--    without a credential.
-- A refused login waits fail_delay_ms (one request process, the others
-- go on).

local M = {}
M.__index = M

M.DEFAULTS = {
  auth_cmd = { "/opt/bmcli/libexec/bmcli-checkpassword-pam", "bmcli-api" },
  tokens_file = "/etc/bmcli/static.token.db",
  local_token_file = "/var/run/bmcli/local-token",
  sessions_dir = "/run/bmcli/sessions",
  shadow_file = "/etc/shadow",
  -- the account re-check of sessions (nil: derived from auth_cmd when it
  -- is our PAM helper; false: none), at most every recheck_s per session
  account_cmd = nil,
  recheck_s = 60,
  idle_s = 1800,
  max_s = 43200,
  cookie_secure = false,
  fail_delay_ms = 1000,
  realm = "bmcli",
}

function M.new(opts)
  local self = setmetatable({}, M)
  for k, v in pairs(M.DEFAULTS) do self[k] = v end
  for k, v in pairs(opts or {}) do self[k] = v end
  local c = self.auth_cmd
  if self.account_cmd == nil and type(c) == "table" and c[1] and c[2]
    and c[1]:find("bmcli%-checkpassword%-pam$") then
    self.account_cmd = { c[1], "-a", c[2] }
  end
  return self
end

--- helpers ---

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64I = {}
for i = 1, 64 do B64I[B64:sub(i, i)] = i - 1 end

function M.base64_decode(s)
  s = s:gsub("%s", "")
  -- no gsub("=+$"): unanchored, it backtracks, O(n^2) on "<16000 '='>x"
  -- before auth (1.4 s CPU; security audit run-2)
  local e = #s
  while e > 0 and s:byte(e) == 61 do e = e - 1 end
  s = s:sub(1, e)
  local out, bits, n = {}, 0, 0
  for c in s:gmatch(".") do
    local v = B64I[c]
    if not v then return nil end
    bits, n = (bits << 6) | v, n + 6
    if n >= 8 then
      n = n - 8
      out[#out + 1] = string.char((bits >> n) & 0xff)
    end
  end
  return table.concat(out)
end

function M.b64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = (a << 16) | ((b or 0) << 8) | (c or 0)
    for j = 3, 0, -1 do
      local k = (n >> (6 * j)) & 63
      out[#out + 1] = B64:sub(k + 1, k + 1)
    end
    if not c then out[#out] = "=" end
    if not b then out[#out - 1] = "=" end
  end
  return table.concat(out)
end

-- constant time for equal lengths
local function same(a, b)
  if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then return false end
  local d = 0
  for i = 1, #a do d = d | (a:byte(i) ~ b:byte(i)) end
  return d == 0
end

local function now() return os.time() end

local function sleep_ms(ms)
  if ms and ms > 0 then
    require("posix.time").nanosleep({ tv_sec = ms // 1000, tv_nsec = (ms % 1000) * 1000000 })
  end
end

local function random_hex(bytes)
  local f = io.open("/dev/urandom", "rb")
  if not f then return nil end
  local raw = f:read(bytes)
  f:close()
  if not raw or #raw ~= bytes then return nil end
  return (raw:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

-- runs a checkpassword program: true | false | nil, err (temporary)
local function run_check(cmd, user, pass)
  -- the helper reads 512 bytes at most: longer is never right
  if user == "" or user:find("%z") or pass:find("%z") or #user + #pass > 480 then return false end
  local unistd = require("posix.unistd")
  local wait = require("posix.sys.wait")
  local r, w = unistd.pipe()
  if not r then return nil, "pipe failed" end
  local pid = unistd.fork()
  if pid == 0 then
    unistd.close(w)
    if r ~= 3 then
      unistd.dup2(r, 3)
      unistd.close(r)
    end
    local argv = {}
    for i = 2, #cmd do argv[#argv + 1] = cmd[i] end
    unistd.execp(cmd[1], argv)
    unistd._exit(111)
  end
  unistd.close(r)
  if not pid then
    unistd.close(w)
    return nil, "fork failed"
  end
  unistd.write(w, user .. "\0" .. pass .. "\0" .. tostring(now()) .. "\0")
  unistd.close(w)
  local _, how, status = wait.wait(pid)
  if how == "exited" and status == 0 then return true end
  if how == "exited" and status == 1 then return false end
  return nil, string.format("%s: %s %s", cmd[1], tostring(how), tostring(status))
end

function M:checkpassword(user, pass) return run_check(self.auth_cmd, user, pass) end

-- PAM still lets user in (the account phase only, no password): true |
-- false | nil, err (temporary, or no account_cmd)
function M:account_ok(user)
  if not self.account_cmd then return nil, "no account_cmd" end
  return run_check(self.account_cmd, user, "")
end

--- static tokens ---

-- the token lines: { { user, token, scopes = { ... } } }
function M:tokens()
  local f = io.open(self.tokens_file, "r")
  if not f then return {} end
  local list = {}
  for line in f:lines() do
    line = line:gsub("^%s+", ""):gsub("%s+$", "")
    if line ~= "" and not line:find("^#") then
      local user, token, scopes = line:match("^([^:]+):([^:]+):?(.*)$")
      if user then
        local sc = {}
        for s in scopes:gmatch("[^,%s]+") do sc[#sc + 1] = s end
        list[#list + 1] = { user = user, token = token, scopes = sc }
      end
    end
  end
  f:close()
  return list
end

-- path allowed by scopes: GET /api/v1 always; "*" all; "node" -> /api/v1/node and
-- below; "metrics" -> /metrics and below (the only scope outside /api/v1)
function M.in_scope(scopes, path)
  if path == "/api/v1" then return true end
  for _, s in ipairs(scopes) do
    if s == "*" then return true end
    for _, base in ipairs({ "/api/v1/" .. s, s == "metrics" and "/metrics" or nil }) do
      if path == base or path:sub(1, #base + 1) == base .. "/" then return true end
    end
  end
  return false
end

--- the local token ---

-- the peer of a request is this board: 127.0.0.0/8, ::1, ::ffff:127.x.x.x
-- (a v4 client of the dual stack listener); peer as api.lua names it:
-- "ADDR:PORT", "[ADDR6]:PORT", "unix"
function M.loopback(peer)
  if type(peer) ~= "string" then return false end
  local h = peer:match("^%[([^%]]*)%]:%d+$") or peer:match("^([^:]*):%d+$")
  if not h then return false end
  h = h:lower():gsub("^::ffff:(%d+%.%d+%.%d+%.%d+)$", "%1")
  if h == "::1" or h == "0:0:0:0:0:0:0:1" then return true end
  local a, b, c, d = h:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  return a == "127" and tonumber(b) < 256 and tonumber(c) < 256 and tonumber(d) < 256 or false
end

-- a new local token, written to local_token_file (mode 0600, through a
-- temporary file and rename, so a reader never sees half of it); kept in
-- self.local_token for the request processes (forked later) | nil, err
-- No file (local_token_file false or ""): no local token.
function M:new_local_token()
  self.local_token = nil
  local p = self.local_token_file
  if not p or p == "" then return true end
  local stat = require("posix.sys.stat")
  local dir = p:match("^(.+)/[^/]*$")
  if dir and not stat.stat(dir) then stat.mkdir(dir, tonumber("755", 8)) end
  local token = random_hex(32)
  if not token then return nil, "no random bytes" end
  local tmp = p .. ".tmp"
  os.remove(tmp)
  local old = stat.umask(tonumber("077", 8))
  local f = io.open(tmp, "w")
  stat.umask(old)
  if not f then return nil, "cannot write " .. tmp end
  f:write(token, "\n")
  f:close()
  stat.chmod(tmp, tonumber("600", 8))
  local ok, re = os.rename(tmp, p)
  if not ok then
    os.remove(tmp)
    return nil, tostring(re)
  end
  self.local_token = token
  return true
end

-- the server stops: the token file goes, the token is void
function M:remove_local_token()
  if self.local_token and self.local_token_file and self.local_token_file ~= "" then
    os.remove(self.local_token_file)
  end
  self.local_token = nil
end

--- sessions ---

local function valid_token(t) return type(t) == "string" and t:find("^%x+$") and #t == 64 end

function M:session_path(token) return self.sessions_dir .. "/" .. token end

-- FNV-1a, 64 bit (Lua integers wrap): a change mark, not a secret
local function fnv(s)
  local h = 0xcbf29ce484222325
  for i = 1, #s do h = (h ~ s:byte(i)) * 0x100000001b3 end
  return string.format("%016x", h)
end

-- the account mark of user: a hash of its shadow password field and expiry
-- date | nil, why ("no shadow": the file is unreadable or the user is not
-- in it, eg. another PAM backend; "locked", "expired", "no such user")
-- A session stores it at login and is valid only while it stays the same,
-- so a password change, passwd -l, userdel or expiry ends the sessions
-- (security audit 2026-12-06).
function M:account_mark(user)
  local f = self.shadow_file and io.open(self.shadow_file, "r")
  if not f then return nil, "no shadow" end
  for line in f:lines() do
    local name, pw, rest = line:match("^([^:]*):([^:]*):?(.*)$")
    if name == user then
      f:close()
      -- rest: lastchg:min:max:warn:inactive:expire:reserved
      local expire = tonumber((rest .. "::::::"):match("^[^:]*:[^:]*:[^:]*:[^:]*:[^:]*:([^:]*)") or "")
      if pw == "" or pw:find("^[!*]") then return nil, "locked" end
      if expire and expire * 86400 <= now() then return nil, "expired" end
      return fnv(user .. ":" .. pw .. ":" .. tostring(expire or ""))
    end
  end
  f:close()
  return nil, "no shadow"
end

-- a session file: "user created mark [checked]" (checked: the time of
-- the last PAM account check; missing: created). Rewritten in place, not
-- renamed: a logout meanwhile must not bring the file back.
local function write_session(p, user, created, mark, checked)
  local f = io.open(p, "r+")
  if not f then return false end
  f:write(string.format("%s %d %s %d\n", user, created, mark, checked))
  f:close()
  return true
end

-- the user of a valid session, touched | nil (sweep: only removed when
-- expired; neither touched nor checked by PAM)
-- Every recheck_s the user's account goes through PAM again (account_cmd):
-- refused there, the session ends (group rules, password aging, other
-- backends; security audit run-2). A temporary error keeps the session,
-- the next request checks again.
function M:session(token, sweep)
  if not valid_token(token) then return nil end
  local p = self:session_path(token)
  local f = io.open(p, "r")
  if not f then return nil end
  local user, created, mark, checked = (f:read("*l") or ""):match("^(%S+)%s+(%d+)%s+(%S+)%s*(%d*)$")
  f:close()
  local st = require("posix.sys.stat").stat(p)
  local t = now()
  if not user or not st or tonumber(created) + self.max_s < t or st.st_mtime + self.idle_s < t
    or (mark ~= "-" and self:account_mark(user) ~= mark) then
    os.remove(p)
    return nil
  end
  if sweep then return user end
  checked = tonumber(checked) or tonumber(created)
  if self.account_cmd and (checked + self.recheck_s <= t or checked > t) then
    local ok = self:account_ok(user)
    if ok == false then
      os.remove(p)
      return nil
    end
    if ok then write_session(p, user, tonumber(created), mark, t) end
  end
  require("posix.utime").utime(p)
  return user
end

-- removes the expired session files (without touching the others: a
-- login must not keep every other session alive)
function M:sweep()
  local ok, dirent = pcall(require, "posix.dirent")
  if not ok then return end
  local okf, files = pcall(dirent.files, self.sessions_dir)
  if not okf then return end
  for name in files do
    if valid_token(name) then self:session(name, true) end
  end
end

function M:new_session(user)
  local stat = require("posix.sys.stat")
  if not stat.stat(self.sessions_dir) then
    local parent = self.sessions_dir:match("^(.*)/[^/]*$")
    if parent and parent ~= "" and not stat.stat(parent) then stat.mkdir(parent, tonumber("755", 8)) end
    stat.mkdir(self.sessions_dir, tonumber("700", 8))
  end
  local token = random_hex(32)
  if not token then return nil, "no random bytes" end
  local p = self:session_path(token)
  local f = io.open(p, "w")
  if not f then return nil, "cannot write " .. p end
  -- "-": not in the shadow file (another backend): not checked again;
  -- "!" (locked or expired in shadow, yet PAM said yes): never valid
  local mark, why = self:account_mark(user)
  local t = now()
  f:write(string.format("%s %d %s %d\n", user, t, mark or (why == "no shadow" and "-" or "!"), t))
  f:close()
  stat.chmod(p, tonumber("600", 8))
  return token
end

function M:cookie(token)
  local c = "bmcli_session=" .. (token or "") .. "; Path=/; HttpOnly; SameSite=Strict"
  if not token then c = c .. "; Max-Age=0" end
  if self.cookie_secure then c = c .. "; Secure" end
  return c
end

--- per request ---

local function cookie_token(req)
  local c = (req.headers or {}).cookie
  return c and c:match("bmcli_session=([%x]+)")
end

local function bearer(req)
  local a = (req.headers or {}).authorization or ""
  return a:match("^[Bb]earer%s+(%S+)$")
end

-- check(req, path) -> true (req.user, req.scopes set; scopes nil: full) |
-- nil, status, message, headers
function M:check(req, path)
  if req.peer == "unix" then
    req.user = "unix"
    return true
  end
  local function refuse(msg, st)
    return nil, st or 401, msg, { ["www-authenticate"] = 'Basic realm="' .. self.realm .. '"' }
  end
  local a = (req.headers or {}).authorization or ""
  local b64 = a:match("^[Bb]asic%s+(%S+)$")
  if b64 then
    -- user:password is 481 bytes at most (checkpassword): 644 base64 chars
    if #b64 > 700 then return refuse("malformed Basic credentials") end
    local up = M.base64_decode(b64) or ""
    local user, pass = up:match("^([^:]*):(.*)$")
    if not user then return refuse("malformed Basic credentials") end
    local ok, err = self:checkpassword(user, pass)
    if ok == nil then return nil, 503, "authentication not available: " .. tostring(err) end
    if not ok then
      req.auth_failed = "user " .. user
      sleep_ms(self.fail_delay_ms)
      return refuse("wrong user or password")
    end
    req.user = user
    return true
  end
  local token = bearer(req) or cookie_token(req)
  if token then
    if self.local_token and same(self.local_token, token) then
      if M.loopback(req.peer) then
        req.user = "local"
        return true
      end
      -- the board's own token from elsewhere: a wrong token, logged
      req.auth_failed = "the local token, not from loopback"
      sleep_ms(self.fail_delay_ms)
      return refuse("invalid or expired token")
    end
    local user = self:session(token)
    if user then
      req.user, req.session = user, token
      return true
    end
    for _, t in ipairs(self:tokens()) do
      if same(t.token, token) then
        req.user = t.user
        if not M.in_scope(t.scopes, path) then
          return nil, 403, string.format("token of '%s' is not for %s", t.user, path)
        end
        req.user, req.scopes = t.user, t.scopes
        return true
      end
    end
    req.auth_failed = "a token"
    sleep_ms(self.fail_delay_ms)
    return refuse("invalid or expired token")
  end
  return refuse("authentication required")
end

-- login(req, params) -> status, answer, headers
function M:login(req, params)
  local user, pass = params.user, params.password
  if type(user) ~= "string" or type(pass) ~= "string" then
    return 400, { ok = false, error = { kind = "usage", message = "send user and password" } }
  end
  local ok, err = self:checkpassword(user, pass)
  if ok == nil then
    return 503, { ok = false, error = { kind = "failed", message = "authentication not available: " .. tostring(err) } }
  end
  if not ok then
    req.auth_failed = "user " .. user
    sleep_ms(self.fail_delay_ms)
    return 401, { ok = false, error = { kind = "unauthorized", message = "wrong user or password" } }
  end
  self:sweep()
  local token, terr = self:new_session(user)
  if not token then return 500, { ok = false, error = { kind = "failed", message = terr } } end
  req.user = user
  return 200, { ok = true, result = { user = user, token = token, idle_s = self.idle_s, max_s = self.max_s } },
    { ["set-cookie"] = self:cookie(token) }
end

-- logout(req): the session of the request ends
function M:logout(req)
  if req.session then os.remove(self:session_path(req.session)) end
  return 200, { ok = true, result = { user = req.user, session = req.session and "ended" or "none" } },
    { ["set-cookie"] = self:cookie(nil) }
end

return M

-- vim: ts=2 et sw=2 ft=lua
