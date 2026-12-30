-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- auth.lua through api.handle, for tests/run.sh (mock environment):
-- unix socket, Basic auth, sessions (cookie, Bearer, logout, expiry),
-- static tokens with scopes, the local token, refusal delay. The checkpassword program is
-- tests/checkpassword.lua (admin / s3cret).
-- usage: lua5.4 tests/auth.lua TMPDIR

local dir = (arg[0]:match("^(.*)/[^/]*$") or ".")
package.path = dir .. "/../lib/?.lua;" .. package.path
local tmp = assert(arg[1], "usage: auth.lua TMPDIR")

local api = require("bmcli.api")
local auth = require("bmcli.auth")
local cli = require("bmcli.cli")
local http = require("bmcli.http")
local log = require("bmcli.log")

local checks, failed = 0, 0
local function check(cond, what)
  checks = checks + 1
  if not cond then
    failed = failed + 1
    print("FAIL: " .. what)
  end
end

local tokens = tmp .. "/static.token.db"
local f = assert(io.open(tokens, "w"))
f:write("# user:token:scopes\n",
  "prom:tok-metrics-0123456789:metrics\n",
  "ops:tok-node-0123456789:node\n",
  "all:tok-all-0123456789:*\n")
f:close()
local sessions = tmp .. "/sessions"
os.execute("rm -rf '" .. sessions .. "'")

-- the account check of sessions reads this shadow fixture (admin's entry
-- is what checkpassword.lua accepts; the hash is never checked here)
local shadow = tmp .. "/shadow"
local function set_shadow(line)
  local sf = assert(io.open(shadow, "w"))
  sf:write("root:*:20000:0:99999:7:::\n", line and (line .. "\n") or "")
  sf:close()
end
set_shadow("admin:$6$salt$old:20000:0:99999:7:::")

local A = auth.new({ auth_cmd = { "lua5.4", dir .. "/checkpassword.lua" }, tokens_file = tokens,
  sessions_dir = sessions, shadow_file = shadow, fail_delay_ms = 0 })
local env = { routes = api.routes(cli.commands), auth = A, context = function(o)
  return cli.context({ dry = o.dry, dry_out = o.dry_out, logger = function() return log.new() end }, "t")
end }

local function call(method, path, headers, body, peer)
  local h = {}
  for k, v in pairs(headers or {}) do h[k:lower()] = v end
  if body and not h["content-type"] then h["content-type"] = "application/json" end
  local p, q = path:match("^([^?]*)%??(.*)$")
  local req = { method = method, target = path, path = p, query = http.parse_query(q), headers = h,
    body = body or "", peer = peer or "10.0.0.2:4711" }
  local st, rh, b = api.handle(req, env)
  return st, api.decode(b), rh, req
end
local function basic(u, p) return { authorization = "Basic " .. require("bmcli.auth").b64(u .. ":" .. p) } end

-- base64
check(auth.base64_decode("YWRtaW46czNjcmV0") == "admin:s3cret", "base64 decode")
check(auth.base64_decode("YQ==") == "a" and auth.base64_decode("YWI=") == "ab", "base64 padding")
check(auth.b64("admin:s3cret") == "YWRtaW46czNjcmV0", "base64 encode")
-- padding stripped in linear time (gsub("=+$") backtracked: 1.4 s CPU for
-- 16 KiB before auth; security audit run-2)
do
  local t0 = os.clock()
  local r = auth.base64_decode(string.rep("=", 16300) .. "x")
  local cpu = os.clock() - t0
  check(r == nil, "base64: '=' inside is refused")
  check(cpu < 0.5, string.format("base64: 16 KiB of '=' in linear time (%.3f s CPU)", cpu))
  check(auth.base64_decode("YWI=\n") == "ab", "base64: padding and white space")
end

-- the unix socket: no credentials
local st, a, h, req = call("GET", "/api/v1/node", {}, nil, "unix")
check(st == 200 and req.user == "unix", "unix socket: allowed as unix")

-- TCP without credentials
st, a, h = call("GET", "/api/v1/node")
check(st == 401 and h["www-authenticate"] == 'Basic realm="bmcli"', "401 with WWW-Authenticate")

-- Basic
st, a, h, req = call("GET", "/api/v1/node", basic("admin", "s3cret"))
check(st == 200 and req.user == "admin", "Basic admin: 200")
st = call("GET", "/api/v1/node", basic("admin", "wrong"))
check(st == 401, "Basic wrong password: 401")
st, a = call("GET", "/api/v1/node", basic("admin", string.rep("x", 600)))
check(st == 401, "an overlong password: 401, not the helper's 503")
st, a = call("GET", "/api/v1/node", basic("broken", "x"))
check(st == 503 and a.error.message:find("not available"), "Basic, checkpassword 111: 503")
st = call("GET", "/api/v1/node", { authorization = "Basic !!!" })
check(st == 401, "Basic malformed: 401")
st = call("GET", "/api/v1/node", { authorization = "Basic " .. string.rep("A", 701) })
check(st == 401, "Basic longer than any credential: 401")

-- login, session by cookie and by Bearer, logout
st = call("GET", "/api/v1/login")
check(st == 405, "GET /api/v1/login: 405")
st, a = call("POST", "/api/v1/login", {}, '{"user":"admin"}')
check(st == 400, "login without password: 400")
st, a = call("POST", "/api/v1/login", {}, '{"user":"admin","password":"bad"}')
check(st == 401 and a.error.kind == "unauthorized", "login wrong password: 401")
st, a, h = call("POST", "/api/v1/login", {}, '{"user":"admin","password":"s3cret"}')
local token = a and a.result and a.result.token
check(st == 200 and token and token:find("^%x+$") and #token == 64, "login: 200, 64 hex token")
local sc = h and h["set-cookie"] or ""
check(sc:find("bmcli_session=" .. tostring(token), 1, true) and sc:find("HttpOnly") and sc:find("SameSite=Strict")
  and not sc:find("Secure"), "login: cookie HttpOnly, SameSite=Strict, no Secure")
local mode = require("posix.sys.stat").stat(sessions)
check(mode and (mode.st_mode & tonumber("777", 8)) == tonumber("700", 8), "sessions dir 0700")
st, a, h, req = call("GET", "/api/v1/node", { cookie = "x=1; bmcli_session=" .. token })
check(st == 200 and req.user == "admin", "session by cookie")
st, a, h, req = call("GET", "/api/v1/node", { authorization = "Bearer " .. token })
check(st == 200 and req.user == "admin", "session by Bearer")
st, a, h, req = call("POST", "/api/v1/node/power/on", { authorization = "Bearer " .. token }, '{"nodes":[1]}')
check(st == 200, "session: full access, POST power on 1")
call("POST", "/api/v1/node/power/off", { authorization = "Bearer " .. token }, '{"nodes":[1]}')
st, a, h = call("POST", "/api/v1/logout", { authorization = "Bearer " .. token }, "")
check(st == 200 and a.result.session == "ended" and h["set-cookie"]:find("Max-Age=0", 1, true),
  "logout: " .. tostring(st) .. " " .. require("bmcli.api").encode(a or {}))
st = call("GET", "/api/v1/node", { authorization = "Bearer " .. token })
check(st == 401, "after logout: 401")
check(not io.open(sessions .. "/" .. token), "logout removed the session file")

-- expiry: idle by mtime, absolute by the creation time
local function login()
  local _, x = call("POST", "/api/v1/login", {}, '{"user":"admin","password":"s3cret"}')
  return x.result.token
end
token = login()
local old = os.time() - 3600
require("posix.utime").utime(sessions .. "/" .. token, old, old)
st = call("GET", "/api/v1/node", { authorization = "Bearer " .. token })
check(st == 401 and not io.open(sessions .. "/" .. token), "idle session expired and removed")
-- a login (sweep) leaves the other sessions' idle time alone
token = login()
old = os.time() - 1000
require("posix.utime").utime(sessions .. "/" .. token, old, old)
login()
check(require("posix.sys.stat").stat(sessions .. "/" .. token).st_mtime == old, "sweep: other sessions not touched")
token = login()
f = assert(io.open(sessions .. "/" .. token, "w"))
f:write("admin ", os.time() - 50000, " -\n")
f:close()
st = call("GET", "/api/v1/node", { authorization = "Bearer " .. token })
check(st == 401, "session past max_s expired")
token = login()
st = call("GET", "/api/v1/node", { authorization = "Bearer " .. token:sub(1, 63) .. (token:sub(64) == "0" and "1" or "0") })
check(st == 401, "unknown token: 401")
st = call("GET", "/api/v1/node", { cookie = "bmcli_session=../../etc/passwd" })
check(st == 401, "path in the cookie: 401")

-- sessions end when the account changes (security audit 2026-12-06)
local function session_ok(t) return (call("GET", "/api/v1/node", { authorization = "Bearer " .. t })) == 200 end
local function first_line(t)
  local sf = io.open(sessions .. "/" .. t)
  local l = sf and sf:read("*l")
  if sf then sf:close() end
  return l or ""
end
token = login()
check(first_line(token):find("^admin %d+ %x+ %d+$") and session_ok(token), "session bound to the account mark")
set_shadow("admin:$6$salt$new:20000:0:99999:7:::")
check(not session_ok(token) and not io.open(sessions .. "/" .. token), "password changed: session ended")
token = login()
set_shadow("admin:!$6$salt$new:20000:0:99999:7:::")
check(not session_ok(token), "account locked (passwd -l): session ended")
set_shadow("admin:$6$salt$new:20000:0:99999:7:::")
token = login()
set_shadow(nil)
check(not session_ok(token), "user removed: session ended")
set_shadow("admin:$6$salt$new:20000:0:99999:7::1:")
token = login()
check(first_line(token):find(" ! %d+$") and not session_ok(token), "expired in shadow: session never valid")
set_shadow("admin:$6$salt$new:20000:0:99999:7:::")
token = login()
f = assert(io.open(sessions .. "/" .. token, "w"))
f:write("admin ", os.time(), "\n")
f:close()
check(not session_ok(token), "old session format without a mark: 401")
set_shadow(nil)
token = login()
check(first_line(token):find(" %- %d+$") and session_ok(token), "user not in shadow (other backend): mark -, valid")
A.shadow_file = tmp .. "/no-such-shadow"
check(session_ok(token), "mark -: not checked again")
set_shadow("admin:$6$salt$new:20000:0:99999:7:::")
A.shadow_file = shadow

-- the PAM account phase, again every recheck_s (security audit run-2)
check(auth.new({}).account_cmd[2] == "-a" and auth.new({}).account_cmd[3] == "bmcli-api",
  "account_cmd: derived from our PAM helper")
check(A.account_cmd == nil and auth.new({ auth_cmd = { "/x/bmcli-checkpassword-pam", "s" },
  account_cmd = false }).account_cmd == false, "account_cmd: not derived from another program, false: none")
local deny = tmp .. "/deny"
os.remove(deny)
A.account_cmd = { "lua5.4", dir .. "/checkpassword.lua", "-a", deny }
local function set_checked(t, when)
  local l = first_line(t)
  local sf = assert(io.open(sessions .. "/" .. t, "w"))
  sf:write((l:gsub("%d+$", tostring(when))), "\n")
  sf:close()
end
for _, mk in ipairs({ "shadow", "-" }) do
  set_shadow(mk == "shadow" and "admin:$6$salt$new:20000:0:99999:7:::" or nil)
  token = login()
  local wd = io.open(deny, "w"); wd:write("removed from the group\n"); wd:close()
  check(session_ok(token), mk .. ": within recheck_s: not checked again")
  set_checked(token, os.time() - 61)
  check(not session_ok(token) and not io.open(sessions .. "/" .. token),
    mk .. ": PAM refuses the account: session ended")
  os.remove(deny)
  token = login()
  set_checked(token, os.time() - 61)
  check(session_ok(token) and tonumber(first_line(token):match("(%d+)$")) >= os.time() - 1,
    mk .. ": PAM lets in: checked time renewed")
  wd = io.open(deny, "w"); wd:write("broken\n"); wd:close()
  set_checked(token, os.time() - 61)
  check(session_ok(token) and io.open(sessions .. "/" .. token), mk .. ": temporary PAM error: session kept")
  os.remove(deny)
end
set_shadow("admin:$6$salt$new:20000:0:99999:7:::")
A.account_cmd = nil
local A2 = auth.new({ cookie_secure = true })
check(A2:cookie("ab"):find("; Secure"), "cookie_secure: Secure")

-- static tokens and scopes
st, a, h, req = call("GET", "/api/v1", { authorization = "Bearer tok-metrics-0123456789" })
check(st == 200 and req.user == "prom", "metrics token: GET /api/v1 allowed")
st = call("GET", "/metrics", { authorization = "Bearer tok-metrics-0123456789" })
check(st == 200, "metrics token: GET /metrics 200")
st = call("GET", "/metrics", { authorization = "Bearer tok-node-0123456789" })
check(st == 403, "node token: GET /metrics 403")
st = call("GET", "/metrics")
check(st == 401, "GET /metrics without login: 401")
st, a = call("GET", "/api/v1/node", { authorization = "Bearer tok-metrics-0123456789" })
check(st == 403 and a.error.kind == "forbidden", "metrics token: /api/v1/node 403")
st, a, h, req = call("GET", "/api/v1/node/power?nodes=1", { authorization = "Bearer tok-node-0123456789" })
check(st == 200 and req.user == "ops" and req.scopes[1] == "node", "node token: /api/v1/node/power 200")
st = call("POST", "/api/v1/node/power/on", { authorization = "Bearer tok-node-0123456789" }, '{"nodes":[1],"dry":1}')
check(st == 200, "node token: POST in node")
st = call("GET", "/api/v1/board", { authorization = "Bearer tok-node-0123456789" })
check(st == 403, "node token: /api/v1/board 403")
st = call("GET", "/api/v1/board", { authorization = "Bearer tok-all-0123456789" })
check(st == 200, "* token: /api/v1/board 200")
check(auth.in_scope({ "metrics" }, "/metrics") and not auth.in_scope({ "metrics" }, "/metricsx")
  and not auth.in_scope({ "node" }, "/api/v1/nodes"), "scope prefixes on path boundaries")
check(not auth.in_scope({ "api" }, "/api/v1/node") and not auth.in_scope({ "api" }, "/api/v1/board")
  and not auth.in_scope({ "node" }, "/node") and not auth.in_scope({ "board" }, "/metrics"),
  "scopes only below /api/v1 (but metrics)")

-- the local token (turingpi.xyz known faults: "Anything on the board was
-- trusted without a login"): loopback never without a credential, the
-- token only from loopback, new at every start, a root only file
check(auth.loopback("127.0.0.1:80") and auth.loopback("127.1.2.3:1") and auth.loopback("[::1]:8080")
  and auth.loopback("[::ffff:127.0.0.1]:8080") and auth.loopback("[0:0:0:0:0:0:0:1]:1"),
  "loopback: 127/8, ::1, v4 mapped")
check(not auth.loopback("10.0.0.2:4711") and not auth.loopback("[::ffff:10.0.0.2]:1")
  and not auth.loopback("[fe80::1]:1") and not auth.loopback("unix") and not auth.loopback("1270.0.0.1:1")
  and not auth.loopback(nil), "loopback: not others")
st, a, h, req = call("GET", "/api/v1/node", {}, nil, "127.0.0.1:5000")
check(st == 401 and h["www-authenticate"], "loopback without credentials: 401")
st = call("GET", "/api/v1/node", {}, nil, "[::1]:5000")
check(st == 401, "::1 without credentials: 401")
local ltf = tmp .. "/run/local-token"
os.execute("rm -rf '" .. tmp .. "/run'")
local AL = auth.new({ auth_cmd = { "lua5.4", dir .. "/checkpassword.lua" }, tokens_file = tokens,
  sessions_dir = sessions, shadow_file = shadow, fail_delay_ms = 0, local_token_file = ltf })
env.auth = AL
check(AL:new_local_token() == true, "local token: written")
local lf = io.open(ltf, "r")
local ltok = lf and lf:read("*l")
if lf then lf:close() end
check(ltok and #ltok == 64 and ltok:find("^%x+$") and ltok == AL.local_token, "local token: 64 hex in the file")
local lst = require("posix.sys.stat").stat(ltf)
check(lst and (lst.st_mode & tonumber("777", 8)) == tonumber("600", 8), "local token: file mode 0600")
local lbear = { authorization = "Bearer " .. (ltok or "") }
st, a, h, req = call("GET", "/api/v1/node", lbear, nil, "127.0.0.1:5000")
check(st == 200 and req.user == "local" and not req.scopes, "local token from 127.0.0.1: full access as local")
st, a, h, req = call("POST", "/api/v1/node/power/on", lbear, '{"nodes":[1],"dry":1}', "[::1]:5000")
check(st == 200 and req.user == "local", "local token from ::1: POST")
st, a, h, req = call("GET", "/api/v1/board", lbear, nil, "[::ffff:127.0.0.1]:5000")
check(st == 200, "local token from a v4 mapped loopback address")
st, a, h, req = call("GET", "/api/v1/node", lbear, nil, "10.0.0.2:4711")
check(st == 401 and req.auth_failed and req.user == nil, "local token from elsewhere: 401, a failed login")
st = call("GET", "/api/v1/node", lbear, nil, "[fe80::1]:4711")
check(st == 401, "local token from a link local address: 401")
check(AL:new_local_token() == true and AL.local_token ~= ltok, "local token: a new one at the next start")
st = call("GET", "/api/v1/node", lbear, nil, "127.0.0.1:5000")
check(st == 401, "local token: the old one is void")
AL:remove_local_token()
check(not io.open(ltf, "r") and AL.local_token == nil, "local token: removed at stop")
st = call("GET", "/api/v1/node", lbear, nil, "127.0.0.1:5000")
check(st == 401, "local token: none after stop")
local AN = auth.new({ tokens_file = tokens, sessions_dir = sessions, fail_delay_ms = 0, local_token_file = false })
check(AN:new_local_token() == true and AN.local_token == nil, "local token: off (no file)")
env.auth = A

-- the refusal delay
local A3 = auth.new({ auth_cmd = { "lua5.4", dir .. "/checkpassword.lua" }, tokens_file = tokens,
  sessions_dir = sessions, fail_delay_ms = 300 })
env.auth = A3
local t0 = http.now_ms()
st = call("GET", "/api/v1/node", basic("admin", "nope"))
check(st == 401 and http.now_ms() - t0 >= 300, "refused login waits fail_delay_ms")

print(string.format("checks: %d, failed: %d", checks, failed))
os.exit(failed == 0 and 0 or 1)

-- vim: ts=2 et sw=2 ft=lua
