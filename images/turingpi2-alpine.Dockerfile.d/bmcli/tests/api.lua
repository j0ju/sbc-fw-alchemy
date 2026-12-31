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
check(R["/api/v1/node"] and R["/api/v1/node"].method == "GET", "route GET /api/v1/node")
check(R["/api/v1/node/power/on"] and R["/api/v1/node/power/on"].method == "POST", "route POST /api/v1/node/power/on")
check(R["/api/v1/board"] and R["/api/v1/board/status"], "route /api/v1/board")
do
  local st, a = call("GET", "/api/v1/board/metrics")
  local names = {}
  for _, f in ipairs(a and a.result and a.result.families or {}) do names[f.name] = f end
  check(st == 200 and names.bmcd_build_info and names.bmcd_board_info, "GET /api/v1/board/metrics: the families")
  check(call("POST", "/api/v1/board/metrics", "{}") == 405, "POST /api/v1/board/metrics: 405")
end
check(not R["/api/v1/board/save"] and not R["/api/v1/board/sync"] and not R["/api/v1/node/inventory/up"], "CLI only: not routed")
check(R["/api/v1/image/list"] and R["/api/v1/image/list"].call == "image_list", "route GET /api/v1/image/list")
check(not R["/api/v1/image"] and not R["/api/v1/img"] and not R["/api/v1/img/list"] and not R["/api/v1/image/ls"]
  and not R["/api/v1/image/status"], "image: list only, no routes for image alone, img, ls")

-- node vlan, board network
check(R["/api/v1/node/vlan"] and R["/api/v1/node/vlan"].call == "vlan_list" and R["/api/v1/node/vlan/list"],
  "route GET /api/v1/node/vlan")
for _, x in ipairs({ "add", "del", "set" }) do
  check(R["/api/v1/node/vlan/" .. x] and R["/api/v1/node/vlan/" .. x].method == "POST", "route POST node/vlan/" .. x)
  check(R["/api/v1/board/network/vlan/" .. x] and R["/api/v1/board/network/vlan/" .. x].call == "net_vlan",
    "route POST board/network/vlan/" .. x)
end
check(not R["/api/v1/node/vlan/remove"] and not R["/api/v1/node/vlan/rm"] and not R["/api/v1/board/network/vlan/rm"],
  "vlan remove, rm: CLI only")
check(R["/api/v1/board/network"] and R["/api/v1/board/network/show"] and R["/api/v1/board/network/set"]
  and R["/api/v1/board/network/confirm"] and R["/api/v1/board/network/revert"], "routes board/network")
check(not R["/v1/node"], "no routes below /v1 any more")

-- describe
local st, a = call("GET", "/api/v1/")
check(st == 200 and a.ok and a.result.board == board and a.result.nodes == 4, "GET /api/v1: board and nodes")
check(a and a.result.limits.msd_max == msd_max, "GET /api/v1: limits.msd_max")
check(a and #a.result.routes > 10, "GET /api/v1: routes")

-- reads
st, a = call("GET", "/api/v1/node")
check(st == 200 and a.ok and #a.result.nodes == 4, "GET /api/v1/node: 4 nodes")
check(a and a.result.status.nodes[1].power == "off", "GET /api/v1/node: node1 off")
st, a = call("GET", "/api/v1/node/power?nodes=2")
check(st == 200 and #a.result.nodes == 1 and a.result.nodes[1] == 2, "GET ?nodes=2")
st, a = call("GET", "/api/v1/node/power?nodes=1,3")
check(st == 200 and #a.result.nodes == 2, "GET ?nodes=1,3")
st, a = call("GET", "/api/v1/board")
check(st == 200 and a.result.board == board and a.result.boot, "GET /api/v1/board")

-- image list
st, a = call("GET", "/api/v1/image/list")
check(st == 200 and a.ok and type(a.result.images) == "table" and a.result.dir == "/mmc", "GET /api/v1/image/list")
st, a = call("GET", "/api/v1/image")
check(st == 404 and a.error.kind == "notfound", "GET /api/v1/image: 404 (CLI only: image = image list)")
st, a = call("GET", "/api/v1/image/list?sbc=RK1&kind=img")
check(st == 200 and a.result.sbc == "RK1" and a.result.kind == "img", "GET /api/v1/image/list?sbc=RK1&kind=img")
st, a = call("GET", "/api/v1/image/list?sbc=rk1")
check(st == 400 and a.error.kind == "usage" and a.error.message:find("sbc: expected RK1", 1, true),
  "image list: exact sbc, 400")
st, a = call("GET", "/api/v1/image/list?kind=iso")
check(st == 400 and a.error.message:find("kind: expected img", 1, true), "image list: bad kind, 400")
st, a = call("GET", "/api/v1/image/list?name=x")
check(st == 400 and a.error.message == "unknown field 'name'", "image list: unknown field, 400")
st, a = call("POST", "/api/v1/image/list", "{}")
check(st == 405, "image list: POST 405")

-- "dry": 1 (a JSON number) is a dry run too
st, a = call("POST", "/api/v1/node/power/on", '{"nodes":[4],"dry":1}')
check(st == 200 and a.log[1] and a.log[1].dry, "dry 1: the steps as dry lines")
st, a = call("GET", "/api/v1/node/power?nodes=4")
check(st == 200 and a.result.status.nodes[4].power == "off", "dry 1: node4 still off")

-- node vlan through the API
st, a = call("GET", "/api/v1/node/vlan?nodes=2")
check(st == 200 and #a.result.nodes == 1 and a.result.nodes[1].pvid == 4094, "GET node/vlan?nodes=2")
st, a = call("POST", "/api/v1/node/vlan/add", '{"nodes":[2],"vids":[10,"20-21"]}')
check(st == 200 and a.result.nodes[1].tagged[3] == 21, "POST node/vlan/add vids list")
st, a = call("POST", "/api/v1/node/vlan/add", '{"nodes":[2],"pvid":100}')
check(st == 409 or (st >= 400 and a.error.kind == "state"), "POST node/vlan/add pvid with a PVID: refused, kind state")
st, a = call("POST", "/api/v1/node/vlan/del", '{"nodes":[2],"pvid":true,"vids":"10"}')
check(st == 200 and a.result.nodes[1].pvid == false, "POST node/vlan/del pvid")
st, a = call("POST", "/api/v1/node/vlan/set", '{"nodes":[2],"pvid":4094,"vids":"none"}')
check(st == 200 and a.result.nodes[1].pvid == 4094 and #a.result.nodes[1].tagged == 0, "POST node/vlan/set back")
st, a = call("POST", "/api/v1/node/vlan/remove", '{"nodes":[2],"vids":"10"}')
check(st == 404, "POST node/vlan/remove: 404")
st, a = call("GET", "/api/v1/board/network")
check(st == 200 and a.result.mode == "bridge" and #a.result.uplinks == 3, "GET board/network")
st, a = call("POST", "/api/v1/board/network/set", '{"mode":"bond","bond":"active-backup"}')
check(st == 400 and a.error.message:find("bond: expected 802.3ad", 1, true), "POST board/network/set: bond mode refused")
st, a = call("POST", "/api/v1/board/network/set", '{"mode":"bond","dry":1}')
check(st == 200 and a.result.changed and a.result.id == nil, "POST board/network/set dry: nothing tried "
  .. tostring(st) .. " " .. tostring(a and (a.error and a.error.message or a.result and a.result.id)))
st, a = call("POST", "/api/v1/board/network/confirm", '{}')
check(st >= 400 and a.error.kind == "state", "POST board/network/confirm: nothing pending " .. tostring(st)
  .. " " .. tostring(a and a.error and a.error.message))
st, a = call("POST", "/api/v1/board/network/revert", '{}')
check(st == 200 and a.result.nothing, "POST board/network/revert: nothing")

-- refusals
st, a = call("GET", "/api/v1/nope")
check(st == 404 and a.error.kind == "notfound", "404 unknown path")
st, a = call("GET", "/v1/node")
check(st == 404 and a.error.kind == "notfound", "404 the old /v1/node")
st, a = call("GET", "/api/v1/board/save")
check(st == 404, "404 CLI only path")
local h
st, a, h = call("GET", "/api/v1/node/power/on")
check(st == 405 and h.allow == "POST", "405 GET of a POST route, Allow: POST")
st, a = call("POST", "/api/v1/node/power/on", '{"nodes":[2]}', "text/plain")
check(st == 415, "415 without application/json")
-- delay and timeout: finite, at most MAX_WAIT_MS (the lock is held that long)
for _, d in ipairs({ "1e999", "-1", "1e9", "3601", '"inf"', '"nan"' }) do
  st, a = call("POST", "/api/v1/node/power/reset", '{"nodes":[3],"delay":' .. d .. ',"dry":1}')
  check(st == 400 and a.error.kind == "usage", "400 reset delay " .. d)
end
st, a = call("POST", "/api/v1/node/power/shutdown", '{"nodes":[3],"timeout":7200,"dry":1}')
check(st == 400 and a.error.message:find("0 to 3600 seconds", 1, true), "400 shutdown timeout 7200")
st, a = call("POST", "/api/v1/node/power/reset", '{"nodes":[3],"delay":3600,"dry":1}')
check(st == 200, "reset delay 3600 (the limit) ok")
st, a = call("POST", "/api/v1/node/power/on", '{"nodes":[2]')
check(st == 400 and a.error.message:find("JSON"), "400 broken JSON")
st, a = call("POST", "/api/v1/node/power/on", '[2]')
check(st == 400 and a.error.message:find("object"), "400 JSON array")
st, a = call("POST", "/api/v1/node/power/on", '{"nodes":[2],"delay":1}')
check(st == 400 and a.error.message:find("unknown field 'delay'"), "400 unknown field")
st, a = call("POST", "/api/v1/node/power/on", '{"nodes":[9]}')
check(st == 400 and a.error.message:find("invalid node '9'"), "400 invalid node")
st, a = call("POST", "/api/v1/node/power/on", '{}')
check(st == 400 and a.error.kind == "usage" and a.error.message:find("give the nodes"), "400 no nodes")
st, a = call("POST", "/api/v1/node/power/reset", '{"nodes":[2],"delay":"x"}')
check(st == 400 and a.error.message:find("delay: expected seconds"), "400 seconds")

-- a switch: result and log
st, a = call("POST", "/api/v1/node/power/on", '{"nodes":[2]}')
check(st == 200 and a.ok and a.result.nodes[1].changed and a.result.nodes[1].after == "on", "POST power on 2")
local l = has_log(a, "power: node2 off -> on")
check(l and l.level == "notice", "POST power on 2: event in log at notice")
st, a = call("POST", "/api/v1/node/power/on?nodes=2", "")
check(st == 200 and a.result.nodes[1].changed == false, "POST power on, nodes in the query, unchanged")
st, a = call("POST", "/api/v1/node/power/off", '{"nodes":"2","dry":true}')
check(st == 200 and has_log(a, "would: "), "POST dry run: would lines in log")
st, a = call("GET", "/api/v1/node/power?nodes=2")
check(a.result.status.nodes[2].power == "on", "dry run changed nothing")

-- error kinds
st, a = call("POST", "/api/v1/node/inventory/refresh", '{"nodes":[2]}')
check(st == 409 and a.error.kind == "state", "409 inventory refresh of a node that is on")
st, a = call("POST", "/api/v1/node/msd/start", '{"nodes":"1,2"}')
if msd_max == 1 then
  check(st == 422 and a.error.kind == "unsupported" and a.error.limit.msd_max == 1, "422 msd start 1,2 on " .. board)
else
  check(st ~= 422, "msd start 1,2 on " .. board .. " not refused as unsupported")
  call("POST", "/api/v1/node/msd/stop", '{"nodes":"1,2"}')
end
st, a = call("GET", "/api/v1/node/inventory/show?nodes=4")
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
st, a = call("POST", "/api/v1/node/power/off", '{"nodes":[2]}')
check(st == 409 and a.error.kind == "busy" and a.error.holder and a.error.holder.what == "node msd start 1",
  "409 busy with the holder")
st, a = call("GET", "/api/v1/node")
check(st == 200, "reads while the lock is held")
local pf = io.open(tmp .. "/api-lock.pid")
local hpid = pf and pf:read("*l")
if pf then pf:close() end
if hpid then os.execute("kill " .. hpid .. " 2> /dev/null; sleep 0.2") end

st, a = call("POST", "/api/v1/node/power/off", '{"nodes":[2]}')
check(st == 200 and a.result.nodes[1].after == "off", "POST power off 2")

-- /metrics: Prometheus text
local function metrics()
  local req = { method = "GET", target = "/metrics", path = "/metrics", query = {}, headers = {}, body = "" }
  local mst, mh, mb = api.handle(req, env)
  return mst, mh, mb
end
call("POST", "/api/v1/node/power/on", '{"nodes":[3]}')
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
check(mb:find('bmcd_board_info{board="' .. board .. '",', 1, true), "metrics: board info")
check(mb:find('bmcd_node_power_state{node="node3"} 1', 1, true) and mb:find('bmcd_node_power_state{node="node1"} 0', 1, true),
  "metrics: power of node 3 on, node 1 off")
check(mb:find('bmcd_node_power_status{node="node3",state="on"} 1', 1, true), "metrics: power status")
check(mb:find('bmcd_node_usb_boot_armed{node="node1"} 0', 1, true), "metrics: usb boot armed")
-- v2.4: only with a node in the mux; v2.5: every node on the hub
check(board ~= "v2_5" or mb:find('bmcd_usb_config{node="node4",mode="', 1, true) and mb:find(',bus_type="Usb hub"} 1', 1, true),
  "metrics: usb config")
local bv = mb:match('\nbmcd_build_info{version="([^"]*)"} 1\n')
check(bv and mb:find('\nbmcli_build_info{version="' .. bv .. '"} 1\n', 1, true), "metrics: build info, bmcd and bmcli the same")
-- bmcli_ names: only these, the rest is bmcd_
local bmcli_ok = { bmcli_build_info = true }
local bmcli_other
for name in mb:gmatch("[\n ](bmcli_[%w_]+)") do
  if not bmcli_ok[name] then bmcli_other = name end
end
check(not bmcli_other, "metrics: no other bmcli_ names (" .. tostring(bmcli_other) .. ")")
check(mb:find('bmcd_switch_port_link{port="ge0",kind="uplink"} 1', 1, true)
  and mb:find('bmcd_switch_port_speed_bits_per_second{port="ge0",kind="uplink"} 1000000000', 1, true)
  and mb:find('bmcd_switch_port_rx_bytes_total{port="ge0",kind="uplink"} 123456', 1, true)
  and mb:find('bmcd_switch_port_link{port="ge1",kind="uplink"} 0', 1, true), "metrics: uplink ports")
check(mb:find('\nbmcd_switch_port_rx_octets_total{port="node4",kind="node"} 914725\n', 1, true)
  and mb:find('\nbmcd_switch_port_tx_octets_total{port="node4",kind="node"} 2032698\n', 1, true)
  and mb:find('\nbmcd_switch_port_rx_octets_total{port="ge0",kind="uplink"} 1807720\n', 1, true)
  and mb:find('\nbmcd_switch_port_tx_octets_total{port="ge1",kind="uplink"} 149012\n', 1, true)
  and mb:find("# TYPE bmcd_switch_port_rx_octets_total counter", 1, true), "metrics: switch MIB octets")
-- the BMC itself, the mock as found: v2.4 one zone, no cooling device, one
-- RTC; v2.5 also the fan and the board's RTC first
local v25 = board == "v2_5"
check(mb:find("\nbmcd_uptime_seconds 1979.14\n", 1, true), "metrics: uptime")
check(mb:find("\nbmcd_load1 0.08\n", 1, true), "metrics: load1")
check(mb:find("\nbmcd_load5 0.09\n", 1, true), "metrics: load5")
check(mb:find("\nbmcd_load15 0.04\n", 1, true), "metrics: load15")
check(mb:find("\nbmcd_memory_total_bytes 122421248\n", 1, true), "metrics: memory total")
check(mb:find("\nbmcd_memory_free_bytes 30715904\n", 1, true), "metrics: memory free")
check(mb:find("\nbmcd_memory_available_bytes 83890176\n", 1, true), "metrics: memory available")
check(mb:find("\nbmcd_process_resident_bytes 757760\n", 1, true), "metrics: process resident")
check(mb:find("\nbmcd_process_threads 1\n", 1, true), "metrics: process threads")
check(mb:find('\nbmcd_temperature_celsius{sensor="bmc-thermal"} 36.1\n# ', 1, true), "metrics: temperature")
if v25 then
  check(mb:find('\nbmcd_cooling_state{device="system fan"} 3\n# ', 1, true)
    and mb:find('\nbmcd_cooling_state_max{device="system fan"} 6\n# ', 1, true), "metrics: the fan, as bmcd names it")
  check(mb:find('\nbmcd_cooling_overridden{device="system fan"} 0\n# ', 1, true), "metrics: the fan's governor on")
  local mhal0 = ctx0.ops.hal
  mhal0.ctl_file("/sys/class/thermal/thermal_zone0/mode", "disabled\n")
  check(select(3, metrics()):find('\nbmcd_cooling_overridden{device="system fan"} 1\n', 1, true),
    "metrics: the fan held, its zone's governor off")
  mhal0.ctl_file("/sys/class/thermal/thermal_zone0/mode", "enabled\n")
else
  check(not mb:find("bmcd_cooling_state", 1, true), "metrics: no cooling device, no cooling families")
end
check(mb:find("\nbmcd_rtc_present 1\n", 1, true), "metrics: rtc present")
check(mb:find(v25 and '\nbmcd_rtc_info{device="rtc0",name="rtc-pcf8563 0-0051"} 1\n'
    .. 'bmcd_rtc_info{device="rtc1",name="sun6i-rtc 7090000.rtc"} 1\n# '
  or '\nbmcd_rtc_info{device="rtc0",name="sun6i-rtc 7090000.rtc"} 1\n# ', 1, true), "metrics: rtc info")
-- more than the boards have: zones 2 and 10 (by number, a zone without a
-- type, below 0), a cpufreq cooling device; v2.4 also the fan and a 2nd RTC
local mhal = ctx0.ops.hal
local extra = {
  ["/sys/class/thermal/thermal_zone10/type"] = "\n",
  ["/sys/class/thermal/thermal_zone10/temp"] = "-1050\n",
  ["/sys/class/thermal/thermal_zone2/type"] = "ddr-thermal\n",
  ["/sys/class/thermal/thermal_zone2/temp"] = "40000\n",
  ["/sys/class/thermal/cooling_device1/type"] = "cpufreq-cpu0\n",
  ["/sys/class/thermal/cooling_device1/cur_state"] = "0\n",
  ["/sys/class/thermal/cooling_device1/max_state"] = "3\n",
}
if not v25 then
  extra["/sys/class/thermal/cooling_device0/type"] = "pwm-fan\n"
  extra["/sys/class/thermal/cooling_device0/cur_state"] = "3\n"
  extra["/sys/class/thermal/cooling_device0/max_state"] = "6\n"
  extra["/sys/bus/platform/drivers/pwm-fan/system-fan/uevent"] = "\n"
  extra["/sys/class/rtc/rtc1/name"] = "rtc-pcf8563 0-0051\n"
end
for path, v in pairs(extra) do mhal.ctl_file(path, v) end
local _, _, mb2 = metrics()
check(mb2:find('\nbmcd_temperature_celsius{sensor="bmc-thermal"} 36.1\n'
  .. 'bmcd_temperature_celsius{sensor="ddr-thermal"} 40\n'
  .. 'bmcd_temperature_celsius{sensor="thermal_zone10"} -1.1\n', 1, true), "metrics: temperature, zones by number")
check(mb2:find('\nbmcd_cooling_state{device="system fan"} 3\nbmcd_cooling_state{device="cooling_device1"} 0\n', 1, true),
  "metrics: cooling state, the pwm-fan as bmcd names it")
check(mb2:find('\nbmcd_cooling_state_max{device="system fan"} 6\nbmcd_cooling_state_max{device="cooling_device1"} 3\n',
  1, true), "metrics: cooling state max")
check(mb2:find('\nbmcd_cooling_overridden{device="cooling_device1"} 0\n', 1, true), "metrics: no zone, not overridden")
check(mb2:find('\nbmcd_rtc_info{device="rtc0",', 1, true) and mb2:find('\nbmcd_rtc_info{device="rtc1",', 1, true),
  "metrics: rtc info, two")
for path in pairs(extra) do mhal.ctl_file(path, "") end
-- a kernel without the switch's octet file: those two families left out
local oct = mhal.read("/sys/devices/platform/ethernet-switch/tp2_octets")
mhal.ctl_file("/sys/devices/platform/ethernet-switch/tp2_octets", "")
local _, _, mb3 = metrics()
check(not mb3:find("octets_total", 1, true) and mb3:find("bmcd_switch_port_rx_bytes_total", 1, true),
  "metrics: no tp2_octets, no octet families")
mhal.ctl_file("/sys/devices/platform/ethernet-switch/tp2_octets", oct)
-- the NAND: not attached on the boards (booted from SD), then as bmcd
-- documents one (2040 LEBs, 5 available, 0 bad, 40 reserved)
check(not mb:find("bmcd_nand_", 1, true), "metrics: no NAND attached, no NAND families")
local ubi = {
  ["/sys/class/ubi/ubi0/total_eraseblocks"] = "2040\n",
  ["/sys/class/ubi/ubi0/avail_eraseblocks"] = "5\n",
  ["/sys/class/ubi/ubi0/bad_peb_count"] = "0\n",
  ["/sys/class/ubi/ubi0/reserved_for_bad"] = "40\n",
  ["/sys/class/ubi/ubi0/eraseblock_size"] = "126976\n",
}
for path, v in pairs(ubi) do mhal.ctl_file(path, v) end
local mb3 = select(3, metrics())
check(mb3:find('\nbmcd_nand_eraseblocks{state="total"} 2040\nbmcd_nand_eraseblocks{state="available"} 5\n'
  .. 'bmcd_nand_eraseblocks{state="bad"} 0\nbmcd_nand_eraseblocks{state="reserved"} 40\n', 1, true),
  "metrics: nand eraseblocks")
check(mb3:find("\nbmcd_nand_eraseblock_size_bytes 126976\n", 1, true), "metrics: nand eraseblock size")
check(mb3:find("\nbmcd_nand_available_bytes 634880\n", 1, true), "metrics: nand available")
for path in pairs(ubi) do mhal.ctl_file(path, "") end
-- the systems on the card: as tipi after an update (new one running and
-- CURRENT, the old one kept); then a newer one staged, one more kept
local R1 = "ROOTFS.turingpi2-alpine.2026-12-10-18.22-bc604db"
local R0 = "ROOTFS.turingpi2-alpine.2026-12-10-16.39-c05a921+dirty"
check(mb:find('\nbmcd_firmware_slot_info{slot="running",volume="' .. R1 .. '",version="'
  .. R1:sub(8) .. '"} 1\nbmcd_firmware_slot_info{slot="rollback",volume="' .. R0 .. '",version="'
  .. R0:sub(8) .. '"} 1\n', 1, true), "metrics: firmware slots, running and rollback")
-- sizes: the root.sqfs of each
check(mb:find('\nbmcd_firmware_slot_size_bytes{slot="running",volume="' .. R1 .. '"} 4000'
  .. '\nbmcd_firmware_slot_size_bytes{slot="rollback",volume="' .. R0 .. '"} 3000\n', 1, true),
  "metrics: firmware slot sizes")
check(mb:find("\nbmcd_firmware_update_staged 0\n", 1, true), "metrics: no update staged")
local R2 = "ROOTFS.turingpi2-alpine.2026-12-11-09.00-0000000"
local Rm = "ROOTFS.turingpi2-alpine.2026-12-09-10.13-7f0551d+dirty"
mhal.ctl_file("/rom/mnt/" .. R2 .. "/root.sqfs", string.rep("s", 5000))
mhal.ctl_file("/rom/mnt/" .. Rm .. "/root.sqfs", string.rep("s", 2000))
mhal.ctl_realpath("/rom/mnt/CURRENT", "/rom/mnt/" .. R2)
local mb4 = select(3, metrics())
check(mb4:find('{slot="running",volume="' .. R1 .. '"', 1, true) and mb4:find('{slot="rollback",volume="' .. R0 .. '"', 1, true)
  and not mb4:find(R2, 1, true), "metrics: firmware slots, the next boot is no rollback, the newest other is")
check(mb4:find("\nbmcd_firmware_update_staged 1\n", 1, true), "metrics: update staged")
mhal.ctl_file("/rom/mnt/" .. R2 .. "/root.sqfs", "")
mhal.ctl_file("/rom/mnt/" .. Rm .. "/root.sqfs", "")
mhal.ctl_realpath("/rom/mnt/CURRENT", "/rom/mnt/" .. R1)
-- the clock, the kernel's NTP state: synchronised (as on the boards),
-- STA_UNSYNC set, TIME_ERROR
check(mb:find("\nbmcd_clock_synchronised 1\n", 1, true), "metrics: clock synchronised")
check(mb:find("\nbmcd_clock_max_error_seconds 0.01682\n", 1, true), "metrics: clock max error")
check(mb:find("\nbmcd_clock_estimated_error_seconds 0.003107\n", 1, true), "metrics: clock estimated error")
mhal.ctl_adjtimex({ status = 0x40 + 0x2000, state = 0 })
check(select(3, metrics()):find("\nbmcd_clock_synchronised 0\n", 1, true), "metrics: clock STA_UNSYNC -> 0")
mhal.ctl_adjtimex({ status = 0, state = 5 })
check(select(3, metrics()):find("\nbmcd_clock_synchronised 0\n", 1, true), "metrics: clock TIME_ERROR -> 0")
mhal.ctl_adjtimex(nil)
-- chrony: stratum as chronyc says; without chronyd running nothing of it
check(mb:find("\nbmcd_clock_stratum 2\n", 1, true), "metrics: clock stratum")
check(mb:find("\nbmcd_clock_offset_seconds -2.6645e-05\n", 1, true), "metrics: clock offset, slow is negative")
mhal.ctl_chrony({ stratum = 3, system = "0.001500000 seconds fast of NTP time" })
check(select(3, metrics()):find("\nbmcd_clock_offset_seconds 0.0015\n", 1, true), "metrics: clock offset, fast is positive")
mhal.ctl_chrony({ stratum = 0, system = "0.000000000 seconds fast of NTP time", leap = "Not synchronised" })
check(select(3, metrics()):find("\nbmcd_clock_stratum 0\n", 1, true), "metrics: clock stratum 0, unsynchronised")
mhal.ctl_chrony(nil)
mhal.ctl_file("/run/chrony/chronyd.pid", "")
local mb5 = select(3, metrics())
check(not mb5:find("bmcd_clock_stratum", 1, true) and not mb5:find("bmcd_clock_offset", 1, true),
  "metrics: no chronyd, no stratum, no offset")
mhal.ctl_file("/run/chrony/chronyd.pid", "1234\n")
check(mb:find("bmcd_scrape_duration_seconds ", 1, true), "metrics: scrape duration")
-- the text format: a family's samples together, after its HELP and TYPE
local seen, cur, grouped = {}, nil, true
for line in mb:gmatch("[^\n]+") do
  local tn = line:match("^# TYPE ([%w_]+) ")
  if tn then
    if seen[tn] then grouped = false end
    seen[tn], cur = true, tn
  elseif not line:find("^#") then
    if line:match("^[%w_]+") ~= cur then grouped = false end
  end
end
check(grouped, "metrics: families grouped, HELP/TYPE once")
check(not mb:find("# TYPE [%w_]+ %a+\n# HELP"), "metrics: no family without samples")
-- power-on seconds: node 3 switched on above (stamped), node 1 off; the
-- boot clock within this boot, the wall clock after a reboot; gone at off
do
  local ph = ctx0.ops.hal
  check(mb:find('\nbmcd_node_power_on_seconds{node="node3"} 0\n', 1, true)
    and not mb:find('bmcd_node_power_on_seconds{node="node1"}', 1, true), "metrics: power on seconds, node 3 just on")
  ph.ctl_file("/proc/uptime", "2079.14 3862.03\n")
  check(select(3, metrics()):find('\nbmcd_node_power_on_seconds{node="node3"} 100\n', 1, true),
    "metrics: power on seconds, the boot clock")
  ph.ctl_file("/proc/sys/kernel/random/boot_id", "00000000-1111-2222-3333-444444444444\n")
  local v = tonumber(select(3, metrics()):match('\nbmcd_node_power_on_seconds{node="node3"} (%d+)\n') or "")
  check(v and v >= 0 and v < 60, "metrics: power on seconds, the wall clock after a reboot (" .. tostring(v) .. ")")
  ph.ctl_file("/proc/uptime", "1979.14 3762.03\n")
  ph.ctl_file("/proc/sys/kernel/random/boot_id", "3f2a6c1e-8b4d-4e2f-9a7c-0d1e2f3a4b5c\n")
end
call("POST", "/api/v1/node/power/off", '{"nodes":[3]}')
local preq = { method = "POST", target = "/metrics", path = "/metrics", query = {}, headers = {}, body = "" }
check(not ctx0.ops:power_on_list()[3] and not select(3, metrics()):find("bmcd_node_power_on_seconds", 1, true),
  "metrics: power off removes the stamp")
local pst, ph = api.handle(preq, env)
check(pst == 405 and ph.allow == "GET", "POST /metrics: 405")

-- static files: /gui/, /docs/, / -> /gui/; no login (an auth that refuses all)
do
  local www = tmp .. "/www"
  os.execute("mkdir -p '" .. www .. "/gui/sub' '" .. www .. "/docs' && ln -sfn /etc/passwd '" .. www .. "/gui/link.txt'")
  local function put(p, data)
    local f = assert(io.open(www .. p, "wb")); f:write(data); f:close()
  end
  put("/gui/index.html", "<p>gui</p>")
  put("/gui/app.js", "export {}")
  put("/gui/app.css", "body{}")
  put("/gui/logo.svg", "<svg/>")
  put("/gui/sub/index.html", "sub")
  put("/gui/data.bin", "\0")
  put("/gui/sub/f.woff2", "wOF2")
  put("/docs/index.html", "<p>docs</p>")
  put("/secret.txt", "secret")
  local refused = 0
  local senv = { routes = env.routes, context = context, www = www,
    auth = { check = function() refused = refused + 1; return nil, 401, "no" end } }
  -- the target as a client sends it, the path decoded as http.lua does
  local function get(target, method)
    local req = { method = method or "GET", target = target, path = http.urldecode(target:match("^[^?]*")),
      query = {}, headers = {}, body = "" }
    return api.handle(req, senv)
  end
  local st, h, b = get("/")
  check(st == 302 and h.location == "/gui/", "GET /: 302 to /gui/")
  st, h = get("/gui")
  check(st == 301 and h.location == "/gui/", "GET /gui: 301 to /gui/")
  st, h, b = get("/gui/")
  check(st == 200 and b == "<p>gui</p>" and h["content-type"]:find("^text/html"), "GET /gui/: index.html")
  check(h["content-security-policy"] == "default-src 'self'" and h["x-content-type-options"] == "nosniff"
    and h["x-frame-options"] == "DENY" and h["cache-control"] == "no-cache", "static: security headers")
  for p, ty in pairs({ ["/gui/app.js"] = "^text/javascript", ["/gui/app.css"] = "^text/css",
    ["/gui/logo.svg"] = "^image/svg%+xml", ["/gui/data.bin"] = "^application/octet%-stream",
    ["/gui/sub/f.woff2"] = "^font/woff2$",
    ["/docs/index.html"] = "^text/html" }) do
    st, h = get(p)
    check(st == 200 and h["content-type"]:find(ty), "static: content type of " .. p)
  end
  st, h = get("/gui/sub")
  check(st == 301 and h.location == "/gui/sub/", "static: a directory without slash: 301")
  st, h, b = get("/gui/sub/")
  check(st == 200 and b == "sub", "static: a sub directory's index.html")
  st, h, b = get("/gui/app.js", "HEAD")
  check(st == 200 and b == "" and h["content-length"] == "9", "static: HEAD, length without body")
  st, h = get("/gui/app.js", "POST")
  check(st == 405 and h.allow == "GET, HEAD", "static: POST 405")
  for _, p in ipairs({ "/gui/../secret.txt", "/gui/%2e%2e/secret.txt", "/gui/%2E%2E/secret.txt",
    "/docs/..", "/gui/./app.js", "/gui//app.js", "/gui/missing.js", "/gui/a%00b", "/gui/a b",
    "/gui/link.txt", "/docs/missing/" }) do
    st, h, b = get(p)
    check(st == 404 and b ~= "secret" and not (b or ""):find("root:"), "static: 404 for " .. p)
  end
  check(refused == 0, "static: no login asked")
  st = get("/api/v1/node")
  check(st == 401 and refused == 1, "static: the API still asks for a login")
  senv.auth.check = function() return nil, 401, "no", { ["www-authenticate"] = 'Basic realm="x"' } end
  st, h = get("/api/v1/node")
  check(st == 401 and h["www-authenticate"], "401: WWW-Authenticate")
  st, h = api.handle({ method = "GET", target = "/api/v1/node", path = "/api/v1/node", query = {},
    headers = { ["x-requested-with"] = "bmcli-gui" }, body = "" }, senv)
  check(st == 401 and not h["www-authenticate"], "401 with X-Requested-With: no WWW-Authenticate (no browser dialog)")
  st = get("/guide")
  check(st == 401, "static: only whole segments (/guide is no /gui)")
  senv.www = nil
  st = get("/gui/")
  check(st == 404, "static: no www root: 404")
  st, h = get("/")
  check(st == 302, "static: / redirects without a www root, too")
end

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
local hs, hh, hb = http.request(c, "GET", "/api/v1/node/power?nodes=3", {}, "", 10000)
unistd.close(c)
local ha = hs and api.decode(hb)
check(hs == 200 and hh["content-type"] == "application/json" and ha.result.nodes[1] == 3, "serve: GET over the socket")
c = connect()
hs, hh, hb = http.request(c, "POST", "/api/v1/node/power/on", { ["content-type"] = "application/json" },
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
    .. "-H 'Content-Type: application/json' -d '{\"nodes\":[3]}' http://localhost/api/v1/node/power/off", sock))
  local out = p:read("*a")
  p:close()
  check(out:find('"after":"off"') and out:find(" 200$"), "serve: curl --unix-socket POST power off 3")
else
  print("skip: curl")
end
require("posix.signal").kill(pid, require("posix.signal").SIGTERM)
require("posix.sys.wait").wait(pid)
check(not io.open(sock), "serve: socket removed on SIGTERM")

-- node serial speed: GET the speeds, POST set (speed: a number, its text
-- or "default"), anything else a 400
do
  check(R["/api/v1/node/serial"] and R["/api/v1/node/serial/speed"] and R["/api/v1/node/serial/speed/set"].method == "POST",
    "routes /api/v1/node/serial, /api/v1/node/serial/speed(/set)")
  local st, a = call("POST", "/api/v1/node/serial/speed/set", '{"nodes":[3],"speed":460800}')
  local x = a and a.result and a.result.nodes[1]
  check(st == 200 and x and x.node == 3 and x.baud == 460800 and x.set and x.stored and x.applied,
    "serial speed set 460800 node 3: 200, stored, applied")
  st, a = call("GET", "/api/v1/node/serial/speed?nodes=3")
  x = a and a.result and a.result.nodes[1]
  check(st == 200 and x and x.baud == 460800 and x.actual == 460800 and x.raw == true and x.tty == "/dev/ttyS3",
    "serial speed node 3: stored and on the tty")
  st, a = call("GET", "/api/v1/node")
  -- keyed by node as inventory (all nodes: an array)
  local s3 = a.result.serial and (a.result.serial[3] or a.result.serial["3"])
  check(st == 200 and s3 and s3.baud == 460800,
    "status: the serial speed of node 3")
  st, a = call("POST", "/api/v1/node/serial/speed/set", '{"nodes":[3],"speed":115201}')
  check(st == 400 and a.error.kind == "usage" and a.error.message:find("not a supported speed", 1, true),
    "serial speed set 115201: 400")
  st, a = call("POST", "/api/v1/node/serial/speed/set", '{"nodes":[3]}')
  check(st == 400 and a.error.message:find("give the speed", 1, true), "serial speed set without speed: 400")
  st, a = call("POST", "/api/v1/node/serial/speed/set", '{"nodes":"3","speed":"default"}')
  x = a and a.result and a.result.nodes[1]
  check(st == 200 and x and x.baud == 115200 and not x.set, "serial speed set default: 200, the default")
end

-- header values: trimmed in linear time (no backtracking pattern:
-- "X: a<16000 spaces>b" took 20 s before; security audit 2026-12-06)
do
  local a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0)
  local value = "a" .. string.rep(" ", 16000) .. "b"
  http.send_all(a, "GET /api/v1 HTTP/1.1\r\nX: " .. value .. "\r\nY: \t v w \t\r\nZ:\r\n\r\n")
  local t0 = os.clock()
  local req = http.read_request(b, { timeout_ms = 5000 })
  local cpu = os.clock() - t0
  unistd.close(a)
  unistd.close(b)
  check(req and req.headers.x == value and req.headers.y == "v w" and req.headers.z == "",
    "header values trimmed, inner spaces kept")
  check(cpu < 1, string.format("16 KiB header parsed in linear time (%.3f s CPU)", cpu))
end

-- the request head: read in linear time when the peer sends it in tiny
-- pieces (buf .. chunk and a find on all of buf per recv: 3 s CPU for 16 KiB
-- in 1-byte records; security audit run-2). A fake connection gives 1 byte
-- per recv; a blank line split over two recvs is still found.
do
  local function conn(data)
    local i = 0
    return { recv = function(_, _) i = i + 1; if i > #data then return "" end return data:sub(i, i) end }
  end
  local head = "GET /api/v1 HTTP/1.1\r\nX: " .. string.rep("a", 16300) .. "\r\n\r\n"
  local t0 = os.clock()
  local req = http.read_request(conn(head), { timeout_ms = 20000 })
  local cpu = os.clock() - t0
  check(req and req.headers.x == string.rep("a", 16300), "1-byte recvs: the head is read")
  check(cpu < 0.5, string.format("1-byte recvs: 16 KiB head in linear time (%.3f s CPU)", cpu))
  req = http.read_request(conn("POST /x HTTP/1.1\nContent-Length: 3\n\nabcdef"), { timeout_ms = 5000 })
  check(req and req.body == "abc" and req.path == "/x", "1-byte recvs: LF only head, body by Content-Length")
  local st = select(2, http.read_request(conn("GET / HTTP/1.1\r\nX: " .. string.rep("a", 17000)), { timeout_ms = 5000 }))
  check(st == 431, "1-byte recvs: a head over 16 KiB gets 431")
end

-- the answer is written within a deadline: a peer that stops reading does
-- not hold the request process forever (security audit run-2: the plain
-- listener's slots were held so)
do
  local a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0)
  local t0 = http.now_ms()
  local ok, e = http.send_all(a, string.rep("x", 8 * 1024 * 1024), 500)
  local dt = http.now_ms() - t0
  unistd.close(a)
  unistd.close(b)
  check(not ok and e == "timeout", "send_all to a peer that does not read: timeout (" .. tostring(e) .. ")")
  check(dt >= 400 and dt < 3000, "send_all: within its deadline (" .. dt .. " ms)")
end

-- the request path: trailing slashes stripped in linear time, before auth
-- ("/" x 16300 .. "x" took 1.4 s CPU; security audit run-2)
do
  local t0 = os.clock()
  local st = call("GET", string.rep("/", 16300) .. "x")
  local cpu = os.clock() - t0
  check(st == 404 or st == 401, "16 KiB slash path: answered (" .. tostring(st) .. ")")
  check(cpu < 0.5, string.format("16 KiB slash path in linear time (%.3f s CPU)", cpu))
  st = call("GET", "/api/v1/node///")
  check(st == 200, "trailing slashes still stripped: GET /api/v1/node/// 200")
end

-- the failed-login tables shrink (security audit run-2)
do
  local t = 100000
  local fails = { ["10.0.0.1"] = { t - 120, t - 90 }, ["10.0.0.2"] = { t - 120, t - 10 } }
  local warned = { ["10.0.0.1"] = t - 1, ["10.0.0.2"] = t + 50 }
  api.prune_fails(fails, warned, t)
  check(fails["10.0.0.1"] == nil and #fails["10.0.0.2"] == 1, "prune_fails: old failures and empty hosts dropped")
  check(warned["10.0.0.1"] == nil and warned["10.0.0.2"] == t + 50, "prune_fails: warnings that ran out dropped")
  check(api.recent_fails(fails, "10.0.0.2", t + 60) == 0 and fails["10.0.0.2"] == nil, "recent_fails: none left, entry gone")
end

print(string.format("checks: %d, failed: %d", checks, failed))
os.exit(failed == 0 and 0 or 1)

-- vim: ts=2 et sw=2 ft=lua
