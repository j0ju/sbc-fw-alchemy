-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- The board switch as bmcli sees it: the bridge sw0 (VLAN aware, DSA
-- offloaded to the RTL8370MB) with the node ports node1..4 and the uplinks,
-- either ge0 and ge1 one by one ("bridge" mode) or both in the bond bond0
-- ("bond" mode, hardware LAG of the BMC-Firmware net-dsa patches).
--
-- A port's VLANs: { pvid = VID | false, tagged = { VID, ... } }: the PVID
-- is the untagged VLAN (ingress untagged frames, egress untagged), tagged
-- the other VIDs. Stored in the state (state.lua) as
--   nodeN_vlan_pvid=4094|none, nodeN_vlan_tagged=10,20-23|none
--   uplink_<ge0|ge1|bond0>_vlan_pvid, uplink_<port>_vlan_tagged
--   net_mode=bridge|bond, net_bond_mode, net_bond_hash, net_bond_lacp_rate
-- A key not stored: the live config is taken as it is (adopted), so a board
-- without bmcli network keys keeps what ifupdown-ng set up.
--
-- Mode and uplink changes are tried (net.try): applied at once, a timer
-- reverts them unless "board network confirm" comes first; only a confirmed
-- config goes into the state. Node VLANs are applied and stored at once.

local state = require("bmcli.state")

local net = {}

net.BRIDGE = "sw0"
net.BOND = "bond0"
net.UPLINKS = { "ge0", "ge1" }
net.UPLINK_PORTS = { "ge0", "ge1", "bond0" }
net.MGMT_VID = 4094
-- what the switch offloads (rtl8365mb_lag_can_offload: tx type hash, hash
-- L2 or L2+L3); anything else would be a software bond through the CPU port
net.BOND_MODES = { "802.3ad", "balance-xor" }
-- active-backup: offloaded by a kernel with BMC-Firmware PR 270's 0021
-- (the backup port's MSTI gate closed), which shows this file
net.AB_MODE = "active-backup"
net.AB_FILE = "/sys/devices/platform/ethernet-switch/tp2_active_backup"
net.HASHES = { "layer2+3", "layer2" }
net.LACP_RATES = { "slow", "fast" }
net.MIIMON = 100
net.DEFAULT = { mode = "bridge", bond = { mode = "802.3ad", hash = "layer2+3", lacp = "slow" },
  port = { pvid = 4094, tagged = {} } }
net.TRY_S = { default = 120, min = 10, max = 3600 }

-- the bond modes this board's switch offloads
function net.bond_modes(o)
  local l = {}
  for i, m in ipairs(net.BOND_MODES) do l[i] = m end
  if o and o.hal.exists and o.hal.exists(net.AB_FILE) then l[#l + 1] = net.AB_MODE end
  return l
end

-- a bond mode that hashes (xmit_hash_policy; lacp_rate with 802.3ad)
function net.hashed(mode) return mode ~= net.AB_MODE end

local function uerr(msg) return nil, { errmsg = msg, exitcode = 1, kind = "usage" } end
local function serr(msg) return nil, { errmsg = msg, exitcode = 2, kind = "state" } end

local function copy_port(p)
  if not p then return nil end
  local t = {}
  for i, v in ipairs(p.tagged or {}) do t[i] = v end
  return { pvid = p.pvid or false, tagged = t }
end

local function member(list, v)
  for _, x in ipairs(list) do if x == v then return true end end
  return false
end

--- VIDs ---

-- "10,20-23", "10 20", 10, { 10, "20-23" }, "none" (an empty list) ->
-- sorted list of VIDs, each once | nil, err (usage)
function net.parse_vids(v)
  local toks = {}
  local function add(x)
    if type(x) == "number" then
      toks[#toks + 1] = x
    elseif type(x) == "string" then
      for w in x:gmatch("[^,%s]+") do toks[#toks + 1] = w end
    else
      return false
    end
    return true
  end
  if type(v) == "table" then
    for _, x in ipairs(v) do
      if not add(x) then return uerr("vids: expected numbers or strings") end
    end
  elseif not add(v) then
    return uerr("vids: expected VIDs, eg. 10,20-23")
  end
  local seen, list = {}, {}
  local function one(a)
    if not seen[a] then seen[a] = true; list[#list + 1] = a end
  end
  for i, t in ipairs(toks) do
    if t == "none" and #toks == 1 then return {} end
    local a, b
    if type(t) == "number" then
      a = math.tointeger(t)
      b = a
    else
      local x, y = t:match("^(%d+)%-(%d+)$")
      a, b = tonumber(x or t:match("^%d+$") or ""), tonumber(y or x or t:match("^%d+$") or "")
    end
    if not a or not b or a < 1 or b > net.MGMT_VID or a > b then
      return uerr(string.format("invalid VID '%s', expected 1..%d (or a range a-b)", tostring(toks[i]), net.MGMT_VID))
    end
    for x = a, b do one(x) end
  end
  table.sort(list)
  return list
end

-- { 10, 20, 21, 22 } -> "10,20-22"; empty -> "none"
function net.format_vids(list)
  if not list or #list == 0 then return "none" end
  local out, i = {}, 1
  while i <= #list do
    local j = i
    while list[j + 1] == list[j] + 1 do j = j + 1 end
    if j - i >= 2 then
      out[#out + 1] = list[i] .. "-" .. list[j]
    else
      for k = i, j do out[#out + 1] = tostring(list[k]) end
    end
    i = j + 1
  end
  return table.concat(out, ",")
end

-- a PVID of a request: a VID (number or text), "none"/false -> false
function net.parse_pvid(v, allow_none)
  if (v == "none" or v == false) and allow_none then return false end
  local n = tonumber(v)
  n = n and math.tointeger(n)
  if not n or n < 1 or n > net.MGMT_VID then
    return uerr(string.format("pvid: expected a VID 1..%d%s, got '%s'", net.MGMT_VID,
      allow_none and " or none" or "", tostring(v)))
  end
  return n
end

function net.equal_port(a, b)
  if not a or not b then return a == b end
  if (a.pvid or false) ~= (b.pvid or false) or #a.tagged ~= #b.tagged then return false end
  for i, v in ipairs(a.tagged) do if b.tagged[i] ~= v then return false end end
  return (a.untagged == nil or #a.untagged == 0) == (b.untagged == nil or #b.untagged == 0)
end

--- the state keys ---

local function port_keys(prefix) return prefix .. "_vlan_pvid", prefix .. "_vlan_tagged" end
function net.node_prefix(n) return "node" .. n end
function net.uplink_prefix(p) return "uplink_" .. p end

-- the stored VLANs of a port over base (a port config | nil): the config,
-- whether anything was stored | nil, false (nothing stored, no base)
function net.port_from_state(t, prefix, base)
  local kp, kt = port_keys(prefix)
  local sp, st = t[kp], t[kt]
  if sp == nil and st == nil then return copy_port(base), false end
  local p = copy_port(base) or { pvid = false, tagged = {} }
  if sp ~= nil then
    local v = net.parse_pvid(sp, true)
    if v ~= nil then p.pvid = v end
  end
  if st ~= nil then
    local l = net.parse_vids(st)
    if l then p.tagged = l end
  end
  return p, true
end

function net.port_to_state(t, prefix, p)
  local kp, kt = port_keys(prefix)
  t[kp] = p.pvid and tostring(p.pvid) or "none"
  t[kt] = net.format_vids(p.tagged)
end

-- a full network config (mode, bond, uplink ports) as state keys
function net.cfg_to_state(t, c)
  t.net_mode = c.mode
  t.net_bond_mode, t.net_bond_hash, t.net_bond_lacp_rate = c.bond.mode, c.bond.hash, c.bond.lacp
  for _, p in ipairs(net.UPLINK_PORTS) do net.port_to_state(t, net.uplink_prefix(p), c.ports[p]) end
  return t
end

--- the live switch ---

-- a port's entries of hal.net_show (vid, pvid, untagged) -> port config;
-- untagged VIDs that are not the PVID are kept apart (shown, then fixed)
function net.port_from_live(entries)
  local p = { pvid = false, tagged = {}, untagged = {} }
  for _, e in ipairs(entries or {}) do
    if e.pvid and not p.pvid and e.untagged then
      p.pvid = e.vid
    elseif e.untagged then
      p.untagged[#p.untagged + 1] = e.vid
    else
      p.tagged[#p.tagged + 1] = e.vid
    end
  end
  table.sort(p.tagged)
  table.sort(p.untagged)
  return p
end

-- { links = { [name] = { master, kind, up, bond } }, ports = { [name] =
-- port }, mode, bond = { mode, hash, lacp } | nil } | nil, err
function net.live(o)
  if not o.hal.net_show then return nil, { errmsg = "network: not supported by hal " .. o.hal.name, exitcode = 2,
    kind = "unsupported" } end
  local s, e = o.hal.net_show()
  if not s then return nil, e end
  local L = { links = s.links or {}, ports = {} }
  for name, entries in pairs(s.vlans or {}) do L.ports[name] = net.port_from_live(entries) end
  local g = L.links[net.UPLINKS[1]]
  L.mode = (g and g.master == net.BOND) and "bond" or "bridge"
  local b = L.links[net.BOND]
  if b and b.bond then
    L.bond = { mode = b.bond.mode, hash = b.bond.hash, lacp = b.bond.lacp_rate, active = b.bond.active }
  end
  return L
end

function net.uplink_ports(mode) return mode == "bond" and { net.BOND } or net.UPLINKS end

-- the effective network config: the state t over the live switch over the
-- defaults. { mode, bond = { mode, hash, lacp }, ports = { ge0, ge1, bond0 },
-- stored = { mode = bool, [port] = bool } }
function net.config(t, live)
  local lb = live and live.bond or {}
  local c = { bond = {}, ports = {}, stored = {} }
  c.mode = t.net_mode or (live and live.mode) or net.DEFAULT.mode
  c.stored.mode = t.net_mode ~= nil
  c.bond.mode = t.net_bond_mode or lb.mode or net.DEFAULT.bond.mode
  c.bond.hash = t.net_bond_hash or lb.hash or net.DEFAULT.bond.hash
  c.bond.lacp = t.net_bond_lacp_rate or lb.lacp or net.DEFAULT.bond.lacp
  -- a bond seen live with a mode bmcli does not offer: shown as it is
  for _, p in ipairs(net.UPLINK_PORTS) do
    local base = live and live.ports[p]
    if not base and p == net.BOND then base = c.ports[net.UPLINKS[1]] end
    c.ports[p], c.stored[p] = net.port_from_state(t, net.uplink_prefix(p), base or net.DEFAULT.port)
  end
  return c
end

-- the VLANs of node n: effective (stored over live), live, stored
function net.node_port(t, live, n)
  local lp = live and live.ports["node" .. n]
  local eff, stored = net.port_from_state(t, net.node_prefix(n), lp or { pvid = false, tagged = {} })
  return eff, lp, stored
end

--- changes of a port's VLANs ---

-- cur: port config; action add|del|set; vids: list | nil; pvid: VID | false
-- (none) | true (del pvid) | nil. Returns new port, warnings | nil, err
function net.change(cur, action, vids, pvid, name)
  local new, warn = copy_port(cur), {}
  name = name or "port"
  if action == "add" then
    if pvid ~= nil then
      if cur.pvid then
        return serr(string.format("%s has PVID %d already: use 'set pvid VID' or 'del pvid' first", name, cur.pvid))
      end
      if type(pvid) ~= "number" then return uerr("add pvid: expected a VID") end
      new.pvid = pvid
    end
    for _, v in ipairs(vids or {}) do
      if not member(new.tagged, v) then new.tagged[#new.tagged + 1] = v end
    end
  elseif action == "del" then
    if pvid ~= nil then
      if not cur.pvid then warn[#warn + 1] = name .. " has no PVID" end
      new.pvid = false
    end
    for _, v in ipairs(vids or {}) do
      if member(new.tagged, v) then
        local t = {}
        for _, x in ipairs(new.tagged) do if x ~= v then t[#t + 1] = x end end
        new.tagged = t
      elseif v == cur.pvid then
        warn[#warn + 1] = string.format("%s: VID %d is the PVID, not tagged (del pvid removes it)", name, v)
      else
        warn[#warn + 1] = string.format("%s: VID %d is not there", name, v)
      end
    end
  elseif action == "set" then
    if pvid ~= nil then
      if pvid == true then return uerr("set pvid: expected a VID or none") end
      new.pvid = pvid
    end
    if vids then
      new.tagged = {}
      for i, v in ipairs(vids) do new.tagged[i] = v end
    end
  else
    return uerr("vlan: unknown action '" .. tostring(action) .. "'")
  end
  table.sort(new.tagged)
  if new.pvid and member(new.tagged, new.pvid) then
    return uerr(string.format("%s: VID %d can't be the PVID and tagged at once", name, new.pvid))
  end
  return new, warn
end

--- applying ---

local function run(o, argv)
  local rc, out = o.hal.net(argv)
  if rc ~= 0 then
    return nil, { errmsg = table.concat(argv, " ") .. ": " .. tostring(out or ""):gsub("%s+$", ""), exitcode = 2,
      kind = "failed" }
  end
  return true
end

-- the port's VLANs from have to want: bridge vlan del/add (an add of a VID
-- there already sets its flags). Returns list of the changes ("add 10",
-- "add 4094 pvid untagged", "del 20") | nil, err
function net.port_apply(o, port, want, have)
  have = have or { pvid = false, tagged = {} }
  local function flags(p)
    local f = {}
    if p.pvid then f[p.pvid] = "pvid" end
    for _, v in ipairs(p.tagged or {}) do f[v] = f[v] or "tagged" end
    for _, v in ipairs(p.untagged or {}) do f[v] = f[v] or "untagged" end
    return f
  end
  local cur, wf = flags(have), flags(want)
  local dels, adds = {}, {}
  for v in pairs(cur) do if not wf[v] then dels[#dels + 1] = v end end
  for v, f in pairs(wf) do if cur[v] ~= f then adds[#adds + 1] = v end end
  table.sort(dels)
  table.sort(adds)
  local done = {}
  for _, v in ipairs(dels) do
    local ok, e = run(o, { "bridge", "vlan", "del", "dev", port, "vid", tostring(v) })
    if not ok then return nil, e end
    done[#done + 1] = "del " .. v
    o:event("net: %s vlan del %d", port, v)
  end
  for _, v in ipairs(adds) do
    local argv = { "bridge", "vlan", "add", "dev", port, "vid", tostring(v) }
    if wf[v] == "pvid" then argv[#argv + 1] = "pvid"; argv[#argv + 1] = "untagged" end
    local ok, e = run(o, argv)
    if not ok then return nil, e end
    done[#done + 1] = "add " .. v .. (wf[v] == "pvid" and " pvid untagged" or "")
    o:event("net: %s vlan add %d%s", port, v, wf[v] == "pvid" and " pvid untagged" or "")
  end
  return done
end

-- the uplinks wired as c.mode wants: bond0 made (again, if its mode
-- differs), ge0/ge1 into it, it into sw0; or ge0/ge1 back into sw0 and
-- bond0 removed. Returns list of the steps | nil, err
function net.mode_apply(o, c, live)
  local steps = {}
  local function ip(...)
    local argv = { "ip", ... }
    local ok, e = run(o, argv)
    if not ok then return nil, e end
    steps[#steps + 1] = table.concat(argv, " ", 2)
    o:event("net: %s", table.concat(argv, " "))
    return true
  end
  local links = live.links
  local function master(p) return links[p] and links[p].master end
  local b = links[net.BOND]
  if c.mode == "bond" then
    local same = b and b.bond and b.bond.mode == c.bond.mode
      and (not net.hashed(c.bond.mode) or b.bond.hash == c.bond.hash)
      and (c.bond.mode ~= "802.3ad" or b.bond.lacp_rate == c.bond.lacp)
    if b and not same then
      for _, g in ipairs(net.UPLINKS) do
        if master(g) == net.BOND then
          local ok, e = ip("link", "set", "dev", g, "nomaster")
          if not ok then return nil, e end
        end
      end
      local ok, e = ip("link", "del", "dev", net.BOND)
      if not ok then return nil, e end
      b = nil
    end
    local changed = false
    if not b then
      local argv = { "link", "add", net.BOND, "type", "bond", "mode", c.bond.mode }
      if net.hashed(c.bond.mode) then argv[#argv + 1] = "xmit_hash_policy"; argv[#argv + 1] = c.bond.hash end
      argv[#argv + 1] = "miimon"; argv[#argv + 1] = tostring(net.MIIMON)
      if c.bond.mode == "802.3ad" then argv[#argv + 1] = "lacp_rate"; argv[#argv + 1] = c.bond.lacp end
      local ok, e = ip(table.unpack(argv))
      if not ok then return nil, e end
      changed = true
    end
    for _, g in ipairs(net.UPLINKS) do
      if changed or master(g) ~= net.BOND then
        if master(g) and master(g) ~= net.BOND then
          local ok, e = ip("link", "set", "dev", g, "nomaster")
          if not ok then return nil, e end
        end
        local ok, e = ip("link", "set", "dev", g, "down")
        if not ok then return nil, e end
        ok, e = ip("link", "set", "dev", g, "master", net.BOND)
        if not ok then return nil, e end
        changed = true
      end
    end
    if changed or master(net.BOND) ~= net.BRIDGE then
      local ok, e = ip("link", "set", "dev", net.BOND, "master", net.BRIDGE)
      if not ok then return nil, e end
      for _, d in ipairs({ net.BOND, net.UPLINKS[1], net.UPLINKS[2] }) do
        ok, e = ip("link", "set", "dev", d, "up")
        if not ok then return nil, e end
      end
    end
  else
    local moved = false
    for _, g in ipairs(net.UPLINKS) do
      if master(g) ~= net.BRIDGE then
        if master(g) then
          local ok, e = ip("link", "set", "dev", g, "nomaster")
          if not ok then return nil, e end
        end
        moved = true
      end
    end
    if b then
      local ok, e = ip("link", "del", "dev", net.BOND)
      if not ok then return nil, e end
    end
    if moved then
      for _, g in ipairs(net.UPLINKS) do
        if master(g) ~= net.BRIDGE then
          local ok, e = ip("link", "set", "dev", g, "master", net.BRIDGE)
          if not ok then return nil, e end
          ok, e = ip("link", "set", "dev", g, "up")
          if not ok then return nil, e end
        end
      end
    end
  end
  return steps
end

-- the whole network config c: mode, then the VLANs of its uplink ports.
-- { steps, vlans = { [port] = changes } } | nil, err
function net.apply(o, c, live)
  if not live then
    local e
    live, e = net.live(o)
    if not live then return nil, e end
  end
  local steps, se = net.mode_apply(o, c, live)
  if not steps then return nil, se end
  if #steps > 0 then
    local e
    live, e = net.live(o)
    if not live then return nil, e end
  end
  local r = { steps = steps, vlans = {} }
  for _, p in ipairs(net.uplink_ports(c.mode)) do
    local d, e = net.port_apply(o, p, c.ports[p], live.ports[p])
    if not d then return nil, e end
    if #d > 0 then r.vlans[p] = d end
  end
  r.changed = #steps > 0 or next(r.vlans) ~= nil
  return r
end

-- board sync: the node ports with stored VLANs to them (the others are
-- left as they are). { { node, changes } | { node, error } }, only nodes
-- with stored VLANs; no switch to read: { { error } }
function net.sync_nodes(o, t)
  local live, e = net.live(o)
  if not live then return { { error = e } } end
  local res = {}
  for n = 1, o.p.nodes do
    local want, lp, stored = net.node_port(t, live, n)
    if stored then
      local item = { node = n, port = "node" .. n }
      if not lp then
        item.error = { errmsg = item.port .. " is no port of the switch", exitcode = 2 }
      else
        local d, ae = net.port_apply(o, item.port, want, lp)
        if d then item.changes = d else item.error = ae end
      end
      res[#res + 1] = item
    end
  end
  return res
end

--- the try: applied now, reverted by a timer unless confirmed ---

function net.pending_path(o)
  return (os.getenv(o.p.run_env or "") or o.p.run_dir) .. "/network.pending"
end

-- { id, deadline, pid, old = cfg, new = cfg, what } | nil
function net.pending(o)
  local text = o.hal.read(net.pending_path(o))
  if not text or text == "" then return nil end
  local t = state.parse(text)
  if not t or not t.id then return nil end
  local function part(prefix)
    local s = {}
    for k, v in pairs(t) do
      local k2 = k:match("^" .. prefix .. "_(.+)$")
      if k2 then s[k2] = v end
    end
    return net.config(s, nil)
  end
  local p = { id = t.id, deadline = tonumber(t.deadline), pid = tonumber(t.pid), what = t.what,
    old = part("old"), new = part("new") }
  if p.deadline then p.remaining = math.max(0, p.deadline - os.time()) end
  return p
end

local function pending_write(o, p)
  local t = { id = p.id, deadline = tostring(p.deadline), pid = p.pid and tostring(p.pid) or nil, what = p.what }
  for k, v in pairs(net.cfg_to_state({}, p.old)) do t["old_" .. k] = v end
  for k, v in pairs(net.cfg_to_state({}, p.new)) do t["new_" .. k] = v end
  local path = net.pending_path(o)
  local dir = path:match("^(.*)/[^/]+$")
  if dir then o.hal.mkdir_p(dir) end
  return o.hal.write_atomic(path, state.format(t, "network try, see 'bmcli board network'"))
end

local function new_id()
  local f = io.open("/dev/urandom", "rb")
  local b = f and f:read(4)
  if f then f:close() end
  if not b or #b < 4 then return string.format("%08x", os.time() % 0x100000000) end
  return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

function net.bmcli_bin()
  return os.getenv("BMCLI_BIN") or "/opt/bmcli/bin/bmcli"
end

-- tries new (a full config): pending file, timer, apply. old: the config
-- now. A failed apply puts old back at once. { id, seconds, deadline,
-- applied } | nil, err
function net.try(o, old, new, seconds, what)
  local cur = net.pending(o)
  if cur then
    return nil, { errmsg = string.format("a network change (%s, id %s) waits for 'board network confirm' or 'revert'%s",
      cur.what or "?", cur.id, cur.remaining and string.format(" (%d s left)", cur.remaining) or ""),
      exitcode = 2, kind = "busy" }
  end
  local p = { id = new_id(), deadline = os.time() + seconds, old = old, new = new, what = what }
  local ok, e = pending_write(o, p)
  if not ok then return nil, e end
  local pid, pe = o.hal.spawn_detached({ net.bmcli_bin(), "-L", "board", "network", "revert", p.id }, seconds,
    { BMCLI_LOCK_WAIT = "60", BMCLI_NET_TIMER = "1" })
  if not pid then
    o.hal.remove(net.pending_path(o))
    return nil, pe
  end
  p.pid = pid
  ok, e = pending_write(o, p)
  if not ok then
    o.hal.kill_timer(pid, p.id)
    o.hal.remove(net.pending_path(o))
    return nil, e
  end
  local r, ae = net.apply(o, new)
  if not r then
    -- back to old, now; if that fails too, the try stays pending and its
    -- timer tries again (security audit run-2: the timer was killed, the
    -- half applied config stayed with nothing left to undo it)
    local back = net.apply(o, old)
    if not back then
      o:event("net: change %s failed, the revert too: the timer tries again in %d s", p.id, seconds)
      ae.errmsg = ae.errmsg .. string.format(" (revert failed too: still pending as %s, reverted in %d s,"
        .. " or 'board network revert')", p.id, seconds)
      return nil, ae
    end
    o.hal.kill_timer(pid, p.id)
    o.hal.remove(net.pending_path(o))
    ae.errmsg = ae.errmsg .. " (reverted)"
    return nil, ae
  end
  return { id = p.id, seconds = seconds, deadline = p.deadline, applied = r }
end

-- the pending try kept: the timer stopped, its config into the state t
-- (the caller saves). { id, cfg } | nil, err
function net.confirm(o, id, t)
  local p = net.pending(o)
  if not p then return serr("no network change waits for a confirm") end
  if id and id ~= p.id then return serr("the pending network change is " .. p.id .. ", not " .. tostring(id)) end
  if p.pid then o.hal.kill_timer(p.pid, p.id) end
  net.cfg_to_state(t, p.new)
  o.hal.remove(net.pending_path(o))
  o:event("net: change %s confirmed", p.id)
  return { id = p.id, cfg = p.new, what = p.what }
end

-- the pending try undone: its old config applied. id given and not the
-- pending one (a late timer): { nothing = true }. timer: the call of the
-- try's own timer (it is not killed; the event says why). { id, applied }
-- | nil, err
function net.revert(o, id, timer)
  local p = net.pending(o)
  if not p or (id and id ~= p.id) then return { nothing = true } end
  local r, e = net.apply(o, p.old)
  if not r then return nil, e end
  if p.pid and not timer then o.hal.kill_timer(p.pid, p.id) end
  o.hal.remove(net.pending_path(o))
  o:event("net: change %s reverted%s", p.id, timer and " (not confirmed in time)" or "")
  return { id = p.id, applied = r, what = p.what }
end

return net

-- vim: ts=2 et sw=2 ft=lua
