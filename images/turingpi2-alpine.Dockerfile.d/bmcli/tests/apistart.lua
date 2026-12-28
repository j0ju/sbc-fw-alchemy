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

-- PROXY protocol: the listener spec, the header reader (a socket pair)
check(api.parse_listen("proxy:127.0.0.1:8080").proxy and api.parse_listen("proxy:[::1]:8080").host == "::1",
  "proxy: loopback listeners")
local _, pe = api.parse_listen("proxy:10.0.0.1:8080")
check(pe and pe.errmsg:find("loopback"), "proxy: not on other addresses")
check(not api.parse_listen("proxy::8080"), "proxy: not on all addresses")
local function bytes(t) local r = {} for _, b in ipairs(t) do r[#r + 1] = string.char(b) end return table.concat(r) end
local function v6(t) local r = {} for _, w in ipairs(t) do r[#r + 1] = string.char(w >> 8, w & 255) end return table.concat(r) end
check(http.ipv6_text(v6({ 0, 0, 0, 0, 0, 0, 0, 1 })) == "::1", "ipv6: ::1")
check(http.ipv6_text(v6({ 0x2001, 0xdb8, 0, 0, 1, 0, 0, 1 })) == "2001:db8::1:0:0:1", "ipv6: first longest run")
check(http.ipv6_text(v6({ 0x2001, 0xdb8, 0, 1, 1, 1, 1, 1 })) == "2001:db8:0:1:1:1:1:1", "ipv6: one zero group kept")
check(http.ipv6_text(v6({ 0xfe80, 0, 0, 0, 0xabc, 0, 0, 0 })) == "fe80::abc:0:0:0", "ipv6: fe80::")
check(http.ipv6_text(v6({ 0, 0, 0, 0, 0, 0xffff, 0x7f00, 1 })) == "::ffff:127.0.0.1", "ipv6: v4 mapped")
local SIG = "\r\n\r\n\0\r\nQUIT\n"
local function v2(cmd, fam, addr)
  return SIG .. string.char(0x20 | cmd, fam, #addr >> 8, #addr & 255) .. addr
end
local v2_4 = v2(1, 0x11, bytes({ 10, 1, 2, 3, 127, 0, 0, 1, 0x12, 0x67, 0x1f, 0x90 }))
local function proxy_read(hdr)
  local a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0)
  socket.send(a, hdr .. "GET")
  local peer, why = http.read_proxy(b, 300)
  local rest = peer and socket.recv(b, 16) or nil
  unistd.close(a)
  unistd.close(b)
  return peer, why, rest
end
local peer, why, rest = proxy_read(v2_4)
check(peer == "10.1.2.3:4711" and rest == "GET", "proxy v2 TCP4, the request left unread (" .. tostring(peer) .. ")")
peer = proxy_read(v2(1, 0x21, v6({ 0x2001, 0xdb8, 0, 0, 0, 0, 0, 7 }) .. v6({ 0, 0, 0, 0, 0, 0, 0, 1 })
  .. bytes({ 0, 80, 1, 187 })))
check(peer == "[2001:db8::7]:80", "proxy v2 TCP6 (" .. tostring(peer) .. ")")
peer = proxy_read(v2(1, 0x21, v6({ 0, 0, 0, 0, 0, 0xffff, 0x7f00, 1 }) .. v6({ 0, 0, 0, 0, 0, 0xffff, 0x7f00, 1 })
  .. bytes({ 0, 80, 1, 187 })))
check(peer == "[::ffff:127.0.0.1]:80", "proxy v2 TCP6, v4 mapped")
peer, why = proxy_read(v2(0, 0, ""))
check(not peer and why:find("LOCAL"), "proxy v2 LOCAL: refused")
peer, why = proxy_read(v2(1, 0x31, ("x"):rep(216)))
check(not peer and why:find("not TCP"), "proxy v2 unix family: refused")
peer, _, rest = proxy_read("PROXY TCP4 10.9.8.7 127.0.0.1 5000 443\r\n")
check(peer == "10.9.8.7:5000" and rest == "GET", "proxy v1 TCP4, the request left unread")
peer = proxy_read("PROXY TCP6 2001:DB8::9 ::1 5000 443\r\n")
check(peer == "[2001:db8::9]:5000", "proxy v1 TCP6")
peer, why = proxy_read("PROXY UNKNOWN\r\n")
check(not peer and why:find("UNKNOWN"), "proxy v1 UNKNOWN: refused")
peer, why = proxy_read("PROXY TCP4 10.9.8.7; 127.0.0.1 5000 443\r\n")
check(not peer and why:find("malformed"), "proxy v1 malformed: refused")
peer, why = proxy_read("GET / HTTP/1.1\r\n\r\n")
check(not peer and why == "no PROXY header", "no PROXY header: refused")
peer, why = proxy_read("PROXY TCP4 " .. ("1"):rep(120))
check(not peer and why:find("too long"), "proxy v1: line too long")

-- a server behind a TLS proxy (simulated: the PROXY header sent first)
local pport = port + 2
local penv = string.format("BMCLI_API_TOKENS=%s BMCLI_API_MAX_FAIL=2", tokens)
pid, errf = start(string.format("nosync loglevel info listen unix:%s listen proxy:127.0.0.1:%d", sock, pport), penv)
local function ptcp(hdr, method, path, headers)
  local c = assert(socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0))
  if not socket.connect(c, { family = socket.AF_INET, addr = "127.0.0.1", port = pport }) then
    unistd.close(c); return nil
  end
  socket.send(c, hdr)
  local st2, _, b = http.request(c, method, path, headers or {}, "", 10000)
  unistd.close(c)
  return st2, b and api.decode(b)
end
local function from(ip) return "PROXY TCP4 " .. ip .. " 127.0.0.1 4711 443\r\n" end
check(wait_for(function() return ptcp(v2_4, "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" }) == 200 end),
  "proxied: server up, static token")
check(ptcp(v2_4, "GET", "/api/v1/node") == 401, "proxied: 401 without login")
check(ptcp("", "GET", "/api/v1", { authorization = "Bearer tok-apistart-1" }) == nil, "proxied: no header, closed")
ltok = read(ltf):match("^(%x+)\n$")
check(ptcp(from("10.1.2.4"), "GET", "/api/v1/board", { authorization = "Bearer " .. ltok }) == 401,
  "proxied: the local token from a remote client refused")
check(ptcp(from("127.0.0.1"), "GET", "/api/v1/board", { authorization = "Bearer " .. ltok }) == 200,
  "proxied: the local token from loopback (through the proxy)")
-- failed logins per client, not per proxy
check(ptcp(v2_4, "GET", "/api/v1/node", { authorization = "Bearer wrong-1" }) == 401, "proxied: wrong token 401")
check(ptcp(v2_4, "GET", "/api/v1/node", { authorization = "Bearer wrong-2" }) == 401, "proxied: wrong token 401 again")
os.execute("sleep 0.3")
local stp, ap = ptcp(v2_4, "GET", "/api/v1/node", { authorization = "Bearer tok-apistart-1" })
check(stp == 429 and ap and ap.error.kind == "busy", "proxied: max_fail of 10.1.2.3: 429 (got " .. tostring(stp) .. ")")
check(ptcp(from("10.1.2.4"), "GET", "/api/v1/node", { authorization = "Bearer tok-apistart-1" }) == 200,
  "proxied: another client behind the same proxy not locked out")
check(unix_get("/api/v1") == 200, "proxied: the unix socket as before")
stop(pid)
log = read(errf)
check(log:find("I: 10.1.2.3:4711 GET /api/v1 200 ops", 1, true), "proxied: access line names the client")
check(log:find("W: api: failed login from 10.1.2.3:4711 as a token", 1, true), "proxied: failed login of the client")
check(log:find("W: api: 10.1.2.3: 2 failed logins within 60s, refused for now", 1, true), "proxied: lockout warned")
check(log:find("W: api: 127.0.0.1:%d+: no PROXY header, closed"),
  "proxied: a connection without header warned")

print(string.format("checks: %d, failed: %d", checks, failed))
os.exit(failed == 0 and 0 or 1)

-- vim: ts=2 et sw=2 ft=lua
