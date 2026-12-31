-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- net.lua against the simulated switch of hal/mock.lua, for tests/run.sh
-- (which sets up the mock and its environment): VID lists, the port
-- changes and their rules, applying VLANs and the uplink mode, the try with
-- confirm and revert, the JSON of ip/bridge as hal/linux.lua reads it.
-- Prints "FAIL: ..." per failed check, "checks: N, failed: M"; exit 1 on
-- a failure. usage: lua5.4 tests/net.lua   (a fresh mock)

local dir = (arg[0]:match("^(.*)/[^/]*$") or ".")
package.path = dir .. "/../lib/?.lua;" .. package.path

local net = require("bmcli.net")
local mock = require("bmcli.hal.mock")
local linux = require("bmcli.hal.linux")
local ops_mod = require("bmcli.ops")
local board = require("bmcli.board")

local checks, failed = 0, 0
local function check(cond, what)
  checks = checks + 1
  if not cond then
    failed = failed + 1
    print("FAIL: " .. what)
  end
end
local function same(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, v in pairs(a) do if not same(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

--- VIDs
check(same(net.parse_vids("20-22,10 10"), { 10, 20, 21, 22 }), "parse_vids: ranges, lists, duplicates")
check(same(net.parse_vids({ 5, "7-8" }), { 5, 7, 8 }), "parse_vids: array")
check(same(net.parse_vids("none"), {}), "parse_vids: none")
check(net.parse_vids("4095") == nil, "parse_vids: 4095 refused")
check(net.parse_vids("0") == nil, "parse_vids: 0 refused")
check(net.parse_vids("9-3") == nil, "parse_vids: reversed range refused")
check(net.parse_vids("x") == nil, "parse_vids: words refused")
local _, e = net.parse_vids("x")
check(e and e.kind == "usage", "parse_vids: usage error")
check(net.format_vids({ 10, 20, 21, 22, 30, 31 }) == "10,20-22,30,31", "format_vids")
check(net.format_vids({}) == "none", "format_vids: empty")
check(net.parse_pvid("none", true) == false, "parse_pvid: none")
check(net.parse_pvid("none") == nil, "parse_pvid: none not allowed")
check(net.parse_pvid(100.0) == 100, "parse_pvid: JSON float")

--- port changes and their rules
local cur = { pvid = 4094, tagged = { 10 } }
local n, w = net.change(cur, "add", { 20, 10 }, nil, "node1")
check(n and same(n.tagged, { 10, 20 }) and n.pvid == 4094 and #w == 0, "change: add tagged")
n, e = net.change(cur, "add", nil, 100, "node1")
check(n == nil and e.kind == "state" and e.errmsg:find("PVID 4094 already"), "change: add pvid with a PVID refused")
n = net.change({ pvid = false, tagged = {} }, "add", { 5 }, 100, "node1")
check(n and n.pvid == 100 and same(n.tagged, { 5 }), "change: add pvid without a PVID")
n, w = net.change(cur, "del", { 10, 30 }, nil, "node1")
check(n and #n.tagged == 0 and #w == 1 and w[1]:find("30 is not there"), "change: del, missing VID a warning")
n = net.change(cur, "del", nil, true, "node1")
check(n and n.pvid == false, "change: del pvid")
n = net.change(cur, "set", { 1, 2 }, false, "node1")
check(n and n.pvid == false and same(n.tagged, { 1, 2 }), "change: set pvid none and tagged")
n = net.change(cur, "set", nil, 7, "node1")
check(n and n.pvid == 7 and same(n.tagged, { 10 }), "change: set keeps what is not given")
n, e = net.change(cur, "add", { 4094 }, nil, "node1")
check(n == nil and e.kind == "usage", "change: a VID PVID and tagged refused")

--- the live switch of the mock
local hal = mock
mock.ctl_reset(os.getenv("BMCLI_BOARD") or "v2_5")
local o = ops_mod.new(hal, board.profiles[os.getenv("BMCLI_BOARD") or "v2_5"])
local live = assert(net.live(o))
check(live.mode == "bridge", "live: bridge mode")
check(live.ports.node1 and live.ports.node1.pvid == 4094 and #live.ports.node1.tagged == 0, "live: node1 PVID 4094")
check(live.ports.sw0 == nil, "live: the bridge itself is no port")
local c = net.config({}, live)
check(c.mode == "bridge" and c.ports.ge0.pvid == 4094 and c.ports.bond0.pvid == 4094, "config: adopted live")
check(c.bond.mode == "802.3ad" and c.bond.hash == "layer2+3" and c.bond.lacp == "slow", "config: bond defaults")
local t = { net_mode = "bond", uplink_ge0_vlan_tagged = "10-11", node1_vlan_pvid = "none" }
c = net.config(t, live)
check(c.mode == "bond" and c.stored.mode and same(c.ports.ge0.tagged, { 10, 11 }) and c.ports.ge0.pvid == 4094,
  "config: stored over live")
local eff, lp, stored = net.node_port(t, live, 1)
check(eff.pvid == false and lp.pvid == 4094 and stored, "node_port: stored PVID none over live")

--- applying VLANs
mock.ctl_clear_log()
local d = assert(net.port_apply(o, "node2", { pvid = 100, tagged = { 10, 20 } }, live.ports.node2))
check(same(d, { "del 4094", "add 10", "add 20", "add 100 pvid untagged" }), "port_apply: changes " .. table.concat(d, "; "))
check(same(mock.ctl_log(), { "bridge vlan del dev node2 vid 4094", "bridge vlan add dev node2 vid 10",
  "bridge vlan add dev node2 vid 20", "bridge vlan add dev node2 vid 100 pvid untagged" }), "port_apply: commands")
live = assert(net.live(o))
check(live.ports.node2.pvid == 100 and same(live.ports.node2.tagged, { 10, 20 }), "port_apply: live after")
d = assert(net.port_apply(o, "node2", { pvid = 100, tagged = { 10, 20 } }, live.ports.node2))
check(#d == 0, "port_apply: nothing to do")
-- a VID made the PVID: only its flags change
d = assert(net.port_apply(o, "node2", { pvid = 10, tagged = { 20 } }, live.ports.node2))
check(same(d, { "del 100", "add 10 pvid untagged" }), "port_apply: tagged VID to PVID " .. table.concat(d, "; "))

--- the uplink mode
mock.ctl_clear_log()
live = assert(net.live(o))
c = net.config({ net_mode = "bond", uplink_bond0_vlan_tagged = "30" }, live)
local r = assert(net.apply(o, c, live))
check(r.changed and #r.steps > 0, "apply: bond made")
live = assert(net.live(o))
check(live.mode == "bond" and live.links.bond0 and live.links.bond0.master == "sw0", "apply: bond0 in sw0")
check(live.links.ge0.master == "bond0" and live.links.ge1.master == "bond0", "apply: ge0, ge1 in bond0")
check(live.bond.mode == "802.3ad" and live.bond.hash == "layer2+3" and live.bond.lacp == "slow", "apply: bond options")
check(live.ports.bond0.pvid == 4094 and same(live.ports.bond0.tagged, { 30 }), "apply: bond0 VLANs")
check(live.ports.ge0 == nil, "apply: ge0 no port of sw0 any more")
r = assert(net.apply(o, c, live))
check(not r.changed, "apply: bond again, nothing to do")
-- another bond mode: bond0 made again
c.bond.mode, c.bond.hash = "balance-xor", "layer2"
r = assert(net.apply(o, c))
live = assert(net.live(o))
check(r.changed and live.bond.mode == "balance-xor" and live.bond.hash == "layer2", "apply: bond mode changed")
check(live.links.ge0.master == "bond0" and live.ports.bond0.pvid == 4094, "apply: members and VLANs again")
-- active-backup: only with the kernel's file; no hash, no LACP
check(same(net.bond_modes(o), { "802.3ad", "balance-xor" }), "bond_modes: no active-backup without " .. net.AB_FILE)
mock.ctl_file(net.AB_FILE, "1")
check(same(net.bond_modes(o), { "802.3ad", "balance-xor", "active-backup" }), "bond_modes: active-backup offered")
check(net.hashed("802.3ad") and not net.hashed("active-backup"), "hashed")
mock.ctl_clear_log()
c.bond.mode = "active-backup"
r = assert(net.apply(o, c))
live = assert(net.live(o))
check(r.changed and live.bond.mode == "active-backup" and live.bond.active == "ge0", "apply: active-backup, ge0 active")
check(table.concat(r.steps, "; "):find("; link add bond0 type bond mode active-backup miimon 100;", 1, true),
  "apply: active-backup without hash " .. table.concat(r.steps, "; "))
r = assert(net.apply(o, c))
check(not r.changed, "apply: active-backup again, the hash not compared")
c.bond.hash = "layer2+3"
r = assert(net.apply(o, c))
check(not r.changed, "apply: active-backup, another stored hash changes nothing")
c.bond.mode, c.bond.hash = "balance-xor", "layer2"
assert(net.apply(o, c))
mock.ctl_file(net.AB_FILE, "")
-- back to bridge: ge0/ge1 in sw0 with their VLANs, bond0 gone
c.mode = "bridge"
c.ports.ge1 = { pvid = 4094, tagged = { 40 } }
r = assert(net.apply(o, c))
live = assert(net.live(o))
check(live.mode == "bridge" and live.links.bond0 == nil, "apply: bridge, bond0 removed")
check(live.links.ge0.master == "sw0" and live.ports.ge0.pvid == 4094, "apply: ge0 back with PVID 4094")
check(same(live.ports.ge1.tagged, { 40 }), "apply: ge1 VLANs")

--- the try
local run_dir = os.getenv("BMCLI_RUN_DIR")
if run_dir then
  linux.mkdir_p(run_dir)
  os.remove(net.pending_path(o))
  mock.ctl_clear_log()
  live = assert(net.live(o))
  local old = net.config({}, live)
  local new = net.config({ net_mode = "bond" }, live)
  local tr = assert(net.try(o, old, new, 120, "mode bond"))
  check(tr.id and tr.seconds == 120 and tr.applied.changed, "try: applied")
  local p = net.pending(o)
  check(p and p.id == tr.id and p.pid and p.old.mode == "bridge" and p.new.mode == "bond", "try: pending file")
  check(p and p.remaining and p.remaining <= 120 and p.remaining >= 118, "try: deadline")
  local log = table.concat(mock.ctl_log(), "\n")
  check(log:find("timer %d+: 120s BMCLI_LOCK_WAIT=60 BMCLI_NET_TIMER=1 /opt/bmcli/bin/bmcli %-L board network revert " .. tr.id),
    "try: timer started")
  local _, be = net.try(o, old, new, 60, "again")
  check(be and be.kind == "busy", "try: a second one busy")
  -- confirm: the state gets it, the timer stops
  local st = {}
  local cf = assert(net.confirm(o, tr.id, st))
  check(cf.id == tr.id and st.net_mode == "bond" and st.uplink_bond0_vlan_pvid == "4094", "confirm: state keys")
  check(net.pending(o) == nil, "confirm: pending removed")
  check(table.concat(mock.ctl_log(), "\n"):find("kill timer " .. p.pid), "confirm: timer killed")
  local _, ce = net.confirm(o, nil, {})
  check(ce and ce.kind == "state", "confirm: nothing pending")
  -- revert: old config back
  live = assert(net.live(o))
  tr = assert(net.try(o, net.config(st, live), net.config({ net_mode = "bridge" }, live), 30, "mode bridge"))
  live = assert(net.live(o))
  check(live.mode == "bridge", "try: back to bridge")
  local rv = assert(net.revert(o, "other", true))
  check(rv.nothing and net.pending(o), "revert: another id (a late timer) does nothing")
  rv = assert(net.revert(o, tr.id, true))
  live = assert(net.live(o))
  check(rv.id == tr.id and live.mode == "bond" and net.pending(o) == nil, "revert: old config back")
  rv = assert(net.revert(o, nil))
  check(rv.nothing, "revert: nothing pending")
  -- a failing apply: reverted at once, no pending left
  mock.ctl_file("/mock/net_fail", "mode balance-xor")
  live = assert(net.live(o))
  local cfg = net.config({ net_mode = "bond", net_bond_mode = "balance-xor" }, live)
  local fr, fe = net.try(o, net.config({}, live), cfg, 30, "bond mode")
  check(fr == nil and fe and fe.errmsg:find("reverted"), "try: failing apply reverted " .. tostring(fe and fe.errmsg))
  check(net.pending(o) == nil, "try: failing apply leaves no pending")
  live = assert(net.live(o))
  check(live.mode == "bond" and live.bond.mode == "802.3ad" and live.links.ge0.master == "bond0",
    "try: failing apply, the old bond back")
  mock.ctl_file("/mock/net_fail", "")
end

--- the JSON of iproute2, as hal/linux.lua reads it (decoded)
local links = {
  { ifname = "sw0", operstate = "UP", linkinfo = { info_kind = "bridge" } },
  { ifname = "ge0", master = "bond0", operstate = "UP", linkinfo = { info_kind = "dsa", info_slave_kind = "bond" } },
  { ifname = "bond0", master = "sw0", operstate = "UP",
    linkinfo = { info_kind = "bond", info_data = { mode = "802.3ad", xmit_hash_policy = "layer2+3",
      ad_lacp_rate = "fast", miimon = 100.0, active_slave = "ge1" } } },
  { ifname = "node1", master = "sw0", operstate = "DOWN", linkinfo = { info_kind = "dsa" } },
}
local vlans = {
  { ifname = "node1", vlans = { { vlan = 4094.0, flags = { "PVID", "Egress Untagged" } }, { vlan = 10.0, vlanEnd = 12.0 } } },
  { ifname = "bond0", vlans = { { vlan = 4094, flags = { "PVID", "Egress Untagged" } } } },
  { ifname = "sw0", vlans = { { vlan = 4094, flags = { "Egress Untagged" } } } },
}
local pn = linux.parse_net(links, vlans)
check(pn.links.bond0.bond.mode == "802.3ad" and pn.links.bond0.bond.lacp_rate == "fast"
  and math.type(pn.links.bond0.bond.miimon) == "integer" and pn.links.bond0.bond.active == "ge1", "parse_net: bond")
check(pn.links.ge0.master == "bond0" and pn.links.node1.up == nil and pn.links.sw0.up, "parse_net: links")
check(#pn.vlans.node1 == 4 and pn.vlans.node1[1].pvid and pn.vlans.node1[4].vid == 12, "parse_net: VLAN ranges")
check(pn.vlans.sw0 == nil, "parse_net: the bridge itself left out")
local lp2 = net.port_from_live(pn.vlans.node1)
check(lp2.pvid == 4094 and same(lp2.tagged, { 10, 11, 12 }), "port_from_live")

--- the timer of hal/linux.lua inherits no fd of the caller (an API
-- request's client socket: the answer waited for the timer)
do
  local unistd = require("posix.unistd")
  local poll = require("posix.poll")
  local r, w = unistd.pipe()
  local pid = linux.spawn_detached({ "true" }, 3)
  check(pid ~= nil, "spawn_detached: a pid")
  unistd.close(w)
  -- EOF at once if no one else holds the write end; else after 3 s
  local ready = poll.rpoll(r, 1000)
  check(ready == 1 and unistd.read(r, 1) == "", "spawn_detached: the timer holds no fd of the caller")
  unistd.close(r)
end

print(string.format("checks: %d, failed: %d", checks, failed))
os.exit(failed == 0 and 0 or 1)

-- vim: ts=2 et sw=2 ft=lua
