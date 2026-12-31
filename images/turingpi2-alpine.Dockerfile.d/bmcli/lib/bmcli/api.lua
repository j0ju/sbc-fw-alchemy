-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- The REST API server: routes from the API marks of the command tables
-- (cli.lua), requests to actions.lua, results as JSON.
--  * api.handle(req, env): one parsed request -> status, headers, body;
--    no sockets, testable as it is
--  * api.listen(spec), api.serve(fds, opts): the listeners (unix socket,
--    TCP), one forked process per connection (Connection: close)
--
-- Answers: { ok, result, log = { { level, message } }, error = { kind,
-- message, ... } }; the HTTP status from the error kind (api.STATUS). A
-- request: GET with a query (?nodes=1,3), POST with a JSON object
-- (Content-Type: application/json, {"nodes":[1,3],"delay":2}); query
-- and body fields mix, the body wins. dry=1|true: a dry run, the changes
-- it would make in log.

local actions = require("bmcli.actions")
local http = require("bmcli.http")
local logm = require("bmcli.log")

local api = {}

api.STATUS = { usage = 400, unsupported = 422, busy = 409, state = 409, notfound = 404, failed = 500 }

--- routes ---

-- { [path] = { path, method, call, req, seconds, fields } } from the API
-- marks of the command tables, under /api/v1; "status" also on the table's
-- path; tables named in ALIASES skipped
function api.routes(commands)
  local routes = {}
  local function walk(t, path)
    if type(t.API) == "table" then
      for action, spec in pairs(t.API) do
        local function add(p)
          routes[p] = { path = p, method = spec.method, call = spec.call, req = spec.req,
            seconds = spec.seconds, fields = spec.fields }
        end
        add(path .. "/" .. action)
        if action == "status" then add(path) end
      end
    end
    for k, v in pairs(t) do
      if type(k) == "string" and k:find("^%l") and type(v) == "table" and not (t.ALIASES and t.ALIASES[k]) then
        walk(v, path .. "/" .. k)
      end
    end
  end
  walk(commands, "/api/v1")
  return routes
end

--- JSON ---

local cjson_ok, cjson = pcall(require, "cjson")

-- plain data as JSON. Our own encoder: cjson 2.1.0 writes every empty
-- table as {} and has no way to mark an array. Here an empty table is []
-- (most are lists: log, actions, missing; [] does no harm where an object
-- is expected), tables with keys 1..n are arrays, every other table an
-- object with string keys, sorted (node maps like { [1] = ..., [3] = ... }
-- become { "1": ..., "3": ... }). NaN and infinity: null.
local ESC = { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n",
  ["\r"] = "\\r", ["\t"] = "\\t" }
local function encode(v, out)
  local t = type(v)
  if v == nil then
    out[#out + 1] = "null"
  elseif t == "boolean" then
    out[#out + 1] = tostring(v)
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then
      out[#out + 1] = "null"
    elseif math.type(v) == "integer" then
      out[#out + 1] = tostring(v)
    else
      out[#out + 1] = string.format("%.14g", v)
    end
  elseif t == "string" then
    out[#out + 1] = '"' .. v:gsub('[%c"\\]', function(c)
      return ESC[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
  elseif t == "table" then
    local n, ints = 0, true
    for k in pairs(v) do
      n = n + 1
      if math.type(k) ~= "integer" or k < 1 then ints = false end
    end
    if n == 0 then
      out[#out + 1] = "[]"
    elseif ints and #v == n then
      out[#out + 1] = "["
      for i = 1, n do
        if i > 1 then out[#out + 1] = "," end
        encode(v[i], out)
      end
      out[#out + 1] = "]"
    else
      local keys = {}
      for k in pairs(v) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      local byname = {}
      for k, x in pairs(v) do byname[tostring(k)] = x end
      out[#out + 1] = "{"
      for i, k in ipairs(keys) do
        if i > 1 then out[#out + 1] = "," end
        encode(k, out)
        out[#out + 1] = ":"
        encode(byname[k], out)
      end
      out[#out + 1] = "}"
    end
  else
    error("JSON: cannot encode a " .. t)
  end
end

function api.encode(v)
  local out = {}
  encode(v, out)
  return table.concat(out)
end

-- cjson.null -> nil, recursively
local function denull(v)
  if v == cjson.null then return nil end
  if type(v) ~= "table" then return v end
  for k, x in pairs(v) do v[k] = denull(x) end
  return v
end

function api.decode(s)
  local ok, v = pcall(cjson.decode, s)
  if not ok then return nil, tostring(v) end
  return denull(v)
end

--- one request ---

local function answer(status, obj, headers)
  local h = { ["content-type"] = "application/json" }
  for k, v in pairs(headers or {}) do h[k] = v end
  return status, h, api.encode(obj) .. "\n"
end

local function fail(status, kind, msg, extra)
  local e = { kind = kind, message = msg }
  for k, v in pairs(extra or {}) do e[k] = v end
  return answer(status, { ok = false, error = e })
end

-- GET /api/v1: the routes and the board's limits
local function describe(env)
  local ctx, cerr = env.context({})
  if not ctx then return fail(500, "failed", cerr and cerr.errmsg or "no context") end
  local p = ctx.ops.p
  local list = {}
  for path, r in pairs(env.routes) do
    local x = { path = path, method = r.method, seconds = r.seconds, fields = r.fields }
    list[#list + 1] = x
  end
  table.sort(list, function(a, b) return a.path < b.path end)
  local u = p.usb or {}
  return answer(200, { ok = true, result = {
    board = p.name, model = p.model, nodes = p.nodes,
    limits = { msd_max = u.msd_max or (p.usb and 1) or 0, mux = u.mux and true or false,
      hub = u.hub and true or false },
    routes = list,
  } })
end

-- a JSON 1 decodes as 1.0 (cjson): numbers compare by value
local function truthy(v) return v == true or v == 1 or v == "1" or v == "true" or v == "yes" end

-- the state is the server's: problems saving it go to the server's log
-- (env.log: stderr or syslog), not into the answer's log; the result keeps
-- them as data (saved, flush_error), client.lua drops them
function api.state_log(lg, res)
  if not lg or type(res) ~= "table" then return end
  local s = res.saved
  if type(s) == "table" then
    if s.error then lg:warning("state not saved: %s", s.error.errmsg or "?") end
    if s.flush_error then
      lg:warning("state not flushed to %s: %s", s.path or "?", s.flush_error.errmsg or "?")
    end
  end
  for _, it in ipairs(type(res.nodes) == "table" and res.nodes or {}) do
    if type(it) == "table" and type(it.flush_error) == "table" then
      lg:warning("state not flushed: %s", it.flush_error.errmsg or "?")
    end
  end
end

-- the fields of a request: the query, then (POST) the JSON body object
-- returns params | nil, status, headers, body (the refusal)
local function fields(req, post)
  local params = {}
  for k, v in pairs(req.query or {}) do params[k] = v end
  if post then
    local ctype = ((req.headers or {})["content-type"] or ""):match("^%s*([^;%s]*)"):lower()
    if ctype ~= "application/json" then
      return nil, fail(415, "usage", "send Content-Type: application/json")
    end
    if req.body and req.body:find("%S") then
      local body, derr = api.decode(req.body)
      if body == nil and derr then return nil, fail(400, "usage", "JSON: " .. derr) end
      if type(body) ~= "table" or (#body > 0) then return nil, fail(400, "usage", "JSON: expected an object") end
      for k, v in pairs(body) do params[k] = v end
    end
  end
  return params
end

--- static files: the GUI and the docs ---

api.WWW = "/opt/bmcli/www"
api.STATIC = { gui = true, docs = true }
api.TYPES = {
  html = "text/html; charset=utf-8", css = "text/css; charset=utf-8",
  js = "text/javascript; charset=utf-8", svg = "image/svg+xml", png = "image/png",
  json = "application/json", txt = "text/plain; charset=utf-8", woff2 = "font/woff2",
}
local STATIC_HEADERS = {
  ["content-security-policy"] = "default-src 'self'",
  ["x-content-type-options"] = "nosniff",
  ["x-frame-options"] = "DENY",
  ["cache-control"] = "no-cache",
}

local function plain(status, text, extra)
  local h = { ["content-type"] = "text/plain; charset=utf-8" }
  for k, v in pairs(STATIC_HEADERS) do h[k] = v end
  for k, v in pairs(extra or {}) do h[k] = v end
  return status, h, text .. "\n"
end

-- "/" -> /gui/, /gui/... and /docs/... from root (api_www=): GET and HEAD,
-- no login (no board data in them). req.path is decoded (http.lua): only
-- [%w._/-], no "." or ".." segment, regular files, no symlinks; a
-- directory serves its index.html. returns status, headers, body | nil (not a static path)
function api.static(req, root)
  local path = req.path
  if path == "/" then return plain(302, "see /gui/", { location = "/gui/" }) end
  local top = path:match("^/([^/]+)")
  if not top or not api.STATIC[top] then return nil end
  if req.method ~= "GET" and req.method ~= "HEAD" then
    return plain(405, "use GET", { allow = "GET, HEAD" })
  end
  local function nf() return plain(404, "not found: " .. path) end
  if not root then return nf() end
  if not path:find("^[%w._/-]+$") then return nf() end
  for seg in path:gmatch("[^/]+") do
    if seg == "." or seg == ".." then return nf() end
  end
  if path:find("//", 1, true) then return nf() end
  local stat = require("posix.sys.stat")
  local file = root .. path
  local st = stat.lstat(file)
  if st and stat.S_ISDIR(st.st_mode) ~= 0 then
    -- relative links need the slash
    if not path:find("/$") then return plain(301, "see " .. path .. "/", { location = path .. "/" }) end
    file = file .. "index.html"
    st = stat.lstat(file)
  end
  if not st or stat.S_ISREG(st.st_mode) == 0 then return nf() end
  local fh = io.open(file, "rb")
  if not fh then return nf() end
  local data = fh:read("a") or ""
  fh:close()
  local h = { ["content-type"] = api.TYPES[file:match("%.(%w+)$") or ""] or "application/octet-stream",
    ["content-length"] = tostring(#data) }
  for k, v in pairs(STATIC_HEADERS) do h[k] = v end
  if req.method == "HEAD" then return 200, h, "" end
  return 200, h, data
end

-- env: routes (api.routes), context(opts) -> ctx | nil, err (a fresh ctx
-- per request; opts: dry, dry_out), auth (auth.lua object: check, login,
-- logout; nil: no authentication), log (the server's logger: state save
-- problems), www (the root of /gui/ and /docs/, nil: none). Sets req.user.
-- returns status, headers, body
function api.handle(req, env)
  if not cjson_ok then return 500, { ["content-type"] = "text/plain" }, "lua5.4-cjson is missing\n" end
  local sst, sh, sb = api.static(req, env.www)
  if sst then return sst, sh, sb end
  -- no gsub("/+$"): unanchored, it backtracks, O(n^2) on "//...//x" before
  -- auth (1.4 s CPU for 16 KiB; security audit run-2)
  local e = #req.path
  while e > 0 and req.path:byte(e) == 47 do e = e - 1 end
  local path = req.path:sub(1, e)
  if env.auth then
    if path == "/api/v1/login" then
      if req.method ~= "POST" then return fail(405, "usage", "use POST") end
      local params, st, h, b = fields(req, true)
      if not params then return st, h, b end
      local s2, obj, hdr = env.auth:login(req, params)
      return answer(s2, obj, hdr)
    end
    local ok, st, msg, hdr = env.auth:check(req, path)
    if not ok then
      local s, h, b = fail(st or 401, st == 403 and "forbidden" or (st == 503 and "failed" or "unauthorized"),
        msg or "authentication required")
      for k, v in pairs(hdr or {}) do h[k] = v end
      -- a script (the GUI: X-Requested-With) shows its own login: no
      -- browser dialog
      if (req.headers or {})["x-requested-with"] then h["www-authenticate"] = nil end
      return s, h, b
    end
    if path == "/api/v1/logout" then
      if req.method ~= "POST" then return fail(405, "usage", "use POST") end
      local params, st2, h2, b2 = fields(req, true)
      if not params then return st2, h2, b2 end
      local s2, obj, hdr2 = env.auth:logout(req)
      return answer(s2, obj, hdr2)
    end
  end
  if path == "/api/v1" then
    if req.method ~= "GET" then return fail(405, "usage", "use GET", nil) end
    return describe(env)
  end
  -- Prometheus (metrics.lua): text, read only
  if path == "/metrics" then
    if req.method ~= "GET" then
      local s, h, b = fail(405, "usage", "use GET")
      h.allow = "GET"
      return s, h, b
    end
    local ctx, cerr = env.context({})
    if not ctx then return fail(500, "failed", cerr and cerr.errmsg or "no context") end
    local ok, text = pcall(require("bmcli.metrics").collect, ctx)
    if not ok then
      ctx.log:err("metrics: %s", tostring(text))
      return fail(500, "failed", "metrics: " .. tostring(text))
    end
    return 200, { ["content-type"] = require("bmcli.metrics").CONTENT_TYPE }, text
  end
  local route = env.routes[path]
  if not route then return fail(404, "notfound", "no such resource: " .. req.path) end
  if req.method ~= route.method then
    local s, h, b = fail(405, "usage", string.format("%s %s: use %s", req.method, path, route.method))
    h.allow = route.method
    return s, h, b
  end

  local params, fst, fh, fb = fields(req, route.method == "POST")
  if not params then return fst, fh, fb end
  local known = { nodes = true, dry = true }
  for _, w in ipairs(route.seconds or {}) do known[w] = true end
  for _, f in ipairs(route.fields or {}) do known[f] = true end
  for k in pairs(params) do
    if not known[k] then return fail(400, "usage", string.format("unknown field '%s'", tostring(k))) end
  end

  -- a fresh context, its log collected for the answer
  local collected = {}
  local dry = truthy(params.dry)
  local ctx, cerr = env.context({ dry = dry, dry_out = function(line)
    collected[#collected + 1] = { level = "info", message = line, dry = true }
  end })
  if not ctx then return fail(500, "failed", cerr and cerr.errmsg or "no context") end
  ctx.log:add({ name = "answer", level = logm.SEVERITIES.info, write = function(sev, msg)
    collected[#collected + 1] = { level = logm.NAMES[sev], message = msg }
  end })

  -- the request of the action
  local areq = {}
  for k, v in pairs(route.req or {}) do areq[k] = v end
  if params.nodes ~= nil then
    local list, ne = actions.parse_nodes(params.nodes, ctx.ops.p.nodes)
    if not list then return fail(400, "usage", ne.errmsg) end
    areq.nodes = list
  end
  for _, w in ipairs(route.seconds or {}) do
    if params[w] ~= nil then
      local sec = tonumber(params[w])
      -- finite, not negative; the upper limit is the action's (MAX_WAIT_MS)
      if not sec or sec ~= sec or sec < 0 or sec == math.huge or sec > 1e9 then
        return fail(400, "usage", w .. ": expected seconds")
      end
      areq[w .. "_ms"] = math.floor(sec * 1000)
    end
  end
  for _, f in ipairs(route.fields or {}) do areq[f] = params[f] end

  local ok, res, ae = pcall(actions[route.call], ctx, areq)
  if not ok then
    ctx.log:err("internal error: %s", tostring(res))
    return fail(500, "failed", "internal error: " .. tostring(res))
  end
  api.state_log(env.log, res)
  if ae then
    local kind = actions.kind(ae)
    return answer(api.STATUS[kind] or 500, { ok = false, result = res, log = collected,
      error = { kind = kind, message = ae.errmsg, exitcode = ae.exitcode, limit = ae.limit, holder = ae.holder } })
  end
  return answer(200, { ok = true, result = res, log = collected })
end

--- listeners ---

local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")

-- "unix:/run/bmcli/api.sock", "[::]:8080", "0.0.0.0:8080", ":8080" (all
-- addresses), "tls::443", "tls:ADDR:PORT", "tls:[ADDR6]:PORT" (HTTPS, the
-- certificate from api_tls_cert=) -> { unix = path } | { host, port, tls }
-- | nil, err
function api.parse_listen(s)
  local p = s:match("^unix:(.+)$")
  if p then return { unix = p } end
  local rest = s:match("^tls:(.+)$")
  local h, port = (rest or s):match("^%[([^%]]*)%]:(%d+)$")
  if not h then h, port = (rest or s):match("^([^:]*):(%d+)$") end
  if not port or tonumber(port) > 65535 then
    return nil, { errmsg = "listen: expected unix:PATH, [tls:]ADDR:PORT, [tls:][ADDR6]:PORT or [tls:]:PORT, got '"
      .. s .. "'", exitcode = 1, kind = "usage" }
  end
  return { host = (h ~= "" and h or "::"), port = tonumber(port), tls = rest and true or nil }
end

-- spec (api.parse_listen) -> fd | nil, err; a unix socket gets mode
-- spec.mode (default 0600); it must not exist (api.unix_free, api.run)
function api.listen(spec)
  local function e(m) return nil, { errmsg = "listen: " .. m, exitcode = 2, kind = "failed" } end
  if spec.unix then
    local fd, se = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0)
    if not fd then return e(tostring(se)) end
    local ok, be = socket.bind(fd, { family = socket.AF_UNIX, path = spec.unix })
    if not ok then unistd.close(fd); return e(spec.unix .. ": " .. tostring(be)) end
    require("posix.sys.stat").chmod(spec.unix, spec.mode or tonumber("600", 8))
    local lok, le = socket.listen(fd, 16)
    if not lok then unistd.close(fd); return e(tostring(le)) end
    return fd
  end
  local addrs, ge = socket.getaddrinfo(spec.host, tostring(spec.port),
    { family = socket.AF_UNSPEC, socktype = socket.SOCK_STREAM, flags = socket.AI_PASSIVE })
  if not addrs then return e(string.format("%s:%d: %s", spec.host, spec.port, tostring(ge))) end
  local a = addrs[1]
  local fd, se = socket.socket(a.family, socket.SOCK_STREAM, 0)
  if not fd then return e(tostring(se)) end
  socket.setsockopt(fd, socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
  if a.family == socket.AF_INET6 then socket.setsockopt(fd, socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0) end
  local ok, be = socket.bind(fd, a)
  if not ok then unistd.close(fd); return e(string.format("%s:%d: %s", spec.host, spec.port, tostring(be))) end
  local lok, le = socket.listen(fd, 16)
  if not lok then unistd.close(fd); return e(tostring(le)) end
  return fd
end

-- a unix socket path before listening: true (free) | true, "stale" (a
-- socket nobody answers on, removed) | nil, err (a server answers on it,
-- or it is no socket)
function api.unix_free(path)
  local stat = require("posix.sys.stat")
  local st = stat.lstat(path)
  if not st then return true end
  if stat.S_ISSOCK(st.st_mode) == 0 then
    return nil, { errmsg = path .. ": exists and is no socket", exitcode = 2, kind = "state" }
  end
  local fd = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0)
  local ok = fd and socket.connect(fd, { family = socket.AF_UNIX, path = path })
  if fd then unistd.close(fd) end
  if ok then
    return nil, { errmsg = path .. ": an API server answers on it already", exitcode = 2, kind = "busy" }
  end
  os.remove(path)
  return true, "stale"
end

local function peer_name(addr)
  if not addr then return "-" end
  if addr.family == socket.AF_UNIX then return "unix" end
  if addr.family == socket.AF_INET6 then return "[" .. tostring(addr.addr) .. "]:" .. tostring(addr.port) end
  return tostring(addr.addr) .. ":" .. tostring(addr.port)
end

-- one connection, in the forked process (fd: the socket, or a TLS
-- connection of tls.lua)
local function connection(fd, peer, opts, t0)
  t0 = t0 or http.now_ms()
  local req, st, msg = http.read_request(fd, { timeout_ms = opts.timeout_ms, max_body = opts.max_body })
  local status, user = st, "-"
  if req then
    req.peer = peer
    local ok, s, h, b = pcall(opts.handle, req)
    if not ok then
      opts.log:err("internal error: %s", tostring(s))
      s, h, b = 500, { ["content-type"] = "application/json" },
        '{"ok":false,"error":{"kind":"failed","message":"internal error"}}\n'
    end
    status, user = s, req.user or "-"
    http.write_response(fd, s, h, b)
    if req.auth_failed then
      -- control characters out: the name is the client's
      opts.log:warning("api: failed login from %s as %s", peer, api.printable(req.auth_failed))
    end
  elseif st then
    http.write_response(fd, st, { ["content-type"] = "application/json" },
      api.encode({ ok = false, error = { kind = "usage", message = msg } }) .. "\n")
  end
  if status then
    -- the target and user as the client sent them: control characters out
    -- (an ESC sequence would reach a terminal reading the log)
    opts.log:info("%s %s %s %d %s %dms", peer, req and req.method or "-", api.printable(req and req.target or "-"),
      status, api.printable(user), http.now_ms() - t0)
  end
  return req and req.auth_failed and api.EXIT_AUTH_FAILED or 0
end

-- s with control characters (C0, DEL) as "?", for log lines
function api.printable(s) return (tostring(s):gsub("[%c\127]", "?")) end

-- the failed logins of host within FAIL_WINDOW_S before t (older ones
-- dropped, the entry too when none is left)
function api.recent_fails(fails, host, t)
  local keep = {}
  for _, x in ipairs(fails[host] or {}) do
    if x + api.FAIL_WINDOW_S > t then keep[#keep + 1] = x end
  end
  fails[host] = #keep > 0 and keep or nil
  return #keep
end

-- drops the hosts without recent failed logins and the warnings that ran
-- out: the tables would else grow with every address ever refused
function api.prune_fails(fails, warned, t)
  local hosts = {}
  for h in pairs(fails) do hosts[#hosts + 1] = h end
  for _, h in ipairs(hosts) do api.recent_fails(fails, h, t) end
  for h, u in pairs(warned) do
    if u < t then warned[h] = nil end
  end
end

-- the exit code of a request process whose credentials were wrong: the
-- server counts them per address
api.EXIT_AUTH_FAILED = 3
-- TCP limits: requests at once; failed logins per address and minute, then
-- 429 for the rest of that minute (the local unix socket has none)
api.MAX_CONN = 16
-- of them from one address (IPv6: one /64) at most: one peer cannot take
-- all (security audit run-2)
api.MAX_CONN_HOST = 4
api.MAX_FAIL = 10
-- failed logins of all addresses together per minute; past it, an address
-- with a failed login of its own is refused at once (a guesser spread
-- over many addresses gets one try per address and minute)
api.MAX_FAIL_ALL = 60
api.ALL_FAILS = "*"
api.FAIL_WINDOW_S = 60

-- a short answer without a fork (limits); closing at once with the
-- client's request unread would reset the connection and lose the answer:
-- half closed now (the client reads to EOF), closed by the caller later
local function busy(fd, status, msg)
  http.write_response(fd, status, { ["content-type"] = "application/json", ["retry-after"] = "60" },
    api.encode({ ok = false, error = { kind = "busy", message = msg } }) .. "\n")
end
local function refuse_now(fd, status, msg)
  busy(fd, status, msg)
  socket.shutdown(fd, socket.SHUT_WR)
end

-- a TLS connection, in the forked process: the handshake, then the request
-- as any; locked: its address has too many failed logins, 429 (after the
-- request is read: an unread one would reset the connection)
local function tls_connection(fd, peer, opts, locked)
  local t0 = http.now_ms()
  local c, why = require("bmcli.tls").accept(opts.tls_ctx, fd, opts.handshake_ms)
  if not c then
    opts.log:info("api: %s: TLS %s", peer, why)
    return 0
  end
  local r = 0
  if locked then
    http.read_request(c, { timeout_ms = 2000, max_body = opts.max_body })
    busy(c, 429, "too many failed logins, try again later")
  else
    r = connection(c, peer, opts, t0)
  end
  c:close()
  return r
end

local function peer_host(addr)
  return addr and addr.addr and tostring(addr.addr) or "-"
end

-- the address a per-address limit counts: IPv4 (also IPv4-mapped IPv6) as
-- it is, IPv6 as its /64 (a host has many of those)
function api.host_key(host)
  local v4 = host:match("^::[fF][fF][fF][fF]:(%d+%.%d+%.%d+%.%d+)$")
  if v4 then return v4 end
  if not host:find(":", 1, true) then return host end
  local a, b = host:match("^(.-)::(.*)$")
  local head = {}
  for g in (a or host):gmatch("[^:]+") do head[#head + 1] = g end
  if a then
    local tail = 0
    for _ in b:gmatch("[^:]+") do tail = tail + 1 end
    for _ = 1, 8 - #head - tail do head[#head + 1] = "0" end
    for g in b:gmatch("[^:]+") do head[#head + 1] = g end
  end
  local t = {}
  for i = 1, 4 do t[i] = string.format("%x", tonumber(head[i] or "0", 16) or 0) end
  return table.concat(t, ":") .. "::/64"
end

-- serves the listener fds until SIGTERM or SIGINT (returns true) or SIGUSR1
-- (returns "reexec": the caller execs itself again). opts: handle(req) ->
-- status, headers, body; log (bmcli.log logger: access lines at info);
-- unix (paths to remove at the end); timeout_ms, max_body; on_ready();
-- max_conn, max_conn_host, max_fail, max_fail_all (TCP, default
-- api.MAX_CONN, api.MAX_CONN_HOST, api.MAX_FAIL, api.MAX_FAIL_ALL); tls (fd ->
-- true: the tls: listeners), tls_ctx (tls.context)
function api.serve(fds, opts)
  local poll = require("posix.poll")
  local signal = require("posix.signal")
  local wait = require("posix.sys.wait")
  local stop, reexec = false, false
  signal.signal(signal.SIGTERM, function() stop = true end)
  signal.signal(signal.SIGINT, function() stop = true end)
  signal.signal(signal.SIGUSR1, function() stop, reexec = true, true end)
  signal.signal(signal.SIGPIPE, signal.SIG_IGN)
  local pfds = {}
  for _, fd in ipairs(fds) do pfds[fd] = { events = { IN = true } } end
  local max_conn, max_fail = opts.max_conn or api.MAX_CONN, opts.max_fail or api.MAX_FAIL
  local max_host = opts.max_conn_host or api.MAX_CONN_HOST
  local max_fail_all = opts.max_fail_all or api.MAX_FAIL_ALL
  local children, tcp_children = {}, 0 -- pid -> host (nil for unix)
  local per_host = {}                   -- api.host_key -> request processes
  local fails, warned = {}, {}          -- host -> { times }, host -> until
  local closing = {}                     -- refused: { fd, at }, closed 1 s later (64 at most)
  local function refused(fd)
    closing[#closing + 1] = { fd = fd, at = os.time() + 1 }
    if #closing > 64 then unistd.close(table.remove(closing, 1).fd) end
  end
  local function recent(host) return api.recent_fails(fails, host, os.time()) end
  local next_prune = os.time() + api.FAIL_WINDOW_S
  if opts.on_ready then opts.on_ready() end
  while not stop do
    local n = poll.poll(pfds, 1000)
    if stop then break end
    while closing[1] and closing[1].at <= os.time() do unistd.close(table.remove(closing, 1).fd) end
    if os.time() >= next_prune then
      api.prune_fails(fails, warned, os.time())
      next_prune = os.time() + api.FAIL_WINDOW_S
    end
    -- reap the finished request processes first: they count no more
    while true do
      local pid, how, code = wait.wait(-1, wait.WNOHANG)
      if not pid or pid == 0 then break end
      local host = children[pid]
      if host then
        tcp_children = tcp_children - 1
        local k = api.host_key(host)
        per_host[k] = (per_host[k] or 1) > 1 and per_host[k] - 1 or nil
        if how == "exited" and code == api.EXIT_AUTH_FAILED then
          -- per address (IPv6: per /64, as the request slots) and in all
          for _, fk in ipairs({ k, api.ALL_FAILS }) do
            recent(fk)
            fails[fk] = fails[fk] or {}
            table.insert(fails[fk], os.time())
          end
        end
      end
      children[pid] = nil
    end
    if n and n > 0 then
      for fd, p in pairs(pfds) do
        if p.revents and p.revents.IN then
          local cfd, addr = socket.accept(fd)
          local host = addr and addr.family ~= socket.AF_UNIX and peer_host(addr) or nil
          local tls = opts.tls and opts.tls[fd]
          local locked = false
          local full = host and (tcp_children >= max_conn or (per_host[api.host_key(host)] or 0) >= max_host)
          if cfd and full and tls then
            -- no answer without a handshake, none in the server: closed
            unistd.close(cfd)
            cfd = nil
          elseif cfd and host and (recent(api.host_key(host)) >= max_fail
            or (recent(api.host_key(host)) > 0 and recent(api.ALL_FAILS) >= max_fail_all)) then
            local k = api.host_key(host)
            if (warned[k] or 0) < os.time() then
              if recent(k) >= max_fail then
                opts.log:warning("api: %s: %d failed logins within %ds, refused for now", k, max_fail,
                  api.FAIL_WINDOW_S)
              else
                opts.log:warning("api: %s: refused for now, %d failed logins of all within %ds", k,
                  recent(api.ALL_FAILS), api.FAIL_WINDOW_S)
              end
              warned[k] = os.time() + api.FAIL_WINDOW_S
            end
            if tls then
              -- the 429 over TLS: in the request process
              locked = true
            else
              refuse_now(cfd, 429, "too many failed logins, try again later")
              refused(cfd)
              cfd = nil
            end
          elseif cfd and full then
            refuse_now(cfd, 503, "too many requests at once, try again")
            refused(cfd)
            cfd = nil
          end
          if cfd then
            local pid = unistd.fork()
            if pid == 0 then
              for _, l in ipairs(fds) do unistd.close(l) end
              signal.signal(signal.SIGTERM, signal.SIG_DFL)
              signal.signal(signal.SIGINT, signal.SIG_DFL)
              signal.signal(signal.SIGUSR1, signal.SIG_DFL)
              local ok, e
              if tls then
                ok, e = pcall(tls_connection, cfd, peer_name(addr), opts, locked)
              else
                ok, e = pcall(connection, cfd, peer_name(addr), opts)
              end
              if not ok then opts.log:err("connection: %s", tostring(e)) end
              unistd.close(cfd)
              unistd._exit(ok and e or 0)
            end
            unistd.close(cfd)
            if not pid then
              opts.log:err("fork failed")
            else
              children[pid] = host or false
              if host then
                tcp_children = tcp_children + 1
                local k = api.host_key(host)
                per_host[k] = (per_host[k] or 0) + 1
              end
            end
          end
        end
      end
    end
  end
  for _, fd in ipairs(fds) do unistd.close(fd) end
  for _, c in ipairs(closing) do unistd.close(c.fd) end
  for _, p in ipairs(opts.unix or {}) do os.remove(p) end
  return reexec and "reexec" or true
end

-- the server: opens the listeners (o.listen: specs as api.parse_listen
-- takes them; parent dirs of unix sockets made 0755; stale sockets
-- removed), writes a new local token (auth.lua, o.env.auth), then serves
-- until SIGTERM / SIGINT, removes its sockets and the token file.
-- o: listen, log (server logger), env (api.handle's), on_ready, tls_cert,
-- tls_key (tls: listeners)
-- returns true | "reexec" (SIGUSR1) | nil, err (nothing could be opened,
-- all closed again)
function api.run(o)
  local stat = require("posix.sys.stat")
  local fds, unix, tls, tls_ctx = {}, {}, {}, nil
  local function undo(e)
    for _, fd in ipairs(fds) do unistd.close(fd) end
    for _, p in ipairs(unix) do os.remove(p) end
    return nil, e
  end
  if #o.listen == 0 then return nil, { errmsg = "api: nothing to listen on", exitcode = 1 } end
  for _, s in ipairs(o.listen) do
    local spec, pe = api.parse_listen(s)
    if not spec then return undo(pe) end
    -- the certificate first, once (read as root, the request processes
    -- inherit the context); a bad one: no server
    if spec.tls and not tls_ctx then
      local ce
      tls_ctx, ce = require("bmcli.tls").context({ cert = o.tls_cert, key = o.tls_key })
      if not tls_ctx then return undo({ errmsg = "api: " .. ce, exitcode = 2, kind = "failed" }) end
    end
    if spec.unix then
      local dir = spec.unix:match("^(.+)/[^/]*$")
      if dir and not stat.stat(dir) then stat.mkdir(dir, tonumber("755", 8)) end
      local free, why = api.unix_free(spec.unix)
      if not free then return undo(why) end
      if why == "stale" then o.log:warning("api: removed the stale socket %s", spec.unix) end
    end
    local fd, le = api.listen(spec)
    if not fd then return undo(le) end
    fds[#fds + 1] = fd
    if spec.unix then unix[#unix + 1] = spec.unix end
    if spec.tls then tls[fd] = true end
  end
  -- before the first request process is forked: they inherit it
  local A = o.env and o.env.auth
  if A and A.new_local_token then
    local ok, te = A:new_local_token()
    if not ok then return undo({ errmsg = "api: local token: " .. tostring(te), exitcode = 1 }) end
  end
  o.log:notice("api: serving %s", table.concat(o.listen, ", "))
  local r = api.serve(fds, { handle = function(req) return api.handle(req, o.env) end, log = o.log, unix = unix,
    on_ready = o.on_ready, max_conn = o.max_conn, max_conn_host = o.max_conn_host, max_fail = o.max_fail,
    max_fail_all = o.max_fail_all, tls = tls, tls_ctx = tls_ctx })
  if A and A.remove_local_token then A:remove_local_token() end
  if r == "reexec" then
    o.log:notice("api: SIGUSR1, executing itself again")
    return "reexec"
  end
  o.log:notice("api: stopped")
  return true
end

return api

-- vim: ts=2 et sw=2 ft=lua
