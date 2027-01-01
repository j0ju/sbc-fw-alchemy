-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Simulated board for tests and development off-target.
-- The simulated hardware lives in BMCLI_MOCK_FILE (a Lua table), so it
-- survives between bmcli invocations like the real board does.
-- Paths that are not simulated (eg. the state files) go to the real
-- filesystem through the linux HAL.
--
-- The reboot model encodes what we EXPECT from the DTS and bmcd; the
-- hardware PoC (tests/hw-poc.sh) is what tells whether it is true.

local real = require("bmcli.hal.linux")

local hal = { name = "mock" }
local FILE = os.getenv("BMCLI_MOCK_FILE") or "/tmp/bmcli-mock.lua"

-- v2.5 latch bits of the slot rails (DTS: slot1 bit 4, slot2 2, slot3 3, slot4 1)
local SLOT_BIT = { 4, 2, 3, 1 }

local function bit(x, b) return math.floor(x / 2 ^ b) % 2 end
local function setbit(x, b, v)
  if bit(x, b) == v then return x end
  if v == 1 then return x + 2 ^ b end
  return x - 2 ^ b
end

local function serialize(v, indent)
  indent = indent or ""
  if type(v) == "table" then
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local out = { "{\n" }
    for _, k in ipairs(keys) do
      local kk = type(k) == "number" and ("[" .. k .. "]") or string.format("[%q]", k)
      out[#out + 1] = indent .. "  " .. kk .. " = " .. serialize(v[k], indent .. "  ") .. ",\n"
    end
    out[#out + 1] = indent .. "}"
    return table.concat(out)
  elseif type(v) == "string" then
    return string.format("%q", v)
  end
  return tostring(v)
end

local function new_world(board)
  local w = { board = board, lines = {}, undriven = {}, files = {}, log = {}, clock = 1000, latch = nil,
    shutdown_at = {} }
  w.files["/proc/device-tree/model"] = (board == "v2_4" and "Turing Pi 2 (v2.4)" or "Turing Pi 2 (v2.5)") .. "\0"
  for n = 1, 4 do
    w.files[string.format("/sys/bus/platform/devices/node%d-power/state", n)] = "disabled\n"
    w.lines[string.format("node%d-en", n)] = 0
    w.files[string.format("/sys/class/net/node%d/carrier", n)] = "0\n"
  end
  -- the BMC itself, as found (12/2026): one thermal zone; v2.4 (tipi): the
  -- pwm-fan driver without a device (no cooling device), the SoC's RTC
  -- only; v2.5 (tp25, v2.5.1): the fan as cooling_device0 (bmcd: "system
  -- fan"), the board's pcf8563 as rtc0 before the SoC's. tests/api.lua adds
  -- more for its checks
  -- the UARTs: ttyS0 the BMC's console, ttyS1..4 the nodes' (both
  -- revisions); after a boot in tty defaults (9600, cooked)
  w.ttys = {}
  for n = 0, 4 do w.ttys[string.format("/dev/ttyS%d", n)] = { speed = 9600, raw = false } end
  w.files["/proc/uptime"] = "1979.14 3762.03\n"
  w.files["/proc/sys/kernel/random/boot_id"] = "3f2a6c1e-8b4d-4e2f-9a7c-0d1e2f3a4b5c\n"
  w.files["/proc/loadavg"] = "0.08 0.09 0.04 1/82 4069\n"
  w.files["/proc/meminfo"] = "MemTotal:         119552 kB\nMemFree:           29996 kB\n"
    .. "MemAvailable:      81924 kB\nBuffers:            2048 kB\n"
  w.files["/run/chrony/chronyd.pid"] = "1234\n"
  w.files["/proc/self/status"] = "Name:\tlua5.4\nVmRSS:\t     740 kB\nThreads:\t1\n"
  w.files["/sys/class/thermal/thermal_zone0/type"] = "bmc-thermal\n"
  w.files["/sys/class/thermal/thermal_zone0/temp"] = "36118\n"
  w.files["/sys/bus/platform/drivers/pwm-fan/bind"] = ""
  w.files["/sys/bus/platform/drivers/pwm-fan/uevent"] = ""
  w.files["/sys/bus/platform/drivers/pwm-fan/unbind"] = ""
  if board == "v2_5" then
    w.files["/sys/class/thermal/cooling_device0/type"] = "pwm-fan\n"
    w.files["/sys/class/thermal/cooling_device0/cur_state"] = "3\n"
    w.files["/sys/class/thermal/cooling_device0/max_state"] = "6\n"
    w.files["/sys/bus/platform/drivers/pwm-fan/system-fan/uevent"] = ""
    -- the zone bound to the fan four times (its trip points), governor on
    w.files["/sys/class/thermal/thermal_zone0/mode"] = "enabled\n"
    w.files["/sys/class/rtc/rtc0/name"] = "rtc-pcf8563 0-0051\n"
    w.files["/sys/class/rtc/rtc1/name"] = "sun6i-rtc 7090000.rtc\n"
  else
    w.files["/sys/class/rtc/rtc0/name"] = "sun6i-rtc 7090000.rtc\n"
  end
  -- the systems on the card, as tipi after an update and reboot: the new one
  -- running (the loop device of /rom) and CURRENT, the old one kept
  local rootfs = "/rom/mnt/ROOTFS.turingpi2-alpine.2026-12-10-18.22-bc604db"
  w.files["/proc/mounts"] = "/dev/loop0 /rom squashfs ro,relatime,errors=continue 0 0\n"
  w.files["/sys/block/loop0/loop/backing_file"] = rootfs .. "/root.sqfs\n"
  w.files[rootfs .. "/root.sqfs"] = string.rep("s", 4000)
  w.files[rootfs .. "/boot/build.meta"] = "turingpi2-alpine.2026-12-10-18.22-bc604db\n"
  w.files["/rom/mnt/ROOTFS.turingpi2-alpine.2026-12-10-16.39-c05a921+dirty/root.sqfs"] = string.rep("s", 3000)
  w.files["/rom/mnt/ROOTFS.turingpi2-alpine.2026-12-10-16.39-c05a921+dirty/boot/build.meta"] =
    "turingpi2-alpine.2026-12-10-16.39-c05a921+dirty\n"
  w.realpaths = { ["/rom/mnt/CURRENT"] = rootfs }
  -- the switch's uplinks: ge0 up at 1 Gbit/s, ge1 down
  w.files["/sys/class/net/ge0/carrier"] = "1\n"
  w.files["/sys/class/net/ge0/speed"] = "1000\n"
  w.files["/sys/class/net/ge0/statistics/rx_bytes"] = "123456\n"
  w.files["/sys/class/net/ge1/carrier"] = "0\n"
  -- the switch's own octet counters (kernel patch 0020): label ns in out
  w.files["/sys/devices/platform/ethernet-switch/tp2_octets"] = "node1 86037039197 0 0\n"
    .. "node2 86041196969 0 0\nnode3 86045274952 318468 391802\nnode4 86049380309 914725 2032698\n"
    .. "ge0 86053578622 1807720 642984\nge1 86057673938 456 149012\n"
  w.files["/sys/class/leds/fp::power/brightness"] = "0\n"
  w.files["/sys/class/leds/fp::status/brightness"] = "0\n"
  -- node USB (msd), an RK1 on node 1, a CM4 on node 3
  if board == "v2_4" then
    -- mux and route lines on gpiochip0, aggregator lines
    w.files["/sys/bus/platform/devices/usb-port-power/state"] = "disabled\n"
    for _, l in ipairs({ 192, 193, 194, 195, 197 }) do w.lines["gpiochip0:" .. l] = 0 end
    for n = 1, 4 do w.lines[string.format("node%d-usbotg-dev", n)] = 0 end
  else
    -- v2.5: route PG2, node 1 source PG0, PG1; the nodes on hub ports
    -- 1..4 (the hub enumerates while it is routed to the BMC); only node 1
    -- has a usbotg-dev line
    w.hub = true
    for _, l in ipairs({ 192, 193, 194 }) do w.lines["gpiochip0:" .. l] = 0 end
    w.lines["node1-usbotg-dev"] = 0
  end
  do
    for n = 1, 4 do w.lines[string.format("node%d-rpiboot", n)] = 0 end
    w.modules = { "rk1", "none", "cm4", "none" }
    w.usbboot = {}
    w.usb = {}
    w.links = {}
    if board == "v2_5" then -- the fan's zone links (its four trip points)
      for i = 0, 3 do w.links["/sys/class/thermal/thermal_zone0/cdev" .. i] = "../cooling_device0" end
    end
    w.dirs = {}
    for _, d in ipairs({ "/sys/bus/usb/devices", "/sys/block", "/sys/bus/usb/drivers/rockusb",
      "/sys/class/thermal", "/sys/bus/platform/drivers/pwm-fan", "/sys/class/rtc", "/rom/mnt" }) do
      w.dirs[d] = true
    end
    w.files["/opt/rockchip/share/rk3588_spl_loader_v1.08.111.bin"] = "loader\n"
    w.files["/sys/module/usb_storage/parameters/delay_use"] = "1\n"
    w.dirs["/opt/rpiboot/share/rpiboot/msd"] = true
  end
  if board == "v2_5" then
    -- en lines active low: logical 0 (disabled) is bit set
    w.latch = 0
    for n = 1, 4 do w.latch = setbit(w.latch, 8 - (n - 1), 1) end
  end
  return w
end

local world
local function load()
  if world then return world end
  local chunk = loadfile(FILE)
  if chunk then
    world = chunk()
  else
    world = new_world(os.getenv("BMCLI_BOARD") or "v2_5")
  end
  return world
end

local function save()
  local f = assert(io.open(FILE .. ".tmp", "wb"))
  f:write("return " .. serialize(world) .. "\n")
  f:close()
  assert(os.rename(FILE .. ".tmp", FILE))
end

-- keep the simulated latch shadow in line with rails and enable lines
local function update_latch(w)
  if not w.latch then return end
  local any = 0
  for n = 1, 4 do
    local st = w.files[string.format("/sys/bus/platform/devices/node%d-power/state", n)]
    local on = (st:find("^enabled") or (w.inherited and w.inherited[n])) and 1 or 0
    if on == 1 then any = 1 end
    w.latch = setbit(w.latch, SLOT_BIT[n], on)
    -- enable line, active low
    w.latch = setbit(w.latch, 8 - (n - 1), 1 - w.lines[string.format("node%d-en", n)])
  end
  w.latch = setbit(w.latch, 0, any)
end

local function latch_file(path)
  local w = load()
  if not w.latch then return nil end
  if path == "/sys/bus/platform/devices/gpio-latch/shadow" then
    return string.format("0x%03x\n", w.latch)
  elseif path == "/sys/bus/platform/devices/gpio-latch/shadow_valid" then
    return "1\n"
  end
  return nil
end

--- node USB: v2.4, the mux routes one node to the BMC, its device is
--- 2-1; v2.5, every node on its port of the hub 2-1 (05e3:0608), 2-1.N.
--- w.usb[n] = { mod = "rk1"|"cm4", plug (loader loaded), gadget (RK1) }
local USB = "/sys/bus/usb/devices"
local HUB = USB .. "/2-1"
local RKDRV = "/sys/bus/usb/drivers/rockusb"
local function devname(w, n) return w.hub and ("2-1." .. n) or "2-1" end
local function devdir(w, n) return USB .. "/" .. devname(w, n) end
local function rkintf(w, n) return devname(w, n) .. ":1.0" end
-- the disks: v2.4 sda, sdb (second LUN, eg. the SATA disk of the CM4);
-- v2.5 two letters per node (node 3: sde, sdf)
local function disk_path(w, n, lun)
  return "/sys/block/sd" .. string.char(97 + (w.hub and (n - 1) * 2 or 0) + (lun or 0))
end
-- USB strings: manufacturer, product, serial, configuration
local STRINGS = {
  rk1 = { "RockChip", "USB-MSC", "rockchip", "" },
  cm4boot = { "Broadcom", "BCM2711 Boot", "", "" },
  cm5boot = { "Broadcom", "BCM2712D0 Boot", "", "" },
  msg64 = { "Raspberry Pi", "CM4 storage gadget", "10000000a1b2c3d4",
    "ACM+MSD;rev=d03141;mem=7998084;mac=e45f01a1b2c3;model=Raspberry Pi Compute Module 4 Rev 1.1" },
  -- CM5 Lite, 16 GB (as tp24 node 2, 12/2026)
  msg64cm5 = { "Raspberry Pi", "CM5 storage gadget", "8d1e2f3a4b5c6d7e",
    "ACM+MSD;rev=e041a0;mem=16396584;mac=2ccf67fb27ad;model=Raspberry Pi Compute Module 5 Lite Rev 1.0" },
  msd = { "Broadcom", "Compute Module", "", "" },
  rk1gadget = { "Turing Machines", "RK1 storage gadget", "8f3c2a1b5d6e7f80",
    "ACM+MSD;soc=rk3588;mem=16063212;mac=;model=Turing Machines RK1, RK3588" },
  -- Jetson Orin NX 16GB in RCM, then the ORIN storage gadget (the RK1
  -- gadget's init: its id and product, soc= tells them apart; tp25 node 1)
  orinrcm = { "NVIDIA Corp.", "APX", "", "" },
  oringadget = { "Turing Machines", "RK1 storage gadget", "1424123456789",
    "ACM+MSD;soc=tegra234;mem=15910208;mac=;model=NVIDIA Jetson Orin NX Engineering Reference Developer Kit Super" },
}
-- the Jetsons in RCM by mockctl module kind: vendor, product
local JETSON = { orin = { "0955", "7323" }, xaviernx = { "0955", "7e19" } }
local function usb_strings(w, n, kind)
  local v = STRINGS[kind]
  for i, a in ipairs({ "manufacturer", "product", "serial", "configuration" }) do
    w.files[devdir(w, n) .. "/" .. a] = v and (v[i] .. "\n") or nil
  end
end
local MUX = { { 0, 0, 1, 1 }, { 1, 0, 1, 1 }, { 1, 1, 0, 0 }, { 1, 1, 1, 0 } }

-- the mdev hook's links of node n's disks (/dev/nodeN/<name>), simulated
-- with "mockctl.lua mdev 1": gone with the disk
local function unlink_disks(w, n, lun)
  for l = lun or 0, lun or 1 do
    local dev = "/dev/" .. disk_path(w, n, l):match("[^/]+$")
    for link, target in pairs(w.links) do
      if target == dev and link:find("^/dev/node%d+/") then
        w.links[link] = nil
        if w.realpaths then w.realpaths[link] = nil end
      end
    end
  end
end

local function usb_remove(w, n)
  unlink_disks(w, n)
  if w.pending then
    local keep = {}
    for _, e in ipairs(w.pending) do if e.n ~= n then keep[#keep + 1] = e end end
    w.pending = #keep > 0 and keep or nil
  end
  local d = devdir(w, n)
  w.dirs[d] = nil
  w.files[d .. "/idVendor"] = nil
  w.files[d .. "/idProduct"] = nil
  usb_strings(w, n, nil)
  w.dirs[RKDRV .. "/" .. rkintf(w, n)] = nil
  for i = 0, 2 do
    w.dirs[d .. "/" .. devname(w, n) .. ":1." .. i] = nil
    w.files[d .. "/" .. devname(w, n) .. ":1." .. i .. "/bInterfaceClass"] = nil
  end
  for lun = 0, 1 do
    local k = disk_path(w, n, lun)
    w.dirs[k] = nil
    w.dirs[k .. "/device"] = nil
    w.files[k .. "/size"] = nil
    w.files[k .. "/device/vendor"] = nil
    w.files[k .. "/device/model"] = nil
    w.files[k .. "/device/rev"] = nil
    if w.realpaths then w.realpaths[k] = nil end
  end
  w.usb[n] = nil
end

local function powered(w, n)
  return w.files[string.format("/sys/bus/platform/devices/node%d-power/state", n)] == "enabled\n"
    and w.lines[string.format("node%d-en", n)] == 1
    and w.usbboot[n] and (w.modules[n] == "rk1" or w.modules[n] == "cm4" or w.modules[n] == "cm5"
      or JETSON[w.modules[n] or ""] ~= nil)
end

local function usb_tick(w)
  if not w.dirs then return end
  local present = {}
  if w.hub then
    local on = w.lines["gpiochip0:194"] == 1
    w.dirs[HUB] = on or nil
    w.files[HUB .. "/idVendor"] = on and "05e3\n" or nil
    w.files[HUB .. "/idProduct"] = on and "0608\n" or nil
    for n = 1, 4 do
      if on and powered(w, n)
        and (n ~= 1 or (w.lines["gpiochip0:192"] == 0 and w.lines["gpiochip0:193"] == 0)) then
        present[n] = w.modules[n]
      end
    end
  elseif w.lines["gpiochip0:197"] == 1
    and w.files["/sys/bus/platform/devices/usb-port-power/state"] == "disabled\n" then
    local sel = { w.lines["gpiochip0:193"], w.lines["gpiochip0:194"], w.lines["gpiochip0:192"], w.lines["gpiochip0:195"] }
    for n = 1, 4 do
      local m = MUX[n]
      if sel[1] == m[1] and sel[2] == m[2] and sel[3] == m[3] and sel[4] == m[4]
        and w.lines[string.format("node%d-usbotg-dev", n)] == 1 and powered(w, n) then
        present[n] = w.modules[n]
      end
    end
  end
  -- gone first (v2.4: another node in the mux, the same device dir)
  for n = 1, 4 do
    if w.usb[n] and w.usb[n].mod ~= present[n] then usb_remove(w, n) end
  end
  -- the boot device appears once; rpiboot then changes its product id
  for n = 1, 4 do
    if present[n] and not w.usb[n] then
      w.usb[n] = { mod = present[n] }
      local d = devdir(w, n)
      w.dirs[d] = true
      local mod = present[n]
      local j = JETSON[mod]
      w.files[d .. "/idVendor"] = j and (j[1] .. "\n") or mod == "rk1" and "2207\n" or "0a5c\n"
      w.files[d .. "/idProduct"] = j and (j[2] .. "\n") or mod == "rk1" and "350b\n"
        or mod == "cm5" and "2712\n" or "2711\n"
      usb_strings(w, n, j and "orinrcm" or mod == "rk1" and "rk1" or mod == "cm5" and "cm5boot" or "cm4boot")
    end
  end
end

local function parent(path) return path:match("^(.*)/[^/]+$") end

local LATCH_DIR = "/sys/bus/platform/devices/gpio-latch"

-- the latch's lines and who holds them (v2.5: regulators, the "nodes"
-- aggregator), as gpioinfo shows them
function hal.gpio_consumers(chip)
  local w = load()
  if not (w.latch and chip == "gpiochip1") then
    return nil, { errmsg = "gpioinfo " .. chip .. ": not simulated", exitcode = 2 }
  end
  local t = { [0] = "regulator-atx-psu" }
  for n = 1, 4 do
    t[SLOT_BIT[n]] = "regulator-slot" .. n
    t[8 - (n - 1)] = "nodes"
  end
  return t
end

function hal.listdir(path)
  local w = load()
  if path == LATCH_DIR and w.latch then return { "gpiochip1", "shadow", "shadow_valid" } end
  if not (w.dirs and w.dirs[path]) then return real.listdir(path) end
  local seen, t = {}, {}
  local prefix = path .. "/"
  local function add(k)
    if k:sub(1, #prefix) == prefix then
      local name = k:sub(#prefix + 1):match("^[^/]+")
      if name and not seen[name] then seen[name] = true; t[#t + 1] = name end
    end
  end
  for k in pairs(w.files) do add(k) end
  for k in pairs(w.dirs) do add(k) end
  for k in pairs(w.links) do add(k) end
  table.sort(t)
  return t
end

-- the simulated files in a directory and below, by the path relative to
-- it (tests: images below /mmc), else the real ones
function hal.files(path)
  local w = load()
  local prefix = path .. "/"
  local t = {}
  for k, v in pairs(w.files) do
    local name = k:sub(1, #prefix) == prefix and k:sub(#prefix + 1)
    if name then t[#t + 1] = { name = name, size = #v } end
  end
  if #t == 0 then return real.files(path) end
  table.sort(t, function(a, b) return a.name < b.name end)
  return t
end

function hal.gpio_get_lines(chip, lines)
  local w = load()
  local t = {}
  for _, l in ipairs(lines) do
    local v = w.lines[chip .. ":" .. l]
    if v == nil then return nil, { errmsg = "gpioget " .. chip .. " " .. l .. ": no such line", exitcode = 2 } end
    t[l] = v
  end
  return t
end

function hal.gpio_set_lines(chip, list)
  local w = load()
  for _, lv in ipairs(list) do
    local key = chip and (chip .. ":" .. lv[1]) or lv[1]
    if w.lines[key] == nil then
      return nil, { errmsg = "gpioset " .. key .. ": no such line", exitcode = 2 }
    end
    w.undriven[key] = nil
    w.lines[key] = tonumber(lv[2])
    w.log[#w.log + 1] = "gpioset " .. key .. "=" .. tostring(lv[2])
  end
  usb_tick(w)
  save()
  return true
end

-- a pipeline (flash, erase): logged as "pipe CMD | CMD"; fails (exit 1)
-- if the file /mock/pipe_fail (mockctl file) is a part of the line
function hal.pipe(cmds)
  local w = load()
  local parts = {}
  for i, argv in ipairs(cmds) do parts[i] = table.concat(argv, " ") end
  local line = table.concat(parts, " | ")
  w.log[#w.log + 1] = "pipe " .. line
  save()
  local f = (w.files["/mock/pipe_fail"] or ""):gsub("\n$", "")
  if f ~= "" and line:find(f, 1, true) then return 1, "simulated failure\n" end
  return 0, ""
end

-- a pipeline started (flash): logged as hal.pipe does, "CMD < INPUT" for
-- the first one; it runs /mock/spawn_ms (mockctl file; default 0: done at
-- once) of the mock clock, reading its input evenly and writing twice
-- that (as unpacked); /mock/pipe_fail as in hal.pipe
function hal.spawn(cmds, opts)
  local w = load()
  local parts = {}
  for i, argv in ipairs(cmds) do parts[i] = table.concat(argv, " ") end
  if opts and opts.input then parts[1] = parts[1] .. " < " .. opts.input end
  local line = table.concat(parts, " | ")
  w.log[#w.log + 1] = "pipe " .. line
  local input = opts and opts.input and w.files[opts.input]
  w.spawn = { start = w.clock, line = line, size = input and #input or 0,
    ms = tonumber((w.files["/mock/spawn_ms"] or ""):match("%d+") or "") or 0 }
  save()
  return { mock = true }
end

function hal.spawn_status()
  local w = load()
  local s = w.spawn
  local el = w.clock - s.start
  local frac = s.ms > 0 and math.min(1, el / s.ms) or 1
  local r = { pos = math.floor(s.size * frac), written = math.floor(s.size * 2 * frac) }
  if frac >= 1 then
    r.done, r.rc, r.out = true, 0, ""
    local f = (w.files["/mock/pipe_fail"] or ""):gsub("\n$", "")
    if f ~= "" and s.line:find(f, 1, true) then r.rc, r.out = 1, "simulated failure\n" end
  end
  return r
end

function hal.readlink(path)
  local w = load()
  if w.links and w.links[path] then return w.links[path] end
  return real.readlink(path)
end

function hal.realpath(path)
  local w = load()
  if w.realpaths and w.realpaths[path] then return w.realpaths[path] end
  if w.dirs and w.dirs[path] then return path end
  return real.realpath(path)
end

function hal.symlink(target, link)
  local w = load()
  if not (w.dirs and w.dirs[parent(link)]) then return real.symlink(target, link) end
  w.links[link] = target
  w.log[#w.log + 1] = "ln -s " .. target .. " " .. link
  save()
  return true
end

function hal.remove(path)
  local w = load()
  if w.links and w.links[path] then
    w.links[path] = nil
  elseif w.files[path] ~= nil then
    w.files[path] = nil
  elseif w.dirs and w.dirs[path] then
    -- rmdir (configfs: a LUN with its attributes)
    w.dirs[path] = nil
    for k in pairs(w.files) do
      if k:sub(1, #path + 1) == path .. "/" then w.files[k] = nil end
    end
  else
    return real.remove(path)
  end
  w.log[#w.log + 1] = "rm " .. path
  save()
  return true
end

function hal.mkdir_p(dir)
  local w = load()
  if not (w.dirs and dir:find("^/sys/")) then return real.mkdir_p(dir) end
  if not w.dirs[dir] then
    w.dirs[dir] = true
    w.log[#w.log + 1] = "mkdir " .. dir
    save()
  end
  return true
end

-- one mass storage interface (class 08) per disk, as the storage gadgets
-- have it (the loaders: one disk)
local function add_intf(w, n, i, class)
  local d = devdir(w, n) .. "/" .. devname(w, n) .. ":1." .. i
  w.dirs[d] = true
  w.files[d .. "/bInterfaceClass"] = class .. "\n"
end

-- rev: the inquiry revision (storage gadgets: the bus); "mockctl.lua uas
-- 1": a storage gadget with the UAS function (f_tcm) has one mass storage
-- interface, each disk a LUN of it
local function add_disk(w, n, vendor, model, sectors, lun, rev)
  lun = lun or 0
  local disk = disk_path(w, n, lun)
  w.realpaths = w.realpaths or {}
  if w.uas and rev then
    w.realpaths[disk] = string.format("%s/%s:1.0/host0/target0:0:0/0:0:0:%d/block/%s", devdir(w, n),
      devname(w, n), lun, disk:match("[^/]+$"))
    if lun == 0 then add_intf(w, n, 0, "08") end
  else
    w.realpaths[disk] = string.format("%s/%s:1.%d/host%d/target%d:0:0/%d:0:0:0/block/%s", devdir(w, n),
      devname(w, n), lun, lun, lun, lun, disk:match("[^/]+$"))
    add_intf(w, n, lun, "08")
  end
  w.dirs[disk] = true
  w.dirs[disk .. "/device"] = true
  w.files[disk .. "/size"] = sectors .. "\n"
  w.files[disk .. "/device/vendor"] = vendor .. "\n"
  w.files[disk .. "/device/model"] = model .. "\n"
  w.files[disk .. "/device/rev"] = (rev or "msd ") .. "\n"
  if w.mdev then
    -- the name as the hook gives it: the gadget's inquiry name, the
    -- loaders' disk is the eMMC
    local name = (vendor .. model):gsub("%s+$", ""):gsub("[^%w_.-]", "_")
    if vendor == "Rockchip" or vendor == "RPi-MSD-" then name = "mmcblk0" end
    local link = string.format("/dev/node%d/%s", n, name)
    w.links[link] = "/dev/" .. disk:match("[^/]+$")
    w.realpaths[link] = w.links[link]
  end
end

-- a storage gadget with the UAS function ("mockctl.lua uas 1"): one mass
-- storage interface, the number of disks (LUNs) in its configuration string
local function uas_config(w, n, luns)
  if not w.uas then return end
  local c = devdir(w, n) .. "/configuration"
  w.files[c] = w.files[c]:gsub("^ACM%+MSD;", "ACM+UAS;luns=" .. luns .. ";")
end

-- the nodes whose USB boot device is a Rockusb one (maskrom, usbplug)
local function rockusb_nodes(w)
  local t = {}
  for n = 1, 4 do
    if w.usb[n] and w.usb[n].mod == "rk1" and not w.usb[n].gadget then t[#t + 1] = n end
  end
  return t
end

-- rkdeveloptool against the simulated RK1s (one Rockusb device at a time,
-- as the real one), rpiboot against the CM4s (-p PORT: only that one)
function hal.exec(argv)
  local w = load()
  if argv[1] == "timeout" then
    local a = {}
    for i = 3, #argv do a[#a + 1] = argv[i] end
    argv = a
  end
  -- chronyc -n tracking, as on tipi (w.chrony: stratum, system = the
  -- "System time" text)
  if argv[1] == "chronyc" and argv[2] == "-n" and argv[3] == "tracking" then
    local c = w.chrony or {}
    return 0, string.format("Reference ID    : CD2EB2A9 (2001:638:610:be01::103)\nStratum         : %d\n"
      .. "Ref time (UTC)  : Thu Dec 10 22:46:30 2026\nSystem time     : %s\n"
      .. "Last offset     : -0.000099266 seconds\nRMS offset      : 0.001068775 seconds\n"
      .. "Frequency       : 24.239 ppm fast\nLeap status     : %s\n", c.stratum or 2,
      c.system or "0.000026645 seconds slow of NTP time", c.leap or "Normal")
  end
  -- busybox adjtimex, read only: the kernel's NTP state (w.adjtimex: status,
  -- state; synchronised as found on the boards)
  if argv[1] == "adjtimex" and not argv[2] then
    local a = w.adjtimex or {}
    local state = a.state or 0
    return 0, string.format("    mode:         0\n-o  offset:       0 us\n-f  freq.adjust:  -1562912 (65536 = 1ppm)\n"
      .. "    maxerror:     %d\n    esterror:     %d\n    status:       %d ()\n-p  timeconstant: 2\n"
      .. "    precision:    1 us\n    tolerance:    32768000\n-t  tick:         10000 us\n"
      .. "    return value: %d (%s)\n", a.maxerror or 16820, a.esterror or 3107, a.status or 8192, state,
      state == 5 and "error" or "clock synchronized")
  end
  if argv[1] == "rpiboot" then
    w.log[#w.log + 1] = "rpiboot " .. table.concat(argv, " ", 2)
    local dir, port
    local i = 2
    while argv[i] do
      if argv[i] == "-d" then dir = argv[i + 1]; i = i + 1
      elseif argv[i] == "-p" then port = argv[i + 1]; i = i + 1 end
      i = i + 1
    end
    local n
    for m = 1, 4 do
      if not n and w.usb[m] and (w.usb[m].mod == "cm4" or w.usb[m].mod == "cm5")
        and (not port or devname(w, m) == port) then n = m end
    end
    if not n then save() return 124, "Waiting for BCM2835/6/7/2711/2712...\n" end
    local u = w.usb[n]
    dir = dir or ""
    -- a netgrub image: U-Boot from RAM, no USB device any more
    if dir:find("netgrub") then
      local mod = u.mod
      usb_remove(w, n)
      w.usb[n] = { mod = mod, plug = true, netgrub = true }
      save()
      return 0, "Second stage boot server done\n"
    end
    local gadget = dir:find("mass%-storage%-gadget") or dir:find("msg64")
    -- the BCM2712 has no legacy msd firmware (no 2712/ in the msd dir)
    if u.mod == "cm5" and not gadget then
      save()
      return 1, "Failed to open the requested file 2712/bootcode5.bin\n"
    end
    if not u.plug then
      u.plug = true
      if gadget then
        -- usbboot mass-storage-gadget64: Linux, its gadget names the disk
        -- in the vendor field, the model is empty
        w.files[devdir(w, n) .. "/idProduct"] = "0104\n"
        usb_strings(w, n, u.mod == "cm5" and "msg64cm5" or "msg64")
        add_intf(w, n, 2, "02") -- ACM, not a disk
        local luns = 0
        if not (w.noemmc and w.noemmc[n]) then
          add_disk(w, n, "mmcblk0 ", "                ", 124735488, 0, "mmc ")
          luns = luns + 1
        end
        -- a SATA disk on the node (the CM4 slot with the SATA controller)
        if w.sata and w.sata[n] then
          add_disk(w, n, "sda     ", "                ", 976773168, 1, "sata")
          luns = luns + 1
        end
        uas_config(w, n, luns)
      else
        w.files[devdir(w, n) .. "/idProduct"] = "0001\n"
        usb_strings(w, n, "msd")
        add_disk(w, n, "RPi-MSD-", "0001            ", 124735488)
      end
    end
    save()
    return 0, "Second stage boot server done\n"
  end
  -- l4tboot against the simulated Jetsons (-p PORT: only that one): the
  -- ORIN storage gadget with an NVMe and the QSPI (mtdblock0); /mock/l4tboot_fail (mockctl file):
  -- fails with that message, the module boots its own OS (gone from USB)
  if argv[1] == "l4tboot" then
    w.log[#w.log + 1] = "l4tboot " .. table.concat(argv, " ", 2)
    local dir, port
    local i = 2
    while argv[i] do
      if argv[i] == "-C" then dir = argv[i + 1]; i = i + 1
      elseif argv[i] == "-p" then port = argv[i + 1]; i = i + 1 end
      i = i + 1
    end
    local n
    for m = 1, 4 do
      if not n and w.usb[m] and JETSON[w.usb[m].mod] and not w.usb[m].plug
        and (not port or devname(w, m) == port) then n = m end
    end
    if not n then save() return 124, "l4tboot: no RCM device\n" end
    local u = w.usb[n]
    local fail = (w.files["/mock/l4tboot_fail"] or ""):gsub("\n$", "")
    if fail ~= "" or not dir then
      local mod = u.mod
      usb_remove(w, n)
      w.usb[n] = { mod = mod, plug = true, netgrub = true }
      save()
      return 1, "l4tboot: " .. (fail ~= "" and fail or "no -C") .. "\n"
    end
    u.plug = true
    w.files[devdir(w, n) .. "/idVendor"] = "1d6b\n"
    w.files[devdir(w, n) .. "/idProduct"] = "0104\n"
    usb_strings(w, n, "oringadget")
    add_intf(w, n, 2, "02") -- ACM, not a disk
    add_disk(w, n, "nvme0n1 ", "                ", 1000215216, 0, "nvme")
    -- the QSPI flash (64 MiB), mtdblock0
    add_disk(w, n, "mtdblock", "0               ", 131072, 1, "mtd ")
    uas_config(w, n, 2)
    save()
    return 0, "l4tboot: blob sent, booting\n"
  end
  if argv[1] ~= "rkdeveloptool" then return 127, argv[1] .. ": not simulated" end
  local rk = rockusb_nodes(w)
  if argv[2] == "ld" then
    if #rk == 0 then return 0, "not found any devices!\n" end
    local t = {}
    for i, n in ipairs(rk) do
      t[i] = string.format("DevNo=%d\tVid=0x2207,Pid=0x350b,LocationID=201\t%s\n", i,
        w.usb[n].plug and "Loader" or "Maskrom")
    end
    return 0, table.concat(t)
  end
  if argv[2] == "db" or argv[2] == "rci" or argv[2] == "rfi" then
    w.log[#w.log + 1] = "rkdeveloptool " .. argv[2] .. (argv[2] == "db" and (" " .. tostring(argv[3])) or "")
    save()
    if #rk > 1 then return 1, "Found too many rockusb devices, please plug devices out!\n" end
  end
  local n = rk[1]
  local u = n and w.usb[n]
  if argv[2] == "db" then
    if not u or u.plug then save() return 1, "Creating Comm Object failed!\n" end
    u.plug = true
    if tostring(argv[3]):find("netgrub") then
      -- a netgrub image: U-Boot from RAM, no USB device any more
      usb_remove(w, n)
      w.usb[n] = { mod = "rk1", plug = true, netgrub = true }
      save()
      return 0, "Downloading bootloader succeeded.\n"
    end
    local a3 = tostring(argv[3])
    if (a3:find("RK1%.mass%-storage%-gadget") or a3:find("rk1%-gadget") or a3:find("RK1/storage%-gadget"))
      and w.uas then
      -- the gadget with the UAS function, as measured (tp25, 01/2027): the
      -- maskrom device is still there for a poll after db, then the
      -- gadget comes with LUN 0, LUN 1 ~100 ms later (pending_tick)
      u.gadget = true
      w.pending = w.pending or {}
      w.pending[#w.pending + 1] = { at = w.clock + 250, kind = "rk1uas", n = n }
      save()
      return 0, "Downloading bootloader succeeded.\n"
    end
    if a3:find("RK1%.mass%-storage%-gadget") or a3:find("rk1%-gadget") or a3:find("RK1/storage%-gadget") then
      -- the RK1 storage gadget: Linux, its gadget names each disk in the
      -- vendor field; node 1 with "sata 1 1": an NVMe as well
      u.gadget = true
      w.files[devdir(w, n) .. "/idVendor"] = "1d6b\n"
      w.files[devdir(w, n) .. "/idProduct"] = "0104\n"
      usb_strings(w, n, "rk1gadget")
      add_intf(w, n, 2, "02") -- ACM, not a disk
      local luns = 0
      if not (w.noemmc and w.noemmc[n]) then
        add_disk(w, n, "mmcblk0 ", "                ", 61071360, 0, "mmc ")
        luns = luns + 1
      end
      -- an older gadget: "msd" in the revision, no bus (UAS: nvme)
      if w.sata and w.sata[n] then
        add_disk(w, n, "nvme0n1 ", "                ", 3907029168, 1, w.uas and "nvme" or nil)
        luns = luns + 1
      end
      uas_config(w, n, luns)
      save()
      return 0, "Downloading bootloader succeeded.\n"
    end
    add_disk(w, n, "Rockchip", "Rockusb device  ", 61071360)
    w.dirs[RKDRV .. "/" .. rkintf(w, n)] = true -- the kernel driver binds
    save()
    return 0, "Downloading bootloader succeeded.\n"
  elseif argv[2] == "rci" or argv[2] == "rfi" then
    if not u or not u.plug or w.dirs[RKDRV .. "/" .. rkintf(w, n)] then
      return 1, "Read Chip Info quit, creating comm object failed!\n"
    end
    if argv[2] == "rci" then return 0, "Chip Info:  38 38 35 33 0 0 0 3 0 0 82 20 80 0 0 0 \n" end
    return 0, "Flash Info:\n\tManufacturer: SAMSUNG, value=00\n\tFlash Size: 29820 MB\n"
      .. "\tFlash Size: 61071360 Sectors\n\tBlock Size: 512 KB\n"
  end
  return 1, "unknown rkdeveloptool command\n"
end

function hal.read(path)
  local w = load()
  local l = latch_file(path)
  if l then return l end
  if w.files[path] ~= nil then return w.files[path] end
  return real.read(path)
end

function hal.size(path)
  local w = load()
  if w.files[path] ~= nil then return #w.files[path] end
  return real.size(path)
end

-- the mdev hook (board/common.lua usb.link_hook): there when simulated
-- (mockctl.lua mdev 1), never the one of the host (an image with bmcli
-- has it: msd would wait for links nobody makes)
local LINK_HOOK = "/etc/mdev.d/node-storage"

function hal.exists(path)
  local w = load()
  if path == LINK_HOOK then return w.mdev ~= nil end
  if latch_file(path) or w.files[path] ~= nil or (w.ttys or {})[path] then return true end
  if w.dirs and (w.dirs[path] or w.links[path]) then return true end
  return real.exists(path)
end

function hal.write(path, value)
  local w = load()
  if path == RKDRV .. "/unbind" or path == RKDRV .. "/bind" then
    local intf = tostring(value):gsub("%s+$", "")
    w.log[#w.log + 1] = "write " .. path .. " " .. intf
    local n
    for m = 1, 4 do
      if w.usb[m] and w.usb[m].mod == "rk1" and rkintf(w, m) == intf then n = m end
    end
    if not n then save() return nil, { errmsg = "write " .. path .. ": No such device", exitcode = 2 } end
    if path:find("unbind$") then
      unlink_disks(w, n, 0)
      w.dirs[RKDRV .. "/" .. intf] = nil
      for _, k in ipairs({ "", "/device" }) do w.dirs[disk_path(w, n, 0) .. k] = nil end
    else
      w.dirs[RKDRV .. "/" .. intf] = true
      add_disk(w, n, "Rockchip", "Rockusb device  ", 61071360)
    end
    save()
    return true
  end
  -- a rail inherited on (v2.5 after a BMC reset, preserve-boot-state):
  -- the regulator reads disabled, "disabled" changes nothing, "enabled"
  -- adopts it (no physical change)
  local rn = tonumber(path:match("^/sys/bus/platform/devices/node(%d)%-power/state$") or "")
  if rn and w.inherited and w.inherited[rn] then
    w.log[#w.log + 1] = "write " .. path .. " " .. tostring(value):gsub("\n$", "")
    if tostring(value):find("^enabled") then
      w.inherited[rn] = nil
      w.files[path] = "enabled\n"
    end
    update_latch(w)
    save()
    return true
  end
  if w.files[path] ~= nil or (w.dirs and w.dirs[parent(path)]) then
    w.files[path] = tostring(value):gsub("\n$", "") .. "\n"
    w.log[#w.log + 1] = "write " .. path .. " " .. tostring(value):gsub("\n$", "")
    -- a cold boot reads the USB boot pin when the rail comes on
    local n = tonumber(path:match("^/sys/bus/platform/devices/node(%d)%-power/state$") or "")
    if n and w.usbboot then
      w.usbboot[n] = tostring(value):find("^enabled") and w.lines[string.format("node%d-rpiboot", n)] == 1 or nil
    end
    update_latch(w)
    usb_tick(w)
    save()
    return true
  end
  return real.write(path, value)
end

function hal.gpio_get(line)
  local w = load()
  local v = w.lines[line]
  if v == nil then
    return nil, { errmsg = "gpioget " .. line .. ": no such line", exitcode = 2 }
  end
  return v
end

function hal.gpio_driven(line)
  local w = load()
  if w.lines[line] == nil then
    return nil, { errmsg = "gpioinfo " .. line .. ": no such line", exitcode = 2 }
  end
  return not w.undriven[line]
end

-- node switch port link: an RK1 powers itself off ~3 s after a falling
-- edge on its en line (power button), then the link drops (measured)
local RK1_OFF_MS = 3000
local function carrier_path(n) return string.format("/sys/class/net/node%d/carrier", n) end

local function link_tick(w)
  for n = 1, 4 do
    local at = w.shutdown_at[n]
    if at and w.clock >= at then
      w.files[carrier_path(n)] = "0\n"
      w.shutdown_at[n] = nil
    end
  end
end

function hal.gpio_set(line, value)
  local w = load()
  if w.lines[line] == nil then
    return nil, { errmsg = "gpioset " .. line .. ": no such line", exitcode = 2 }
  end
  local n = tonumber(line:match("^node(%d)%-en$") or "")
  if n and w.lines[line] == 1 and tonumber(value) == 0 and w.files[carrier_path(n)] == "1\n"
    and (w.files[string.format("/sys/bus/platform/devices/node%d-power/state", n)] == "enabled\n"
      or (w.inherited and w.inherited[n])) then
    w.shutdown_at[n] = w.clock + RK1_OFF_MS
  end
  w.undriven[line] = nil
  w.lines[line] = tonumber(value)
  w.log[#w.log + 1] = "gpioset " .. line .. "=" .. tostring(value)
  update_latch(w)
  usb_tick(w)
  save()
  return true
end

-- timed USB events (w.pending: at, kind, n): the RK1 UAS gadget
-- enumerating after the maskrom device, its LUNs one after the other
local function pending_tick(w)
  local keep = {}
  for _, e in ipairs(w.pending or {}) do
    local n, u = e.n, w.usb[e.n]
    if w.clock < e.at then
      keep[#keep + 1] = e
    elseif u and e.kind == "rk1uas" then
      w.files[devdir(w, n) .. "/idVendor"] = "1d6b\n"
      w.files[devdir(w, n) .. "/idProduct"] = "0104\n"
      usb_strings(w, n, "rk1gadget")
      add_intf(w, n, 2, "02") -- ACM, not a disk
      local luns = (w.noemmc and w.noemmc[n]) and 0 or 1
      if luns == 1 then add_disk(w, n, "mmcblk0 ", "                ", 61071360, 0, "mmc ") end
      if w.sata and w.sata[n] then
        luns = luns + 1
        keep[#keep + 1] = { at = w.clock + 100, kind = "rk1uas_lun1", n = n }
      end
      uas_config(w, n, luns)
    elseif u and e.kind == "rk1uas_lun1" then
      add_disk(w, n, "nvme0n1 ", "                ", 3907029168, 1, "nvme")
    end
  end
  w.pending = #keep > 0 and keep or nil
end

function hal.sleep_ms(ms)
  local w = load()
  w.clock = w.clock + (ms or 0)
  link_tick(w)
  pending_tick(w)
  save()
end

function hal.now_ms() return load().clock end
hal.write_atomic = real.write_atomic
hal.mtime = real.mtime

-- the ttys of the world (stty): as hal/linux.lua
function hal.tty_get(dev)
  local t = (load().ttys or {})[dev]
  if not t then return nil, { errmsg = "stty " .. dev .. ": stty: " .. dev .. ": No such file or directory", exitcode = 2 } end
  return { speed = t.speed, raw = t.raw }
end

function hal.tty_set(dev, baud)
  local w = load()
  local t = (w.ttys or {})[dev]
  if not t then
    return nil, { errmsg = "stty " .. dev .. " " .. tostring(baud) .. ": stty: " .. dev .. ": No such file or directory",
      exitcode = 2 }
  end
  t.speed, t.raw = tonumber(baud), true
  w.log[#w.log + 1] = "stty " .. dev .. " " .. tostring(baud) .. " raw -echo"
  save()
  return true
end

--- the switch: sw0 with node1..4, ge0, ge1 (as the image's interfaces.d
-- sets it up: VLAN aware, PVID 4094 untagged on every port), a bond0 made
-- by "ip link add"; hal.net runs the ip/bridge commands net.lua uses

local function new_net()
  local n = { links = { sw0 = { kind = "bridge", up = true }, eth0 = { kind = "sun8i-emac", up = true },
    mgmt = { kind = "vlan", up = true } }, vlans = {} }
  for _, p in ipairs({ "node1", "node2", "node3", "node4", "ge0", "ge1" }) do
    n.links[p] = { master = "sw0", kind = "dsa", up = true }
    n.vlans[p] = { { vid = 4094, pvid = true, untagged = true } }
  end
  return n
end

local function net_world(w)
  w.net = w.net or new_net()
  return w.net
end

local function copy(v)
  if type(v) ~= "table" then return v end
  local t = {}
  for k, x in pairs(v) do t[k] = copy(x) end
  return t
end

function hal.net_show()
  local w = load()
  local n = copy(net_world(w))
  -- /mock/net_fail "show": reading fails; else the commands it names (hal.net)
  if (w.files["/mock/net_fail"] or ""):find("^show") then
    return nil, { errmsg = "network: ip/bridge (iproute2) failed: mock", exitcode = 2 }
  end
  -- an active-backup bond: its first member that is up is the active one
  for name, l in pairs(n.links) do
    if l.bond and l.bond.mode == "active-backup" then
      for _, g in ipairs({ "ge0", "ge1" }) do
        local m = n.links[g]
        if m and m.master == name and m.up and not l.bond.active then l.bond.active = g end
      end
    end
  end
  -- the bridge's ports only, sorted by VID (as bridge vlan show)
  for p, list in pairs(n.vlans) do
    if not n.links[p] or n.links[p].master ~= "sw0" then n.vlans[p] = nil
    else table.sort(list, function(a, b) return a.vid < b.vid end) end
  end
  return n
end

local function nerr(argv, msg) return 2, (msg or "Error") .. "\n" end

function hal.net(argv)
  local w = load()
  local n = net_world(w)
  local line = table.concat(argv, " ")
  local f = (w.files["/mock/net_fail"] or ""):gsub("\n$", "")
  if f ~= "" and line:find(f, 1, true) then
    w.log[#w.log + 1] = line .. " (failed)"
    save()
    return nerr(argv, "RTNETLINK answers: Operation not supported (mock)")
  end
  local a = argv
  if a[1] == "bridge" and a[2] == "vlan" and (a[3] == "add" or a[3] == "del") and a[4] == "dev" and a[6] == "vid" then
    local port, vid = a[5], tonumber(a[7])
    local l = n.links[port]
    if not l or l.master ~= "sw0" then return nerr(argv, "Error: " .. port .. " is no port of a bridge") end
    local list = n.vlans[port] or {}
    local keep = {}
    for _, e in ipairs(list) do if e.vid ~= vid then keep[#keep + 1] = e end end
    if a[3] == "add" then
      local e = { vid = vid }
      for i = 8, #a do
        if a[i] == "pvid" then e.pvid = true elseif a[i] == "untagged" then e.untagged = true end
      end
      -- one PVID per port: a new one takes it from the old
      if e.pvid then for _, x in ipairs(keep) do x.pvid = nil end end
      keep[#keep + 1] = e
    elseif #keep == #list then
      return nerr(argv, "RTNETLINK answers: No such file or directory")
    end
    n.vlans[port] = keep
  elseif a[1] == "ip" and a[2] == "link" and a[3] == "add" and a[5] == "type" and a[6] == "bond" then
    if n.links[a[4]] then return nerr(argv, "RTNETLINK answers: File exists") end
    local b = { kind = "bond", bond = { miimon = 100, lacp_rate = "slow", hash = "layer2", mode = "balance-rr" } }
    for i = 7, #a - 1, 2 do
      local k, v = a[i], a[i + 1]
      if k == "mode" then b.bond.mode = v elseif k == "xmit_hash_policy" then b.bond.hash = v
      elseif k == "lacp_rate" then b.bond.lacp_rate = v elseif k == "miimon" then b.bond.miimon = tonumber(v) end
    end
    n.links[a[4]] = b
  elseif a[1] == "ip" and a[2] == "link" and a[3] == "del" and a[4] == "dev" then
    local name = a[5]
    if not n.links[name] then return nerr(argv, "Cannot find device \"" .. name .. "\"") end
    for _, l in pairs(n.links) do if l.master == name then l.master = nil end end
    n.links[name] = nil
    n.vlans[name] = nil
  elseif a[1] == "ip" and a[2] == "link" and a[3] == "set" and a[4] == "dev" then
    local name, l = a[5], n.links[a[5]]
    if not l then return nerr(argv, "Cannot find device \"" .. name .. "\"") end
    if a[6] == "up" then l.up = true
    elseif a[6] == "down" then l.up = nil
    elseif a[6] == "nomaster" then
      -- leaving a bridge loses the port's VLANs
      if l.master == "sw0" then n.vlans[name] = nil end
      l.master = nil
    elseif a[6] == "master" then
      local m = n.links[a[7]]
      if not m then return nerr(argv, "Cannot find device \"" .. a[7] .. "\"") end
      if l.master then return nerr(argv, "Error: " .. name .. " has a master already") end
      if m.kind == "bond" and l.up then return nerr(argv, "Error: a bond slave must be down") end
      l.master = a[7]
      -- the bridge without default PVID (interfaces.d: bridge-default-pvid
      -- no): a new port has no VLAN
      if m.kind == "bridge" then n.vlans[name] = {} end
    else
      return nerr(argv, "mock: unknown ip link set " .. tostring(a[6]))
    end
  else
    return nerr(argv, "mock: unknown command " .. line)
  end
  w.log[#w.log + 1] = line
  save()
  return 0, ""
end

-- the timer of a network try: not run, recorded (w.timers[pid] = argv);
-- tests call the revert themselves
function hal.spawn_detached(argv, delay_s, env)
  local w = load()
  w.timers = w.timers or {}
  local pid = 4242 + #w.log
  while w.timers[pid] do pid = pid + 1 end
  w.timers[pid] = table.concat(argv, " ")
  local e = {}
  for k, v in pairs(env or {}) do e[#e + 1] = k .. "=" .. v end
  table.sort(e)
  w.log[#w.log + 1] = string.format("timer %d: %ds %s%s", pid, delay_s, #e > 0 and (table.concat(e, " ") .. " ") or "",
    table.concat(argv, " "))
  save()
  return pid
end

function hal.kill_timer(pid, mark)
  local w = load()
  local t = (w.timers or {})[pid]
  if not t or not t:find(tostring(mark), 1, true) then return false end
  w.timers[pid] = nil
  w.log[#w.log + 1] = "kill timer " .. pid
  save()
  return true
end

-- the network of the world (copy of a net table) | nil: the image default
function hal.ctl_net(n)
  local w = load()
  w.net = n
  save()
end

--- test control (tests/mockctl.lua) ---

-- a tty: { speed =, raw = } | nil (removed)
function hal.ctl_tty(dev, t)
  local w = load()
  w.ttys = w.ttys or {}
  w.ttys[dev] = t
  save()
end


-- a line read as VALUE but not driven by the BMC (input)
-- a SATA disk on node n (exported as a second LUN by the CM4 gadget)
-- any file of the simulated world (eg. /proc/mounts), "" removes it
-- chronyc tracking: { stratum =, system = "<s> seconds slow|fast of NTP
-- time", leap = }, nil = as on tipi
function hal.ctl_chrony(c)
  local w = load()
  w.chrony = c
  save()
end

-- the kernel's NTP state for adjtimex: { status =, state =, maxerror =,
-- esterror = }, nil = synchronised
function hal.ctl_adjtimex(a)
  local w = load()
  w.adjtimex = a
  save()
end

-- what readlink -f gives for path (eg. /rom/mnt/CURRENT), nil: removed
function hal.ctl_realpath(path, target)
  local w = load()
  w.realpaths = w.realpaths or {}
  w.realpaths[path] = target
  save()
end

function hal.ctl_file(path, content)
  local w = load()
  w.files[path] = content ~= "" and content or nil
  save()
end

function hal.ctl_sata(n, on)
  local w = load()
  w.sata = w.sata or {}
  w.sata[n] = on and true or nil
  save()
end

-- what is in slot n: rk1, cm4, none
-- a module without eMMC (CM4 Lite without SD card): its gadget has no disk
function hal.ctl_emmc(n, on)
  local w = load()
  w.noemmc = w.noemmc or {}
  w.noemmc[n] = not on or nil
  save()
end

-- the storage gadgets with the UAS function (f_tcm): one mass storage
-- interface, the disks as its LUNs, "ACM+UAS;luns=N;..." (from now on)
function hal.ctl_uas(on)
  local w = load()
  w.uas = on or nil
  save()
end

-- the mdev hook's /dev/nodeN/<name> links of the disks added from now on
function hal.ctl_mdev(on)
  local w = load()
  w.mdev = on or nil
  save()
end

function hal.ctl_module(n, kind)
  local w = load()
  w.modules[n] = kind
  save()
end

function hal.ctl_undriven(line, value)
  local w = load()
  w.lines[line] = value
  w.undriven[line] = true
  save()
end

function hal.ctl_reset(board)
  world = new_world(board)
  save()
end

function hal.ctl_log()
  return load().log
end

function hal.ctl_clear_log()
  load().log = {}
  save()
end

-- warm: BMC reboot, kexec: the same plus the hook's DT mark, cold: whole
-- board lost power
function hal.ctl_reboot(kind)
  local w = load()
  w.files["/proc/device-tree/chosen/bmc-kexec"] = kind == "kexec" and "1796384040\0" or nil
  if kind == "kexec" then kind = "warm" end
  for n = 1, 4 do
    local reg = string.format("/sys/bus/platform/devices/node%d-power/state", n)
    local en = string.format("node%d-en", n)
    if kind == "warm" and w.latch then
      -- v2.5: the latch holds, the rails stay as they were; the regulator
      -- of a rail that is on reads disabled (preserve-boot-state, seen on
      -- a v2.5.1 board with 6.18.63): inherited until enabled
      w.inherited = w.inherited or {}
      w.inherited[n] = bit(w.latch, SLOT_BIT[n]) == 1 or nil
      w.files[reg] = "disabled\n"
      w.lines[en] = 1 - bit(w.latch, 8 - (n - 1))
    elseif w.latch then
      -- expected v2.5 cold: the SPL clears the latch, rails and ATX off,
      -- the active low enable lines then read as asserted (bmcd comment)
      if w.inherited then w.inherited[n] = nil end
      w.files[reg] = "disabled\n"
      w.lines[en] = 1
    else
      -- expected v2.4 warm and cold: SoC pins back to reset state
      w.files[reg] = "disabled\n"
      w.lines[en] = 0
    end
    -- after a boot nothing drives the lines, except the latch on v2.5 warm
    if not (kind == "warm" and w.latch) then w.undriven[en] = true end
    -- the USB boot lines: inputs; v2.5 reads them asserted (seen on a
    -- v2.5.1 board: active low, physically low), v2.4 not
    local boot = string.format("node%d-rpiboot", n)
    if w.lines[boot] ~= nil then
      w.lines[boot] = w.latch and 1 or 0
      w.undriven[boot] = true
    end
    if w.files[carrier_path(n)] and w.files[reg] ~= "enabled\n" then w.files[carrier_path(n)] = "0\n" end
  end
  w.files["/sys/class/leds/fp::power/brightness"] = "0\n"
  -- the network as ifupdown-ng sets it up from the image's files, no timers
  w.net, w.timers = nil, nil
  -- the UARTs in tty defaults again
  for _, t in pairs(w.ttys or {}) do t.speed, t.raw = 9600, false end
  update_latch(w)
  w.log = {}
  save()
end

return hal

-- vim: ts=2 et sw=2 ft=lua
