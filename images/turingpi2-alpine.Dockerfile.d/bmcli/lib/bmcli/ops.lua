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
    if want == "on" then
      if before.power == "on" then return end
      if before.rail ~= "on" then
        act("rail on", self.hal.write(reg, "enabled"))
        self.hal.sleep_ms(self.p.settle_ms)
      end
      if before.en ~= 1 then
        act("en=1", self.hal.gpio_set(line, 1))
      end
    else
      if before.rail == "off" and before.en == 0 then return end
      if before.rail ~= "off" then
        act("rail off", self.hal.write(reg, "disabled"))
        self.hal.sleep_ms(self.p.settle_ms)
      end
      if before.en ~= 0 then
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

-- power LED on if any node is on, as bmcd does
function ops:sync()
  local st = self:status()
  local any = false
  for _, s in ipairs(st.nodes) do
    if s.power == "on" then any = true end
  end
  local r = { power_led = any and "1" or "0", changed = false, status = st }
  local p = self:led_path("power")
  if not p then
    r.warning = "no power LED found"
    return r
  end
  if trim(self.hal.read(p)) ~= r.power_led then
    local ok, err = self.hal.write(p, r.power_led)
    if not ok then return nil, err end
    r.changed = true
  end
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
