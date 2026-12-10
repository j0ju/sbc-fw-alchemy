-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- api.lua against the simulated board, for tests/run.sh (which sets up the
-- mock and its environment, nodes off): api.handle (routes, status codes,
-- fields, dry run, error kinds, busy) and api.serve end to end on a unix
-- socket (our http client and curl --unix-socket).
-- Prints "FAIL: ..." per failed check, "checks: N, failed: M"; exit 1 on
-- a failure. usage: lua5.4 tests/api.lua TMPDIR

local dir = (arg[0]:match("^(.*)/[^/]*$") or ".")
package.path = dir .. "/../lib/?.lua;" .. package.path
local tmp = assert(arg[1], "usage: api.lua TMPDIR")

local api = require("bmcli.api")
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

-- a context per request, without stderr output
local function context(o)
  return cli.context({ dry = o.dry, dry_out = o.dry_out, logger = function() return log.new() end }, "bmcli-test")
end
local env = { routes = api.routes(cli.commands), context = context }

-- a request through api.handle: status, decoded answer, headers
local function call(method, target, body, ctype)
  local path, q = target:match("^([^?]*)%??(.*)$")
  local req = { method = method, target = target, path = path, query = http.parse_query(q),
    headers = { ["content-type"] = ctype or (body and "application/json") or nil }, body = body or "" }
  local st, h, b = api.handle(req, env)
  return st, api.decode(b), h
end
local function has_log(a, text)
  for _, l in ipairs(a and a.log or {}) do
    if l.message:find(text, 1, true) then return l end
  end
end

local ctx0 = assert(context({}))
local board = ctx0.ops.p.name
local msd_max = ctx0.ops.p.usb and (ctx0.ops.p.usb.msd_max or 1)

-- routes from the API marks
local R = env.routes
check(R["/v1/node"] and R["/v1/node"].method == "GET", "route GET /v1/node")
check(R["/v1/node/power/on"] and R["/v1/node/power/on"].method == "POST", "route POST /v1/node/power/on")
check(R["/v1/board"] and R["/v1/board/status"], "route /v1/board")
check(not R["/v1/board/save"] and not R["/v1/board/sync"] and not R["/v1/node/inventory/up"], "CLI only: not routed")
check(R["/v1/image/list"] and R["/v1/image/list"].call == "image_list", "route GET /v1/image/list")
check(not R["/v1/image"] and not R["/v1/img"] and not R["/v1/img/list"] and not R["/v1/image/ls"]
  and not R["/v1/image/status"], "image: list only, no routes for image alone, img, ls")

-- describe
local st, a = call("GET", "/v1/")
check(st == 200 and a.ok and a.result.board == board and a.result.nodes == 4, "GET /v1: board and nodes")
check(a and a.result.limits.msd_max == msd_max, "GET /v1: limits.msd_max")
check(a and #a.result.routes > 10, "GET /v1: routes")

-- reads
st, a = call("GET", "/v1/node")
check(st == 200 and a.ok and #a.result.nodes == 4, "GET /v1/node: 4 nodes")
check(a and a.result.status.nodes[1].power == "off", "GET /v1/node: node1 off")
st, a = call("GET", "/v1/node/power?nodes=2")
check(st == 200 and #a.result.nodes == 1 and a.result.nodes[1] == 2, "GET ?nodes=2")
st, a = call("GET", "/v1/node/power?nodes=1,3")
check(st == 200 and #a.result.nodes == 2, "GET ?nodes=1,3")
st, a = call("GET", "/v1/board")
check(st == 200 and a.result.board == board and a.result.boot, "GET /v1/board")

-- image list
st, a = call("GET", "/v1/image/list")
check(st == 200 and a.ok and type(a.result.images) == "table" and a.result.dir == "/mmc", "GET /v1/image/list")
st, a = call("GET", "/v1/image")
check(st == 404 and a.error.kind == "notfound", "GET /v1/image: 404 (CLI only: image = image list)")
st, a = call("GET", "/v1/image/list?sbc=RK1&kind=img")
check(st == 200 and a.result.sbc == "RK1" and a.result.kind == "img", "GET /v1/image/list?sbc=RK1&kind=img")
st, a = call("GET", "/v1/image/list?sbc=rk1")
check(st == 400 and a.error.kind == "usage" and a.error.message:find("sbc: expected RK1", 1, true),
  "image list: exact sbc, 400")
st, a = call("GET", "/v1/image/list?kind=iso")
check(st == 400 and a.error.message:find("kind: expected img", 1, true), "image list: bad kind, 400")
st, a = call("GET", "/v1/image/list?name=x")
check(st == 400 and a.error.message == "unknown field 'name'", "image list: unknown field, 400")
st, a = call("POST", "/v1/image/list", "{}")
check(st == 405, "image list: POST 405")

-- refusals
st, a = call("GET", "/v1/nope")
check(st == 404 and a.error.kind == "notfound", "404 unknown path")
st, a = call("GET", "/v1/board/save")
check(st == 404, "404 CLI only path")
local h
st, a, h = call("GET", "/v1/node/power/on")
check(st == 405 and h.allow == "POST", "405 GET of a POST route, Allow: POST")
st, a = call("POST", "/v1/node/power/on", '{"nodes":[2]}', "text/plain")
check(st == 415, "415 without application/json")
-- delay and timeout: finite, at most MAX_WAIT_MS (the lock is held that long)
for _, d in ipairs({ "1e999", "-1", "1e9", "3601", '"inf"', '"nan"' }) do
  st, a = call("POST", "/v1/node/power/reset", '{"nodes":[3],"delay":' .. d .. ',"dry":1}')
  check(st == 400 and a.error.kind == "usage", "400 reset delay " .. d)
end
st, a = call("POST", "/v1/node/power/shutdown", '{"nodes":[3],"timeout":7200,"dry":1}')
check(st == 400 and a.error.message:find("0 to 3600 seconds", 1, true), "400 shutdown timeout 7200")
st, a = call("POST", "/v1/node/power/reset", '{"nodes":[3],"delay":3600,"dry":1}')
check(st == 200, "reset delay 3600 (the limit) ok")
st, a = call("POST", "/v1/node/power/on", '{"nodes":[2]')
check(st == 400 and a.error.message:find("JSON"), "400 broken JSON")
st, a = call("POST", "/v1/node/power/on", '[2]')
check(st == 400 and a.error.message:find("object"), "400 JSON array")
st, a = call("POST", "/v1/node/power/on", '{"nodes":[2],"delay":1}')
check(st == 400 and a.error.message:find("unknown field 'delay'"), "400 unknown field")
st, a = call("POST", "/v1/node/power/on", '{"nodes":[9]}')
check(st == 400 and a.error.message:find("invalid node '9'"), "400 invalid node")
st, a = call("POST", "/v1/node/power/on", '{}')
check(st == 400 and a.error.kind == "usage" and a.error.message:find("give the nodes"), "400 no nodes")
st, a = call("POST", "/v1/node/power/reset", '{"nodes":[2],"delay":"x"}')
check(st == 400 and a.error.message:find("delay: expected seconds"), "400 seconds")

-- a switch: result and log
st, a = call("POST", "/v1/node/power/on", '{"nodes":[2]}')
check(st == 200 and a.ok and a.result.nodes[1].changed and a.result.nodes[1].after == "on", "POST power on 2")
local l = has_log(a, "power: node2 off -> on")
check(l and l.level == "notice", "POST power on 2: event in log at notice")
st, a = call("POST", "/v1/node/power/on?nodes=2", "")
check(st == 200 and a.result.nodes[1].changed == false, "POST power on, nodes in the query, unchanged")
st, a = call("POST", "/v1/node/power/off", '{"nodes":"2","dry":true}')
check(st == 200 and has_log(a, "would: "), "POST dry run: would lines in log")
st, a = call("GET", "/v1/node/power?nodes=2")
check(a.result.status.nodes[2].power == "on", "dry run changed nothing")

-- error kinds
st, a = call("POST", "/v1/node/inventory/refresh", '{"nodes":[2]}')
check(st == 409 and a.error.kind == "state", "409 inventory refresh of a node that is on")
st, a = call("POST", "/v1/node/msd/start", '{"nodes":"1,2"}')
if msd_max == 1 then
  check(st == 422 and a.error.kind == "unsupported" and a.error.limit.msd_max == 1, "422 msd start 1,2 on " .. board)
else
  check(st ~= 422, "msd start 1,2 on " .. board .. " not refused as unsupported")
  call("POST", "/v1/node/msd/stop", '{"nodes":"1,2"}')
end
st, a = call("GET", "/v1/node/inventory/show?nodes=4")
check(st == 404 and a.error.kind == "notfound" and a.result.missing[1] == 4, "404 inventory show, nothing stored")

-- busy: another process holds the lock
local ready = tmp .. "/api-lock.ready"
os.remove(ready)
local lockfile = require("bmcli.actions").lock_path(ctx0)
os.execute(string.format("lua5.4 %s/lockhold.lua %s %s 5 'node msd start 1' & echo $! > %s/api-lock.pid",
  dir, lockfile, ready, tmp))
for _ = 1, 50 do
  if io.open(ready) then break end
  os.execute("sleep 0.1")
end
st, a = call("POST", "/v1/node/power/off", '{"nodes":[2]}')
check(st == 409 and a.error.kind == "busy" and a.error.holder and a.error.holder.what == "node msd start 1",
  "409 busy with the holder")
st, a = call("GET", "/v1/node")
check(st == 200, "reads while the lock is held")
local pf = io.open(tmp .. "/api-lock.pid")
local hpid = pf and pf:read("*l")
if pf then pf:close() end
if hpid then os.execute("kill " .. hpid .. " 2> /dev/null; sleep 0.2") end

st, a = call("POST", "/v1/node/power/off", '{"nodes":[2]}')
check(st == 200 and a.result.nodes[1].after == "off", "POST power off 2")

-- /metrics: Prometheus text
local function metrics()
  local req = { method = "GET", target = "/metrics", path = "/metrics", query = {}, headers = {}, body = "" }
  local mst, mh, mb = api.handle(req, env)
  return mst, mh, mb
end
call("POST", "/v1/node/power/on", '{"nodes":[3]}')
local mst, mh, mb = metrics()
check(mst == 200 and mh["content-type"]:find("^text/plain; version=0.0.4"), "GET /metrics: 200, text 0.0.4")
local bad
for line in mb:gmatch("[^\n]+") do
  if not line:find("^# HELP [%w_]+ .+$") and not line:find("^# TYPE [%w_]+ %a+$")
    and not line:find('^[%a_][%w_]*{?[^}]*}? %-?[%d.e+-]+$') then
    bad = bad or line
  end
end
check(not bad, "metrics: every line valid (" .. tostring(bad) .. ")")
check(mb:find('bmcli_board_info{board="' .. board .. '",', 1, true), "metrics: board info")
check(mb:find('bmcli_node_power_on{node="3"} 1', 1, true) and mb:find('bmcli_node_power_on{node="1"} 0', 1, true),
  "metrics: power of node 3 on, node 1 off")
check(mb:find('bmcli_node_power_state{node="3",state="on"} 1', 1, true), "metrics: power state")
check(mb:find("bmcli_scrape_duration_seconds ", 1, true), "metrics: scrape duration")
call("POST", "/v1/node/power/off", '{"nodes":[3]}')
local preq = { method = "POST", target = "/metrics", path = "/metrics", query = {}, headers = {}, body = "" }
local pst, ph = api.handle(preq, env)
check(pst == 405 and ph.allow == "GET", "POST /metrics: 405")

-- JSON of node maps
check(api.encode({ [1] = "a", [3] = "b" }):find('"3":"b"'), "sparse node map as object")
check(api.encode({ "a", "b" }) == '["a","b"]', "array stays an array")
check(api.encode({ log = {} }) == '{"log":[]}', "empty table as []")
check(api.encode({ b = 1, a = 2 }) == '{"a":2,"b":1}', "object keys sorted")
check(api.encode('a"b\n\1') == '"a\\"b\\n\\u0001"', "string escapes")
local r2 = api.decode(api.encode({ x = { 1, 2 }, y = "z", n = 1.5 }))
check(r2 and r2.x[2] == 2 and r2.y == "z" and r2.n == 1.5, "encode/decode round trip")

--- end to end: api.serve on a unix socket
local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")
local sock = tmp .. "/api.sock"
os.remove(sock)
local fd = assert(api.listen({ unix = sock }))
local pid = unistd.fork()
if pid == 0 then
  api.serve({ fd }, { handle = function(req) return api.handle(req, env) end, log = log.new(), unix = { sock } })
  unistd._exit(0)
end
unistd.close(fd)
local mode = require("posix.sys.stat").stat(sock)
check(mode and (mode.st_mode & tonumber("777", 8)) == tonumber("600", 8), "unix socket mode 0600")

local function connect()
  local c = assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0))
  assert(socket.connect(c, { family = socket.AF_UNIX, path = sock }))
  return c
end
local c = connect()
local hs, hh, hb = http.request(c, "GET", "/v1/node/power?nodes=3", {}, "", 10000)
unistd.close(c)
local ha = hs and api.decode(hb)
check(hs == 200 and hh["content-type"] == "application/json" and ha.result.nodes[1] == 3, "serve: GET over the socket")
c = connect()
hs, hh, hb = http.request(c, "POST", "/v1/node/power/on", { ["content-type"] = "application/json" },
  '{"nodes":[3]}', 10000)
unistd.close(c)
ha = hs and api.decode(hb)
check(hs == 200 and ha.result.nodes[1].after == "on", "serve: POST power on 3 over the socket")
-- a broken request line
c = connect()
http.send_all(c, "NONSENSE\r\n\r\n")
local raw = ""
while true do
  local chunk = socket.recv(c, 4096)
  if not chunk or chunk == "" then break end
  raw = raw .. chunk
end
unistd.close(c)
check(raw:find("^HTTP/1.1 400"), "serve: 400 for a broken request line")
if os.execute("command -v curl > /dev/null") then
  local p = io.popen(string.format("curl -s -w ' %%{http_code}' --unix-socket %s -X POST "
    .. "-H 'Content-Type: application/json' -d '{\"nodes\":[3]}' http://localhost/v1/node/power/off", sock))
  local out = p:read("*a")
  p:close()
  check(out:find('"after":"off"') and out:find(" 200$"), "serve: curl --unix-socket POST power off 3")
else
  print("skip: curl")
end
require("posix.signal").kill(pid, require("posix.signal").SIGTERM)
require("posix.sys.wait").wait(pid)
check(not io.open(sock), "serve: socket removed on SIGTERM")

-- header values: trimmed in linear time (no backtracking pattern:
-- "X: a<16000 spaces>b" took 20 s before; security audit 2026-12-06)
do
  local a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0)
  local value = "a" .. string.rep(" ", 16000) .. "b"
  http.send_all(a, "GET /v1 HTTP/1.1\r\nX: " .. value .. "\r\nY: \t v w \t\r\nZ:\r\n\r\n")
  local t0 = os.clock()
  local req = http.read_request(b, { timeout_ms = 5000 })
  local cpu = os.clock() - t0
  unistd.close(a)
  unistd.close(b)
  check(req and req.headers.x == value and req.headers.y == "v w" and req.headers.z == "",
    "header values trimmed, inner spaces kept")
  check(cpu < 1, string.format("16 KiB header parsed in linear time (%.3f s CPU)", cpu))
end

print(string.format("checks: %d, failed: %d", checks, failed))
os.exit(failed == 0 and 0 or 1)

-- vim: ts=2 et sw=2 ft=lua
