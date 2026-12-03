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
