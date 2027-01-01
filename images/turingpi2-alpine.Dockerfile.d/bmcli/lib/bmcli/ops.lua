-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Operations on the board. Returns plain tables and structured errors,
-- never prints and never exits, so the CLI and a later API share it.

local state = require("bmcli.state")

local ops = {}
ops.__index = ops

function ops.new(hal, profile)
  return setmetatable({ hal = hal, p = profile }, ops)
end

-- what a long operation is doing, as it goes, to ops.log (a bmcli.log
-- logger) if the caller set it, else nothing. note: a wait or a step, no
-- prefix, severity info; event: a change, "power: ...", "usb: ...",
-- "usbboot: ...", severity notice (info in a dry run: nothing changed)
function ops:note(fmt, ...)
  if self.log then self.log:info(fmt, ...) end
end
function ops:event(fmt, ...)
  if not self.log then return end
  if self.hal.name:find("dryrun") then self.log:info(fmt, ...) else self.log:notice(fmt, ...) end
end

local function trim(s) return s and (s:gsub("%s+$", "")) end
-- a string the node chose (USB descriptors, SCSI inquiry): control
-- characters replaced, 128 bytes at most (security audit run-2: an ESC
-- sequence reached the operator's terminal through the status views)
local function printable(s) return s and (s:gsub("[%c\127]", "_"):sub(1, 128)) end
local function bit(x, b) return math.floor(x / 2 ^ b) % 2 end

-- v2.5: the latch line of each node's rail, from the consumer names of
-- the latch's lines (regulator "slotN" holds its line; v2.5 and v2.5.1
-- wire slot 2 and 3 to other lines): { [n] = offset } | nil
function ops:latch_rail_bits()
  if self._rail_bits ~= nil then return self._rail_bits or nil end
  local l = self.p.latch
  local t, chip
  for _, e in ipairs(self.hal.listdir(l.dir)) do
    if e:match("^gpiochip%d+$") then chip = e end
  end
  local cons = chip and self.hal.gpio_consumers and self.hal.gpio_consumers(chip)
  for off, c in pairs(cons or {}) do
    local n = tonumber(c:match("^" .. l.rail_consumer:gsub("%%d", "(%%d+)"):gsub("%-", "%%-") .. "$") or "")
    if n then
      t = t or {}
      t[n] = off
    end
  end
  self._rail_bits = t or false
  return t
end

-- v2.5 only: which nodes the latch shadow says are powered (as bmcd does)
-- returns { [n] = "on"|"off", rail = { [n] = "on"|"off" } } | nil;
-- rail: the slot rail's latch line, which may be on while the kernel's
-- regulator reads disabled (preserve-boot-state: a rail inherited on, eg.
-- after a BMC reset, starts as disabled in the regulator core)
function ops:latch_state()
  local l = self.p.latch
  if not l then return nil end
  local shadow = trim(self.hal.read(l.dir .. "/shadow"))
  local valid = trim(self.hal.read(l.dir .. "/shadow_valid"))
  if not shadow or not valid then return nil end
  local word = tonumber((shadow:gsub("^0[xX]", "")), 16)
  if not word then return nil end
  local t = { shadow = shadow, valid = valid }
  for n = 1, self.p.nodes do
    local on = valid == "1" and bit(word, l.atx_bit) == 1 and bit(word, l.node1_en_bit - (n - 1)) == 0
    t[n] = on and "on" or "off"
  end
  local bits = self:latch_rail_bits()
  if bits then
    t.rail = {}
    for n = 1, self.p.nodes do
      local on = valid == "1" and bits[n] and bit(word, l.atx_bit) == 1 and bit(word, bits[n]) == 1
      t.rail[n] = on and "on" or "off"
    end
  end
  return t
end

-- the node's USB boot line exists and nobody drives it (input)
function ops:boot_undriven(n)
  local u = self.p.usb
  if not (u and u.boot_line and self.hal.gpio_driven) then return false end
  return self.hal.gpio_driven(u.boot_line:format(n)) == false
end

-- how the BMC kernel was started: { kind = "kexec"|"u-boot", loaded = epoch
-- seconds the kexec was loaded (kexec only), uptime_s }
function ops:boot_info()
  local t = { kind = "u-boot" }
  local m = self.p.kexec_marker and self.hal.read(self.p.kexec_marker)
  if m then
    t.kind = "kexec"
    t.loaded = tonumber((m:gsub("%z", ""):gsub("%s+$", "")))
  end
  t.uptime_s = tonumber((self.hal.read("/proc/uptime") or ""):match("^(%d+)") or "")
  return t
end

-- actual state of one node from every source we have
function ops:node_status(n, latch)
  local s = { node = n }
  local reg = trim(self.hal.read(self.p.regulator:format(n)))
  if reg == "enabled" then s.rail = "on" elseif reg == "disabled" then s.rail = "off" end
  -- inherited: the latch drives the rail, the regulator does not know it
  -- (writing "disabled" would do nothing); power and sync adopt it
  if s.rail == "off" and latch and latch.rail and latch.rail[n] == "on" then
    s.rail, s.inherited = "on", true
  end
  local en, err = self.hal.gpio_get(self.p.en_line:format(n))
  s.en = en
  s.en_err = err and err.errmsg
  -- nil (unknown) counts as driven, so it never forces a write
  if en ~= nil and self.hal.gpio_driven then
    s.en_driven = self.hal.gpio_driven(self.p.en_line:format(n)) ~= false
  else
    s.en_driven = true
  end
  if latch then s.latch = latch[n] end

  if s.rail == nil then
    s.power = "unknown"
  elseif s.rail == "off" then
    s.power = "off"
  elseif s.en == 1 then
    s.power = "on"
  elseif s.en == 0 then
    s.power = "partial" -- rail on, node held disabled
  else
    s.power = "unknown"
  end
  if s.latch and s.power ~= "unknown" and s.latch ~= (s.power == "on" and "on" or "off") then
    s.mismatch = "latch says " .. s.latch
  end
  return s
end

function ops:status()
  local latch = self:latch_state()
  local nodes = {}
  for n = 1, self.p.nodes do
    nodes[n] = self:node_status(n, latch)
  end
  local led = trim(self:led_read("power"))
  local msd, routing = self:msd_all()
  for n, m in pairs(msd) do
    if nodes[n] then nodes[n].msd = m end
  end
  return { board = self.p.name, nodes = nodes, latch = latch, power_led = led, msd = msd, usb = routing }
end

-- first existing LED path of a kind
function ops:led_path(kind)
  for _, p in ipairs(self.p.leds[kind] or {}) do
    if self.hal.exists(p) then return p end
  end
  return nil
end

function ops:led_read(kind)
  local p = self:led_path(kind)
  return p and self.hal.read(p)
end

-- idempotent: does nothing if the node already is in the wanted state
-- want: "on" | "off"
function ops:power_set(n, want)
  local t0 = self.hal.now_ms()
  local before = self:node_status(n, self:latch_state())
  local r = { node = n, want = want, before = before.power, actions = {} }
  local reg = self.p.regulator:format(n)
  local line = self.p.en_line:format(n)
  local function act(desc, ok, err)
    r.actions[#r.actions + 1] = desc
    if not ok then error(err) end
  end

  local ok, perr = pcall(function()
    -- en counts only when driven: an undriven line (input after a BMC
    -- boot) reads 1 through its pull-up, but is not the same as driven
    -- high, an RK1 then boots without its console reaching the BMC
    if want == "on" then
      if before.power == "on" and before.en_driven then return end
      if before.inherited then act("rail adopted", self.hal.write(reg, "enabled")) end
      -- the USB boot pin, undriven after a BMC boot, reads asserted on v2.5
      -- (active low input, pulled low): a node would boot from USB; msd
      -- drives it before, so only an undriven one is released
      if before.rail ~= "on" and self:boot_undriven(n) then
        act("boot=0", self.hal.gpio_set(self.p.usb.boot_line:format(n), 0))
      end
      if before.rail ~= "on" then
        act("rail on", self.hal.write(reg, "enabled"))
        self.hal.sleep_ms(self.p.settle_ms)
      end
      if before.en ~= 1 or not before.en_driven then
        act("en=1", self.hal.gpio_set(line, 1))
      end
    else
      if before.rail == "off" and before.en == 0 and before.en_driven then return end
      -- the regulator has to be enabled to be switched off
      if before.inherited then act("rail adopted", self.hal.write(reg, "enabled")) end
      if before.rail ~= "off" then
        act("rail off", self.hal.write(reg, "disabled"))
        self.hal.sleep_ms(self.p.settle_ms)
      end
      if before.en ~= 0 or not before.en_driven then
        act("en=0", self.hal.gpio_set(line, 0))
      end
    end
  end)
  if not ok then
    return nil, type(perr) == "table" and perr or { errmsg = tostring(perr), exitcode = 2 }
  end

  r.changed = #r.actions > 0
  if r.changed then
    self:event("power: node%d %s -> %s (%s)", n, before.power, want, table.concat(r.actions, ", "))
  end
  if want == "on" and before.rail ~= "on" and r.changed and not self.hal.name:find("dryrun") then
    self:power_on_mark(n)
  end
  if self.hal.name:find("dryrun") then
    r.after = r.changed and want or before.power
  else
    r.after = self:node_status(n, self:latch_state()).power
    if r.after ~= want then
      r.ms = self.hal.now_ms() - t0
      return nil, {
        errmsg = string.format("node%d: wanted %s, reads back %s after %s", n, want, r.after,
          table.concat(r.actions, ", ")),
        exitcode = 2, result = r,
      }
    end
  end
  r.ms = self.hal.now_ms() - t0
  return r
end

-- power-on stamps (metrics: bmcd_node_power_on_seconds), as bmcd: the wall
-- clock and the boot (boot_id:seconds since boot) at the moment a rail is
-- switched on; kept in the state by the next save (no write of their own:
-- the cache, flushed as the rest), removed there when the node is off
local function power_on_keys(n)
  return string.format("node%d_power_on", n), string.format("node%d_power_on_boot", n)
end

-- this boot: boot_id, whole seconds since boot | nil
function ops:boot_clock()
  local id = trim(self.hal.read("/proc/sys/kernel/random/boot_id"))
  local up = tonumber((self.hal.read("/proc/uptime") or ""):match("^%s*([%d.]+)") or "")
  if not (id and id ~= "" and up) then return nil end
  return id, math.floor(up)
end

function ops:power_on_mark(n)
  self.power_on = self.power_on or {}
  local id, up = self:boot_clock()
  self.power_on[n] = { wall = os.time(), boot = id and (id .. ":" .. up) or nil }
end

-- the stamps of node n into the state table t, its power now cur
function ops:power_on_apply(t, n, cur)
  local kw, kb = power_on_keys(n)
  local mark = self.power_on and self.power_on[n]
  if cur == "off" then
    t[kw], t[kb] = nil, nil
  elseif cur == "on" and mark then
    t[kw], t[kb] = tostring(mark.wall), mark.boot
  end
end

-- the stored stamps: { [n] = { wall =, boot_id =, boot_s = } }
function ops:power_on_list()
  local t = state.load_saved(self.hal) or {}
  local list = {}
  for n = 1, self.p.nodes do
    local kw, kb = power_on_keys(n)
    local wall = tonumber(t[kw] or "")
    if wall then
      local id, s = (t[kb] or ""):match("^([%x-]+):(%d+)$")
      list[n] = { wall = wall, boot_id = id, boot_s = tonumber(s or "") }
    end
  end
  return list
end

-- seconds node n is on, from its stamp: the boot clock within the boot it
-- was stamped in, else the wall clock (not below 0) | nil
function ops:power_on_seconds(stamp)
  if not stamp then return nil end
  local id, up = self:boot_clock()
  if id and stamp.boot_id == id and stamp.boot_s and up >= stamp.boot_s then return up - stamp.boot_s end
  return math.max(0, os.time() - stamp.wall)
end

-- en lines in line with the rails, then the power LED on if any node is
-- on, as bmcd does: rail off -> en driven 0, rail on and en 1 -> driven 1.
-- A partial node (rail on, en 0) is left alone, it is reported.
function ops:sync()
  local en, adopted = {}, {}
  local latch = self:latch_state()
  for n = 1, self.p.nodes do
    local s = self:node_status(n, latch)
    -- a rail on by the latch, disabled in the regulator core: enabled
    -- there too (no physical change), so power off works and reads right
    if s.inherited then
      local ok, err = self.hal.write(self.p.regulator:format(n), "enabled")
      if not ok then return nil, err end
      adopted[#adopted + 1] = n
    end
  end
  -- USB boot lines nobody drives (after a BMC boot): released, as bmcd
  -- does on start (v2.5: they read asserted)
  local boot = {}
  for n = 1, self.p.nodes do
    if self:boot_undriven(n) then
      local ok, err = self.hal.gpio_set(self.p.usb.boot_line:format(n), 0)
      if not ok then return nil, err end
      boot[#boot + 1] = n
    end
  end
  for n = 1, self.p.nodes do
    local s = self:node_status(n, latch)
    local want
    if s.rail == "off" and (s.en ~= 0 or not s.en_driven) then
      want = 0
    elseif s.rail == "on" and s.en == 1 and not s.en_driven then
      want = 1
    end
    if want then
      local ok, err = self.hal.gpio_set(self.p.en_line:format(n), want)
      if not ok then return nil, err end
      en[#en + 1] = { node = n, en = want }
    end
  end
  local st = self:status()
  local any = false
  for _, s in ipairs(st.nodes) do
    if s.power == "on" then any = true end
  end
  local r = { power_led = any and "1" or "0", changed = #en > 0 or #adopted > 0 or #boot > 0, en = en,
    adopted = adopted, boot = boot, status = st }
  local p = self:led_path("power")
  if not p then
    r.warning = "no power LED found"
    return r
  end
  if trim(self.hal.read(p)) ~= r.power_led then
    local ok, err = self.hal.write(p, r.power_led)
    if not ok then return nil, err end
    r.changed = true
    r.led_changed = true
  end
  return r
end

-- clean power off of a module that takes en as its power button (RK1):
-- press (en 1 -> 0 -> 1), wait for the link of its switch port to drop,
-- settle, then switch off as power_set does. Without a link at the start
-- there is no sign of the module going off: it waits the whole timeout.
-- opts: press_ms, timeout_ms, settle_ms (defaults from the profile)
function ops:shutdown(n, opts)
  local d = self.p.shutdown
  opts = opts or {}
  local press = opts.press_ms or d.press_ms
  local timeout = opts.timeout_ms or d.timeout_ms
  local settle = opts.settle_ms or d.settle_ms
  local t0 = self.hal.now_ms()
  local before = self:node_status(n, self:latch_state())
  local line = self.p.en_line:format(n)
  local link = self.p.link:format(n)
  local function link_up() return trim(self.hal.read(link)) == "1" end
  local had_link = link_up()
  local r = { node = n, want = "shutdown", before = before.power, actions = {} }
  -- partial (rail on, en held 0) but its link is up: the module runs (an
  -- RK1, en is its power button, eg. after a BMC reset): release en, then
  -- press it as for a node that is on
  local running = before.power == "partial" and had_link
  if before.power ~= "on" and not running then
    -- nothing to press: off already, or partial (en held 0), plain off
    local off, err = self:power_set(n, "off")
    if off then off.want = "shutdown" end
    return off, err
  end
  local ok, err
  if running then
    ok, err = self.hal.gpio_set(line, 1)
    if not ok then return nil, err end
    self.hal.sleep_ms(press)
    r.actions[#r.actions + 1] = "en released (partial, link up)"
  end

  self:event("power: node%d button (en) pressed %dms", n, press)
  ok, err = self.hal.gpio_set(line, 0)
  if not ok then return nil, err end
  self.hal.sleep_ms(press)
  ok, err = self.hal.gpio_set(line, 1)
  if not ok then return nil, err end
  r.actions[#r.actions + 1] = string.format("en pressed %dms", press)

  local tw = self.hal.now_ms()
  local went_off = false
  if self.hal.name:find("dryrun") then
    went_off = true
  else
    if had_link then
      self:note("node%d: waiting for its link to drop (timeout %ds)", n, timeout // 1000)
    else
      self:note("node%d: no link to watch, waiting %ds", n, timeout // 1000)
    end
    while self.hal.now_ms() - tw < timeout do
      if had_link and not link_up() then went_off = true break end
      self.hal.sleep_ms(d.poll_ms)
    end
  end
  local waited = self.hal.now_ms() - tw
  if went_off then
    self:note("node%d: link down after %.1fs", n, waited / 1000)
    r.actions[#r.actions + 1] = string.format("link down after %.1fs", waited / 1000)
    self.hal.sleep_ms(settle)
  elseif had_link then
    r.actions[#r.actions + 1] = string.format("timeout %ds, link still up, forced", timeout // 1000)
    r.forced = true
  else
    r.actions[#r.actions + 1] = string.format("no link to watch, waited %ds", timeout // 1000)
  end

  local off, oerr = self:power_set(n, "off")
  if not off then return nil, oerr end
  for _, a in ipairs(off.actions) do r.actions[#r.actions + 1] = a end
  r.after = off.after
  r.changed = true
  r.ms = self.hal.now_ms() - t0
  return r
end

-- hard reset by power cycling: rail off (as power off), wait, on again (as
-- power on). Only a node whose rail is on (on, partial) is cycled, a node
-- that is off stays off. opts.off_ms: time off (default from the profile)
function ops:reset(n, opts)
  opts = opts or {}
  local off_ms = opts.off_ms or self.p.reset.off_ms
  local t0 = self.hal.now_ms()
  local before = self:node_status(n, self:latch_state())
  if before.rail == "off" then
    return { node = n, want = "reset", before = before.power, after = before.power,
      actions = {}, changed = false, ms = self.hal.now_ms() - t0 }
  end
  if before.rail ~= "on" then
    return nil, { errmsg = string.format("node%d: power %s, not reset", n, before.power), exitcode = 2, kind = "state" }
  end
  local r = { node = n, want = "reset", before = before.power, actions = {}, changed = true }
  local off, err = self:power_set(n, "off")
  if not off then return nil, err end
  for _, a in ipairs(off.actions) do r.actions[#r.actions + 1] = a end
  self:note("node%d: waiting %.1fs before power on", n, off_ms / 1000)
  self.hal.sleep_ms(off_ms)
  r.actions[#r.actions + 1] = string.format("off %.1fs", off_ms / 1000)
  if self.hal.name:find("dryrun") then
    -- nothing was switched off, power_set would see the node on: the steps
    -- of a power on from off
    self.hal.write(self.p.regulator:format(n), "enabled")
    self.hal.sleep_ms(self.p.settle_ms)
    self.hal.gpio_set(self.p.en_line:format(n), 1)
    r.actions[#r.actions + 1] = "rail on"
    r.actions[#r.actions + 1] = "en=1"
    r.after = "on"
  else
    local on, oerr = self:power_set(n, "on")
    if not on then return nil, oerr end
    for _, a in ipairs(on.actions) do r.actions[#r.actions + 1] = a end
    r.after = on.after
  end
  r.ms = self.hal.now_ms() - t0
  return r
end

--- node msd: the node's storage as a block device on the BMC ---

local function has(list, name)
  for _, x in ipairs(list or {}) do if x == name then return true end end
  return false
end

-- "key=value;..." (the storage gadgets' configuration string) -> table
local function kv(str)
  local t = {}
  for part in (str or ""):gmatch("[^;]+") do
    local k, v = part:match("^%s*([%w_]+)=(.*)$")
    if k then t[k] = v end
  end
  return t
end

-- polls fn() until it returns a value or timeout_ms passed
function ops:wait_for(timeout_ms, poll_ms, fn)
  local t0 = self.hal.now_ms()
  while true do
    local v = fn()
    if v then return v end
    if self.hal.now_ms() - t0 >= timeout_ms then return nil end
    self.hal.sleep_ms(poll_ms)
  end
end

local function nonempty(v)
  if v == "" then return nil end
  return v
end

-- "vendor:product" of a USB device dir, nil if it is none
function ops:usb_id(dir)
  local v = trim(self.hal.read(dir .. "/idVendor"))
  local p = trim(self.hal.read(dir .. "/idProduct"))
  if v and p then return v .. ":" .. p end
  return nil
end

-- the string descriptors of a USB device: manufacturer, product, serial,
-- configuration (the current configuration's string), nil if empty
function ops:usb_strings(dir)
  local t = {}
  for _, a in ipairs({ "manufacturer", "product", "serial", "configuration" }) do
    t[a] = nonempty(printable(trim(self.hal.read(dir .. "/" .. a))))
  end
  return t
end

-- "vendor:product" and the name (eg. 2-1.3) of the USB device a block
-- device hangs off
function ops:block_usb_dev(name)
  local d = self.hal.realpath(self.p.block .. "/" .. name)
  while d and d ~= "" and d ~= "/" do
    local id = self:usb_id(d)
    if id then return id, d:match("[^/]+$") end
    d = d:match("^(.*)/[^/]*$")
  end
  return nil
end

function ops:block_usb_id(name)
  return (self:block_usb_dev(name))
end

-- the USB port of node n, as sysfs names the device there (eg. 2-1.3):
-- v2.5, the node on port n of the hub; nil if there is no hub (v2.4: the
-- mux routes one node, its device is the one there) or it is not found
function ops:node_port(n)
  local h = self.p.usb and self.p.usb.hub
  if not h or not n then return nil end
  local base = self.p.usb_devices
  for _, d in ipairs(self.hal.listdir(base)) do
    if not d:find(":") and self:usb_id(base .. "/" .. d) == h.id then return d .. "." .. n end
  end
  return nil
end

-- the USB devices to look at for node n: its hub port (v2.5), all (v2.4)
function ops:usb_candidates(n)
  local base = self.p.usb_devices
  if self.p.usb and self.p.usb.hub then
    local port = self:node_port(n)
    return port and { port } or {}
  end
  local t = {}
  for _, d in ipairs(self.hal.listdir(base)) do
    if not d:find(":") then t[#t + 1] = d end
  end
  return t
end

-- the USB boot device of node n (v2.4: of the node the mux routes, n
-- not needed), waiting for its loader or loaded: its sysfs dir and the
-- usbboot driver
function ops:usbboot_device(n)
  local base = self.p.usb_devices
  for _, d in ipairs(self:usb_candidates(n)) do
    local drv = self:usbboot_driver(base .. "/" .. d)
    if drv then return base .. "/" .. d, drv end
  end
  return nil
end

-- the usbboot driver of a USB device (its sysfs dir), nil if none claims
-- its id; an id several drivers claim (the storage gadgets of RK1 and
-- ORIN share 1d6b:0104, one /init): the driver whose chips know the soc=
-- of the gadget's configuration string, else the first
function ops:usbboot_driver(dir)
  local id = self:usb_id(dir)
  if not id then return nil end
  local found = {}
  for _, drv in ipairs(self.p.usbboot) do
    if has(drv.boot, id) or has(drv.disk, id) then found[#found + 1] = drv end
  end
  if #found > 1 then
    local soc = (kv(self.hal.read(dir .. "/configuration")).soc or ""):gsub("%s+$", ""):upper()
    for _, drv in ipairs(found) do
      if has(drv.named, id) and drv.chips and drv.chips[soc] then return drv end
    end
  end
  return found[1]
end

-- the block devices of a USB boot driver, by the USB ids they hang off,
-- sorted by name: { name, dev, size (bytes), model, id, node_name, bus }
-- bus: usb, sata, nvme, mmc, mtd from a storage gadget (its inquiry revision),
-- else nil
-- node_name: what the node calls it (the gadget's inquiry name, sanitised
-- as the mdev hook does, else the driver's node_name)
-- n: only those on the node's hub port (v2.5)
local BUSES = { usb = true, sata = true, nvme = true, mmc = true, mtd = true }
function ops:usbboot_disks(drv, n)
  local base = self.p.block
  local port = self:node_port(n)
  local list = {}
  for _, b in ipairs(self.hal.listdir(base)) do
    local id, dev = self:block_usb_dev(b)
    if id and has(drv.disk, id) and (not port or dev == port) then
      local sectors = tonumber(trim(self.hal.read(base .. "/" .. b .. "/size")) or "")
      local vendor = self.hal.read(base .. "/" .. b .. "/device/vendor") or ""
      local model = self.hal.read(base .. "/" .. b .. "/device/model") or ""
      local node_name = drv.node_name
      local bus
      if has(drv.named, id) then
        bus = trim(self.hal.read(base .. "/" .. b .. "/device/rev") or "")
        bus = BUSES[bus] and bus or nil
        -- the gadget's name: vendor (8 bytes) + product, padding removed
        model = vendor:gsub("\n$", "") .. model:gsub("\n$", "")
        node_name = nonempty((trim(model) or ""):gsub("[^%w_.-]", "_"))
      end
      list[#list + 1] = { name = b, dev = "/dev/" .. b, size = sectors and sectors * 512, id = id,
        model = nonempty(printable(trim(model))) or nonempty(printable(trim(vendor))), node_name = node_name, bus = bus }
    end
  end
  table.sort(list, function(x, y) return x.name < y.name end)
  return list
end

-- the first of them
function ops:usbboot_disk(drv, n)
  return self:usbboot_disks(drv, n)[1]
end

local function names(list)
  local t = {}
  for i, d in ipairs(list) do t[i] = d.name end
  return table.concat(t, " ")
end

-- how many disks the USB boot device of drv brings, nil if unknown: a
-- storage gadget (drv.named) has one mass storage interface (class 08) per
-- disk, all there when it enumerates (its /init binds the UDC after setting
-- up every LUN): with its interfaces there but none of class 08 it has no
-- disk (a CM4 without eMMC and nothing attached: only the ACM console); one
-- with the UAS function (f_tcm: one interface, each disk a LUN of it) says
-- how many in its configuration string ("ACM+UAS;luns=N;..."); the other
-- loaders bring one disk
function ops:expected_disks(drv, n)
  local base = self.p.usb_devices
  for _, d in ipairs(self:usb_candidates(n)) do
    local id = self:usb_id(base .. "/" .. d)
    if id and has(drv.disk, id) then
      if not has(drv.named, id) then return 1 end
      local n, intfs = 0, 0
      for _, i in ipairs(self.hal.listdir(base .. "/" .. d)) do
        if i:find("^" .. d:gsub("%p", "%%%0") .. ":%d+%.%d+$") then
          intfs = intfs + 1
          if trim(self.hal.read(base .. "/" .. d .. "/" .. i .. "/bInterfaceClass")) == "08" then n = n + 1 end
        end
      end
      if intfs == 0 then return nil end
      local luns = tonumber(kv(self.hal.read(base .. "/" .. d .. "/configuration")).luns or "")
      return luns or n
    end
  end
  return nil
end

-- waits for the disks of drv: all it brings (expected_disks), else the
-- first one, then until the list is unchanged for disk_settle_ms; a storage
-- gadget without disks: {} at once. The count is taken on every poll, not
-- once: right after the load the boot device (eg. the RK1's maskrom, a
-- loader id: one disk) can still be there, the gadget's count comes with
-- the gadget (UAS: its LUNs show up one after the other)
function ops:wait_disks(drv, n)
  local u = self.p.usb
  local timeout = u.disk_timeout_ms
  local want
  local last = self:wait_for(timeout, u.poll_ms, function()
    want = self:expected_disks(drv, n) or want
    local l = self:usbboot_disks(drv, n)
    if want == 0 then return l end
    if #l == 0 then return nil end
    if want and #l < want then return nil end
    return l
  end)
  if not last then
    -- not all of them in time: what is there
    local l = self:usbboot_disks(drv, n)
    return #l > 0 and l or nil
  end
  if want then return last end
  local t0 = self.hal.now_ms()
  local since = t0
  while self.hal.now_ms() - since < (u.disk_settle_ms or 0) and self.hal.now_ms() - t0 < timeout do
    self.hal.sleep_ms(u.poll_ms)
    local now = self:usbboot_disks(drv, n)
    if names(now) ~= names(last) then last, since = now, self.hal.now_ms() end
  end
  return last
end

-- a USB boot image of a type (RK1, CM4, CM5, ORIN) by name (storage-gadget,
-- netgrub): env (eg. BMCLI_CM4_MSG64) if set ("": none), else
-- <dir>/<type>/<name>.usbboot.bin in the first of the image dirs that has
-- it, the storage gadget also by its old name <old dir>/<type>.storage-
-- gadget.usbboot.bin (a warning), else the one in the first dir (for the
-- messages); exists: whether it is there
function ops:usbboot_image(gtype, name, env)
  local bin = os.getenv(env or "")
  if bin then return bin, bin ~= "" and self.hal.exists(bin) end
  local dirs = self.p.gadget_dirs or {}
  local rel = string.format(self.p.image_name or "%s/%s.usbboot.bin", gtype or "?", name)
  for _, d in ipairs(dirs) do
    if self.hal.exists(d .. "/" .. rel) then return d .. "/" .. rel, true end
  end
  if name == "storage-gadget" and self.p.gadget_old_name then
    local old = string.format(self.p.gadget_old_name, gtype or "?")
    for i, d in ipairs(self.p.gadget_old_dirs or dirs) do
      if self.hal.exists(d .. "/" .. old) then
        if self.log then
          self.log:warning("%s/%s: old name, move it to %s/%s", d, old, dirs[i] or dirs[1] or d, rel)
        end
        return d .. "/" .. old, true
      end
    end
  end
  return (dirs[1] or ".") .. "/" .. rel, false
end

-- the storage gadget of a type (RK1, CM4, CM5), see usbboot_image
function ops:gadget(gtype, env)
  return self:usbboot_image(gtype, "storage-gadget", env)
end

-- the kinds of image files, by name: usbboot <name>.usbboot.bin (a USB
-- boot image, see usbboot_image), img <name>.img (a disk image), tar
-- <name>.tar (a rootfs tarball); img and tar also compressed, the
-- compressor's suffix after it (<name>.img.xz), tar also as .tgz, .txz, ...
ops.IMAGE_KINDS = { "img", "tar", "usbboot" }
local COMPRESSORS = { gz = "gzip", xz = "xz", zst = "zstd", zstd = "zstd", bz2 = "bzip2", lz4 = "lz4", lzma = "lzma" }
local TAR_SHORT = { tgz = "gzip", txz = "xz", tzst = "zstd", tbz2 = "bzip2", tbz = "bzip2" }

-- kind, compressor ("" for none) of a file name; nil if it is no image
function ops.image_kind(name)
  -- exactly .usbboot.bin, as usbboot_image looks them up
  if name:find(".%.usbboot%.bin$") then return "usbboot", "" end
  local n = name:lower()
  local short = TAR_SHORT[n:match("%.(%w+)$") or ""]
  if short then return "tar", short end
  local comp = ""
  local base, suffix = n:match("^(.+)%.(%w+)$")
  if base and COMPRESSORS[suffix] then n, comp = base, COMPRESSORS[suffix] end
  if n:find(".%.img$") then return "img", comp end
  if n:find(".%.tar$") then return "tar", comp end
  return nil
end


-- the images below <dir>/<type>/ of the image dirs (gadget_dirs: /mmc,
-- then the image's /opt/bmcli/lib), by type then dir then name; f.sbc,
-- f.kind: only these (nil: all); a usbboot image in a later dir that an
-- earlier one has too is marked shadowed (usbboot_image takes the first)
-- returns { { sbc =, kind =, comp =, size =, path =, name =, shadowed = }, ... };
-- ops.image_list(hal, p, f) the same without an ops object (completion):
-- p a board profile (gadget_dirs, image_types)
function ops.image_list(hal, p, f)
  f = f or {}
  local list = {}
  for _, t in ipairs(p.image_types or {}) do
    if not f.sbc or f.sbc == t then
      local seen = {}
      for _, d in ipairs(p.gadget_dirs or {}) do
        for _, e in ipairs(hal.files(d .. "/" .. t)) do
          local kind, comp = ops.image_kind(e.name)
          if kind and (not f.kind or f.kind == kind) then
            list[#list + 1] = { sbc = t, kind = kind, comp = comp, size = e.size, name = e.name,
              path = d .. "/" .. t .. "/" .. e.name, shadowed = kind == "usbboot" and seen[e.name] or nil }
            seen[e.name] = true
          end
        end
      end
    end
  end
  return list
end

function ops:images(f)
  return ops.image_list(self.hal, self.p, f)
end

-- what node boot can load and completion offers: the images of image list
-- kind usbboot (of a type, all types: sbc nil), by name without
-- .usbboot.bin, sorted, each once
function ops.usbboot_names(hal, p, sbc)
  local seen, names = {}, {}
  for _, x in ipairs(ops.image_list(hal, p, { sbc = sbc, kind = "usbboot" })) do
    local name = x.name:sub(1, -#".usbboot.bin" - 1)
    if not seen[name] then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

-- loads what makes the module a USB storage device; returns a description
-- rpiboot: the boot dir, BMCLI_RPIBOOT_DIR, else the storage gadget of
-- the boot device (id: CM4 0a5c:2711, CM5 0a5c:2712) if its bootfiles.bin
-- is there (linked into a run dir), else the legacy msd firmware (CM4
-- only); and what it loads
function ops:rpiboot_dir(drv, id)
  local dir = os.getenv(drv.env)
  if dir then return dir, "msd firmware loaded" end
  local g = drv.gadgets and drv.gadgets[id] or {}
  local bin, there = self:gadget(g.type, g.env)
  if g.legacy == false and not there then
    error({ errmsg = string.format("%s (%s): no legacy msd firmware, needs its storage gadget: %s missing "
      .. "(make output/turingpi2-alpine.mmc-data.seed.tar.zst)", g.type or "?", id or "?",
      bin ~= "" and bin or g.env .. "=\"\""), exitcode = 2 })
  end
  if there then
    dir = (os.getenv(self.p.run_env or "") or self.p.run_dir) .. "/" .. (g.dir or "rpiboot-msg64")
    local ok, err = self.hal.mkdir_p(dir)
    if not ok then error(err) end
    -- an old link, maybe dangling (exists() follows it): always remove
    self.hal.remove(dir .. "/bootfiles.bin")
    ok, err = self.hal.symlink(bin, dir .. "/bootfiles.bin")
    if not ok then error(err) end
    return dir, "mass-storage-gadget64 loaded"
  end
  return drv.loader, "msd firmware loaded"
end

-- rockusb: BMCLI_RK_LOADER, else the RK1 storage gadget if it is there,
-- else the SPL loader (usbplug)
function ops:rockusb_loader(drv)
  local l = os.getenv(drv.env)
  if l then return l, "usbplug loaded" end
  local bin, there = self:gadget(drv.type, drv.gadget_env)
  if there then return bin, "RK1 storage gadget loaded" end
  return drv.loader, "usbplug loaded"
end

-- the other nodes whose USB boot device is a Rockusb one (maskrom or the
-- usbplug loader): rkdeveloptool talks to one such device at a time
function ops:rockusb_others(n, drv)
  local t = {}
  if not (self.p.usb and self.p.usb.hub) then return t end
  for m = 1, self.p.nodes do
    local d = m ~= n and self:usbboot_device(m)
    if d and has(drv.boot, self:usb_id(d)) then t[#t + 1] = m end
  end
  return t
end

-- whether a storage gadget of a type with one per variant (ORIN) is in
-- one of the image dirs
function ops:gadget_variants(gtype)
  for _, drv in ipairs(self.p.usbboot or {}) do
    if drv.type == gtype and drv.variants then
      for _, v in pairs(drv.variants) do
        for _, d in ipairs(self.p.gadget_dirs or {}) do
          if self.hal.exists(string.format("%s/%s/%s/rcmbootcmd.txt", d, gtype, drv.gadget_name:format(v))) then
            return true
          end
        end
      end
    end
  end
  return false
end

-- tegrarcm: the ORIN storage gadget dir of the variant the RCM id names
-- (<dir>/ORIN/storage-gadget.<variant>.usbboot/, the first of gadget_dirs
-- with its rcmbootcmd.txt; BMCLI_ORIN_GADGET: that dir); dir, description
-- or an error (the node is switched off: off = true)
function ops:tegrarcm_dir(drv, id)
  local what = drv.unsupported and drv.unsupported[id]
  if what then
    error({ errmsg = string.format("%s (%s): not supported, only Jetson Orin NX / Orin Nano (Tegra234)", what, id),
      exitcode = 2, kind = "unsupported", off = true })
  end
  local variant = drv.variants and drv.variants[id]
  if not variant then
    error({ errmsg = string.format("%s: unknown Jetson (RCM id %s)", drv.type, id or "?"), exitcode = 2, off = true })
  end
  local name = string.format(drv.gadget_name, variant)
  local dir = os.getenv(drv.gadget_env or "")
  if not dir then
    for _, d in ipairs(self.p.gadget_dirs or {}) do
      local x = string.format("%s/%s/%s", d, drv.type, name)
      if self.hal.exists(x .. "/rcmbootcmd.txt") then dir = x break end
    end
  end
  if not dir or not self.hal.exists(dir .. "/rcmbootcmd.txt") then
    error({ errmsg = string.format("%s %s (%s): no storage gadget, %s/rcmbootcmd.txt missing "
      .. "(make input/turingpi2-alpine.ORIN.storage-gadget.tar, tar -xf it -C /mmc)", drv.type, variant, id,
      dir or string.format("%s/%s/%s", (self.p.gadget_dirs or { "/mmc" })[1], drv.type, name)),
      exitcode = 2, off = true })
  end
  return dir, string.format("%s storage gadget (%s) loaded", drv.type, variant)
end

-- the type of the module behind a USB boot device (RK1, CM4, CM5, ORIN)
function ops:usbboot_type(drv, dev)
  if drv.gadgets then
    local g = drv.gadgets[dev and self:usb_id(dev) or ""]
    return g and g.type or drv.type
  end
  return drv.type
end

-- a USB boot image (not the storage gadget) for the node's USB boot
-- device: rockusb the file itself, rpiboot a run dir with the file linked
-- as its bootfiles.bin; the loader and what it loads, or an error
function ops:usbboot_image_loader(drv, dev, name)
  local gtype = self:usbboot_type(drv, dev)
  local bin, there = self:usbboot_image(gtype, name)
  if not there then
    error({ errmsg = string.format("%s: no %s image: %s missing (make output/turingpi2-alpine.mmc-data.seed.tar.zst)",
      gtype or "?", name, bin), exitcode = 2 })
  end
  if drv.name ~= "rpiboot" then return bin, name .. " loaded" end
  local dir = (os.getenv(self.p.run_env or "") or self.p.run_dir) .. "/rpiboot-" .. name:gsub("/", "_") .. "." .. gtype
  local ok, err = self.hal.mkdir_p(dir)
  if not ok then error(err) end
  self.hal.remove(dir .. "/bootfiles.bin")
  ok, err = self.hal.symlink(bin, dir .. "/bootfiles.bin")
  if not ok then error(err) end
  return dir, name .. " loaded"
end

-- n, dev: the node and its USB boot device (rpiboot -p <port> on a hub);
-- image: a USB boot image by name (netgrub), else the storage gadget or
-- the msd loader
function ops:usbboot_load(drv, n, dev, image)
  if drv.name == "tegrarcm" then
    if image and image ~= "storage-gadget" then
      error({ errmsg = string.format("%s: only the storage gadget, no %s image (%s)", drv.type, image, drv.name),
        exitcode = 2, kind = "unsupported", off = true })
    end
    local dir, loaded = self:tegrarcm_dir(drv, dev and self:usb_id(dev))
    -- the node's device by its port (sysfs name: on a hub the node's port,
    -- v2.4 the one the mux routes), several Jetsons may wait
    local argv = { "timeout", tostring(drv.timeout_s), drv.tool, "-C", dir }
    local port = dev and dev:match("[^/]+$")
    if port then
      argv[#argv + 1] = "-p"
      argv[#argv + 1] = port
    end
    local rc, out = self.hal.exec(argv)
    if rc ~= 0 then
      error({ errmsg = drv.tool .. ": " .. (out or ""):gsub("%s+$", ""):gsub(".*\n", ""), exitcode = 2, off = true })
    end
    return loaded
  end
  local loader, loaded = os.getenv(drv.env) or drv.loader, nil
  if image then
    loader, loaded = self:usbboot_image_loader(drv, dev, image)
  elseif drv.name == "rpiboot" then
    loader, loaded = self:rpiboot_dir(drv, dev and self:usb_id(dev))
  elseif drv.name == "rockusb" then
    loader, loaded = self:rockusb_loader(drv)
  end
  if not self.hal.exists(loader) then
    error({ errmsg = drv.name .. ": " .. loader .. " missing", exitcode = 2 })
  end
  if drv.name == "rockusb" then
    local rc, out = self.hal.exec({ drv.tool, "ld" })
    local _, count = (rc == 0 and out or ""):gsub("DevNo=", "")
    if count > 1 then
      local others = self:rockusb_others(n, drv)
      local hint = #others > 0 and string.format(": bmcli node msd stop %s", table.concat(others, ","))
        or ""
      error({ errmsg = string.format("node%d: %d Rockusb devices, %s loads one at a time (another RK1 in "
        .. "maskrom or msd with the usbplug loader)%s", n or 0, count, drv.tool, hint), exitcode = 2, kind = "busy" })
    end
    if rc == 0 and out:find("Maskrom") then
      local drc, dout = self.hal.exec({ drv.tool, "db", loader })
      if drc ~= 0 then
        error({ errmsg = drv.tool .. " db: " .. dout:gsub("%s+$", ""), exitcode = 2 })
      end
      return loaded
    end
    return nil
  elseif drv.name == "rpiboot" then
    local argv = { "timeout", tostring(drv.timeout_s), drv.tool, "-d", loader }
    -- on a hub only the node's port (several CM4 may wait for rpiboot)
    local port = self:node_port(n)
    if port and dev and dev:match("[^/]+$") == port then
      argv[#argv + 1] = "-p"
      argv[#argv + 1] = port
    end
    local rc, out = self.hal.exec(argv)
    if rc ~= 0 then
      error({ errmsg = drv.tool .. ": " .. out:gsub("%s+$", ""):gsub(".*\n", ""), exitcode = 2 })
    end
    return loaded
  end
end

-- USB routing of the nodes, read from the lines. v2.4: one node at a
-- time through the mux, to the BMC or the USB-A port; v2.5: all nodes on
-- the hub, the hub to the BMC or the USB-C port, node 1 to the hub or its
-- USB-A port:
-- { to = "bmc"|"usb-a"|"usb-c", node = n|nil (mux selection),
--   hub = name|nil (v2.5, eg. "2-1"), node1 = "hub"|"usb-a"|nil (v2.5),
--   port_power (v2.4), nodes = { [n] = { device = 0|1|nil, boot = 0|1|nil } } }
-- | nil, err
function ops:usb_routing()
  local u = self.p.usb
  if not u then
    return nil, { errmsg = "USB routing: not supported on " .. self.p.model .. " yet", exitcode = 2, kind = "unsupported" }
  end
  local r = { nodes = {} }
  -- every line on the route's chip in one read
  local chip, lines = u.route.chip, { u.route.line }
  local function add(t)
    if t and t.chip == chip then
      for _, l in ipairs(t.lines) do lines[#lines + 1] = l end
    end
  end
  add(u.mux)
  add(u.node1_source)
  local v, err = self.hal.gpio_get_lines(chip, lines)
  if not v then return nil, err end
  r.to = v[u.route.line] == u.route.bmc and "bmc" or (u.route.alt or "usb-a")
  if u.mux then
    for n, want in ipairs(u.mux.nodes) do
      local match = true
      for i, l in ipairs(u.mux.lines) do
        if v[l] ~= want[i] then match = false break end
      end
      if match then r.node = n break end
    end
  end
  if u.node1_source then
    local hub = true
    for i, l in ipairs(u.node1_source.lines) do
      if v[l] ~= u.node1_source.hub[i] then hub = false end
    end
    r.node1 = hub and "hub" or "usb-a"
  end
  if u.hub then r.hub = (self:node_port(1) or ""):match("^(.*)%.%d+$") end
  if u.port_power then r.port_power = trim(self.hal.read(u.port_power)) end
  for n = 1, self.p.nodes do
    r.nodes[n] = {
      device = u.device_line and self.hal.gpio_get(u.device_line:format(n)) or nil,
      boot = self.hal.gpio_get(u.boot_line:format(n)),
    }
  end
  return r
end

-- the nodes in msd, read from the hardware: the USB routed to the BMC,
-- the node selected in the mux (v2.4) resp. on its hub port, node 1 not
-- switched to its USB-A port (v2.5), its USB boot device present;
-- returns { [n] = { node, driver, drv, dev, id, usb (strings),
--   disks = { ... }, disk = disks[1], routing } }, routing
function ops:msd_all()
  local t = {}
  local routing = self:usb_routing()
  if not routing or routing.to ~= "bmc" then return t, routing end
  local cand = {}
  if self.p.usb.hub then
    local src = self.p.usb.node1_source
    for n = 1, self.p.nodes do
      if not (src and n == src.node and routing.node1 ~= "hub") then cand[#cand + 1] = n end
    end
  elseif routing.node then
    cand[1] = routing.node
  end
  for _, n in ipairs(cand) do
    local dev, drv = self:usbboot_device(n)
    if dev then
      local disks = self:usbboot_disks(drv, n)
      t[n] = { node = n, driver = drv.name, drv = drv, dev = dev, id = self:usb_id(dev),
        usb = self:usb_strings(dev), disks = disks, disk = disks[1], routing = routing }
    end
  end
  return t, routing
end

-- msd of node n (nil: the first node in msd), routing
function ops:msd_status(n)
  local t, routing = self:msd_all()
  if n then return t[n], routing end
  for m = 1, self.p.nodes do
    if t[m] then return t[m], routing end
  end
  return nil, routing
end

-- the lines that link node n's USB to the BMC (node device, BMC host):
-- the switch to the BMC (v2.5: the hub's upstream, all nodes), USB-A port
-- power off (v2.4), the mux to n (v2.4), node 1 from its USB-A port to the
-- hub (v2.5, n = 1); step(desc, ok, err) raises on an error
function ops:route_bmc_lines(n, step)
  local u = self.p.usb
  step(nil, self.hal.gpio_set_lines(u.route.chip, { { u.route.line, u.route.bmc } }))
  if u.port_power then
    step("usb to bmc", self.hal.write(u.port_power, "disabled"))
  else
    step("usb to bmc", true)
  end
  if u.mux then
    local mux = {}
    for i, l in ipairs(u.mux.lines) do mux[i] = { l, u.mux.nodes[n][i] } end
    step(string.format("usb mux node%d", n), self.hal.gpio_set_lines(u.mux.chip, mux))
  end
  local src = u.node1_source
  if src and src.node == n then
    local t = {}
    for i, l in ipairs(src.lines) do t[i] = { l, src.hub[i] } end
    step(string.format("node%d usb to the hub", n), self.hal.gpio_set_lines(src.chip, t))
  end
end

local function usb_unsupported(self, what)
  return nil, { errmsg = string.format("%s: not available on %s%s", what, self.p.model,
    self.p.usb and " yet" or ""), exitcode = 2, kind = "unsupported" }
end

-- node n's USB to the BMC, the node as USB device (its running OS can offer
-- a gadget: network, serial, storage), the BMC as host; power and boot pin
-- untouched. v2.4: the mux to n, every node's role device (one link at a
-- time: refused while another node is in msd); v2.5: the hub to the BMC,
-- which moves all four nodes. Returns { node, changed, actions, hub } |
-- nil, err
function ops:usb_route(n, target)
  local u = self.p.usb
  if not u or target ~= "bmc" then return usb_unsupported(self, "usb route " .. tostring(target)) end
  local all, routing = self:msd_all()
  if not routing then return nil, { errmsg = "USB routing: cannot read the lines", exitcode = 2 } end
  local other, oerr = self:msd_other(n, all)
  if other then return nil, oerr end
  local r = { node = n, actions = {}, hub = u.hub and true or nil }
  -- what is already as wanted
  local done = routing.to == "bmc"
  if u.port_power then done = done and routing.port_power == "disabled" end
  if u.mux then done = done and routing.node == n end
  if u.node1_source and u.node1_source.node == n then done = done and routing.node1 == "hub" end
  local roles = {}
  if u.device_line then
    for m = 1, self.p.nodes do
      if routing.nodes[m].device ~= 1 then roles[#roles + 1] = { u.device_line:format(m), 1 } end
    end
  end
  if done and #roles == 0 then return r end
  local ok, perr = pcall(function()
    local function step(desc, sok, serr)
      if not sok then error(serr) end
      if desc then r.actions[#r.actions + 1] = desc end
    end
    self:route_bmc_lines(n, step)
    if #roles > 0 then step("role device", self.hal.gpio_set_lines(nil, roles)) end
  end)
  if not ok then
    return nil, type(perr) == "table" and perr or { errmsg = tostring(perr), exitcode = 2 }
  end
  self:event("usb: node%d to the BMC (%s)", n, table.concat(r.actions, ", "))
  r.changed = true
  return r
end

-- the block devices of "disks" (and their partitions) mounted on the BMC
function ops:mounted(disks)
  local t = {}
  local m = self.hal.read("/proc/mounts") or ""
  for _, d in ipairs(disks or {}) do
    for line in m:gmatch("[^\n]+") do
      local dev, dir = line:match("^(%S+)%s+(%S+)")
      if dev and (dev == d.dev or dev:match("^" .. d.dev:gsub("%p", "%%%0") .. "%d+$")) then
        t[#t + 1] = dev .. " on " .. dir
      end
    end
  end
  return t
end

-- v2.4: node n's USB link released: the mux off (no node has a link), the
-- USB-A port power off; only if n is the node in the mux. The node stays
-- as it is: a node in msd keeps running (its storage gadget, eg. as a
-- witness on its serial console) without USB; refused while one of its
-- disks is mounted on the BMC. v2.5: not available (the hub keeps every
-- node). Returns { node, changed, actions, msd, other = m (another node is
-- routed) }
function ops:usb_release(n)
  local u = self.p.usb
  if not (u and u.mux and u.mux.release) then return usb_unsupported(self, "usb release") end
  local all, routing = self:msd_all()
  if not routing then return nil, { errmsg = "USB routing: cannot read the lines", exitcode = 2 } end
  local r = { node = n, actions = {} }
  if all[n] then
    local busy = self:mounted(all[n].disks)
    if #busy > 0 then
      return nil, { errmsg = string.format("node%d: %s mounted on the BMC, unmount first",
        n, table.concat(busy, ", ")), exitcode = 2, kind = "busy" }
    end
    r.msd = true
  end
  if routing.node ~= n then
    r.other = routing.node
    return r
  end
  local lines = {}
  for i, v in pairs(u.mux.release) do lines[#lines + 1] = { u.mux.lines[i], v } end
  local ok, e = self.hal.gpio_set_lines(u.mux.chip, lines)
  if not ok then return nil, e end
  r.actions[#r.actions + 1] = "mux off"
  if u.port_power and routing.port_power ~= "disabled" then
    ok, e = self.hal.write(u.port_power, "disabled")
    if not ok then return nil, e end
    r.actions[#r.actions + 1] = "port power off"
  end
  if r.msd then
    if not self.hal.name:find("dryrun") then self:msd_mark(n, false) end
    r.actions[#r.actions + 1] = "msd left, node stays on"
  end
  self:event("usb: node%d released (%s)", n, table.concat(r.actions, ", "))
  r.changed = true
  return r
end

-- node n into USB boot towards the BMC, up to its USB boot device: off,
-- USB to the BMC with the boot pin, before_on(), on, the boot pin held
-- until the device is there. Returns drv, usbdev, t_on (power on, ms);
-- nothing in a dry run; errors are raised (tables, as step does)
function ops:usbboot_start(n, step, before_on)
  local u = self.p.usb
  local dry = self.hal.name:find("dryrun")
  local off, oerr = self:power_set(n, "off")
  step(off and off.changed and "power off" or nil, off, oerr)
  self:route_bmc_lines(n, step)
  -- v2.4: every node a device, only node n with the boot pin (one goes
  -- through the mux); on a hub only node n, the others may be in msd
  local lines = {}
  for m = 1, self.p.nodes do
    if u.mux or m == n then
      if u.device_line then lines[#lines + 1] = { u.device_line:format(m), 1 } end
      lines[#lines + 1] = { u.boot_line:format(m), m == n and 1 or 0 }
    end
  end
  step("usb boot", self.hal.gpio_set_lines(nil, lines))
  self:event("usb: node%d to the BMC, boot pin set", n)
  -- switched off just now: the rails discharge, so the power on is a
  -- cold boot that reads the boot pin; a node that was off needs no wait
  if off and off.changed then self.hal.sleep_ms(u.settle_ms) end
  if before_on then before_on() end
  local on, onerr = self:power_set(n, "on")
  step("power on", on, onerr)
  local t_on = self.hal.now_ms()
  if dry then
    self.hal.sleep_ms(u.boot_hold_ms)
    step(nil, self.hal.gpio_set_lines(nil, { { u.boot_line:format(n), 0 } }))
    return nil
  end

  -- the boot pin stays set until the USB boot device is there: the boot
  -- ROM has read it then (released as well when it never comes)
  local drv
  self:note("node%d: waiting for its USB boot device (timeout %ds)", n, u.enum_timeout_ms // 1000)
  local usbdev = self:wait_for(u.enum_timeout_ms, u.poll_ms, function()
    local d, dr = self:usbboot_device(n)
    drv = dr
    return d
  end)
  step(nil, self.hal.gpio_set_lines(nil, { { u.boot_line:format(n), 0 } }))
  self:event("usb: node%d boot pin released", n)
  if not usbdev then
    error({ errmsg = string.format("node%d: no USB boot device (%s) after %ds, "
      .. "the node is left on in USB boot: bmcli node msd stop %d", n,
      table.concat(self.p.image_types or { "RK1", "CM4", "CM5" }, ", "), u.enum_timeout_ms // 1000, n), exitcode = 2,
      gone = "module" })
  end
  self:event("usbboot: node%d %s %s after %.1fs, loading", n, drv.name, self:usb_id(usbdev) or "?",
    (self.hal.now_ms() - t_on) / 1000)
  return drv, usbdev, t_on
end

-- node n boots a USB boot image from RAM (name: eg. netgrub,
-- <dir>/<type>/netgrub.usbboot.bin; the storage gadget too, without msd's
-- bookkeeping, v2.4 releases its USB link): as msd up to the
-- load, then the node's USB is released (v2.4: the mux off), the node
-- stays on and runs it. sbc (RK1, CM4, CM5, ORIN): the image of that type, the
-- node has to present it; nil: the type of the USB boot device the node
-- presents. v2.4: refused while another node is in msd, a node in msd is
-- stopped first (refused while one of its disks is mounted)
function ops:boot(n, name, sbc)
  local u = self.p.usb
  if not u then
    return nil, { errmsg = "boot: not supported on " .. self.p.model .. " yet", exitcode = 2 }
  end
  local dry = self.hal.name:find("dryrun")
  local t0 = self.hal.now_ms()
  local r = { node = n, image = name, actions = {} }
  -- a name in the SBC dir, maybe below it (sub/name), never out of it:
  -- it becomes part of file and run dir names
  if type(name) ~= "string" or not name:find("^[%w][%w._+/-]*$") or name:find("//")
    or name:find("/$") or name:find("%.%.") then
    return nil, { errmsg = string.format("boot: invalid image name '%s'", tostring(name)), exitcode = 1 }
  end
  local all = self:msd_all()
  local other, oerr = self:msd_other(n, all)
  if other then return nil, oerr end
  if all[n] then
    local busy = self:mounted(all[n].disks)
    if #busy > 0 then
      return nil, { errmsg = string.format("node%d: in msd, %s mounted on the BMC, unmount first",
        n, table.concat(busy, ", ")), exitcode = 2 }
    end
  end
  -- before anything is switched: the image of the type given, else of at
  -- least one type, is there
  local any
  for _, t in ipairs(self.p.image_types or { "RK1", "CM4", "CM5" }) do
    if not sbc or sbc == t then
      local _, there = self:usbboot_image(t, name)
      any = any or there or (name == "storage-gadget" and self:gadget_variants(t))
    end
  end
  if not any then
    local names = ops.usbboot_names(self.hal, self.p, sbc)
    return nil, { errmsg = string.format("boot %s: no %s image (%s), %s; make output/turingpi2-alpine.mmc-data.seed.tar.zst",
      name, name, select(1, self:usbboot_image(sbc or "<type>", name)),
      #names > 0 and ("there: " .. table.concat(names, ", ")) or "none there"), exitcode = 2 }
  end
  if not dry then self:msd_mark(n, true) end
  local function step(desc, ok, err)
    if not ok then error(err) end
    if desc then r.actions[#r.actions + 1] = desc end
  end
  local ok, perr = pcall(function()
    local drv, usbdev, t_on = self:usbboot_start(n, step)
    if not drv then return end
    r.driver, r.type = drv.name, self:usbboot_type(drv, usbdev)
    if sbc and r.type ~= sbc then
      error({ errmsg = string.format("node%d presents a %s (%s), not a %s: not booting the %s image of a %s",
        n, r.type or "?", drv.name, sbc, sbc, sbc), exitcode = 2, off = true })
    end
    local loaded = self:usbboot_load(drv, n, usbdev, name)
    if loaded then r.actions[#r.actions + 1] = loaded end
    self:event("usbboot: node%d %s loaded, %.1f seconds", n, name, (self.hal.now_ms() - t_on) / 1000)
  end)
  if not dry then self:msd_mark(n, false) end
  if not ok then
    -- the image of its type missing, another type than given: the node is
    -- off again
    if type(perr) == "table" and (perr.off or (perr.errmsg and perr.errmsg:find("image: .* missing"))) then
      if self:power_set(n, "off") and perr.off and not dry then perr.errmsg = perr.errmsg .. ", node switched off" end
    end
    return nil, type(perr) == "table" and perr or { errmsg = tostring(perr), exitcode = 2 }
  end
  if u.mux and u.mux.release and not dry then
    local rr, re = self:usb_release(n)
    if not rr then return nil, re end
    if rr.changed then r.actions[#r.actions + 1] = "usb released" end
  end
  r.ms = self.hal.now_ms() - t0
  return r
end

-- node n into USB boot towards the BMC, its storage as block devices on
-- the BMC (/dev/sdX, linked as /dev/nodeN/<name> by the mdev hook).
-- RK1 (maskrom: RK1 storage gadget or usbplug, rockusb) and CM4 (rpiboot:
-- storage gadget or msd firmware). v2.4: one node at a time (USB mux);
-- v2.5: each node on its hub port, several at once (not tested on
-- hardware yet).
function ops:msd(n)
  local u = self.p.usb
  if not u then
    return nil, { errmsg = "msd: not supported on " .. self.p.model .. " yet", exitcode = 2, kind = "unsupported" }
  end
  local dry = self.hal.name:find("dryrun")
  local t0 = self.hal.now_ms()
  local r = { node = n, actions = {} }
  -- v2.4: one node at a time (the mux); the same node again: only what
  -- is missing
  local all = self:msd_all()
  local cur = all[n]
  local other, oerr = self:msd_other(n, all)
  if other then return nil, oerr end
  -- claimed before anything is switched: a second msd (another shell) sees
  -- it while this node is not on USB yet
  if not dry then self:msd_mark(n, true) end
  if cur then
    r.already, r.driver = true, cur.driver
    if #cur.disks == 0 then self:note("node%d: already in msd, waiting for its disks", n) end
    r.disks = #cur.disks > 0 and cur.disks or (self:wait_disks(cur.drv, n) or {})
    r.disk = r.disks[1]
    r.actions[#r.actions + 1] = "already in msd"
  end
  local restore_delay
  local function step(desc, ok, err)
    if not ok then error(err) end
    if desc then r.actions[#r.actions + 1] = desc end
  end

  local ok, perr = pcall(function()
    if r.already then return end
    -- usb-storage scans a new device after delay_use seconds (default 1):
    -- the gadgets have their LUNs ready when they enumerate
    local drv, usbdev, t_on = self:usbboot_start(n, step, function()
      if dry then return end
      local du = trim(self.hal.read(u.delay_use or "") or "")
      if du and du ~= "0" and self.hal.write(u.delay_use, "0") then restore_delay = du end
    end)
    if not drv then return end
    r.driver = drv.name
    local loaded = self:usbboot_load(drv, n, usbdev)
    if loaded then r.actions[#r.actions + 1] = loaded end
    self:note("node%d: waiting for its disks (timeout %ds)", n, u.disk_timeout_ms // 1000)
    local disks = self:wait_disks(drv, n)
    if not disks then
      error({ errmsg = string.format("node%d: no block device on %s after %ds (%s)",
        n, table.concat(drv.disk, ", "), u.disk_timeout_ms // 1000, drv.name),
        exitcode = 2, gone = "disks", off = drv.off_on_fail })
    end
    r.disks, r.disk = disks, disks[1]
    -- what came up: a storage gadget's kernel, else the loader itself
    -- (usbplug, msd firmware); since power on
    local what = loaded and loaded:gsub(" loaded$", "") or drv.name
    if what:find("gadget") then what = "kernel" end
    self:event("usbboot: node%d %s up, %.1f seconds, %d disk%s", n, what, (self.hal.now_ms() - t_on) / 1000,
      #disks, #disks == 1 and "" or "s")
    self:wait_links(n, disks)
  end)
  if restore_delay then self.hal.write(u.delay_use, restore_delay) end
  if not ok then
    -- nothing in the slot (no USB boot device) or no disks: what the
    -- state still says about it is stale (as inventory refresh does)
    if type(perr) == "table" and perr.gone and not dry then
      perr.forgot = self:inventory_forget(n, perr.gone == "disks" and { "disks" } or nil)
    end
    -- a module that must not run on (ORIN: it would boot its own OS from
    -- its flash, mounting the disks): off, the boot pin released
    if type(perr) == "table" and perr.off and not dry then
      if self:msd_stop(n) then perr.errmsg = perr.errmsg .. ", node switched off" end
    end
    return nil, type(perr) == "table" and perr or { errmsg = tostring(perr), exitcode = 2 }
  end

  -- the module read as inventory refresh does, stored in the state; a
  -- node already in msd: no rkdeveloptool (it unbinds the disk, which may
  -- be in use), chip and flash stay as stored
  if not dry then
    local m = self:msd_status(n)
    if m then
      local inv = self:inventory_read(n, m, { no_unbind = r.already })
      if inv.rebound then
        -- the disk went and came back: its name may have changed
        r.disks, r.disk = m.disks, m.disks[1]
        self:wait_links(n, m.disks)
      end
      local saved, serr = self:inventory_store(n, inv)
      r.inventory = inv
      r.inventory_flush_error = saved and saved.flush_err or (not saved and serr) or nil
    end
  end

  r.ms = self.hal.now_ms() - t0
  return r
end

-- the mdev hook links each disk as /dev/nodeN/<name>, a moment after the
-- disk (it takes the node from the run file or the hub port): waits for
-- those links, if the hook is there
function ops:wait_links(n, disks)
  local u = self.p.usb
  if not (u.link_hook and self.hal.exists(u.link_hook)) then return end
  self:note("node%d: waiting for the /dev/node%d links", n, n)
  self:wait_for(u.link_timeout_ms or 3000, u.poll_ms, function()
    for _, d in ipairs(disks) do
      if d.node_name and not self.hal.exists(string.format("/dev/node%d/%s", n, d.node_name)) then return nil end
    end
    return true
  end)
end

-- another node in msd or starting it, nil if none: the v2.4 USB mux routes
-- one node at a time to the BMC (usb.msd_max = 1). In msd: its USB boot
-- device is there (all, msd_all()); starting: the run file names it and
-- it is on (msd start claims it before switching; a node switched off
-- without "msd stop" left a stale entry, ignored)
function ops:msd_other(n, all)
  local u = self.p.usb
  if (u.msd_max or 1) > 1 then return nil end
  local m
  for x = 1, self.p.nodes do
    if all and all[x] and x ~= n then m = x break end
  end
  if not m then
    m = tonumber((trim(self.hal.read(self:msd_file()) or "") or ""):match("^node(%d+)$") or "")
    if m and (m == n or self:node_status(m).power ~= "on") then m = nil end
  end
  if not m or m == n then return nil end
  return m, { errmsg = string.format("node%d is in msd; %s routes one node at a time to the BMC "
    .. "(USB mux): bmcli node msd stop %d", m, self.p.model, m), exitcode = 2, kind = "busy" }
end

-- v2.4 (one node, USB mux): the run file of the node in msd, "nodeN" or
-- empty, for the mdev hook, which then needs no "bmcli node" per disk event
-- (0.5 s each on the BMC), and for msd_other (a start in progress). Best
-- effort, the hook falls back to "bmcli node". v2.5 needs none: the hook
-- takes the node from the hub port the disk hangs off.
function ops:msd_file()
  return (os.getenv(self.p.run_env or "") or self.p.run_dir) .. "/msd"
end

-- n in msd (on = true) or no more; v2.4 only
function ops:msd_mark(n, on)
  if self.p.usb and self.p.usb.hub then return end
  local f = self:msd_file()
  if not self.hal.mkdir_p(f:match("^(.*)/[^/]*$")) then return end
  if on then
    self.hal.write(f, string.format("node%d", n))
  elseif trim(self.hal.read(f) or "") == string.format("node%d", n) then
    self.hal.write(f, "")
  end
end

-- back from msd: node off, USB boot pin released
function ops:msd_stop(n)
  local u = self.p.usb
  if not u then
    return nil, { errmsg = "msd: not supported on " .. self.p.model .. " yet", exitcode = 2, kind = "unsupported" }
  end
  local r = { node = n, actions = {} }
  local off, oerr = self:power_set(n, "off")
  if not off then return nil, oerr end
  if off.changed then r.actions[#r.actions + 1] = "power off" end
  local ok, gerr = self.hal.gpio_set_lines(nil, { { u.boot_line:format(n), 0 } })
  if not ok then return nil, gerr end
  if not self.hal.name:find("dryrun") then self:msd_mark(n, false) end
  if off.changed then self:event("usb: node%d out of msd, boot pin released", n) end
  return r
end

-- state of the board as it is now, as a state file table
function ops:current_state()
  local st = self:status()
  local t = { board = self.p.name }
  local skipped = {}
  for _, s in ipairs(st.nodes) do
    if s.power == "on" or s.power == "off" then
      t[string.format("node%d_power", s.node)] = s.power
    else
      skipped[#skipped + 1] = string.format("node%d (%s)", s.node, s.power)
    end
  end
  return t, skipped
end

-- nodes == nil: snapshot of the whole board ("board save")
-- nodes == { n, ... }: merge only these nodes into the saved state (autosave
-- after a change), so a single command after a cold boot does not overwrite
-- the desired state of the other nodes before "board restore" ran
-- written to the cache, flushed to the persistent file if due (opts.force:
-- always); see state.lua
function ops:save(nodes, opts)
  local t, skipped = self:current_state()
  if nodes then
    local merged = state.load_saved(self.hal) or {}
    merged.board = t.board
    for _, n in ipairs(nodes) do
      local k = string.format("node%d_power", n)
      merged[k] = t[k] or merged[k]
      self:power_on_apply(merged, n, t[k])
    end
    t = merged
  else
    -- a snapshot of the power state; other keys (inventory) are kept, so
    -- is the saved power of a node in an undefined state (skipped)
    local old = state.load_saved(self.hal)
    for k, v in pairs(old or {}) do
      if k ~= "board" and (not k:find("^node%d+_power$") or t[k] == nil) then t[k] = v end
    end
    for n = 1, self.p.nodes do self:power_on_apply(t, n, t[string.format("node%d_power", n)]) end
  end
  local r, err = state.save(self.hal, t, nil, opts)
  if not r then return nil, err end
  r.skipped, r.state = skipped, t
  return r
end

-- applies the saved state (or the image default); no state file: no change
-- opts.stagger: ms to wait before each further node that gets switched on
function ops:restore(opts)
  opts = opts or {}
  local t, src = state.load(self.hal)
  if t == nil and src ~= nil then return nil, src end -- parse error
  local r = { source = src, results = {} }
  if not t then
    return r
  end
  if t.board and t.board ~= self.p.name then
    r.warning = "state was saved on board " .. t.board .. ", this is " .. self.p.name
  end
  local switched_on = 0
  for n = 1, self.p.nodes do
    local want = t[string.format("node%d_power", n)]
    if want == "on" or want == "off" then
      if want == "on" and switched_on > 0 and opts.stagger and opts.stagger > 0 then
        local cur = self:node_status(n).power
        if cur ~= "on" then
          self:note("node%d: waiting %dms before switching it on (stagger)", n, opts.stagger)
          self.hal.sleep_ms(opts.stagger)
        end
      end
      local res, err = self:power_set(n, want)
      if not res then return nil, err end
      if want == "on" and res.changed then switched_on = switched_on + 1 end
      r.results[#r.results + 1] = res
    elseif want ~= nil then
      return nil, { errmsg = string.format("%s: node%d_power=%s, expected on|off", src, n, want), exitcode = 2 }
    end
  end
  return r
end

--- node inventory: what is in a slot, read while it is in msd ---

-- Raspberry Pi revision code (new style): type, RAM; a CM5 Lite is a CM5
-- here (the model line names it)
local RPI_TYPES = { [0x11] = "Pi 4B", [0x13] = "Pi 400", [0x14] = "CM4", [0x15] = "CM4S", [0x17] = "Pi 5",
  [0x18] = "CM5", [0x19] = "Pi 500", [0x1a] = "CM5" }
local RPI_CHIPS = { [0] = "BCM2835", "BCM2836", "BCM2837", "BCM2711", "BCM2712" }
-- a disk size (bytes) for people and the inventory, base 1024 with IEC
-- units: GiB with one decimal, below 0.9 GiB whole MiB (0.1 GiB steps say
-- little there, eg. a QSPI flash: 64MiB); sep between number and unit
function ops.disk_size(bytes, sep)
  sep = sep or ""
  if bytes < 0.9 * 2 ^ 30 then return string.format("%d%sMiB", math.floor(bytes / 2 ^ 20 + 0.5), sep) end
  return string.format("%.1f%sGiB", bytes / 2 ^ 30, sep)
end

local RPI_RAM = { [0] = "256MiB", "512MiB", "1GiB", "2GiB", "4GiB", "8GiB", "16GiB" }
function ops.rpi_revision(rev)
  local r = tonumber(rev or "", 16)
  if not r or (r >> 23) & 1 == 0 then return nil end
  local ty = (r >> 4) & 0xff
  return { type = RPI_TYPES[ty] or string.format("type 0x%02x", ty), ram = RPI_RAM[(r >> 20) & 7],
    chip = RPI_CHIPS[(r >> 12) & 0xf], revision = "1." .. (r & 0xf) }
end

-- "a=b;c=d" -> { a = "b", c = "d" }
-- RK1: chip and flash by rkdeveloptool, the kernel driver unbound meanwhile
-- (it holds the interface), bound again after; returns info, err
function ops:rockusb_info(drv, usbdev)
  local base = usbdev:match("[^/]+$")
  local intfs = {}
  for _, e in ipairs(self.hal.listdir(drv.driver_dir)) do
    if e:sub(1, #base + 1) == base .. ":" then intfs[#intfs + 1] = e end
  end
  for _, i in ipairs(intfs) do
    local ok, err = self.hal.write(drv.driver_dir .. "/unbind", i)
    if not ok then return nil, err end
  end
  local info = {}
  local rc, out = self.hal.exec({ drv.tool, "rci" })
  local chip = rc == 0 and out:match("Chip Info:%s*(%x%x %x%x %x%x %x%x)")
  local known = chip and drv.chips and drv.chips[chip:upper()]
  if known then
    info.chip, info.type = known.chip, known.type
  elseif chip then
    info.chip = chip
  end
  rc, out = self.hal.exec({ drv.tool, "rfi" })
  if rc == 0 then
    local maker, mb = out:match("Manufacturer:%s*([^,\n]+)"), out:match("Flash Size:%s*(%d+)%s*MB")
    -- rkdeveloptool's MB: 2^20 bytes (sectors * 512 / 2^20)
    if mb then info.flash = string.format("eMMC %s %d MiB", maker or "?", tonumber(mb)) end
  end
  for _, i in ipairs(intfs) do self.hal.write(drv.driver_dir .. "/bind", i) end
  if #intfs == 0 then info.warning = "no " .. drv.name .. " interface to unbind" end
  return info
end

-- RAM size from MemTotal (kB): the power of two in GiB above it (the
-- kernel keeps some), below 1 GiB in MiB; nil unless digits up to 2^40 kB:
-- the value is the node's (its gadget's configuration string), and
-- "mem=1e30" wrapped gb to 0 below, an endless loop under the board lock
-- (security audit run-2)
function ops.ram_of_kb(kb)
  kb = tostring(kb or "")
  kb = kb:find("^%d+$") and #kb <= 13 and tonumber(kb) or nil
  if not kb or kb <= 0 or kb > (1 << 40) then return nil end
  local mb = kb / 1024
  if mb < 1024 then return string.format("%dMiB", math.floor(mb)) end
  local gb = 1
  while gb * 1024 < mb do gb = gb * 2 end
  return string.format("%dGiB", gb)
end

local INV_KEYS = { "type", "model", "ram", "serial", "mac", "chip", "flash", "revision", "disks", "inventory" }

-- "e45f01e5edaa" (the storage gadgets' configuration string) -> "e4:5f:01:e5:ed:aa"
function ops.mac_of(hex)
  hex = (hex or ""):lower()
  if not hex:match("^%x+$") or #hex ~= 12 or hex == "000000000000" then return nil end
  return (hex:gsub("(%x%x)", "%1:"):sub(1, 17))
end
ops.INV_KEYS = INV_KEYS

-- collects what is in slot n: boots it into msd unless it is there already
-- (refuses a node that is on), reads the module's data, switches it off
-- again; stored as nodeN_<key> in the state (cache)
-- returns inv = { node, type, model, ram, serial, mac, chip, flash, revision,
-- disks = "name:size,...", inventory = UTC time, driver, usb }, saved | nil, err
function ops:inventory(n)
  local u = self.p.usb
  if not u then
    return nil, { errmsg = "inventory: not supported on " .. self.p.model .. " yet (needs msd)", exitcode = 2, kind = "unsupported" }
  end
  local all = self:msd_all()
  local other, oerr = self:msd_other(n, all)
  if other then return nil, oerr end
  local was_msd = all[n] ~= nil
  local r_msd
  if not was_msd then
    local st = self:node_status(n)
    if st.power ~= "off" then
      return nil, { errmsg = string.format("node%d is %s: inventory boots it into msd, switch it off first "
        .. "(bmcli node power off %d)", n, st.power, n), exitcode = 2, kind = "state" }
    end
    self:note("node%d: off, booting it into msd to read the module", n)
    local r, e = self:msd(n)
    r_msd = r
    if not r then
      -- msd forgot the stale inventory (nothing in the slot, no disks);
      -- msd_stop switches the node off
      self:msd_stop(n)
      if e and e.gone == "module" then
        e.errmsg = string.format("node%d: no module found (no USB boot device after %ds), switched off",
          n, u.enum_timeout_ms // 1000)
      end
      return nil, e
    end
  end
  -- msd start read and stored it already
  if not was_msd and r_msd and r_msd.inventory then
    local ok, se = self:msd_stop(n)
    if not ok then return nil, se end
    return r_msd.inventory, { flush_err = r_msd.inventory_flush_error }
  end
  local m = self:msd_status(n)
  if not m then
    if not was_msd then self:msd_stop(n) end
    return nil, { errmsg = string.format("node%d: not in msd after the USB boot", n), exitcode = 2 }
  end
  local inv = self:inventory_read(n, m)
  if not was_msd then
    local ok, se = self:msd_stop(n)
    if not ok then return nil, se end
  end
  local saved, serr = self:inventory_store(n, inv)
  return inv, saved or { flush_err = serr }
end

-- reads the module of node n in msd (m: its msd_status) into an inventory:
-- { node, type, model, ram, serial, mac, chip, flash, revision, disks,
-- inventory = UTC time, driver, id, usb, warning, rebound, kept }
-- RK1 without its gadget (usbplug): rkdeveloptool, with the rockusb driver
-- unbound meanwhile, its disk goes and comes back (rebound = true, m.disks
-- updated); opts.no_unbind: not that, chip and flash kept from the stored
-- inventory (kept = { chip = true, flash = true })
function ops:inventory_read(n, m, opts)
  opts = opts or {}
  self:note("node%d: reading the module (%s)", n, m.driver)
  local inv = { node = n, driver = m.driver, id = m.id, usb = m.usb }
  local drv = m.drv
  if drv.chips and has(drv.named, m.id) then
    -- the RK1 storage gadget (the ORIN one too): SoC, memory, model in its
    -- configuration string, the module's serial as its USB serial
    local cfg = kv(m.usb.configuration)
    inv.type = drv.type
    if cfg.soc and cfg.soc ~= "" then
      inv.chip = cfg.soc:upper()
      local known = drv.chips and drv.chips[cfg.soc:upper()]
      if known then inv.type = known.type end
    end
    inv.ram = ops.ram_of_kb(cfg.mem)
    inv.model = cfg.model
    inv.serial = m.usb.serial
    inv.mac = ops.mac_of(cfg.mac)
  elseif drv.name == "rockusb" then
    local others = self:rockusb_others(n, drv)
    local info, ierr
    if opts.no_unbind then
      inv.kept = { chip = true, flash = true }
    elseif #others > 0 then
      ierr = { errmsg = string.format("not read, %s talks to one Rockusb device at a time, node%s too",
        drv.tool, table.concat(others, ",node")) }
    else
      info, ierr = self:rockusb_info(drv, m.dev)
      inv.rebound = true
    end
    if info then
      for k, v in pairs(info) do inv[k] = v end
    elseif ierr then
      inv.warning = ierr.errmsg
    end
    -- the type by the driver, if the chip was not read
    inv.type = inv.type or drv.type
    if inv.rebound then m.disks = self:wait_disks(drv, n) or {} end
  else
    inv.type = drv.type
    if has(drv.named, m.id) then
      -- the CM4 storage gadget: revision code, model, memory in its
      -- configuration string, the CM4 serial as its USB serial
      local cfg = kv(m.usb.configuration)
      local rev = ops.rpi_revision(cfg.rev)
      if rev then inv.type, inv.ram, inv.chip, inv.revision = rev.type, rev.ram, rev.chip, rev.revision end
      inv.model = cfg.model
      inv.ram = inv.ram or ops.ram_of_kb(cfg.mem)
      inv.serial = m.usb.serial
      inv.mac = ops.mac_of(cfg.mac)
    else
      inv.warning = "legacy msd firmware: no type, RAM and serial (put the storage gadget into /mmc/CM4)"
    end
  end
  local d = {}
  for _, x in ipairs(m.disks) do
    d[#d + 1] = string.format("%s:%s%s", x.node_name or x.name, x.size and ops.disk_size(x.size) or "?",
      x.bus and (":" .. x.bus) or "")
  end
  inv.disks = table.concat(d, ",")
  inv.inventory = os.date("!%Y-%m-%dT%H:%M:%SZ")
  return inv
end

-- into the saved state: the node's old inventory keys replaced (but those
-- in inv.kept, which stay as stored); returns what state.save returns
function ops:inventory_store(n, inv)
  local t = state.load_saved(self.hal) or {}
  t.board = self.p.name
  for _, k in ipairs(INV_KEYS) do
    local key = string.format("node%d_%s", n, k)
    if not (inv.kept and inv.kept[k] and inv[k] == nil) then
      t[key] = inv[k] ~= "" and inv[k] or nil
    end
  end
  return state.save(self.hal, t)
end

-- removes the keys (default: all inventory keys) of node n from the saved
-- state; returns what it removed ("disks", "inventory"), nil if nothing
function ops:inventory_forget(n, keys)
  local t = state.load_saved(self.hal) or {}
  local any = false
  for _, k in ipairs(keys or INV_KEYS) do
    local key = string.format("node%d_%s", n, k)
    if t[key] then t[key], any = nil, true end
  end
  if not any then return nil end
  state.save(self.hal, t)
  return keys and table.concat(keys, ", ") or "inventory"
end

-- the stored inventory: { [n] = { type = ..., ... } } (only nodes with one);
-- serial_speed with it, a setting of the slot (ops:serial_set, kept over
-- an inventory refresh and forget), not an inventory of its own
function ops:inventory_list()
  local t = state.load_saved(self.hal) or {}
  local list = {}
  for n = 1, self.p.nodes do
    for _, k in ipairs(INV_KEYS) do
      local v = t[string.format("node%d_%s", n, k)]
      if v then
        list[n] = list[n] or {}
        list[n][k] = v
      end
    end
    if list[n] then list[n].serial_speed = t[string.format("node%d_serial_speed", n)] end
  end
  return list
end

--- node consoles: the UART of a node on the BMC, its speed ---

-- the speeds a node console may be set to: the standard rates of a Linux
-- serial port up to 3 Mbaud (as bmcd's uart_baud); anything else is
-- refused, a rounded speed would only show as garbage on the console
ops.BAUD_RATES = { 300, 600, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800,
  500000, 576000, 921600, 1000000, 1152000, 1500000, 2000000, 2500000, 3000000 }

local function serial_key(n) return string.format("node%d_serial_speed", n) end

-- a speed of a request: a number (or its text) of BAUD_RATES -> baud,
-- "default" -> false (the stored speed removed) | nil, err (usage)
function ops.baud_of(v)
  if v == "default" then return false end
  local b = tonumber(v)
  if b and math.type(b) == "float" then b = math.tointeger(b) end
  for _, r in ipairs(ops.BAUD_RATES) do
    if b == r then return b end
  end
  local list = {}
  for _, r in ipairs(ops.BAUD_RATES) do list[#list + 1] = tostring(r) end
  return nil, { errmsg = string.format("serial speed: '%s' is not a supported speed, expected default or one of %s",
    tostring(v), table.concat(list, ", ")), exitcode = 1, kind = "usage" }
end

-- the console of each node: { [n] = { tty, baud, set (stored, else the
-- default) } }; t: the saved state, if loaded already
function ops:serial_list(t)
  t = t or state.load_saved(self.hal) or {}
  local c, list = self.p.console, {}
  for n = 1, self.p.nodes do
    local b = tonumber(t[serial_key(n)] or "")
    list[n] = { tty = c.tty:format(n), baud = b or c.baud, set = b ~= nil }
  end
  return list
end

-- the tty of node n to its speed, raw, no echo, unless it is so already:
-- { node, tty, baud, before = { speed, raw }, applied } | { node, tty,
-- missing = true } (no such tty) | nil, err
function ops:serial_apply(n, x)
  local r = { node = n, tty = x.tty, baud = x.baud }
  if not self.hal.exists(x.tty) then
    r.missing = true
    return r
  end
  local cur = self.hal.tty_get(x.tty)
  r.before = cur
  if cur and cur.speed == x.baud and cur.raw then return r end
  local ok, e = self.hal.tty_set(x.tty, x.baud)
  if not ok then return nil, e end
  r.applied = true
  self:event("serial: node%d %s %d raw", n, x.tty, x.baud)
  return r
end

-- board sync: every node console to its speed; { r of serial_apply } (an
-- error as { node, tty, error })
function ops:serial_sync()
  local res = {}
  for n, x in ipairs(self:serial_list()) do
    local r, e = self:serial_apply(n, x)
    res[#res + 1] = r or { node = n, tty = x.tty, error = e }
  end
  return res
end

-- stores baud (false: the stored one removed, the default) for the nodes,
-- applies it: { items = { r of serial_apply + set, stored, previous,
-- changed } | { node, tty, error } }, the state table, whether it changed
-- (the caller saves it)
function ops:serial_set(list, baud, each)
  local t = state.load_saved(self.hal) or {}
  t.board = self.p.name
  local before = self:serial_list(t)
  local items, dirty = {}, false
  for _, n in ipairs(list) do
    local k = serial_key(n)
    local v = baud and tostring(baud) or nil
    local stored = t[k] ~= v
    t[k] = v
    dirty = dirty or stored
    local x = self:serial_list(t)[n]
    local r, e = self:serial_apply(n, x)
    local item = r or { node = n, tty = x.tty, error = e }
    item.baud, item.set, item.stored, item.previous = x.baud, x.set, stored, before[n].baud
    item.changed = stored or item.applied or false
    items[#items + 1] = item
    if each then each(item) end
  end
  return items, t, dirty
end

--- node flash / erase: a disk of a node in msd, through /dev/nodeN/DEV ---

-- what decompresses an image to stdout, by image_kind's compressor names
-- (busybox: zcat, xzcat, bzcat, lzcat; zstdcat from zstd, lz4cat from lz4)
local DECOMPRESS = { gzip = "zcat", xz = "xzcat", zstd = "zstdcat", bzip2 = "bzcat", lz4 = "lz4cat", lzma = "lzcat" }
-- erase: zeroes at the start and the end of the disk, at least
ops.ERASE_BYTES = 16 * 1024

-- the disk dev (a name as the node calls it: mmcblk0, nvme0n1, sda) of
-- node n: a node not in msd is put into it first (as msd start: a node
-- that is on is switched off for that; it stays in msd after), then
-- /dev/nodeN/DEV must exist and be a disk of node n in msd; returns
-- { link, dev (/dev/sdX), name (sdX), size (bytes), node_name,
-- msd_started }, m (msd_status) | nil, err. Dry run, node not in msd: what
-- msd would do, a disk with the link only (dry = true), m nil
function ops:node_disk(n, dev, what)
  if type(dev) ~= "string" or not dev:find("^[%w][%w_.-]*$") then
    return nil, { errmsg = string.format("%s: invalid disk name '%s'", what, tostring(dev)), exitcode = 1,
      kind = "usage", untouched = true }
  end
  local link = string.format("/dev/node%d/%s", n, dev)
  local started
  if not self:msd_status(n) then
    self:note("node%d: not in msd, starting it for %s", n, what)
    local r, e = self:msd(n)
    if not r then
      e.errmsg = string.format("%s: node%d into msd: %s", what, n, e.errmsg or "?")
      -- refused before anything was switched (another node in msd, no USB)
      if e.kind == "busy" or e.kind == "unsupported" then e.untouched = true end
      return nil, e
    end
    started = true
    if self.hal.name:find("dryrun") then return { link = link, dev = link, dry = true, msd_started = true } end
  end
  if not self.hal.exists(link) then
    local m, there = self:msd_status(n), {}
    for _, d in ipairs(m and m.disks or {}) do there[#there + 1] = d.node_name or d.name end
    return nil, { errmsg = string.format("%s: %s does not exist, node%d in msd has: %s", what, link, n,
      #there > 0 and table.concat(there, ", ") or "no disk"), exitcode = 2, kind = "notfound" }
  end
  local real = self.hal.realpath(link)
  local m = self:msd_status(n)
  for _, d in ipairs(m and m.disks or {}) do
    if real and d.dev == real then
      return { link = link, dev = d.dev, name = d.name, size = d.size, node_name = d.node_name, model = d.model,
        msd_started = started }, m
    end
  end
  return nil, { errmsg = string.format("%s: %s -> %s is no disk of node%d in msd", what, link, tostring(real), n),
    exitcode = 2, kind = "state" }
end

-- the partitions of a disk (sdX): their device paths (/dev/sdX1, ...)
function ops:partitions(disk)
  local t = {}
  local pat = "^" .. disk.name:gsub("%p", "%%%0") .. "p?%d+$"
  for _, e in ipairs(self.hal.listdir(self.p.block .. "/" .. disk.name)) do
    if e:find(pat) then t[#t + 1] = "/dev/" .. e end
  end
  table.sort(t)
  return t
end

-- refuses a disk with something mounted on the BMC
local function busy(self, what, disk)
  local m = self:mounted({ disk })
  if #m > 0 then
    return { errmsg = string.format("%s: %s mounted on the BMC, unmount first", what, table.concat(m, ", ")),
      exitcode = 2, kind = "busy" }
  end
end

-- runs a pipeline (hal.pipe), an error table if it failed
local function run_pipe(self, cmds, what)
  local rc, out = self.hal.pipe(cmds)
  if rc ~= 0 then
    return { errmsg = string.format("%s failed (exit %s): %s", what, tostring(rc), (out or ""):gsub("%s+$", "")),
      exitcode = 2, kind = "failed" }
  end
end

-- the kernel's partitions of the disk (its BMC device, /dev/sdX) follow
-- the new table, so the mdev hook links them: partx -u, failing that
-- partx -d and (add: after flash, a table to add) partx -a. Returns a
-- warning (the disk is written anyway) or nil
local function reread(self, disk, add)
  if not run_pipe(self, { { "partx", "-u", disk.dev } }, "partx -u " .. disk.dev) then return nil end
  self:note("%s: partx -u failed, partitions removed%s", disk.dev, add and " and added again" or "")
  local e = run_pipe(self, { { "partx", "-d", disk.dev } }, "partx -d " .. disk.dev)
  if not e and add then e = run_pipe(self, { { "partx", "-a", disk.dev } }, "partx -a " .. disk.dev) end
  return e and e.errmsg or nil
end

-- an image of kind img for node n: "SBC/NAME" or NAME (relative to the
-- SBC dir as image list shows it): NAME of the type the node presents
-- first, else the only SBC that has it. Exact names only (it overwrites
-- a disk). Returns the image_list entry | nil, err
function ops:flash_image(name, ntype)
  if type(name) ~= "string" or name == "" then
    return nil, { errmsg = "flash: give the image (bmcli image list kind img)", exitcode = 1, kind = "usage" }
  end
  local list = self:images({ kind = "img" })
  local sbc, rest = name:match("^([^/]+)/(.+)$")
  local hits = {}
  for _, x in ipairs(list) do
    if (sbc and x.sbc == sbc and x.name == rest) or x.name == name then hits[#hits + 1] = x end
  end
  if #hits > 1 and ntype then
    local own = {}
    for _, x in ipairs(hits) do if x.sbc == ntype then own[#own + 1] = x end end
    if #own > 0 then hits = own end
  end
  if #hits == 0 then
    local names = {}
    for _, x in ipairs(list) do names[#names + 1] = x.sbc .. "/" .. x.name end
    return nil, { errmsg = string.format("flash: no image '%s' (%s)", name,
      #names > 0 and ("there: " .. table.concat(names, ", ")) or "no img images in " .. table.concat(self.p.gadget_dirs, ", ")),
      exitcode = 2, kind = "notfound" }
  end
  if #hits > 1 then
    local names = {}
    for _, x in ipairs(hits) do names[#names + 1] = x.sbc .. "/" .. x.name end
    return nil, { errmsg = string.format("flash: '%s' is ambiguous: %s", name, table.concat(names, ", ")),
      exitcode = 1, kind = "usage" }
  end
  return hits[1]
end

-- writes image (an image list name, see flash_image) to the disk dev of
-- node n in msd, through /dev/nodeN/DEV; compressed images are unpacked on
-- the fly. Refused: no such image or link, an image of another type than
-- the node presents, an uncompressed image larger than the disk, a disk
-- mounted on the BMC. opts.progress(p): called about every second while it
-- writes (see flash_wait). Returns { node, dev, link, image, path, sbc,
-- comp, size, written, ms } | nil, err
function ops:flash(n, image, dev, opts)
  opts = opts or {}
  local r, e = self:flash_write(n, image, dev, opts)
  return self:disk_done(n, opts.keep_msd, r, e)
end

-- flash and erase end with the node off again (msd stop), unless keep
-- (-k, --keep-msd): after a failure too, once the node was switched (an
-- error marked untouched: refused before, the node as it was)
function ops:disk_done(n, keep, r, e)
  if keep or (e and e.untouched) then return r, e end
  local s, se = self:msd_stop(n)
  if r then
    r.msd_stopped = s and true or nil
    if not s then
      r.warning = (r.warning and (r.warning .. "; ") or "") .. "not switched off: " .. (se and se.errmsg or "?")
    end
  elseif e then
    e.errmsg = (e.errmsg or "?") .. (s and string.format(" (node%d off again)", n)
      or string.format(" (node%d not switched off: %s)", n, se and se.errmsg or "?"))
  end
  return r, e
end

function ops:flash_write(n, image, dev, opts)
  local t0 = self.hal.now_ms()
  -- the image there at all, before the node is put into msd (a NAME of
  -- several SBCs is resolved by the node's type after)
  local _, pe = self:flash_image(image, nil)
  if pe and (pe.kind ~= "usage" or not pe.errmsg:find("ambiguous")) then
    pe.untouched = true
    return nil, pe
  end
  local disk, m = self:node_disk(n, dev, "flash")
  if not disk then return nil, m end
  -- the time of the write, without msd's
  t0 = self.hal.now_ms()
  local ntype = m and self:usbboot_type(m.drv, m.dev)
  local x, ie = self:flash_image(image, ntype)
  if not x then return nil, ie end
  if ntype and x.sbc ~= ntype then
    return nil, { errmsg = string.format("flash: %s/%s is a %s image, node%d is a %s", x.sbc, x.name, x.sbc, n, ntype),
      exitcode = 2, kind = "state" }
  end
  if x.comp == "" and x.size and disk.size and x.size > disk.size then
    return nil, { errmsg = string.format("flash: %s (%d bytes) is larger than %s (%d bytes)", x.path, x.size,
      disk.link, disk.size), exitcode = 2, kind = "state" }
  end
  local be = busy(self, "flash", disk)
  if be then return nil, be end
  -- the image is the first command's stdin: its read position is the
  -- progress. O_DIRECT: no page cache on the 116 MB BMC, the bytes written
  -- are on the disk; fullblock: whole 4M blocks from the pipe (a short read
  -- would make busybox dd drop O_DIRECT; it does so for a last block that
  -- is no multiple of 512 bytes, tested 1.37); 4M: fewer synchronous writes
  local dd = { "dd", "of=" .. disk.link, "bs=4M", "iflag=fullblock", "oflag=direct", "conv=fsync" }
  local cmds = x.comp == "" and { dd } or { { DECOMPRESS[x.comp] or x.comp }, dd }
  self:event("flash: node%d %s (%s) <- %s", n, disk.link, disk.dev, x.path)
  local r = { node = n, dev = dev, link = disk.link, image = x.sbc .. "/" .. x.name, path = x.path, sbc = x.sbc,
    comp = x.comp, size = x.size, msd_started = disk.msd_started }
  local h, se = self.hal.spawn(cmds, { input = x.path, stat = disk.name and (self.p.block .. "/" .. disk.name .. "/stat"),
    dir = (os.getenv(self.p.run_env or "") or self.p.run_dir) .. "/flash-node" .. n })
  if not h then return nil, se end
  local st = self:flash_wait(h, r, opts.progress)
  if st.rc ~= 0 then
    return nil, { errmsg = string.format("flash %s failed (exit %s): %s", disk.link, tostring(st.rc),
      (st.out or ""):gsub("%s+$", "")), exitcode = 2, kind = "failed" }
  end
  r.warning = reread(self, disk, true)
  r.ms = self.hal.now_ms() - t0
  self:event("flash: node%d %s written, %.1f seconds%s", n, disk.link, r.ms / 1000,
    r.written and string.format(", %.1f MiB, %.1f MiB/s", r.written / 2 ^ 20, r.written / 2 ^ 20 / math.max(r.ms / 1000, 0.001))
    or "")
  return r
end

-- polls a spawned flash every poll ms (default 1000) until it is done;
-- progress(p), if given, with p = { node, image, link, size (bytes of the
-- image file), pos (read of it), percent, written (bytes to the disk; nil
-- if its stat cannot be read), rate (bytes/s, over the last ~3 s), avg
-- (bytes/s since the start), eta_s, elapsed_ms, done }; rate and avg of
-- the bytes written, else of the image read. Sets r.written. Returns the
-- last spawn_status
function ops:flash_wait(h, r, progress, poll)
  poll = poll or 1000
  local t0 = self.hal.now_ms()
  local base
  local samples = {}
  while true do
    local st = self.hal.spawn_status(h)
    local now = self.hal.now_ms()
    if base == nil then base = st.written or false end
    local written = base and st.written and (st.written - base) or nil
    local bytes = written or st.pos or 0
    samples[#samples + 1] = { t = now, b = bytes, pos = st.pos or 0 }
    if #samples > 4 then table.remove(samples, 1) end
    if progress then
      local el = now - t0
      local first = samples[1]
      local dt = (now - first.t) / 1000
      local p = { node = r.node, image = r.image, link = r.link, size = r.size, pos = st.pos, written = written,
        elapsed_ms = el, done = st.done or nil,
        rate = dt > 0 and (bytes - first.b) / dt or nil,
        avg = el > 0 and bytes / (el / 1000) or nil }
      if r.size and r.size > 0 and st.pos then
        p.percent = math.min(100, st.pos * 100 / r.size)
        local in_avg = el > 0 and st.pos / (el / 1000) or 0
        if in_avg > 0 and not st.done then p.eta_s = math.floor((r.size - st.pos) / in_avg + 0.5) end
      end
      if st.done and st.rc == 0 then p.percent = 100 end
      progress(p)
    end
    if st.done then
      r.written = written
      return st
    end
    self.hal.sleep_ms(poll)
  end
end

-- erases the disk dev of node n in msd, through /dev/nodeN/DEV: wipefs -af
-- on each partition, then on the disk, then zeroes ERASE_BYTES at its
-- start and its end; then the node off again unless opts.keep_msd (see
-- disk_done). Returns { node, dev, link, partitions, bytes, ms,
-- msd_started, msd_stopped, warning } | nil, err
function ops:erase(n, dev, opts)
  opts = opts or {}
  local r, e = self:erase_write(n, dev)
  return self:disk_done(n, opts.keep_msd, r, e)
end

function ops:erase_write(n, dev)
  local t0 = self.hal.now_ms()
  local disk, m = self:node_disk(n, dev, "erase")
  if not disk then return nil, m end
  t0 = self.hal.now_ms()
  local be = busy(self, "erase", disk)
  if be then return nil, be end
  if disk.dry then
    -- dry run of a node not in msd yet: size and partitions not known
    for _, c in ipairs({ { "wipefs", "-af", "<partitions>" }, { "wipefs", "-af", disk.link },
      { "dd", "if=/dev/zero", "of=" .. disk.link, "bs=512", "count=" .. ops.ERASE_BYTES // 512, "conv=fsync" },
      { "dd", "if=/dev/zero", "of=" .. disk.link, "bs=512", "count=" .. ops.ERASE_BYTES // 512, "seek=<end>",
        "conv=fsync" } }) do
      self.hal.pipe({ c })
    end
    return { node = n, dev = dev, link = disk.link, partitions = {}, bytes = ops.ERASE_BYTES, ms = 0,
      msd_started = true }
  end
  if not disk.size or disk.size < 2 * ops.ERASE_BYTES then
    return nil, { errmsg = string.format("erase: %s: size %s unknown or too small", disk.link, tostring(disk.size)),
      exitcode = 2, kind = "state" }
  end
  local parts = self:partitions(disk)
  self:event("erase: node%d %s (%s)%s", n, disk.link, disk.dev,
    #parts > 0 and (", partitions " .. table.concat(parts, " ")) or "")
  for _, p in ipairs(parts) do
    local e = run_pipe(self, { { "wipefs", "-af", p } }, "wipefs " .. p)
    if e then return nil, e end
  end
  local e = run_pipe(self, { { "wipefs", "-af", disk.link } }, "wipefs " .. disk.link)
  if e then return nil, e end
  -- in 512 byte blocks: the disk's size always is a multiple of them
  local bs, count = 512, ops.ERASE_BYTES // 512
  local blocks = disk.size // bs
  e = run_pipe(self, { { "dd", "if=/dev/zero", "of=" .. disk.link, "bs=" .. bs, "count=" .. count, "conv=fsync" } },
    "zeroing the start of " .. disk.link)
  if e then return nil, e end
  e = run_pipe(self, { { "dd", "if=/dev/zero", "of=" .. disk.link, "bs=" .. bs, "count=" .. count,
    "seek=" .. (blocks - count), "conv=fsync" } }, "zeroing the end of " .. disk.link)
  if e then return nil, e end
  local r = { node = n, dev = dev, link = disk.link, partitions = parts, bytes = ops.ERASE_BYTES,
    msd_started = disk.msd_started }
  r.warning = reread(self, disk, false)
  r.ms = self.hal.now_ms() - t0
  self:event("erase: node%d %s erased, %.1f seconds", n, disk.link, r.ms / 1000)
  return r
end

return ops

-- vim: ts=2 et sw=2 ft=lua
