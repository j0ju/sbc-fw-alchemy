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
  w.files["/sys/class/leds/fp::power/brightness"] = "0\n"
  w.files["/sys/class/leds/fp::status/brightness"] = "0\n"
  if board == "v2_4" then
    -- node USB (msd): mux and route lines on gpiochip0, aggregator lines,
    -- an RK1 on node 1, a CM4 on node 3
    w.files["/sys/bus/platform/devices/usb-port-power/state"] = "disabled\n"
    for _, l in ipairs({ 192, 193, 194, 195, 197 }) do w.lines["gpiochip0:" .. l] = 0 end
    for n = 1, 4 do
      w.lines[string.format("node%d-usbotg-dev", n)] = 0
      w.lines[string.format("node%d-rpiboot", n)] = 0
    end
    w.modules = { "rk1", "none", "cm4", "none" }
    w.usbboot = {}
    w.usbplug = false
    w.links = {}
    w.dirs = {}
    for _, d in ipairs({ "/sys/bus/usb/devices", "/sys/block", "/sys/bus/usb/drivers/rockusb" }) do w.dirs[d] = true end
    w.files["/opt/rockchip/share/rk3588_spl_loader_v1.08.111.bin"] = "loader\n"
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
    local on = st:find("^enabled") and 1 or 0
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

--- node USB (v2.4 mux): which node reaches the BMC in USB boot mode ---
local USB_DEV = "/sys/bus/usb/devices/2-1"
local DISK = "/sys/block/sda"
local DISK2 = "/sys/block/sdb" -- second LUN of the CM4 gadget: its SATA disk
local RKDRV = "/sys/bus/usb/drivers/rockusb"
local RKINTF = "2-1:1.0"
-- USB strings: manufacturer, product, serial, configuration
local STRINGS = {
  rk1 = { "RockChip", "USB-MSC", "rockchip", "" },
  cm4boot = { "Broadcom", "BCM2711 Boot", "", "" },
  msg64 = { "Raspberry Pi", "CM4 storage gadget", "10000000a1b2c3d4",
    "ACM+MSD;rev=d03141;mem=7998084;model=Raspberry Pi Compute Module 4 Rev 1.1" },
  msd = { "Broadcom", "Compute Module", "", "" },
  rk1gadget = { "Turing Machines", "RK1 storage gadget", "8f3c2a1b5d6e7f80",
    "ACM+MSD;soc=rk3588;mem=16063212;model=Turing Machines RK1, RK3588" },
}
local function usb_strings(w, kind)
  local v = STRINGS[kind]
  for i, a in ipairs({ "manufacturer", "product", "serial", "configuration" }) do
    w.files[USB_DEV .. "/" .. a] = v and (v[i] .. "\n") or nil
  end
end
local MUX = { { 0, 0, 1, 1 }, { 1, 0, 1, 1 }, { 1, 1, 0, 0 }, { 1, 1, 1, 0 } }

local function usb_tick(w)
  if not w.dirs then return end
  local present = nil
  if w.lines["gpiochip0:197"] == 1
    and w.files["/sys/bus/platform/devices/usb-port-power/state"] == "disabled\n" then
    local sel = { w.lines["gpiochip0:193"], w.lines["gpiochip0:194"], w.lines["gpiochip0:192"], w.lines["gpiochip0:195"] }
    for n = 1, 4 do
      local m = MUX[n]
      if sel[1] == m[1] and sel[2] == m[2] and sel[3] == m[3] and sel[4] == m[4]
        and w.files[string.format("/sys/bus/platform/devices/node%d-power/state", n)] == "enabled\n"
        and w.lines[string.format("node%d-en", n)] == 1
        and w.lines[string.format("node%d-usbotg-dev", n)] == 1
        and w.usbboot[n] and (w.modules[n] == "rk1" or w.modules[n] == "cm4") then
        present = w.modules[n]
      end
    end
  end
  if present then
    -- the boot device appears once; rpiboot then changes its product id
    if w.usbmod ~= present then
      w.dirs[USB_DEV] = true
      w.files[USB_DEV .. "/idVendor"] = present == "rk1" and "2207\n" or "0a5c\n"
      w.files[USB_DEV .. "/idProduct"] = present == "rk1" and "350b\n" or "2711\n"
      usb_strings(w, present == "rk1" and "rk1" or "cm4boot")
    end
    w.usbmod = present
  else
    w.usbmod = nil
    w.dirs[USB_DEV] = nil
    w.files[USB_DEV .. "/idVendor"] = nil
    w.files[USB_DEV .. "/idProduct"] = nil
    usb_strings(w, nil)
    w.dirs[RKDRV .. "/" .. RKINTF] = nil
    w.usbplug = false
    w.rkgadget = false
    for _, d in ipairs({ DISK, DISK2 }) do
      w.dirs[d] = nil
      w.dirs[d .. "/device"] = nil
      w.files[d .. "/size"] = nil
      w.files[d .. "/device/vendor"] = nil
      w.files[d .. "/device/model"] = nil
    end
  end
end

local function parent(path) return path:match("^(.*)/[^/]+$") end

function hal.listdir(path)
  local w = load()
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

local function add_disk(w, vendor, model, sectors, disk, lun)
  disk, lun = disk or DISK, lun or 0
  w.realpaths = w.realpaths or {}
  w.realpaths[disk] = string.format("%s/2-1:1.0/host0/target0:0:0/0:0:0:%d/block/%s", USB_DEV, lun, disk:match("[^/]+$"))
  w.dirs[disk] = true
  w.dirs[disk .. "/device"] = true
  w.files[disk .. "/size"] = sectors .. "\n"
  w.files[disk .. "/device/vendor"] = vendor .. "\n"
  w.files[disk .. "/device/model"] = model .. "\n"
end

-- rkdeveloptool against the simulated RK1, rpiboot against the CM4
function hal.exec(argv)
  local w = load()
  if argv[1] == "timeout" then
    local a = {}
    for i = 3, #argv do a[#a + 1] = argv[i] end
    argv = a
  end
  if argv[1] == "rpiboot" then
    w.log[#w.log + 1] = "rpiboot " .. table.concat(argv, " ", 2)
    if w.usbmod ~= "cm4" then save() return 124, "Waiting for BCM2835/6/7/2711/2712...\n" end
    if not w.usbplug then
      w.usbplug = true
      if (argv[#argv] or ""):find("mass%-storage%-gadget") or (argv[#argv] or ""):find("msg64") then
        -- usbboot mass-storage-gadget64: Linux, its gadget names the disk
        -- in the vendor field, the model is empty
        w.files[USB_DEV .. "/idProduct"] = "0104\n"
        usb_strings(w, "msg64")
        add_disk(w, "mmcblk0 ", "                ", 124735488)
        -- node 3 (the CM4 slot with the SATA controller): its SATA disk too
        if w.sata and w.sata[3] then add_disk(w, "sda     ", "                ", 976773168, DISK2, 1) end
      else
        w.files[USB_DEV .. "/idProduct"] = "0001\n"
        usb_strings(w, "msd")
        add_disk(w, "RPi-MSD-", "0001            ", 124735488)
      end
    end
    save()
    return 0, "Second stage boot server done\n"
  end
  if argv[1] ~= "rkdeveloptool" then return 127, argv[1] .. ": not simulated" end
  local present = w.usbmod == "rk1"
  if argv[2] == "ld" then
    if not present or w.rkgadget then return 0, "not found any devices!\n" end
    return 0, "DevNo=1\tVid=0x2207,Pid=0x350b,LocationID=201\t" .. (w.usbplug and "Loader" or "Maskrom") .. "\n"
  elseif argv[2] == "db" then
    w.log[#w.log + 1] = "rkdeveloptool db " .. tostring(argv[3])
    if not present or w.usbplug then save() return 1, "Creating Comm Object failed!\n" end
    w.usbplug = true
    if tostring(argv[3]):find("RK1%.mass%-storage%-gadget") or tostring(argv[3]):find("rk1%-gadget") then
      -- the RK1 storage gadget: Linux, its gadget names each disk in the
      -- vendor field; node 1 with "sata 1 1": an NVMe as well
      w.rkgadget = true
      w.files[USB_DEV .. "/idVendor"] = "1d6b\n"
      w.files[USB_DEV .. "/idProduct"] = "0104\n"
      usb_strings(w, "rk1gadget")
      add_disk(w, "mmcblk0 ", "                ", 61071360)
      if w.sata and w.sata[1] then add_disk(w, "nvme0n1 ", "                ", 3907029168, DISK2, 1) end
      save()
      return 0, "Downloading bootloader succeeded.\n"
    end
    add_disk(w, "Rockchip", "Rockusb device  ", 61071360)
    w.dirs[RKDRV .. "/" .. RKINTF] = true -- the kernel driver binds
    save()
    return 0, "Downloading bootloader succeeded.\n"
  elseif argv[2] == "rci" or argv[2] == "rfi" then
    w.log[#w.log + 1] = "rkdeveloptool " .. argv[2]
    save()
    if not present or not w.usbplug or w.dirs[RKDRV .. "/" .. RKINTF] then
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

function hal.exists(path)
  local w = load()
  if latch_file(path) or w.files[path] ~= nil then return true end
  if w.dirs and (w.dirs[path] or w.links[path]) then return true end
  return real.exists(path)
end

function hal.write(path, value)
  local w = load()
  if path == RKDRV .. "/unbind" or path == RKDRV .. "/bind" then
    local intf = tostring(value):gsub("%s+$", "")
    w.log[#w.log + 1] = "write " .. path .. " " .. intf
    if intf ~= RKINTF or w.usbmod ~= "rk1" then save() return nil, { errmsg = "write " .. path .. ": No such device", exitcode = 2 } end
    if path:find("unbind$") then
      w.dirs[RKDRV .. "/" .. intf] = nil
      for _, k in ipairs({ "", "/device" }) do w.dirs[DISK .. k] = nil end
    else
      w.dirs[RKDRV .. "/" .. intf] = true
      add_disk(w, "Rockchip", "Rockusb device  ", 61071360)
    end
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
    and w.files[string.format("/sys/bus/platform/devices/node%d-power/state", n)] == "enabled\n" then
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

function hal.sleep_ms(ms)
  local w = load()
  w.clock = w.clock + (ms or 0)
  link_tick(w)
  save()
end

function hal.now_ms() return load().clock end
hal.write_atomic = real.write_atomic
hal.mtime = real.mtime

--- test control (tests/mockctl.lua) ---

-- a line read as VALUE but not driven by the BMC (input)
-- a SATA disk on node n (exported as a second LUN by the CM4 gadget)
function hal.ctl_sata(n, on)
  local w = load()
  w.sata = w.sata or {}
  w.sata[n] = on and true or nil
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

-- warm: BMC reboot, cold: whole board lost power
function hal.ctl_reboot(kind)
  local w = load()
  for n = 1, 4 do
    local reg = string.format("/sys/bus/platform/devices/node%d-power/state", n)
    local en = string.format("node%d-en", n)
    if kind == "warm" and w.latch then
      -- expected v2.5: latch holds, regulators come up from the latch state
      -- (preserve-boot-state), so the rails stay as they were
      w.files[reg] = (bit(w.latch, SLOT_BIT[n]) == 1) and "enabled\n" or "disabled\n"
      w.lines[en] = 1 - bit(w.latch, 8 - (n - 1))
    elseif w.latch then
      -- expected v2.5 cold: the SPL clears the latch, rails and ATX off,
      -- the active low enable lines then read as asserted (bmcd comment)
      w.files[reg] = "disabled\n"
      w.lines[en] = 1
    else
      -- expected v2.4 warm and cold: SoC pins back to reset state
      w.files[reg] = "disabled\n"
      w.lines[en] = 0
    end
    -- after a boot nothing drives the lines, except the latch on v2.5 warm
    if not (kind == "warm" and w.latch) then w.undriven[en] = true end
    if w.files[carrier_path(n)] and w.files[reg] ~= "enabled\n" then w.files[carrier_path(n)] = "0\n" end
  end
  w.files["/sys/class/leds/fp::power/brightness"] = "0\n"
  update_latch(w)
  w.log = {}
  save()
end

return hal

-- vim: ts=2 et sw=2 ft=lua
