-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- GET /metrics: the board in the Prometheus text format (0.0.4). Read only,
-- no lock, never an inventory refresh: actions.status, the stored
-- inventory, the node ports in /sys/class/net/nodeN (missing files: the
-- metric is left out). Static token scope "metrics".
--
-- Names and labels as bmcd of the turingpi.xyz firmware (excavador-turing/
-- bmcd, bmcd/src/api/metrics.rs, v2.52.0), so one dashboard and one set of
-- rules fit both: node="node1".."node4", port="node1".., kind="node". A
-- family without samples is left out, header included (as bmcd).
--
-- as bmcd:
-- bmcd_build_info{version}                            1 (the image: /boot/build.meta)
-- bmcd_node_power_state{node}                         0/1 (unknown: left out)
-- bmcd_node_usb_boot_armed{node}                      0/1 (boot pin, every node)
-- bmcd_node_power_on_seconds{node}                    (on: since bmcli switched its rail
--     on: the boot clock within that boot, else the wall clock; no stamp: left out)
-- bmcd_usb_config{node,mode,route,bus_type}           1 (v2.4: the node selected,
--     v2.5: every node; mode host, device, flash, unknown; route bmc,
--     alternative-port; bus_type "Single bus" (mux), "Usb hub")
-- bmcd_switch_port_present{port,kind}, bmcd_switch_port_link{port,kind}  0/1
--     (port node1..node4 kind node, ge0, ge1 kind uplink)
-- bmcd_switch_port_speed_bits_per_second{port,kind}   (link up only)
-- bmcd_switch_port_{rx,tx}_{bytes,errors}_total{port,kind}
-- bmcd_uptime_seconds                                (/proc/uptime)
-- bmcd_load1, bmcd_load5, bmcd_load15                (/proc/loadavg)
-- bmcd_memory_total_bytes, bmcd_memory_free_bytes, bmcd_memory_available_bytes
--                                                  (/proc/meminfo)
-- bmcd_process_resident_bytes, bmcd_process_threads (/proc/self/status)
-- bmcd_temperature_celsius{sensor}                   (thermal_zoneN: type, temp, 0.1 C)
-- bmcd_cooling_state{device}, bmcd_cooling_state_max{device}  (cooling_deviceN:
--     cur_state, max_state; device:
--     its name, a pwm-fan named by its platform device, "-" -> " ", eg. "system fan")
-- bmcd_cooling_overridden{device}                    0/1 (its thermal zone's mode is
--     "disabled": the governor paused, the step held; no zone: 0; as bmcd)
-- bmcd_rtc_present                                   0/1 (/sys/class/rtc/rtcN)
-- bmcd_rtc_info{device,name}                         1 (rtcN, its name attribute)
-- bmcd_clock_synchronised                            0/1 (the kernel's NTP state,
--     adjtimex(2) by busybox adjtimex: any NTP client; no answer: left out)
-- bmcd_clock_stratum                                 (chronyc -n tracking, with chronyd
--     running only: its pid file; as bmcd)
-- bmcd_clock_offset_seconds                          (chrony's "System time": slow is
--     negative, the system clock minus true time; as bmcd)
-- bmcd_nand_eraseblocks{state}                       (/sys/class/ubi/ubi0: total, available,
--     bad, reserved; only with the NAND attached)
-- bmcd_nand_eraseblock_size_bytes                    (ubi0 eraseblock_size)
-- bmcd_nand_available_bytes                          (avail_eraseblocks * eraseblock_size)
-- bmcd_firmware_slot_info{slot,volume,version}       1 (the systems in /rom/mnt: running =
--     the one booted (the loop device of /rom), rollback = the newest other
--     ROOTFS.* that is not the next boot; volume ROOTFS.<version>)
-- bmcd_firmware_slot_size_bytes{slot,volume}         (its root.sqfs)
-- bmcd_firmware_update_staged                        0/1 (CURRENT, the next boot, is not
--     the running one: after an OS/MMC update, before the reboot)
-- bmcli only, in the same scheme:
-- bmcli_build_info{version}                           1 (= bmcd_build_info: this is
--     bmcli, the bmcd_ names are compatibility glue)
-- bmcd_board_info{board,model}                        1
-- bmcd_boot_info{kind}                                1 (kexec, u-boot)
-- bmcd_power_led_on                                   0/1
-- bmcd_node_power_status{node,state}                  1 (on, off, partial, unknown)
-- bmcd_node_rail_on{node}, bmcd_node_en{node},
-- bmcd_node_en_driven{node}                           0/1
-- bmcd_node_usb_device{node}, bmcd_node_msd{node}     0/1
-- bmcd_node_info{node,type,model,chip,serial,mac,revision}  1 (inventory)
-- bmcd_node_ram_bytes{node}                           (inventory, binary units)
-- bmcd_node_disk_bytes{node,disk,kind}                (inventory, GiB/MiB; GB = 1e9, MB = 1e6 of older states)
-- bmcd_node_inventory_timestamp_seconds{node}
-- bmcd_switch_port_{rx,tx}_{packets,dropped}_total{port,kind}
-- bmcd_switch_port_{rx,tx}_octets_total{port,kind}    (the switch's MIB ifInOctets,
--     ifOutOctets read at the scrape, FCS included: tp2_octets of kernel
--     patch 0020; rx = received by the switch on that port, so a node's
--     transmit; no file: left out)
-- bmcd_clock_max_error_seconds                       (adjtimex maxerror, us -> s)
-- bmcd_clock_estimated_error_seconds                 (adjtimex esterror, us -> s)
-- bmcd_scrape_duration_seconds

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

-- a writer: m.family(name, type, help), m.sample(name, labels, order, value);
-- the samples of a family together, families in the order declared, one
-- without samples left out
local function writer()
  local fams, by = {}, {}
  local m = {}
  function m.family(name, typ, help)
    if by[name] then return end
    by[name] = { name = name, typ = typ, help = help, lines = {} }
    fams[#fams + 1] = by[name]
  end
  function m.sample(name, l, order, value)
    if value == nil then return end
    if type(value) == "boolean" then value = value and 1 or 0 end
    local f = assert(by[name], "metrics: no family " .. name)
    f.lines[#f.lines + 1] = string.format("%s%s %s", name, labels(l or {}, order or {}), num(value))
    -- the same as data: the labels in their order, as given
    local lt = {}
    for _, k in ipairs(order or {}) do
      if (l or {})[k] ~= nil then lt[#lt + 1] = { k, tostring(l[k]) } end
    end
    f.samples = f.samples or {}
    f.samples[#f.samples + 1] = { labels = lt, value = value }
  end
  -- the families with samples as data: { { name, type, help, samples =
  -- { { labels = { { key, value }, ... }, value }, ... } }, ... }
  function m.data()
    local t = {}
    for _, f in ipairs(fams) do
      if f.samples then t[#t + 1] = { name = f.name, type = f.typ, help = f.help, samples = f.samples } end
    end
    return t
  end
  function m.text()
    local out = {}
    for _, f in ipairs(fams) do
      if #f.lines > 0 then
        out[#out + 1] = string.format("# HELP %s %s", f.name, f.help)
        out[#out + 1] = string.format("# TYPE %s %s", f.name, f.typ)
        for _, line in ipairs(f.lines) do out[#out + 1] = line end
      end
    end
    return #out > 0 and (table.concat(out, "\n") .. "\n") or ""
  end
  return m
end

-- the image version: written by lib/img-mangler/gen-sqfs.sh
M.BUILD_META = "/boot/build.meta"

-- RAM: base 1024, IEC units (KB, MB, GB, TB of older states: the same)
local UNITS = { KB = 2 ^ 10, MB = 2 ^ 20, GB = 2 ^ 30, TB = 2 ^ 40,
  KiB = 2 ^ 10, MiB = 2 ^ 20, GiB = 2 ^ 30, TiB = 2 ^ 40 }
-- disks: IEC units base 1024; GB, MB of older states decimal
local DISK_UNITS = { GiB = 2 ^ 30, MiB = 2 ^ 20, TiB = 2 ^ 40, GB = 1e9, MB = 1e6 }
local function ram_bytes(s)
  local n, u = tostring(s or ""):match("^([%d.]+)%s*([KMGT]i?B)$")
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

M.THERMAL = "/sys/class/thermal"

-- the entries of dir named prefix<N>, by N: { { name =, n = }, ... }
local function numbered(hal, dir, prefix)
  local t = {}
  for _, name in ipairs(hal.listdir(dir)) do
    local n = tonumber(name:match("^" .. prefix .. "(%d+)$") or "")
    if n then t[#t + 1] = { name = name, n = n } end
  end
  table.sort(t, function(a, b) return a.n < b.n end)
  return t
end

local function trim_num(s) return tonumber((tostring(s or "")):match("^%s*(-?%d+)")) end

M.PWM_FAN = "/sys/bus/platform/drivers/pwm-fan"
M.OCTETS = "/sys/devices/platform/ethernet-switch/tp2_octets"
M.RTC = "/sys/class/rtc"
M.UBI = "/sys/class/ubi/ubi0"

-- a pwm-fan cooling device as bmcd names it: the first device bound to
-- the pwm-fan driver, "-" -> " " (eg. "system fan"); nil if none
local function pwm_fan_name(hal)
  local skip = { bind = true, unbind = true, uevent = true, module = true, new_id = true, remove_id = true }
  for _, name in ipairs(hal.listdir(M.PWM_FAN)) do
    if not skip[name] then return (name:gsub("-", " ")) end
  end
end

-- the zone each cooling device is bound to (the zone's cdevN links, the
-- first zone wins, as bmcd): { cooling_deviceN = thermal_zoneM }
local function zone_bindings(hal)
  local t = {}
  for _, z in ipairs(numbered(hal, M.THERMAL, "thermal_zone")) do
    local i = 0
    while true do
      local target = hal.readlink(M.THERMAL .. "/" .. z.name .. "/cdev" .. i)
      if not target then break end
      local dev = target:match("([^/]+)$")
      if dev and not t[dev] then t[dev] = z.name end
      i = i + 1
    end
  end
  return t
end

-- the kernel's cooling devices: { { device =, cur =, max =, overridden = }, ... }
local function cooling_devices(hal)
  local t = {}
  local zones = zone_bindings(hal)
  for _, c in ipairs(numbered(hal, M.THERMAL, "cooling_device")) do
    local dir = M.THERMAL .. "/" .. c.name
    local device = c.name
    if (hal.read(dir .. "/type") or ""):gsub("%s+$", "") == "pwm-fan" then device = pwm_fan_name(hal) or device end
    -- held: the zone's governor off (mode "disabled"); no zone or no mode: not
    local zone = zones[c.name]
    local mode = zone and (hal.read(M.THERMAL .. "/" .. zone .. "/mode") or ""):gsub("%s+$", "")
    t[#t + 1] = { device = device, cur = trim_num(hal.read(dir .. "/cur_state")),
      max = trim_num(hal.read(dir .. "/max_state")), overridden = mode == "disabled" }
  end
  return t
end

-- the kernel's NTP state, adjtimex(2) read by busybox adjtimex without
-- options (read only): { state = return value, status = flags,
-- maxerror =, esterror = (us) } | nil
local function kernel_clock(hal)
  local rc, out = hal.exec({ "adjtimex" })
  if rc ~= 0 or not out then return nil end
  local t = {
    state = tonumber(out:match("return value:%s*(%-?%d+)") or ""),
    status = tonumber(out:match("status:%s*(%d+)") or ""),
    maxerror = tonumber(out:match("maxerror:%s*(%d+)") or ""),
    esterror = tonumber(out:match("esterror:%s*(%d+)") or ""),
  }
  return t.state and t or nil
end

-- chrony's view, as bmcd reads it: `chronyc -n tracking` (text; -n: no
-- name lookups), only with chronyd running (its pid file: the socket can
-- not be opened as a file), at most 2 s: { stratum =, offset = } | nil
M.CHRONYD_PID = "/run/chrony/chronyd.pid"
local function chrony_tracking(hal)
  if not hal.exists(M.CHRONYD_PID) then return nil end
  local rc, out = hal.exec({ "timeout", "2", "chronyc", "-n", "tracking" })
  if rc ~= 0 or not out then return nil end
  local t = { stratum = tonumber(out:match("\nStratum%s*:%s*(%d+)") or out:match("^Stratum%s*:%s*(%d+)") or "") }
  -- "System time : 0.000026645 seconds slow of NTP time": slow = behind
  local v, dir = out:match("System time%s*:%s*([%d.]+) seconds (%a+) of NTP time")
  if v and (dir == "slow" or dir == "fast") then t.offset = (dir == "slow" and -1 or 1) * tonumber(v) end
  return (t.stratum or t.offset) and t or nil
end

-- synchronised: not TIME_ERROR (5) and STA_UNSYNC (0x40) clear
local STA_UNSYNC, TIME_ERROR = 0x40, 5
local function clock_synchronised(k)
  if not (k and k.status) then return nil end
  return k.state ~= TIME_ERROR and (k.status & STA_UNSYNC) == 0
end

-- the systems in /rom/mnt (lib/img-mangler, OS update): { running =,
-- next = (CURRENT), rollback = (names ROOTFS.<version>), dir = } | nil
local function rootfs_slots(hal)
  local dev = (hal.read("/proc/mounts") or ""):match("\n?/dev/(loop%d+) /rom squashfs ")
  local backing = dev and (hal.read("/sys/block/" .. dev .. "/loop/backing_file") or ""):gsub("%s+$", "")
  local dir, running = (backing or ""):match("^(.*)/(ROOTFS%.[^/]+)/[^/]+$")
  if not running then return nil end
  local next = (hal.realpath(dir .. "/CURRENT") or ""):match("/(ROOTFS%.[^/]+)$")
  local others = {}
  for _, name in ipairs(hal.listdir(dir)) do
    if name:find("^ROOTFS%.") and name ~= running and name ~= next then others[#others + 1] = name end
  end
  table.sort(others)
  return { dir = dir, running = running, next = next, rollback = others[#others] }
end

-- bmcd's USB mode of node n: flash (boot pin), device, host, unknown
local function usb_mode(u)
  if u.boot == 1 then return "flash" end
  if u.device == 1 then return "device" end
  if u.device == 0 then return "host" end
  return "unknown"
end

-- the metrics of the board in ctx (ctx.ops), in a writer
local function build(ctx)
  local now_ms = require("bmcli.http").now_ms
  local t0 = now_ms()
  local m = writer()
  local p = ctx.ops.p
  local res = actions.status(ctx, {})
  local st = res.status
  local function node(n) return "node" .. n end

  local version = ((ctx.ops.hal.read(M.BUILD_META) or ""):match("^%s*([^\n]*)") or ""):gsub("%s+$", "")
  if version == "" then version = "unknown" end
  m.family("bmcd_build_info", "gauge", "Version of the daemon that produced these metrics.")
  m.sample("bmcd_build_info", { version = version }, { "version" }, 1)
  m.family("bmcli_build_info", "gauge", "Version of bmcli (the image); the bmcd_ names are compatibility glue.")
  m.sample("bmcli_build_info", { version = version }, { "version" }, 1)

  m.family("bmcd_board_info", "gauge", "The board revision.")
  m.sample("bmcd_board_info", { board = p.name, model = p.model }, { "board", "model" }, 1)
  local boot = ctx.ops:boot_info()
  m.family("bmcd_boot_info", "gauge", "How the BMC was started: kexec or u-boot.")
  m.sample("bmcd_boot_info", { kind = boot.kind }, { "kind" }, 1)
  local led = trim_num(st.power_led)
  m.family("bmcd_power_led_on", "gauge", "The front panel power LED.")
  if led then m.sample("bmcd_power_led_on", nil, nil, led > 0) end

  -- the nodes
  local fam = {
    { "bmcd_node_power_state", "Whether a compute module is powered on." },
    { "bmcd_node_power_on_seconds", "Seconds since a compute module was powered on." },
    { "bmcd_node_power_status", "Node power state: on, off, partial (rail on, held disabled), unknown." },
    { "bmcd_node_rail_on", "Node power rail on." },
    { "bmcd_node_en", "Node enable line level." },
    { "bmcd_node_en_driven", "Node enable line driven by the BMC." },
    { "bmcd_node_usb_boot_armed", "1 when a module's USB-boot pin is asserted, which stops it booting from its own eMMC." },
    { "bmcd_node_usb_device", "Node USB in device mode (1) or host mode (0)." },
    { "bmcd_node_msd", "Node storage exposed to the BMC (msd)." },
  }
  for _, f in ipairs(fam) do m.family(f[1], "gauge", f[2]) end
  local r = st.usb
  local un = (r and r.nodes) or {}
  local stamps = ctx.ops:power_on_list()
  for n = 1, p.nodes do
    local s = st.nodes[n] or {}
    local l, o = { node = node(n) }, { "node" }
    if s.power == "on" or s.power == "off" or s.power == "partial" then
      m.sample("bmcd_node_power_state", l, o, s.power == "on")
    end
    if s.power == "on" then m.sample("bmcd_node_power_on_seconds", l, o, ctx.ops:power_on_seconds(stamps[n])) end
    m.sample("bmcd_node_power_status", { node = node(n), state = s.power or "unknown" }, { "node", "state" }, 1)
    if s.rail then m.sample("bmcd_node_rail_on", l, o, s.rail == "on") end
    m.sample("bmcd_node_en", l, o, s.en)
    if s.en ~= nil then m.sample("bmcd_node_en_driven", l, o, s.en_driven and true or false) end
    local u = un[n] or {}
    m.sample("bmcd_node_usb_boot_armed", l, o, u.boot)
    m.sample("bmcd_node_usb_device", l, o, u.device)
    m.sample("bmcd_node_msd", l, o, (st.msd or {})[n] ~= nil)
  end

  -- the USB: v2.4 the node in the mux, v2.5 every node (all on the hub)
  m.family("bmcd_usb_config", "gauge", "The board's USB multiplexer configuration, as read from the lines.")
  if r then
    local route = r.to == "bmc" and "bmc" or "alternative-port"
    local bus = (p.usb and p.usb.hub) and "Usb hub" or "Single bus"
    local order = { "node", "mode", "route", "bus_type" }
    for n = 1, p.nodes do
      if (p.usb and p.usb.hub) or r.node == n then
        m.sample("bmcd_usb_config", { node = node(n), mode = usb_mode(un[n] or {}), route = route, bus_type = bus },
          order, 1)
      end
    end
  end

  -- the stored inventory
  local inv = ctx.ops:inventory_list()
  m.family("bmcd_node_info", "gauge", "What is in the slot, as the last inventory refresh found it.")
  m.family("bmcd_node_ram_bytes", "gauge", "Node RAM (inventory).")
  m.family("bmcd_node_disk_bytes", "gauge", "Node disk size (inventory: 0.1 GiB steps, below 0.9 GiB whole MiB).")
  m.family("bmcd_node_inventory_timestamp_seconds", "gauge", "When the inventory of the node was collected.")
  for n = 1, p.nodes do
    local x = inv[n]
    if x then
      local keys = { "node", "type", "model", "chip", "serial", "mac", "revision" }
      local l = { node = node(n) }
      for k = 2, #keys do l[keys[k]] = x[keys[k]] end
      m.sample("bmcd_node_info", l, keys, 1)
      m.sample("bmcd_node_ram_bytes", { node = node(n) }, { "node" }, ram_bytes(x.ram))
      for d in (x.disks or ""):gmatch("[^,]+") do
        local name, size, kind = d:match("^([^:]*):?([^:]*):?([^:]*)")
        local num, unit = (size or ""):match("^([%d.]+)(%a+)$")
        local v = tonumber(num or "")
        if v and DISK_UNITS[unit] then
          m.sample("bmcd_node_disk_bytes", { node = node(n), disk = name, kind = kind ~= "" and kind or nil },
            { "node", "disk", "kind" }, math.floor(v * DISK_UNITS[unit] + 0.5))
        end
      end
      m.sample("bmcd_node_inventory_timestamp_seconds", { node = node(n) }, { "node" }, iso_time(x.inventory))
    end
  end

  -- the ports of the switch: the nodes', the uplinks
  local base = p.link and p.link:match("^(.*)/carrier$")
  if base then
    local hal = ctx.ops.hal
    local stats = {
      { "rx_bytes", "rx_bytes", "Bytes received on a switch port." },
      { "tx_bytes", "tx_bytes", "Bytes transmitted on a switch port." },
      { "rx_errors", "rx_errors", "Receive errors on a switch port." },
      { "tx_errors", "tx_errors", "Transmit errors on a switch port." },
      { "rx_packets", "rx_packets", "Packets received on a switch port." },
      { "tx_packets", "tx_packets", "Packets transmitted on a switch port." },
      { "rx_dropped", "rx_dropped", "Received packets dropped on a switch port." },
      { "tx_dropped", "tx_dropped", "Transmitted packets dropped on a switch port." },
    }
    m.family("bmcd_switch_port_present", "gauge", "Whether the kernel has a netdev for this switch port.")
    m.family("bmcd_switch_port_link", "gauge", "Whether a switch port has carrier.")
    m.family("bmcd_switch_port_speed_bits_per_second", "gauge", "Negotiated line rate of a switch port.")
    for _, s in ipairs(stats) do m.family("bmcd_switch_port_" .. s[1] .. "_total", "counter", s[3]) end
    local ports = {}
    for n = 1, p.nodes do ports[#ports + 1] = { dir = base:format(n), name = node(n), kind = "node" } end
    for _, u in ipairs(p.uplinks or {}) do
      ports[#ports + 1] = { dir = base:gsub("node%%d$", u), name = u, kind = "uplink" }
    end
    for _, port in ipairs(ports) do
      local dir = port.dir
      local l, o = { port = port.name, kind = port.kind }, { "port", "kind" }
      m.sample("bmcd_switch_port_present", l, o, hal.exists(dir .. "/carrier") and true or false)
      local carrier = trim_num(hal.read(dir .. "/carrier"))
      if carrier then
        m.sample("bmcd_switch_port_link", l, o, carrier == 1)
        local speed = trim_num(hal.read(dir .. "/speed"))
        if carrier == 1 and speed and speed > 0 then
          m.sample("bmcd_switch_port_speed_bits_per_second", l, o, speed * 1000000)
        end
      end
      for _, s in ipairs(stats) do
        m.sample("bmcd_switch_port_" .. s[1] .. "_total", l, o, trim_num(hal.read(dir .. "/statistics/" .. s[2])))
      end
    end
    -- the switch's MIB octets, read now (the netdev counters above are
    -- polled by the driver every few seconds)
    local oct = {}
    for line in (hal.read(M.OCTETS) or ""):gmatch("[^\n]+") do
      local label, rx, tx = line:match("^(%S+)%s+%d+%s+(%d+)%s+(%d+)%s*$")
      if label then oct[label] = { tonumber(rx), tonumber(tx) } end
    end
    m.family("bmcd_switch_port_rx_octets_total", "counter",
      "Octets the switch received on a port (its MIB ifInOctets, FCS included, read at the scrape).")
    m.family("bmcd_switch_port_tx_octets_total", "counter",
      "Octets the switch sent on a port (its MIB ifOutOctets, FCS included, read at the scrape).")
    for _, port in ipairs(ports) do
      local x = oct[port.name]
      if x then
        local l, o = { port = port.name, kind = port.kind }, { "port", "kind" }
        m.sample("bmcd_switch_port_rx_octets_total", l, o, x[1])
        m.sample("bmcd_switch_port_tx_octets_total", l, o, x[2])
      end
    end
  end

  -- the BMC itself
  local hal = ctx.ops.hal
  m.family("bmcd_uptime_seconds", "gauge", "Seconds since the BMC booted.")
  m.sample("bmcd_uptime_seconds", nil, nil, tonumber((hal.read("/proc/uptime") or ""):match("^%s*([%d.]+)") or ""))
  local load = {}
  for v in (hal.read("/proc/loadavg") or ""):gmatch("%S+") do load[#load + 1] = tonumber(v) end
  for i, f in ipairs({
    { "bmcd_load1", "1-minute load average of the BMC." },
    { "bmcd_load5", "5-minute load average of the BMC." },
    { "bmcd_load15", "15-minute load average of the BMC." },
  }) do
    m.family(f[1], "gauge", f[2])
    m.sample(f[1], nil, nil, load[i])
  end
  local mem = {}
  for k, v in (hal.read("/proc/meminfo") or ""):gmatch("(%w+):%s*(%d+) kB") do mem[k] = tonumber(v) * 1024 end
  for _, f in ipairs({
    { "bmcd_memory_total_bytes", "MemTotal", "Total memory of the BMC." },
    { "bmcd_memory_free_bytes", "MemFree", "Free memory of the BMC." },
    { "bmcd_memory_available_bytes", "MemAvailable",
      "Memory available to a new allocation on the BMC, reclaim included." },
  }) do
    m.family(f[1], "gauge", f[3])
    m.sample(f[1], nil, nil, mem[f[2]])
  end
  -- the process serving this request (the API server forks one per connection)
  local proc = hal.read("/proc/self/status") or ""
  local rss = tonumber(proc:match("\nVmRSS:%s*(%d+) kB") or "")
  m.family("bmcd_process_resident_bytes", "gauge", "This process's own resident set.")
  m.sample("bmcd_process_resident_bytes", nil, nil, rss and rss * 1024)
  m.family("bmcd_process_threads", "gauge", "Threads this process has.")
  m.sample("bmcd_process_threads", nil, nil, tonumber(proc:match("\nThreads:%s*(%d+)") or ""))
  -- the kernel's thermal zones, rounded to 0.1 C as bmcd
  m.family("bmcd_temperature_celsius", "gauge", "Temperature reported by a kernel thermal zone.")
  for _, z in ipairs(numbered(hal, M.THERMAL, "thermal_zone")) do
    local dir = M.THERMAL .. "/" .. z.name
    local milli = trim_num(hal.read(dir .. "/temp"))
    local sensor = (hal.read(dir .. "/type") or ""):gsub("%s+$", "")
    if milli then
      -- half away from zero, as Rust's round
      local d = milli / 100
      d = d < 0 and -math.floor(-d + 0.5) or math.floor(d + 0.5)
      m.sample("bmcd_temperature_celsius", { sensor = sensor ~= "" and sensor or z.name }, { "sensor" }, d / 10)
    end
  end
  local cooling = cooling_devices(hal)
  m.family("bmcd_cooling_state", "gauge", "Step a cooling device is currently at.")
  for _, c in ipairs(cooling) do m.sample("bmcd_cooling_state", { device = c.device }, { "device" }, c.cur) end
  m.family("bmcd_cooling_state_max", "gauge", "Highest step a cooling device accepts.")
  for _, c in ipairs(cooling) do m.sample("bmcd_cooling_state_max", { device = c.device }, { "device" }, c.max) end
  m.family("bmcd_cooling_overridden", "gauge",
    "1 when a cooling device is held at a step and its zone's governor is paused.")
  for _, c in ipairs(cooling) do m.sample("bmcd_cooling_overridden", { device = c.device }, { "device" }, c.overridden) end
  local rtcs = numbered(hal, M.RTC, "rtc")
  m.family("bmcd_rtc_present", "gauge", "Whether the BMC has a real-time clock at all.")
  m.sample("bmcd_rtc_present", nil, nil, #rtcs > 0)
  m.family("bmcd_rtc_info", "gauge", "A real-time clock the kernel registered on the BMC.")
  for _, r in ipairs(rtcs) do
    local name = (hal.read(M.RTC .. "/" .. r.name .. "/name") or ""):gsub("%s+$", "")
    m.sample("bmcd_rtc_info", { device = r.name, name = name }, { "device", "name" }, 1)
  end
  -- the NAND, when UBI has it attached (not when booted from SD/MMC)
  m.family("bmcd_nand_eraseblocks", "gauge", "Eraseblocks of the BMC's NAND, by what UBI counts them as.")
  for _, s in ipairs({ { "total", "total_eraseblocks" }, { "available", "avail_eraseblocks" },
    { "bad", "bad_peb_count" }, { "reserved", "reserved_for_bad" } }) do
    m.sample("bmcd_nand_eraseblocks", { state = s[1] }, { "state" }, trim_num(hal.read(M.UBI .. "/" .. s[2])))
  end
  local leb = trim_num(hal.read(M.UBI .. "/eraseblock_size"))
  m.family("bmcd_nand_eraseblock_size_bytes", "gauge", "Size of one logical eraseblock of the BMC's NAND.")
  m.sample("bmcd_nand_eraseblock_size_bytes", nil, nil, leb)
  local avail = trim_num(hal.read(M.UBI .. "/avail_eraseblocks"))
  m.family("bmcd_nand_available_bytes", "gauge", "Unallocated space on the BMC's NAND.")
  m.sample("bmcd_nand_available_bytes", nil, nil, avail and leb and avail * leb)
  -- the systems on the SD/MMC card: running, rollback
  local slots = rootfs_slots(hal)
  m.family("bmcd_firmware_slot_info", "gauge",
    "A system (ROOTFS) on the BMC's SD/MMC card: the running one, the newest other one not booted next.")
  for _, role in ipairs({ "running", "rollback" }) do
    local v = slots and slots[role]
    if v then
      m.sample("bmcd_firmware_slot_info", { slot = role, volume = v, version = v:gsub("^ROOTFS%.", "") },
        { "slot", "volume", "version" }, 1)
    end
  end
  m.family("bmcd_firmware_slot_size_bytes", "gauge", "Size of the firmware in a slot (its root.sqfs).")
  for _, role in ipairs({ "running", "rollback" }) do
    local v = slots and slots[role]
    if v then
      m.sample("bmcd_firmware_slot_size_bytes", { slot = role, volume = v }, { "slot", "volume" },
        hal.size(slots.dir .. "/" .. v .. "/root.sqfs"))
    end
  end
  m.family("bmcd_firmware_update_staged", "gauge",
    "Whether another system is staged for the next boot (CURRENT is not the running one).")
  if slots and slots.next then m.sample("bmcd_firmware_update_staged", nil, nil, slots.next ~= slots.running) end
  -- the clock as the kernel sees it, whatever NTP client disciplines it
  local kclock = kernel_clock(hal)
  m.family("bmcd_clock_synchronised", "gauge",
    "Whether the BMC's system clock is disciplined (the kernel's NTP state). Absent when that cannot be determined.")
  m.sample("bmcd_clock_synchronised", nil, nil, clock_synchronised(kclock))
  local chrony = chrony_tracking(hal)
  m.family("bmcd_clock_stratum", "gauge", "Stratum of the time source the BMC is synchronised to.")
  m.sample("bmcd_clock_stratum", nil, nil, chrony and chrony.stratum)
  m.family("bmcd_clock_offset_seconds", "gauge",
    "The BMC's system clock minus true time; negative when the board is behind.")
  m.sample("bmcd_clock_offset_seconds", nil, nil, chrony and chrony.offset)
  m.family("bmcd_clock_max_error_seconds", "gauge", "The kernel's maximum error of the BMC's clock (adjtimex maxerror; grows while no NTP client updates it).")
  m.sample("bmcd_clock_max_error_seconds", nil, nil, kclock and kclock.maxerror and kclock.maxerror / 1e6)
  m.family("bmcd_clock_estimated_error_seconds", "gauge", "The kernel's estimated error of the BMC's clock (adjtimex esterror).")
  m.sample("bmcd_clock_estimated_error_seconds", nil, nil, kclock and kclock.esterror and kclock.esterror / 1e6)

  m.family("bmcd_scrape_duration_seconds", "gauge", "How long this scrape took.")
  m.sample("bmcd_scrape_duration_seconds", nil, nil, (now_ms() - t0) / 1000)
  return m
end

-- the metrics text of the board in ctx (GET /metrics)
function M.collect(ctx) return build(ctx).text() end

-- the same as data (bmcli board metrics): see m.data
function M.data(ctx) return build(ctx).data() end

-- a value as in the text: integral without a decimal point
M.num = num

return M

-- vim: ts=2 et sw=2 ft=lua
