-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- "bmcli api start" as a process, for tests/run.sh (mock environment,
-- BMCLI_RUN_DIR set): default unix socket, TCP with auth (static token,
-- the local token: new per start, removed at stop),
-- a second server refused, a stale socket removed, SIGTERM removes the
-- socket, usage errors. usage: lua5.4 tests/apistart.lua TMPDIR

local dir = (arg[0]:match("^(.*)/[^/]*$") or ".")
package.path = dir .. "/../lib/?.lua;" .. package.path
local tmp = assert(arg[1], "usage: apistart.lua TMPDIR")
local bmcli = dir .. "/../bin/bmcli"
local run_dir = assert(os.getenv("BMCLI_RUN_DIR"), "BMCLI_RUN_DIR not set")
local sock = run_dir .. "/api.sock"

local api = require("bmcli.api")
local http = require("bmcli.http")
local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")
local signal = require("posix.signal")

local checks, failed = 0, 0
local function check(cond, what)
  checks = checks + 1
  if not cond then
    failed = failed + 1
    print("FAIL: " .. what)
  end
end

local function sh(cmd)
  local p = io.popen(cmd .. " 2>&1")
  local o = p:read("a")
  local _, _, rc = p:close()
  return rc, o
end
local function exists(p) return require("posix.sys.stat").lstat(p) ~= nil end
local function wait_for(fn, ms)
  for _ = 1, (ms or 5000) // 50 do
    if fn() then return true end
    os.execute("sleep 0.05")
  end
  return false
end

-- starts a server in the background: pid, its stderr file
local n = 0
local function start(args, env)
  n = n + 1
  local errf = string.format("%s/apistart.%d.err", tmp, n)
  local pidf = string.format("%s/apistart.%d.pid", tmp, n)
  os.execute(string.format("%s lua5.4 %s api start %s 2> %s < /dev/null > /dev/null & echo $! > %s",
    env or "", bmcli, args, errf, pidf))
  local f = io.open(pidf)
  local pid = tonumber(f:read("l"))
  f:close()
  return pid, errf
end
local function alive(pid) return signal.kill(pid, 0) == 0 end
local function stop(pid)
  signal.kill(pid, signal.SIGTERM)
  return wait_for(function() return not alive(pid) end)
end
local function read(p) local f = io.open(p) local s = f and f:read("a") or "" if f then f:close() end return s end

local function unix_get(path)
  local c = assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0))
  if not socket.connect(c, { family = socket.AF_UNIX, path = sock }) then unistd.close(c); return nil end
  local st, _, b = http.request(c, "GET", path, {}, "", 10000)
  unistd.close(c)
  return st, b and api.decode(b)
end
local function tcp(port, method, path, headers, body)
  local c = assert(socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0))
  if not socket.connect(c, { family = socket.AF_INET, addr = "127.0.0.1", port = port }) then
    unistd.close(c); return nil
  end
  local st, _, b = http.request(c, method, path, headers or {}, body or "", 10000)
  unistd.close(c)
  return st, b and api.decode(b)
end

-- usage errors, no server
local rc, out = sh("lua5.4 " .. bmcli .. " api")
check(rc == 1 and out:find("expected start"), "api alone: usage")
rc, out = sh("lua5.4 " .. bmcli .. " api start listen nonsense")
check(rc == 1 and out:find("expected unix:PATH"), "listen spec checked")
rc, out = sh("lua5.4 " .. bmcli .. " api start log file")
check(rc == 1 and out:find("expected stderr or syslog"), "log: stderr or syslog")
rc, out = sh("lua5.4 " .. bmcli .. " api start loglevel loud")
check(rc ~= 0 and out:find("unknown log level"), "loglevel checked")
rc, out = sh("lua5.4 " .. bmcli .. " -n api start")
check(rc == 1 and out:find("no dry run"), "no dry run server")

-- a token for TCP
local tokens = tmp .. "/apistart.tokens"
local f = io.open(tokens, "w")
f:write("ops:tok-apistart-1:node\n")
f:close()
os.execute("chmod 600 " .. tokens)

-- default listener: the unix socket in BMCLI_RUN_DIR, plus TCP
local port = 20000 + (unistd.getpid() % 20000)
local env = "BMCLI_API_TOKENS=" .. tokens .. " BMCLI_API_LISTEN='unix:" .. sock .. " 127.0.0.1:" .. port .. "'"
local pid, errf = start("loglevel info", env)
check(wait_for(function() return exists(sock) end), "default socket created in BMCLI_RUN_DIR")
local st, a = unix_get("/api/v1/node/power?nodes=1")
check(st == 200 and a.result.nodes[1] == 1, "unix: GET without login")
st = tcp(port, "GET", "/api/v1/node")
check(st == 401, "tcp: 401 without login")
st, a = tcp(port, "GET", "/api/v1/node/power?nodes=2", { authorization = "Bearer tok-apistart-1" })
check(st == 200 and a.result.nodes[1] == 2, "tcp: static token in scope")
st = tcp(port, "POST", "/api/v1/node/power/on", { authorization = "Bearer tok-apistart-1",
  ["content-type"] = "application/json" }, '{"nodes":[4]}')
check(st == 200, "tcp: POST power on 4")
tcp(port, "POST", "/api/v1/node/power/off", { authorization = "Bearer tok-apistart-1",
  ["content-type"] = "application/json" }, '{"nodes":[4]}')
-- control characters in the target: not in the access line
st = tcp(port, "GET", "/api/v1/x\27[31mred\127")
check(st == 404 or st == 401, "tcp: target with ESC answered (got " .. tostring(st) .. ")")
-- the local token: in BMCLI_RUN_DIR (the tests), 0600, full access from
-- 127.0.0.1
local ltf = run_dir .. "/local-token"
local ltok = read(ltf):match("^(%x+)\n$")
check(ltok and #ltok == 64, "local token written at start")
local lmode = require("posix.sys.stat").stat(ltf)
check(lmode and (lmode.st_mode & tonumber("777", 8)) == tonumber("600", 8), "local token: mode 0600")
st, a = tcp(port, "GET", "/api/v1/board", { authorization = "Bearer " .. (ltok or "-") })
check(st == 200, "tcp from 127.0.0.1: the local token, full access (got " .. tostring(st) .. ")")

-- a second server on the same socket is refused
rc, out = sh(env .. " lua5.4 " .. bmcli .. " api start listen unix:" .. sock)
check(rc == 2 and out:find("answers on it already"), "second server refused")
check(exists(sock) and alive(pid), "first server untouched")

check(stop(pid), "SIGTERM stops the server")
check(not exists(sock), "socket removed on SIGTERM")
check(not exists(ltf), "local token removed on SIGTERM")
local log = read(errf)
check(log:find("N: api: serving unix:", 1, true) and log:find("N: api: stopped", 1, true), "start and stop logged")
check(log:find("I: unix GET /api/v1/node/power?nodes=1 200 unix", 1, true), "access line, unix")
check(log:find("GET /api/v1/node 401 -", 1, true) and log:find("200 ops", 1, true), "access lines, tcp users")
check(log:find("GET /api/v1/board 200 local", 1, true), "access line, the local token's user")
check(log:find("GET /api/v1/x?[31mred? ", 1, true) and not log:find("\27", 1, true) and not log:find("\127", 1, true),
  "access line: control characters replaced")
check(not log:find(ltok or "-", 1, true), "the local token is not logged")
check(log:find("N: power: node4 off -> on", 1, true), "events in the server log")

-- a stale socket: bound, nobody listening
local s = assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0))
assert(socket.bind(s, { family = socket.AF_UNIX, path = sock }))
unistd.close(s)
check(exists(sock), "stale socket prepared")
pid, errf = start("listen unix:" .. sock)
check(wait_for(function() return unix_get("/api/v1") == 200 end), "server up over a stale socket")
check(read(errf):find("W: api: removed the stale socket", 1, true), "stale socket warned")
local ltok2 = read(ltf):match("^(%x+)\n$")
check(ltok2 and ltok2 ~= ltok, "a new local token at the next start")
stop(pid)

-- no socket file: a plain file is not removed
f = io.open(sock, "w")
f:close()
rc, out = sh("lua5.4 " .. bmcli .. " api start listen unix:" .. sock)
check(rc == 2 and out:find("no socket") and exists(sock), "plain file at the socket path kept")
os.remove(sock)

-- TCP limits: requests at once (503), failed logins per address (429)
local lport = port + 1
local lenv = string.format("BMCLI_API_TOKENS=%s BMCLI_API_MAX_CONN=1 BMCLI_API_MAX_FAIL=2", tokens)
pid, errf = start(string.format("nosync listen 127.0.0.1:%d", lport), lenv)
check(wait_for(function() return tcp(lport, "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" }) == 200 end),
  "limits: server up")
-- an idle connection holds the one request slot (until its 10 s timeout);
-- first the request process of the last check ends
os.execute("sleep 0.3")
local idle = assert(socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0))
assert(socket.connect(idle, { family = socket.AF_INET, addr = "127.0.0.1", port = lport }))
os.execute("sleep 0.3")
local st503 = tcp(lport, "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" })
check(st503 == 503, "limits: max_conn reached: 503 at once (got " .. tostring(st503) .. ")")
unistd.close(idle)
check(wait_for(function() return tcp(lport, "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" }) == 200 end),
  "limits: the slot free again: 200")
-- max_conn is 1: after each answer the request process needs a moment to end
os.execute("sleep 0.3")
check(tcp(lport, "GET", "/api/v1/node", { authorization = "Bearer wrong-1" }) == 401, "limits: wrong token 401")
os.execute("sleep 0.3")
check(tcp(lport, "GET", "/api/v1/node", { authorization = "Bearer wrong-2" }) == 401, "limits: wrong token 401 again")
os.execute("sleep 0.3")
local st429, a429 = tcp(lport, "GET", "/api/v1/node", { authorization = "Bearer tok-apistart-1" })
check(st429 == 429 and a429 and a429.error.kind == "busy", "limits: max_fail reached: 429, a good token too")
stop(pid)
log = read(errf)
check(log:find("W: api: failed login from 127.0.0.1:%d+ as a token"), "limits: failed login warned")
check(log:find("W: api: 127.0.0.1: 2 failed logins within 60s, refused for now", 1, true), "limits: lockout warned")

-- TCP limits per address: one address (127.0.0.2) holds api_max_conn_host
-- (2) idle connections, its third gets 503, another address (127.0.0.1)
-- is still served (security audit run-2: one peer took all slots)
do
  check(api.host_key("192.0.2.7") == "192.0.2.7" and api.host_key("::ffff:192.0.2.7") == "192.0.2.7",
    "host_key: IPv4, IPv4-mapped")
  check(api.host_key("2001:db8:1:2:3:4:5:6") == "2001:db8:1:2::/64" and api.host_key("2001:db8::1") == "2001:db8:0:0::/64"
    and api.host_key("2001:db8:0:0:ffff::9") == "2001:db8:0:0::/64" and api.host_key("::1") == "0:0:0:0::/64",
    "host_key: IPv6 as its /64")
  local hport = port + 4
  pid, errf = start(string.format("nosync listen 127.0.0.1:%d", hport),
    string.format("BMCLI_API_TOKENS=%s BMCLI_API_MAX_CONN_HOST=2", tokens))
  check(wait_for(function() return tcp(hport, "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" }) == 200 end),
    "per address: server up")
  local function from2()
    local c = assert(socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0))
    assert(socket.bind(c, { family = socket.AF_INET, addr = "127.0.0.2", port = 0 }))
    assert(socket.connect(c, { family = socket.AF_INET, addr = "127.0.0.1", port = hport }))
    return c
  end
  local i1, i2 = from2(), from2()
  os.execute("sleep 0.3")
  local c3 = from2()
  local st3 = http.request(c3, "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" }, "", 5000)
  unistd.close(c3)
  check(st3 == 503, "per address: the third from 127.0.0.2: 503 (got " .. tostring(st3) .. ")")
  check(tcp(hport, "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" }) == 200,
    "per address: 127.0.0.1 still served")
  unistd.close(i1)
  unistd.close(i2)
  stop(pid)
  rc, out = sh("BMCLI_API_MAX_CONN_HOST=0 lua5.4 " .. bmcli .. " api start nosync listen 127.0.0.1:" .. hport)
  check(rc ~= 0 and out:find("api_max_conn_host=0", 1, true), "per address: api_max_conn_host checked")
end

-- failed logins of all addresses (security audit run-2: a guesser spread
-- over many addresses): past api_max_fail_all, an address with a failed
-- login of its own gets 429, one without is served
do
  local gport = port + 5
  pid, errf = start(string.format("nosync listen 127.0.0.1:%d", gport),
    string.format("BMCLI_API_TOKENS=%s BMCLI_API_MAX_FAIL=5 BMCLI_API_MAX_FAIL_ALL=2", tokens))
  check(wait_for(function() return tcp(gport, "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" }) == 200 end),
    "all addresses: server up")
  local function from(addr, auth)
    local c = assert(socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0))
    assert(socket.bind(c, { family = socket.AF_INET, addr = addr, port = 0 }))
    assert(socket.connect(c, { family = socket.AF_INET, addr = "127.0.0.1", port = gport }))
    local st = http.request(c, "GET", "/api/v1/node", { authorization = "Bearer " .. auth }, "", 5000)
    unistd.close(c)
    os.execute("sleep 0.3")
    return st
  end
  check(from("127.0.0.2", "wrong-a") == 401 and from("127.0.0.3", "wrong-b") == 401, "all addresses: two failed logins")
  local st2 = from("127.0.0.2", "tok-apistart-1")
  check(st2 == 429, "all addresses: 127.0.0.2 with a failure: 429 (got " .. tostring(st2) .. ")")
  local st4 = from("127.0.0.4", "tok-apistart-1")
  check(st4 == 200, "all addresses: 127.0.0.4 without one: 200 (got " .. tostring(st4) .. ")")
  stop(pid)
  log = read(errf)
  check(log:find("W: api: 127.0.0.2: refused for now, 2 failed logins of all within 60s", 1, true),
    "all addresses: warned")
end

-- tls: listeners (luasec; openssl and curl make the certificate and the
-- requests); skipped without them
local tspec = api.parse_listen("tls::8443")
check(tspec and tspec.tls and tspec.host == "::" and tspec.port == 8443, "tls: listener spec")
tspec = api.parse_listen("tls:[::1]:8443")
check(tspec and tspec.tls and tspec.host == "::1", "tls: v6 listener spec")
check(not api.parse_listen("tls:"), "tls: without a port refused")
local have_tls = require("bmcli.tls").lib() ~= nil and sh("command -v curl && command -v openssl") == 0
if not have_tls then
  print("SKIP: tls: listeners (no luasec, curl or openssl)")
else
  local pem = tmp .. "/apistart.tls.pem"
  rc = sh(string.format("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 "
    .. "-subj /CN=localhost -keyout %s.key -out %s.crt && cat %s.key %s.crt > %s", pem, pem, pem, pem, pem))
  check(rc == 0, "tls: test certificate made")
  local tport = port + 3
  local tenv = string.format("BMCLI_API_TOKENS=%s BMCLI_API_MAX_FAIL=2 BMCLI_API_TLS_CERT=%s", tokens, pem)
  pid, errf = start(string.format("nosync loglevel info listen tls:127.0.0.1:%d listen unix:%s", tport, sock), tenv)
  local base = string.format("https://127.0.0.1:%d", tport)
  local function curl(args)
    local _, o = sh("curl -s -k --max-time 10 -o /dev/null -w '%{http_code}' " .. args)
    return tonumber(o)
  end
  check(wait_for(function() return curl("-H 'Authorization: Bearer tok-apistart-1' " .. base .. "/api/v1") == 200 end),
    "tls: server up, static token 200")
  check(curl(base .. "/api/v1/node") == 401, "tls: 401 without login")
  check(curl(string.format("-H 'Authorization: Bearer tok-apistart-1' -H content-type:application/json "
    .. "-d '{\"nodes\":[4],\"dry\":true}' %s/api/v1/node/power/on", base)) == 200, "tls: POST with a body")
  local _, big = sh(string.format("curl -s -k --max-time 10 -H 'Authorization: Bearer tok-apistart-1' "
    .. "%s/api/v1/node | wc -c", base))
  check(tonumber(big) and tonumber(big) > 100, "tls: an answer read whole")
  check(curl(string.format("http://127.0.0.1:%d/api/v1", tport)) ~= 200, "tls: plain HTTP on the TLS port: no answer")
  local _, o12 = sh(string.format("echo | openssl s_client -connect 127.0.0.1:%d -tls1_2", tport))
  check(o12:find("alert protocol version", 1, true), "tls: TLS 1.2 refused")
  local _, o13 = sh(string.format("echo | openssl s_client -connect 127.0.0.1:%d -tls1_3", tport))
  check(o13:find("TLSv1.3", 1, true), "tls: TLS 1.3")
  check(unix_get("/api/v1") == 200, "tls: the unix socket next to it")
  -- failed logins per address, the 429 answered over TLS
  check(curl("-H 'Authorization: Bearer wrong-1' " .. base .. "/api/v1/node") == 401, "tls: wrong token 401")
  check(curl("-H 'Authorization: Bearer wrong-2' " .. base .. "/api/v1/node") == 401, "tls: wrong token 401 again")
  os.execute("sleep 0.3")
  local st4 = curl("-H 'Authorization: Bearer tok-apistart-1' " .. base .. "/api/v1/node")
  check(st4 == 429, "tls: max_fail reached: 429 over TLS (got " .. tostring(st4) .. ")")
  stop(pid)
  log = read(errf)
  check(log:find("I: 127.0.0.1:%d+ GET /api/v1 200 ops"), "tls: access line with the client")
  check(log:find("W: api: 127.0.0.1: 2 failed logins within 60s, refused for now", 1, true), "tls: lockout warned")
  check(log:find("api: 127.0.0.1:%d+: TLS handshake"), "tls: a failed handshake logged")
  -- a bad certificate: no server
  rc, out = sh(string.format("BMCLI_API_TLS_CERT=%s/nonexistent.pem lua5.4 %s api start nosync listen tls:127.0.0.1:%d"
    .. " listen unix:%s", tmp, bmcli, tport, sock))
  check(rc == 2 and out:find("TLS") and not exists(sock), "tls: a missing certificate: no server, no socket")
end

print(string.format("checks: %d, failed: %d", checks, failed))
os.exit(failed == 0 and 0 or 1)

-- vim: ts=2 et sw=2 ft=lua
