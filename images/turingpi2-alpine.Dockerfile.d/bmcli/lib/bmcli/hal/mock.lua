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
  return real.exists(path)
end

function hal.write(path, value)
  local w = load()
  if w.files[path] ~= nil then
    w.files[path] = tostring(value) .. "\n"
    w.log[#w.log + 1] = "write " .. path .. " " .. tostring(value)
    update_latch(w)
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
hal.mkdir_p = real.mkdir_p
hal.write_atomic = real.write_atomic

--- test control (tests/mockctl.lua) ---

-- a line read as VALUE but not driven by the BMC (input)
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
