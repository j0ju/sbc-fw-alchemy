-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- GET /metrics: the board in the Prometheus text format (0.0.4). Read only,
-- no lock, never an inventory refresh: actions.status, the stored
-- inventory, the node ports in /sys/class/net/nodeN (missing files: the
-- metric is left out). Static token scope "metrics".
--
-- bmcli_board_info{board,model}                       1
-- bmcli_boot_info{kind}                               1 (kexec, u-boot)
-- bmcli_power_led_on                                  0/1
-- bmcli_usb_route_info{to,node}                       1 (node: selected, v2.4)
-- bmcli_node_power_on{node}                           0/1
-- bmcli_node_power_state{node,state}                  1 (on, off, partial, unknown)
-- bmcli_node_rail_on{node}, bmcli_node_en{node},
-- bmcli_node_en_driven{node}                          0/1
-- bmcli_node_usb_device{node}, bmcli_node_usb_boot{node}  0/1
-- bmcli_node_msd{node}                                0/1
-- bmcli_node_info{node,type,model,chip,serial,mac,revision}  1 (inventory)
-- bmcli_node_ram_bytes{node}                          (inventory, binary units)
-- bmcli_node_disk_bytes{node,disk,kind}               (inventory, 1 GB = 1e9)
-- bmcli_node_inventory_timestamp_seconds{node}
-- bmcli_node_link_up{node}, bmcli_node_link_speed_bits{node}
-- bmcli_node_network_{receive,transmit}_{bytes,packets,errs,drop}_total{node}
-- bmcli_scrape_duration_seconds

local actions = require("bmcli.actions")

local M = {}

M.CONTENT_TYPE = "text/plain; version=0.0.4; charset=utf-8"

local function esc(v)
  return (tostring(v):gsub("\\", "\\\\"):gsub("\n", "\\n"):gsub('"', '\\"'))
end

local function labels(t, order)
  local parts = {}
  for _, k in ipairs(order) do
    if t[k] ~= nil then parts[#parts + 1] = string.format('%s="%s"', k, esc(t[k])) end
  end
  return #parts > 0 and ("{" .. table.concat(parts, ",") .. "}") or ""
end

local function num(v)
  if math.type(v) == "integer" then return tostring(v) end
  if v == math.floor(v) and math.abs(v) < 2 ^ 53 then return string.format("%d", v) end
  return string.format("%.9g", v)
end

-- a writer: m:family(name, type, help), m:sample(name, labels, order, value)
local function writer()
  local out, seen = {}, {}
  local m = {}
  function m.family(name, typ, help)
    if seen[name] then return end
    seen[name] = true
    out[#out + 1] = string.format("# HELP %s %s", name, help)
    out[#out + 1] = string.format("# TYPE %s %s", name, typ)
  end
  function m.sample(name, l, order, value)
    if value == nil then return end
    if type(value) == "boolean" then value = value and 1 or 0 end
    out[#out + 1] = string.format("%s%s %s", name, labels(l or {}, order or {}), num(value))
  end
  function m.text() return table.concat(out, "\n") .. "\n" end
  return m
end

local UNITS = { KB = 2 ^ 10, MB = 2 ^ 20, GB = 2 ^ 30, TB = 2 ^ 40 }
local function ram_bytes(s)
  local n, u = tostring(s or ""):match("^([%d.]+)%s*([KMGT]B)$")
  return n and math.floor(tonumber(n) * UNITS[u]) or nil
end

local function iso_time(s)
  local y, mo, d, h, mi, se = tostring(s or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)Z$")
  if not y then return nil end
  -- UTC: os.time takes local time, correct by the offset at that time
  local t = os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = se, isdst = false })
  local utc = os.time(os.date("!*t", t))
  return t + (t - utc)
end

local function trim_num(s) return tonumber((tostring(s or "")):match("^%s*(-?%d+)")) end

-- the metrics text of the board in ctx (ctx.ops)
function M.collect(ctx)
  local now_ms = require("bmcli.http").now_ms
  local t0 = now_ms()
  local m = writer()
  local p = ctx.ops.p
  local res = actions.status(ctx, {})
  local st = res.status

  m.family("bmcli_board_info", "gauge", "The board revision.")
  m.sample("bmcli_board_info", { board = p.name, model = p.model }, { "board", "model" }, 1)
  local boot = ctx.ops:boot_info()
  m.family("bmcli_boot_info", "gauge", "How the BMC was started: kexec or u-boot.")
  m.sample("bmcli_boot_info", { kind = boot.kind }, { "kind" }, 1)
  local led = trim_num(st.power_led)
  if led then
    m.family("bmcli_power_led_on", "gauge", "The front panel power LED.")
    m.sample("bmcli_power_led_on", nil, nil, led > 0)
  end
  local r = st.usb
  if r then
    m.family("bmcli_usb_route_info", "gauge", "Where the USB of the nodes goes (to), the node selected (v2.4).")
    m.sample("bmcli_usb_route_info", { to = r.to or "unknown", node = r.node }, { "to", "node" }, 1)
  end

  local fam = {
    { "bmcli_node_power_on", "Node power on (rail on and enabled)." },
    { "bmcli_node_power_state", "Node power state: on, off, partial (rail on, held disabled), unknown." },
    { "bmcli_node_rail_on", "Node power rail on." },
    { "bmcli_node_en", "Node enable line level." },
    { "bmcli_node_en_driven", "Node enable line driven by the BMC." },
    { "bmcli_node_usb_device", "Node USB in device mode (1) or host mode (0)." },
    { "bmcli_node_usb_boot", "Node USB boot pin asserted." },
    { "bmcli_node_msd", "Node storage exposed to the BMC (msd)." },
  }
  for _, f in ipairs(fam) do m.family(f[1], "gauge", f[2]) end
  local un = (r and r.nodes) or {}
  for n = 1, p.nodes do
    local s = st.nodes[n] or {}
    local l, o = { node = n }, { "node" }
    m.sample("bmcli_node_power_on", l, o, s.power == "on")
    m.sample("bmcli_node_power_state", { node = n, state = s.power or "unknown" }, { "node", "state" }, 1)
    if s.rail then m.sample("bmcli_node_rail_on", l, o, s.rail == "on") end
    m.sample("bmcli_node_en", l, o, s.en)
    if s.en ~= nil then m.sample("bmcli_node_en_driven", l, o, s.en_driven and true or false) end
    local u = un[n] or {}
    m.sample("bmcli_node_usb_device", l, o, u.device)
    m.sample("bmcli_node_usb_boot", l, o, u.boot)
    m.sample("bmcli_node_msd", l, o, (st.msd or {})[n] ~= nil)
  end

  -- the stored inventory
  local inv = ctx.ops:inventory_list()
  m.family("bmcli_node_info", "gauge", "What is in the slot, as the last inventory refresh found it.")
  m.family("bmcli_node_ram_bytes", "gauge", "Node RAM (inventory).")
  m.family("bmcli_node_disk_bytes", "gauge", "Node disk size (inventory; GB as 1e9 bytes, 0.1 GB steps).")
  m.family("bmcli_node_inventory_timestamp_seconds", "gauge", "When the inventory of the node was collected.")
  for n = 1, p.nodes do
    local x = inv[n]
    if x then
      local keys = { "node", "type", "model", "chip", "serial", "mac", "revision" }
      local l = { node = n }
      for k = 2, #keys do l[keys[k]] = x[keys[k]] end
      m.sample("bmcli_node_info", l, keys, 1)
      m.sample("bmcli_node_ram_bytes", { node = n }, { "node" }, ram_bytes(x.ram))
      for d in (x.disks or ""):gmatch("[^,]+") do
        local name, size, kind = d:match("^([^:]*):?([^:]*):?([^:]*)")
        local gb = tonumber((size or ""):match("^([%d.]+)GB$") or "")
        if gb then
          m.sample("bmcli_node_disk_bytes", { node = n, disk = name, kind = kind ~= "" and kind or nil },
            { "node", "disk", "kind" }, math.floor(gb * 1e9 + 0.5))
        end
      end
      m.sample("bmcli_node_inventory_timestamp_seconds", { node = n }, { "node" }, iso_time(x.inventory))
    end
  end

  -- the node ports
  local base = p.link and p.link:match("^(.*)/carrier$")
  if base then
    local hal = ctx.ops.hal
    local stats = {
      { "receive_bytes", "rx_bytes" }, { "transmit_bytes", "tx_bytes" },
      { "receive_packets", "rx_packets" }, { "transmit_packets", "tx_packets" },
      { "receive_errs", "rx_errors" }, { "transmit_errs", "tx_errors" },
      { "receive_drop", "rx_dropped" }, { "transmit_drop", "tx_dropped" },
    }
    m.family("bmcli_node_link_up", "gauge", "Node switch port link (carrier).")
    m.family("bmcli_node_link_speed_bits", "gauge", "Node switch port speed in bit/s (link up only).")
    for _, s in ipairs(stats) do
      m.family("bmcli_node_network_" .. s[1] .. "_total", "counter", "Node switch port " .. s[2] .. ".")
    end
    for n = 1, p.nodes do
      local dir = base:format(n)
      local l, o = { node = n }, { "node" }
      local carrier = trim_num(hal.read(dir .. "/carrier"))
      if carrier then
        m.sample("bmcli_node_link_up", l, o, carrier == 1)
        local speed = trim_num(hal.read(dir .. "/speed"))
        if carrier == 1 and speed and speed > 0 then m.sample("bmcli_node_link_speed_bits", l, o, speed * 1000000) end
      end
      for _, s in ipairs(stats) do
        m.sample("bmcli_node_network_" .. s[1] .. "_total", l, o, trim_num(hal.read(dir .. "/statistics/" .. s[2])))
      end
    end
  end

  m.family("bmcli_scrape_duration_seconds", "gauge", "How long this scrape took.")
  m.sample("bmcli_scrape_duration_seconds", nil, nil, (now_ms() - t0) / 1000)
  return m.text()
end

return M

-- vim: ts=2 et sw=2 ft=lua
