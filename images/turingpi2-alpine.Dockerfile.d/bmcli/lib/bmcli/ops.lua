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

local function trim(s) return s and (s:gsub("%s+$", "")) end
local function bit(x, b) return math.floor(x / 2 ^ b) % 2 end

-- v2.5 only: which nodes the latch shadow says are powered (as bmcd does)
-- returns { [n] = "on"|"off" } | nil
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
  return t
end

-- actual state of one node from every source we have
function ops:node_status(n, latch)
  local s = { node = n }
  local reg = trim(self.hal.read(self.p.regulator:format(n)))
  if reg == "enabled" then s.rail = "on" elseif reg == "disabled" then s.rail = "off" end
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
  local msd = self:msd_status()
  if msd and nodes[msd.node] then nodes[msd.node].msd = msd end
  return { board = self.p.name, nodes = nodes, latch = latch, power_led = led }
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
      if before.rail ~= "on" then
        act("rail on", self.hal.write(reg, "enabled"))
        self.hal.sleep_ms(self.p.settle_ms)
      end
      if before.en ~= 1 or not before.en_driven then
        act("en=1", self.hal.gpio_set(line, 1))
      end
    else
      if before.rail == "off" and before.en == 0 and before.en_driven then return end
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

-- en lines in line with the rails, then the power LED on if any node is
-- on, as bmcd does: rail off -> en driven 0, rail on and en 1 -> driven 1.
-- A partial node (rail on, en 0) is left alone, it is reported.
function ops:sync()
  local en = {}
  for n = 1, self.p.nodes do
    local s = self:node_status(n)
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
  local r = { power_led = any and "1" or "0", changed = #en > 0, en = en, status = st }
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
  if before.power ~= "on" then
    -- nothing to press: off already, or partial (en held 0), plain off
    local r, err = self:power_set(n, "off")
    if r then r.want = "shutdown" end
    return r, err
  end
  local line = self.p.en_line:format(n)
  local link = self.p.link:format(n)
  local function link_up() return trim(self.hal.read(link)) == "1" end
  local r = { node = n, want = "shutdown", before = before.power, actions = {} }
  local had_link = link_up()

  local ok, err = self.hal.gpio_set(line, 0)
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
    while self.hal.now_ms() - tw < timeout do
      if had_link and not link_up() then went_off = true break end
      self.hal.sleep_ms(d.poll_ms)
    end
  end
  local waited = self.hal.now_ms() - tw
  if went_off then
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
    return nil, { errmsg = string.format("node%d: power %s, not reset", n, before.power), exitcode = 2 }
  end
  local r = { node = n, want = "reset", before = before.power, actions = {}, changed = true }
  local off, err = self:power_set(n, "off")
  if not off then return nil, err end
  for _, a in ipairs(off.actions) do r.actions[#r.actions + 1] = a end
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

-- "vendor:product" of the USB device a block device hangs off
function ops:block_usb_id(name)
  local d = self.hal.realpath(self.p.block .. "/" .. name)
  while d and d ~= "" and d ~= "/" do
    local id = self:usb_id(d)
    if id then return id end
    d = d:match("^(.*)/[^/]*$")
  end
  return nil
end

-- the USB boot device of a module (one node at a time on the v2.4 mux),
-- waiting for its loader or loaded: its sysfs dir and the usbboot driver
function ops:usbboot_device()
  local base = self.p.usb_devices
  for _, d in ipairs(self.hal.listdir(base)) do
    local id = self:usb_id(base .. "/" .. d)
    for _, drv in ipairs(self.p.usbboot) do
      if id and (has(drv.boot, id) or has(drv.disk, id)) then return base .. "/" .. d, drv end
    end
  end
  return nil
end

-- block device of a USB boot driver, by the USB ids it hangs off:
-- { name, dev, size (bytes), model, id }
function ops:usbboot_disk(drv)
  local base = self.p.block
  for _, b in ipairs(self.hal.listdir(base)) do
    local id = self:block_usb_id(b)
    if id and has(drv.disk, id) then
      local sectors = tonumber(trim(self.hal.read(base .. "/" .. b .. "/size")) or "")
      local vendor = self.hal.read(base .. "/" .. b .. "/device/vendor") or ""
      local model = self.hal.read(base .. "/" .. b .. "/device/model") or ""
      if has(drv.named, id) then
        -- the gadget's name: vendor (8 bytes) + product, padding removed
        model = vendor:gsub("\n$", "") .. model:gsub("\n$", "")
      end
      return { name = b, dev = "/dev/" .. b, size = sectors and sectors * 512, id = id,
        model = nonempty(trim(model)) or nonempty(trim(vendor)) }
    end
  end
  return nil
end

-- loads what makes the module a USB storage device; returns a description
-- rpiboot: the boot dir, BMCLI_RPIBOOT_DIR, else mass-storage-gadget64 if
-- its bootfiles.bin is there (linked into a run dir), else the legacy msd
-- firmware; and what it loads
function ops:rpiboot_dir(drv)
  local dir = os.getenv(drv.env)
  if dir then return dir, "msd firmware loaded" end
  local bin = os.getenv(drv.gadget_env or "") or drv.gadget_bin
  if bin and bin ~= "" and self.hal.exists(bin) then
    dir = (os.getenv(self.p.run_env or "") or self.p.run_dir) .. "/rpiboot-msg64"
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

function ops:usbboot_load(drv)
  local loader, loaded = os.getenv(drv.env) or drv.loader, nil
  if drv.name == "rpiboot" then loader, loaded = self:rpiboot_dir(drv) end
  if not self.hal.exists(loader) then
    error({ errmsg = drv.name .. ": " .. loader .. " missing", exitcode = 2 })
  end
  if drv.name == "rockusb" then
    local rc, out = self.hal.exec({ drv.tool, "ld" })
    if rc == 0 and out:find("Maskrom") then
      local drc, dout = self.hal.exec({ drv.tool, "db", loader })
      if drc ~= 0 then
        error({ errmsg = drv.tool .. " db: " .. dout:gsub("%s+$", ""), exitcode = 2 })
      end
      return "usbplug loaded"
    end
    return nil
  elseif drv.name == "rpiboot" then
    local rc, out = self.hal.exec({ "timeout", tostring(drv.timeout_s), drv.tool, "-d", loader })
    if rc ~= 0 then
      error({ errmsg = drv.tool .. ": " .. out:gsub("%s+$", ""):gsub(".*\n", ""), exitcode = 2 })
    end
    return loaded
  end
end

-- is the mass storage function linked into the gadget config?
function ops:gadget_exported()
  local g = self.p.gadget
  if not self.hal.exists(g.dir .. "/UDC") then return false end
  return has(self.hal.listdir(g.dir .. "/" .. g.config), g.func:match("[^/]+$"))
end

-- detach the gadget from its UDC, run fn(), attach it again
function ops:gadget_rebind(fn)
  local g = self.p.gadget
  local udc = trim(self.hal.read(g.dir .. "/UDC")) or ""
  if udc == "" then udc = self.hal.listdir(g.udcs)[1] or "" end
  local ok, err = self.hal.write(g.dir .. "/UDC", "\n")
  if not ok then return nil, err end
  local r, ferr = fn()
  if udc ~= "" then
    local aok, aerr = self.hal.write(g.dir .. "/UDC", udc)
    if not aok and r then return nil, aerr end
  end
  if not r then return nil, ferr end
  return udc
end

-- dev as LUN 0 of the BMC gadget; returns { gadget, udc }
function ops:gadget_export(dev)
  local g = self.p.gadget
  if not self.hal.exists(g.dir .. "/UDC") then
    return nil, { errmsg = "no USB gadget at " .. g.dir .. " (service otg)", exitcode = 2 }
  end
  local func = g.dir .. "/" .. g.func
  local link = g.dir .. "/" .. g.config .. "/" .. g.func:match("[^/]+$")
  local udc, err = self:gadget_rebind(function()
    local ok, e = self.hal.mkdir_p(func)
    if not ok then return nil, e end
    ok, e = self.hal.write(func .. "/lun.0/file", dev)
    if not ok then return nil, e end
    if not self:gadget_exported() then
      ok, e = self.hal.symlink(func, link)
      if not ok then return nil, e end
    end
    return true
  end)
  if not udc then return nil, err end
  return { gadget = g.dir, udc = udc }
end

function ops:gadget_unexport()
  if not self:gadget_exported() then return false end
  local g = self.p.gadget
  local link = g.dir .. "/" .. g.config .. "/" .. g.func:match("[^/]+$")
  local udc, err = self:gadget_rebind(function()
    local ok, e = self.hal.remove(link)
    if not ok then return nil, e end
    self.hal.write(g.dir .. "/" .. g.func .. "/lun.0/file", "\n")
    return true
  end)
  if not udc then return nil, err end
  return true
end

-- which node is in msd, read from the hardware: its USB routed to the
-- BMC, selected in the mux, a USB boot device present; returns
-- { node, driver, disk = { dev, ... } | nil, exported } or nil
function ops:msd_status()
  local u = self.p.usb
  if not u or u.route.chip ~= u.mux.chip then return nil end
  local lines = { u.route.line }
  for _, l in ipairs(u.mux.lines) do lines[#lines + 1] = l end
  local v = self.hal.gpio_get_lines(u.route.chip, lines)
  if not v or v[u.route.line] ~= u.route.bmc then return nil end
  local node
  for n, want in ipairs(u.mux.nodes) do
    local match = true
    for i, l in ipairs(u.mux.lines) do
      if v[l] ~= want[i] then match = false break end
    end
    if match then node = n break end
  end
  if not node then return nil end
  local dev, drv = self:usbboot_device()
  if not dev then return nil end
  local m = { node = node, driver = drv.name, disk = self:usbboot_disk(drv), exported = false }
  if m.disk and self:gadget_exported() then
    local g = self.p.gadget
    m.exported = trim(self.hal.read(g.dir .. "/" .. g.func .. "/lun.0/file")) == m.disk.dev
  end
  return m
end

-- node n into USB boot towards the BMC, its storage as a block device,
-- exported as mass storage of the BMC gadget unless opts.export == false.
-- RK1 (maskrom, usbplug, rockusb) and CM4 (rpiboot msd), v2.4 only (USB mux).
function ops:msd(n, opts)
  opts = opts or {}
  local u = self.p.usb
  if not u then
    return nil, { errmsg = "msd: not supported on " .. self.p.model .. " yet", exitcode = 2 }
  end
  local dry = self.hal.name:find("dryrun")
  local t0 = self.hal.now_ms()
  local r = { node = n, actions = {} }
  local function step(desc, ok, err)
    if not ok then error(err) end
    if desc then r.actions[#r.actions + 1] = desc end
  end

  local ok, perr = pcall(function()
    if self:gadget_exported() then step("gadget lun released", self:gadget_unexport()) end
    local off, oerr = self:power_set(n, "off")
    step(off and off.changed and "power off" or nil, off, oerr)
    step(nil, self.hal.gpio_set_lines(u.route.chip, { { u.route.line, u.route.bmc } }))
    step("usb to bmc", self.hal.write(u.port_power, "disabled"))
    local mux = {}
    for i, l in ipairs(u.mux.lines) do mux[i] = { l, u.mux.nodes[n][i] } end
    step(string.format("usb mux node%d", n), self.hal.gpio_set_lines(u.mux.chip, mux))
    local lines = {}
    for m = 1, self.p.nodes do
      lines[#lines + 1] = { u.device_line:format(m), 1 }
      lines[#lines + 1] = { u.boot_line:format(m), m == n and 1 or 0 }
    end
    step("usb boot", self.hal.gpio_set_lines(nil, lines))
    self.hal.sleep_ms(u.settle_ms)
    local on, onerr = self:power_set(n, "on")
    step("power on", on, onerr)
    self.hal.sleep_ms(u.boot_hold_ms)
    step(nil, self.hal.gpio_set_lines(nil, { { u.boot_line:format(n), 0 } }))
    if dry then return end

    local drv
    local usbdev = self:wait_for(u.enum_timeout_ms, u.poll_ms, function()
      local d, dr = self:usbboot_device()
      drv = dr
      return d
    end)
    if not usbdev then
      error({ errmsg = string.format("node%d: no USB boot device (RK1, CM4) after %ds, "
        .. "the node is left on in USB boot: bmcli node %d msd stop", n, u.enum_timeout_ms // 1000, n), exitcode = 2 })
    end
    r.driver = drv.name
    local loaded = self:usbboot_load(drv)
    if loaded then r.actions[#r.actions + 1] = loaded end
    local disk = self:wait_for(u.disk_timeout_ms, u.poll_ms, function() return self:usbboot_disk(drv) end)
    if not disk then
      error({ errmsg = string.format("node%d: no block device on %s after %ds (%s)",
        n, table.concat(drv.disk, ", "), u.disk_timeout_ms // 1000, drv.name), exitcode = 2 })
    end
    r.disk = disk
  end)
  if not ok then
    return nil, type(perr) == "table" and perr or { errmsg = tostring(perr), exitcode = 2 }
  end

  if r.disk and opts.export ~= false then
    local ex, eerr = self:gadget_export(r.disk.dev)
    if ex then
      r.export = ex
      r.actions[#r.actions + 1] = "gadget lun " .. r.disk.dev
    else
      r.export_err = eerr.errmsg
    end
  end
  r.ms = self.hal.now_ms() - t0
  return r
end

-- back from msd: gadget LUN released, node off, USB boot pin released
function ops:msd_stop(n)
  local u = self.p.usb
  if not u then
    return nil, { errmsg = "msd: not supported on " .. self.p.model .. " yet", exitcode = 2 }
  end
  local r = { node = n, actions = {} }
  local ex, err = self:gadget_unexport()
  if ex == nil then return nil, err end
  if ex then r.actions[#r.actions + 1] = "gadget lun released" end
  local off, oerr = self:power_set(n, "off")
  if not off then return nil, oerr end
  if off.changed then r.actions[#r.actions + 1] = "power off" end
  local ok, gerr = self.hal.gpio_set_lines(nil, { { u.boot_line:format(n), 0 } })
  if not ok then return nil, gerr end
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
function ops:save(nodes)
  local t, skipped = self:current_state()
  if nodes then
    local merged = {}
    local text = self.hal.read(state.path())
    if text then
      local old = state.parse(text)
      if old then merged = old end
    end
    merged.board = t.board
    for _, n in ipairs(nodes) do
      local k = string.format("node%d_power", n)
      merged[k] = t[k] or merged[k]
    end
    t = merged
  end
  local path, changed = state.save(self.hal, t)
  if not path then return nil, changed end
  return { path = path, changed = changed, skipped = skipped, state = t }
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
        if cur ~= "on" then self.hal.sleep_ms(opts.stagger) end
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

return ops

-- vim: ts=2 et sw=2 ft=lua
