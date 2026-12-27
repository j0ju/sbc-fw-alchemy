-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- The ifupdown-ng files of the switch, written by "board save" from the
-- network config (net.lua), so the next boot sets up what bmcli stored:
--   node1..4  bridge-pvid, bridge-vids of the node ports
--   ge0, ge1  bridge mode: their VLANs; bond mode: members of bond0
--   bond0     bond mode: bond-members ge0 ge1, mode, hash, lacp rate,
--             miimon, its VLANs; bridge mode: a comment only
--   sw0       the bridge, bridge-ports by the mode
-- The option names as the ifupdown-ng executors read them (bond: every
-- bond-* option goes to "ip link add type bond", bridge: the port stanza's
-- bridge-pvid, bridge-vids, bridge-allow-untagged). The image ships the
-- same files (273_seed_config.sh.d), so a first save changes nothing.

local net = require("bmcli.net")

local ifaces = {}

ifaces.HEADER = "# written by bmcli board save (bmcli node vlan, board network), changes here are overwritten"

function ifaces.dir()
  return os.getenv("BMCLI_IFACES_DIR") or "/etc/network/interfaces.d"
end

local function port_lines(p, uplink)
  local l = {}
  if uplink then
    l[#l + 1] = "  # untagged frames for the PVID (eg. mgmt, VID " .. net.MGMT_VID .. ")"
    l[#l + 1] = "    bridge-allow-untagged " .. (p.pvid and "yes" or "no")
  end
  if p.pvid then l[#l + 1] = "    bridge-pvid " .. p.pvid end
  if #p.tagged > 0 then
    local v = {}
    for i, x in ipairs(p.tagged) do v[i] = tostring(x) end
    l[#l + 1] = "  # tagged VLANs"
    l[#l + 1] = "    bridge-vids " .. table.concat(v, " ")
  end
  return l
end

local function file(lines)
  return ifaces.HEADER .. "\n" .. table.concat(lines, "\n") .. "\n\n# vim: ts=2 sw=2 et foldmethod=indent\n"
end

-- the files: { [name] = content }. c: the network config, nodes: { [n] =
-- port config }
function ifaces.render(c, nodes)
  local f = {}
  for n, p in ipairs(nodes) do
    local l = { "# node port " .. n .. ", its VLANs: bmcli node vlan", "iface node" .. n }
    for _, x in ipairs(port_lines(p)) do l[#l + 1] = x end
    f["node" .. n] = file(l)
  end
  local bond = c.mode == "bond"
  for _, g in ipairs(net.UPLINKS) do
    local l = { "# uplink port, its VLANs: bmcli board network vlan", "iface " .. g }
    if bond then
      l[#l + 1] = "  # a member of bond0 (bond mode), its VLANs are bond0's"
    else
      for _, x in ipairs(port_lines(c.ports[g], true)) do l[#l + 1] = x end
    end
    f[g] = file(l)
  end
  if bond then
    local l = { "# the uplinks bonded (bmcli board network set mode bond), a port of sw0", "iface bond0",
      "    bond-members " .. table.concat(net.UPLINKS, " "),
      "    bond-mode " .. c.bond.mode }
    if net.hashed(c.bond.mode) then l[#l + 1] = "    bond-xmit-hash-policy " .. c.bond.hash end
    l[#l + 1] = "    bond-miimon " .. net.MIIMON
    if c.bond.mode == "802.3ad" then l[#l + 1] = "    bond-lacp-rate " .. c.bond.lacp end
    for _, x in ipairs(port_lines(c.ports.bond0, true)) do l[#l + 1] = x end
    f.bond0 = file(l)
  else
    f.bond0 = file({ "# bridge mode: no bond (bmcli board network set mode bond makes one of ge0 ge1)" })
  end
  local ports = { "node1", "node2", "node3", "node4" }
  if bond then ports[#ports + 1] = "bond0" else ports[#ports + 1] = "ge0"; ports[#ports + 1] = "ge1" end
  f.sw0 = file({
    "# switch / bridge interface",
    "auto sw0",
    "iface sw0",
    "  # MUST not add eth0 here; the uplinks: bmcli board network",
    "    bridge-ports " .. table.concat(ports, " "),
    "  # enable VLAN awareness",
    "    bridge-vlan-aware yes",
    "  # no IP addresses on this interface",
    "    force-no-l3-address yes",
    "  # no default VLAN: a port has only the VLANs of its stanza",
    "    bridge-allow-untagged no",
    "    bridge-default-pvid no",
    "  # the bridge itself: the mgmt VID (mgmt is VLAN " .. net.MGMT_VID .. " on sw0)",
    "    bridge-vids " .. net.MGMT_VID,
    "  # enable spanning tree if needed",
    "    bridge-stp off",
    "  # disable multicast snooping, as it seems to disrupt IPv6 NDS",
    "    post-up echo 0 > /sys/devices/virtual/net/$IFACE/bridge/multicast_snooping",
  })
  return f
end

ifaces.NAMES = { "node1", "node2", "node3", "node4", "ge0", "ge1", "bond0", "sw0" }

-- the files from the state t and the live switch, each written if it
-- differs. { dir, written = { names }, unchanged = { names } } | that +
-- error (the first write that failed, eg. a read-only /etc)
function ifaces.write(o, t, live)
  local c = net.config(t, live)
  local nodes = {}
  for n = 1, o.p.nodes do
    local eff = net.node_port(t, live, n)
    nodes[n] = eff or { pvid = net.MGMT_VID, tagged = {} }
  end
  local files = ifaces.render(c, nodes)
  local dir = ifaces.dir()
  local r = { dir = dir, written = {}, unchanged = {} }
  if not o.hal.read(dir .. "/sw0") then
    local ok, e = o.hal.mkdir_p(dir)
    if not ok then
      r.error = e
      return r
    end
  end
  for _, name in ipairs(ifaces.NAMES) do
    local path = dir .. "/" .. name
    if o.hal.read(path) == files[name] then
      r.unchanged[#r.unchanged + 1] = name
    else
      local ok, e = o.hal.write_atomic(path, files[name])
      if not ok then
        r.error = e
        return r
      end
      r.written[#r.written + 1] = name
    end
  end
  return r
end

return ifaces

-- vim: ts=2 et sw=2 ft=lua
