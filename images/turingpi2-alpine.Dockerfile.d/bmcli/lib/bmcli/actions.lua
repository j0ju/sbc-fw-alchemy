-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- The commands as data: a request in (nodes and options, already parsed),
-- a result out. Plain data only (strings, numbers, booleans, arrays,
-- maps; JSON as it is), nothing printed, nothing logged but the ops'
-- own events and notes. cli.lua parses argv into the request and renders
-- the result as text; the API (planned) builds the request from JSON and
-- sends the result back as JSON.
--
--  * A.x(ctx, req, each) -> result | result, err (some nodes failed, the
--    result has them as items with .error) | nil, err
--  * each(item): optional, called per node as soon as it is done (the CLI
--    prints as it goes)
--  * ctx: ops, dry; req.nodes: node ids (nil or empty: all, where allowed)
--  * errors: { errmsg, exitcode, kind }, kind (A.kind) one of usage,
--    unsupported, busy, state, notfound, failed
--  * switching actions hold the board lock (lock.lua) while they run, after
--    their arguments are checked; not in a dry run. ctx.lock_wait_ms: how
--    long to wait for it (default 0: busy at once)

local lock = require("bmcli.lock")
local state = require("bmcli.state")
local net = require("bmcli.net")

local A = {}

-- the kind of an error: its own, else by the exit code (1 usage, else failed)
function A.kind(e)
  if not e then return nil end
  if e.kind then return e.kind end
  return e.exitcode == 1 and "usage" or "failed"
end

local function err(msg, kind, code)
  return nil, { errmsg = msg, kind = kind or "usage", exitcode = code or 1 }
end

-- the lock file: in the run dir of the board profile (BMCLI_RUN_DIR wins)
function A.lock_path(ctx)
  local p = ctx.ops.p
  return (os.getenv(p.run_env or "") or p.run_dir) .. "/lock"
end

-- fn() with the board lock held: its results | nil, err (busy)
local function locked(ctx, what, fn)
  if ctx.dry then return fn() end
  local l, e = lock.acquire({ path = A.lock_path(ctx), what = what, wait_ms = ctx.lock_wait_ms })
  if not l then return nil, e end
  local ok, r, re = pcall(fn)
  l.release()
  if not ok then error(r, 0) end
  return r, re
end

local function ids(list) return table.concat(list, ",") end

-- the nodes of an API request (JSON or a query string): an array of ids,
-- one id, or the CLI words ("2", "1,3", "2-4", "all"; several separated by
-- spaces), also inside the array. Returns list (unsorted, may repeat) |
-- nil, err (usage)
function A.parse_nodes(v, max)
  local list = {}
  local function bad(x)
    return nil, { errmsg = string.format("invalid node '%s', expected 1..%d, all, or lists like 1,3 or 2-4",
      tostring(x), max), exitcode = 1, kind = "usage" }
  end
  local function word(w)
    if w == "all" then
      for n = 1, max do list[#list + 1] = n end
      return true
    end
    if not w:find("^%d[%d,%-]*$") then return bad(w) end
    for part in w:gmatch("[^,]+") do
      local a, b = part:match("^(%d+)%-(%d+)$")
      a, b = tonumber(a or part), tonumber(b or a or part)
      if not a or not b or a < 1 or b > max or a > b then return bad(part) end
      for n = a, b do list[#list + 1] = n end
    end
    return true
  end
  local function one(x)
    -- JSON numbers come as floats (cjson): 2.0 is node 2
    if math.type(x) == "float" then x = math.tointeger(x) or x end
    if math.type(x) == "integer" then
      if x < 1 or x > max then return bad(x) end
      list[#list + 1] = x
      return true
    elseif type(x) == "string" then
      for w in x:gmatch("%S+") do
        local ok, e = word(w)
        if not ok then return nil, e end
      end
      return true
    end
    return bad(x)
  end
  if type(v) == "table" then
    local n = 0
    for _ in pairs(v) do n = n + 1 end
    if n ~= #v then return bad("(an object)") end
    for _, x in ipairs(v) do
      local ok, e = one(x)
      if not ok then return nil, e end
    end
  elseif v ~= nil then
    local ok, e = one(v)
    if not ok then return nil, e end
  end
  return list
end

-- the nodes of a request, sorted, each once; all nodes if none given
function A.nodes(ctx, req)
  local seen, list = {}, {}
  for _, n in ipairs(req.nodes or {}) do
    if not seen[n] then seen[n] = true; list[#list + 1] = n end
  end
  if #list == 0 then
    for n = 1, ctx.ops.p.nodes do list[#list + 1] = n end
  end
  table.sort(list)
  return list
end

-- the nodes an action switches: given explicitly, "all" included
local function nodes_given(ctx, req, what)
  if not req.nodes or #req.nodes == 0 then
    return err(what .. ": give the nodes, eg. 2, 1,3, 2-4 or all")
  end
  return A.nodes(ctx, req)
end

-- after a change: keep LEDs and the saved state in line. Returns what the
-- save did ({} in a dry run or without autosave) | nil, err (sync failed).
-- The nodes are switched already: a state that cannot be saved (eg. a
-- read-only overlay) is only a warning (saved.error, saved.flush_error)
local function after_change(ctx, nodes)
  if ctx.dry then return {} end
  local s, e = ctx.ops:sync()
  if not s then return nil, e end
  if os.getenv("BMCLI_AUTOSAVE") == "0" then return {} end
  local r, se = ctx.ops:save(nodes)
  if not r then return { error = se or { errmsg = "?" } } end
  return { changed = r.changed, cache = r.cache, path = r.path, flushed = r.flushed,
    why = r.why, flush_error = r.flush_err }
end

-- switches the nodes by fn(n) -> r, e, then syncs and saves:
-- { action, nodes = { r | { node, error } }, saved }
local function switch(ctx, list, what, fn, each)
  local res = { action = what, nodes = {} }
  local changed, first_err, touched = false, nil, {}
  for _, n in ipairs(list) do
    local r, e = fn(n)
    local item = r or { node = n, error = e }
    if r then
      changed = changed or r.changed
      if r.changed then touched[#touched + 1] = n end
    else
      first_err = first_err or e
      changed = true
    end
    res.nodes[#res.nodes + 1] = item
    if each then each(item) end
  end
  if changed then
    local saved, se = after_change(ctx, touched)
    if not saved then return res, se end
    res.saved = saved
  end
  if first_err then
    return res, { errmsg = "not all nodes reached '" .. what .. "'", exitcode = first_err.exitcode,
      kind = A.kind(first_err) }
  end
  return res
end

-- a node's VLANs: effective (stored over live), stored or not, the live
-- ones and whether they differ
local function vlan_item(t, live, n)
  local eff, lp, stored = net.node_port(t, live, n)
  local item = { node = n, port = "node" .. n, pvid = eff.pvid, tagged = eff.tagged, set = stored }
  if lp then
    item.live = { pvid = lp.pvid, tagged = lp.tagged, untagged = #lp.untagged > 0 and lp.untagged or nil }
    item.differs = not net.equal_port(eff, lp)
  else
    item.missing = true
  end
  return item
end

--- node status ---

-- the status view of the nodes: USB routing, power, USB mode, boot pin,
-- msd (with the /dev/nodeN/NAME links that exist), and the stored
-- inventory of the nodes that have one, the console speed of each
-- { nodes = list, status = ops:status(), inventory = { [n] = ... },
-- serial = { [n] = { tty, baud, set } } }
function A.status(ctx, req)
  local list = A.nodes(ctx, req)
  local st = ctx.ops:status()
  for n, m in pairs(st.msd or {}) do
    for _, d in ipairs(m.disks or {}) do
      local link = d.node_name and string.format("/dev/node%d/%s", n, d.node_name)
      if link and ctx.ops.hal.exists(link) then d.link = link end
    end
  end
  local inv, known = ctx.ops:inventory_list(), {}
  local sl, serial = ctx.ops:serial_list(), {}
  for _, n in ipairs(list) do known[n], serial[n] = inv[n], sl[n] end
  -- the VLANs of each node port, as they are (no switch: left out)
  local vlan
  local live = ctx.ops.hal.net_show and net.live(ctx.ops)
  if live then
    local t = state.load_saved(ctx.ops.hal) or {}
    vlan = {}
    for _, n in ipairs(list) do vlan[n] = vlan_item(t, live, n) end
  end
  return { nodes = list, status = st, inventory = known, serial = serial, vlan = vlan }
end

--- power ---

-- the longest delay or timeout a request may ask for: the board lock is
-- held for that long (an API caller could hold it for years otherwise)
A.MAX_WAIT_MS = 3600 * 1000

-- req.action: on, off, reset (req.delay_ms), shutdown (req.timeout_ms)
function A.power(ctx, req, each)
  local a = req.action
  for _, k in ipairs({ "delay_ms", "timeout_ms" }) do
    local v = req[k]
    if v ~= nil and (math.type(v) ~= "integer" or v < 0 or v > A.MAX_WAIT_MS) then
      return err(string.format("power %s: %s: expected 0 to %d seconds", tostring(a), k:gsub("_ms$", ""),
        A.MAX_WAIT_MS // 1000))
    end
  end
  local fn
  if a == "on" or a == "off" then
    fn = function(n) return ctx.ops:power_set(n, a) end
  elseif a == "reset" then
    fn = function(n) return ctx.ops:reset(n, { off_ms = req.delay_ms }) end
  elseif a == "shutdown" then
    fn = function(n) return ctx.ops:shutdown(n, { timeout_ms = req.timeout_ms }) end
  else
    return err(string.format("power: unknown action '%s', expected on, off, reset or shutdown", tostring(a)))
  end
  local list, le = nodes_given(ctx, req, "power " .. a)
  if not list then return nil, le end
  return locked(ctx, "node power " .. a .. " " .. ids(list), function()
    return switch(ctx, list, a, fn, each)
  end)
end

--- msd ---

-- several nodes: not on a board whose USB mux routes one node at a time to
-- the BMC (v2.4, usb.msd_max = 1); on a hub one after the other.
-- { nodes = { { node, already, disks, driver, ms, actions } | { node, dry } } }
function A.msd_start(ctx, req, each)
  local u = ctx.ops.p.usb
  if not req.nodes or #req.nodes == 0 then return err("msd start: give the nodes") end
  local list = A.nodes(ctx, req)
  local max = u and (u.msd_max or 1)
  if max == 1 and #list > 1 then
    local _, e = err(string.format("msd start: %s routes one node at a time to the BMC (USB mux), "
      .. "give one node", ctx.ops.p.model), "unsupported")
    e.limit = { msd_max = max }
    return nil, e
  end
  return locked(ctx, "node msd start " .. ids(list), function()
    local res = { nodes = {} }
    for _, n in ipairs(list) do
      local r, me = ctx.ops:msd(n)
      if not r then
        if not ctx.dry then ctx.ops:sync() end
        return res, me
      end
      local item = r
      item.node = n
      item.dry = ctx.dry or nil
      res.nodes[#res.nodes + 1] = item
      if each then each(item) end
    end
    if not ctx.dry then
      local s, se = ctx.ops:sync()
      if not s then return res, se end
    end
    return res
  end)
end

-- { nodes = { { node, actions } } }
function A.msd_stop(ctx, req, each)
  if not req.nodes or #req.nodes == 0 then return err("msd stop: give the nodes") end
  local list = A.nodes(ctx, req)
  return locked(ctx, "node msd stop " .. ids(list), function()
    local res = { nodes = {} }
    for _, n in ipairs(list) do
      local r, se = ctx.ops:msd_stop(n)
      if not r then return res, se end
      r.node = n
      res.nodes[#res.nodes + 1] = r
      if each then each(r) end
    end
    if not ctx.dry then
      local s, ye = ctx.ops:sync()
      if not s then return res, ye end
    end
    return res
  end)
end

--- flash, erase: a disk of a node in msd ---

-- one node after the other through fn(n), stops at the first error:
-- { nodes = { r } }
-- a node not in msd is put into it (ops:node_disk): LEDs and en lines
-- synced after
local function disk_switch(ctx, list, fn, each)
  local res = { nodes = {} }
  local function synced(e)
    if not ctx.dry then ctx.ops:sync() end
    return res, e
  end
  for _, n in ipairs(list) do
    local r, e = fn(n)
    if not r then return synced(e) end
    r.dry = ctx.dry or nil
    res.nodes[#res.nodes + 1] = r
    if each then each(r) end
  end
  return synced(nil)
end

-- req.image (image list name: SBC/NAME or NAME), req.dev (the disk as the
-- node names it, /dev/nodeN/DEV): writes the image to it; ctx.progress(p):
-- called about every second while writing (ops:flash_wait); then the node
-- is off again (msd stop) unless req.keep_msd
-- { nodes = { { node, dev, link, image, path, sbc, comp, size, ms } } }
function A.flash(ctx, req, each)
  if type(req.image) ~= "string" or req.image == "" then return err("flash: give the image: image IMAGE") end
  if type(req.dev) ~= "string" or req.dev == "" then return err("flash: give the disk: dev DEV") end
  local list, le = nodes_given(ctx, req, "flash")
  if not list then return nil, le end
  return locked(ctx, "node flash image " .. req.image .. " dev " .. req.dev .. " " .. ids(list), function()
    return disk_switch(ctx, list, function(n)
      return ctx.ops:flash(n, req.image, req.dev, { progress = ctx.progress, keep_msd = req.keep_msd })
    end, each)
  end)
end

-- req.dev: wipefs on its partitions and itself, zeroes at its start and end
-- { nodes = { { node, dev, link, partitions, bytes, ms } } }
function A.erase(ctx, req, each)
  if type(req.dev) ~= "string" or req.dev == "" then return err("erase: give the disk: dev DEV") end
  local list, le = nodes_given(ctx, req, "erase")
  if not list then return nil, le end
  return locked(ctx, "node erase dev " .. req.dev .. " " .. ids(list), function()
    return disk_switch(ctx, list, function(n) return ctx.ops:erase(n, req.dev, { keep_msd = req.keep_msd }) end, each)
  end)
end

--- usb ---

-- one node after the other, stops at the first error
local function usb_switch(ctx, list, fn, each)
  local res = { nodes = {} }
  for _, n in ipairs(list) do
    local r, e = fn(n)
    if not r then return res, e end
    r.dry = (ctx.dry and r.changed) or nil
    res.nodes[#res.nodes + 1] = r
    if each then each(r) end
  end
  return res
end

-- req.target: bmc (the only one so far)
function A.usb_route(ctx, req, each)
  if req.target ~= "bmc" then return err("usb route: give the target: bmc") end
  local list, le = nodes_given(ctx, req, "usb route")
  if not list then return nil, le end
  local u = ctx.ops.p.usb
  if u and u.mux and #list > 1 then
    return err(string.format("usb route: %s routes one node at a time (USB mux), give one node",
      ctx.ops.p.model), "unsupported")
  end
  return locked(ctx, "node usb route bmc " .. ids(list), function()
    return usb_switch(ctx, list, function(n) return ctx.ops:usb_route(n, "bmc") end, each)
  end)
end

function A.usb_release(ctx, req, each)
  local list, le = nodes_given(ctx, req, "usb release")
  if not list then return nil, le end
  return locked(ctx, "node usb release " .. ids(list), function()
    return usb_switch(ctx, list, function(n) return ctx.ops:usb_release(n) end, each)
  end)
end

--- inventory ---

-- the stored inventory: { nodes = list, inventory = { [n] = { key = value } } }
function A.inventory_list(ctx, req)
  local list = A.nodes(ctx, req)
  local inv, sel = ctx.ops:inventory_list(), {}
  for _, n in ipairs(list) do sel[n] = inv[n] end
  return { nodes = list, inventory = sel }
end

-- the same for the nodes given; missing: the ones without; an error if
-- none has one
function A.inventory_show(ctx, req)
  local list, le = nodes_given(ctx, req, "inventory show")
  if not list then return nil, le end
  local res = A.inventory_list(ctx, req)
  res.missing = {}
  for _, n in ipairs(list) do
    if not res.inventory[n] then res.missing[#res.missing + 1] = n end
  end
  if #res.missing == #list then
    local _, e = err("inventory show: nothing stored for the nodes given", "notfound")
    return res, e
  end
  return res
end

-- collect, node by node:
-- { nodes = { { node, inventory, flush_error } | { node, error, forgot } } }
function A.inventory_refresh(ctx, req, each)
  local list, le = nodes_given(ctx, req, "inventory refresh")
  if not list then return nil, le end
  if ctx.dry then return err("inventory refresh: no dry run, it boots the nodes") end
  return locked(ctx, "node inventory refresh " .. ids(list), function()
    local res, first_err = { nodes = {} }, nil
    for _, n in ipairs(list) do
      local inv, saved = ctx.ops:inventory(n)
      local item
      if inv then
        item = { node = n, inventory = inv, flush_error = saved and saved.flush_err }
      else
        item = { node = n, error = saved, forgot = saved.forgot }
        first_err = first_err or saved
      end
      res.nodes[#res.nodes + 1] = item
      if each then each(item) end
    end
    ctx.ops:sync()
    if first_err then
      return res, { errmsg = "inventory incomplete", exitcode = first_err.exitcode, kind = A.kind(first_err) }
    end
    return res
  end)
end

--- node consoles ---

-- the console of the nodes: what is stored and what the tty is at now
-- { nodes = { { node, tty, baud, set, actual, raw } | { node, tty, baud,
-- set, missing = true } } }
function A.serial_speed(ctx, req)
  local list = A.nodes(ctx, req)
  local sl, res = ctx.ops:serial_list(), { nodes = {} }
  for _, n in ipairs(list) do
    local x = sl[n]
    local item = { node = n, tty = x.tty, baud = x.baud, set = x.set }
    if ctx.ops.hal.exists(x.tty) then
      local t, te = ctx.ops.hal.tty_get(x.tty)
      if t then item.actual, item.raw = t.speed, t.raw else item.error = te end
    else
      item.missing = true
    end
    res.nodes[#res.nodes + 1] = item
  end
  return res
end

-- req.speed: a rate of ops.BAUD_RATES or "default", stored for the nodes
-- given and applied to their ttys: { nodes = { item }, saved } (items as
-- ops:serial_set; saved as after a switch)
function A.serial_speed_set(ctx, req, each)
  local list, le = nodes_given(ctx, req, "serial speed set")
  if not list then return nil, le end
  if req.speed == nil then return err("serial speed set: give the speed, eg. 115200 or default") end
  local baud, be = ctx.ops.baud_of(req.speed)
  if baud == nil then return nil, be end
  return locked(ctx, "node serial speed set " .. ids(list), function()
    local items, t, dirty = ctx.ops:serial_set(list, baud, each)
    local res, first_err = { nodes = items }, nil
    for _, x in ipairs(items) do first_err = first_err or x.error end
    if dirty and not ctx.dry then
      local r, se = state.save(ctx.ops.hal, t)
      if r then
        res.saved = { changed = r.changed, cache = r.cache, path = r.path, flushed = r.flushed, why = r.why,
          flush_error = r.flush_err }
      else
        res.saved = { error = se or { errmsg = "?" } }
      end
    end
    if first_err then
      return res, { errmsg = "serial speed stored, not all ttys set", exitcode = first_err.exitcode,
        kind = A.kind(first_err) }
    end
    return res
  end)
end

--- node VLANs (net.lua) ---

local function state_result(r, se)
  if r then
    return { changed = r.changed, cache = r.cache, path = r.path, flushed = r.flushed, why = r.why,
      flush_error = r.flush_err }
  end
  return { error = se or { errmsg = "?" } }
end

-- { nodes = { { node, port, pvid (VID | false), tagged, set, live = {
-- pvid, tagged, untagged }, differs } | { ..., missing = true } } }
function A.vlan_list(ctx, req)
  local list = A.nodes(ctx, req)
  local live, e = net.live(ctx.ops)
  if not live then return nil, e end
  local t = state.load_saved(ctx.ops.hal) or {}
  local res = { nodes = {} }
  for _, n in ipairs(list) do res.nodes[#res.nodes + 1] = vlan_item(t, live, n) end
  return res
end

-- req.action add|del|set, req.vids (VIDs: "10,20-23", a list; "none" for
-- set), req.pvid (add: a VID; set: a VID or "none"; del: true). Checked for
-- all nodes first (add pvid on a node with a PVID: kind state, nothing
-- changed), then applied and stored. { action, nodes = { { node, port,
-- pvid, tagged, previous = { pvid, tagged }, changes, warnings, stored,
-- changed } | { node, ..., error } }, saved }
function A.vlan_change(ctx, req, each)
  local action = req.action
  if action ~= "add" and action ~= "del" and action ~= "set" then
    return err("vlan: expected add, del or set, got '" .. tostring(action) .. "'")
  end
  local list, le = nodes_given(ctx, req, "vlan " .. action)
  if not list then return nil, le end
  local vids, pvid
  if req.vids ~= nil then
    local v, ve = net.parse_vids(req.vids)
    if not v then return nil, ve end
    if #v == 0 and action ~= "set" then return err("vlan " .. action .. ": none only goes with set") end
    vids = v
  end
  if req.pvid ~= nil and req.pvid ~= false then
    if action == "del" then
      pvid = true
    else
      local p, pe = net.parse_pvid(req.pvid, action == "set")
      if p == nil then return nil, pe end
      pvid = p
    end
  elseif req.pvid == false and action == "set" then
    pvid = false
  end
  if not vids and pvid == nil then
    return err("vlan " .. action .. ": give VIDs (eg. 10,20-23) or pvid" .. (action == "set" and " VID|none" or
      (action == "add" and " VID" or "")))
  end
  return locked(ctx, "node vlan " .. action .. " " .. ids(list), function()
    local live, e = net.live(ctx.ops)
    if not live then return nil, e end
    local t = state.load_saved(ctx.ops.hal) or {}
    t.board = ctx.ops.p.name
    -- all nodes checked before anything is changed
    local plan = {}
    for _, n in ipairs(list) do
      local eff, lp = net.node_port(t, live, n)
      local new, w = net.change(eff, action, vids, pvid, "node" .. n)
      if not new then return nil, w end
      plan[#plan + 1] = { n = n, eff = eff, lp = lp, new = new, warn = w }
    end
    local res, dirty, first_err = { action = action, nodes = {} }, false, nil
    for _, x in ipairs(plan) do
      local port = "node" .. x.n
      local item = { node = x.n, port = port, pvid = x.new.pvid, tagged = x.new.tagged,
        previous = { pvid = x.eff.pvid, tagged = x.eff.tagged }, warnings = x.warn }
      if not x.lp then
        item.error = { errmsg = port .. " is no port of the switch", exitcode = 2, kind = "failed" }
      else
        local d, ae = net.port_apply(ctx.ops, port, x.new, x.lp)
        if d then item.changes = d else item.error = ae end
      end
      first_err = first_err or item.error
      local kp = "node" .. x.n .. "_vlan_pvid"
      local kt = "node" .. x.n .. "_vlan_tagged"
      local before = (t[kp] or "") .. "|" .. (t[kt] or "")
      net.port_to_state(t, net.node_prefix(x.n), x.new)
      item.stored = before ~= t[kp] .. "|" .. t[kt]
      dirty = dirty or item.stored
      item.changed = item.stored or (item.changes ~= nil and #item.changes > 0)
      res.nodes[#res.nodes + 1] = item
      if each then each(item) end
    end
    if dirty and not ctx.dry then res.saved = state_result(state.save(ctx.ops.hal, t)) end
    if first_err then
      return res, { errmsg = "vlan stored, not all ports set", exitcode = first_err.exitcode,
        kind = A.kind(first_err) }
    end
    return res
  end)
end

--- the board network: the uplink mode, the uplink VLANs (net.lua) ---

local function trimmed(s) return s and (s:gsub("%s+$", "")) end

-- the network config, effective (state over live), the live one and a
-- pending try: { mode, mode_set, live_mode, bond = { mode, hash, lacp },
-- live_bond, uplinks = { { port, pvid, tagged, set, active, master, up,
-- carrier, speed, live = { pvid, tagged }, differs } }, pending = { id,
-- what, remaining, deadline, mode } }
function A.net_show(ctx)
  local o = ctx.ops
  local live, e = net.live(o)
  if not live then return nil, e end
  local t = state.load_saved(o.hal) or {}
  local c = net.config(t, live)
  local active = {}
  for _, p in ipairs(net.uplink_ports(c.mode)) do active[p] = true end
  local res = { mode = c.mode, mode_set = c.stored.mode, live_mode = live.mode, bond = c.bond, live_bond = live.bond,
    bond_modes = net.bond_modes(o), uplinks = {} }
  for _, p in ipairs(net.UPLINK_PORTS) do
    local x = c.ports[p]
    local l, lp = live.links[p], live.ports[p]
    local item = { port = p, pvid = x.pvid, tagged = x.tagged, set = c.stored[p], active = active[p] or false }
    if l then item.master, item.up = l.master, l.up or false end
    local car = trimmed(o.hal.read("/sys/class/net/" .. p .. "/carrier"))
    if car then item.carrier = car == "1" end
    local sp = tonumber(trimmed(o.hal.read("/sys/class/net/" .. p .. "/speed")) or "")
    if sp and sp > 0 then item.speed = sp end
    if lp then
      item.live = { pvid = lp.pvid, tagged = lp.tagged }
      item.differs = not net.equal_port(x, lp)
    elseif active[p] then
      item.differs = true
    end
    res.uplinks[#res.uplinks + 1] = item
  end
  local pd = net.pending(o)
  if pd then
    res.pending = { id = pd.id, what = pd.what, remaining = pd.remaining, deadline = pd.deadline, mode = pd.new.mode }
  end
  return res
end

local function pick(v, list, what)
  for _, x in ipairs(list) do if v == x then return x end end
  return err(string.format("%s: expected %s, got '%s'", what, table.concat(list, ", "), tostring(v)))
end

local function try_seconds(v)
  if v == nil then return net.TRY_S.default end
  local n = tonumber(v)
  n = n and math.tointeger(n)
  if not n or n < net.TRY_S.min or n > net.TRY_S.max then
    return err(string.format("try: expected seconds %d..%d, got '%s'", net.TRY_S.min, net.TRY_S.max, tostring(v)))
  end
  return n
end

local function cfg_copy(c)
  local n = { mode = c.mode, bond = { mode = c.bond.mode, hash = c.bond.hash, lacp = c.bond.lacp }, ports = {} }
  for p, x in pairs(c.ports) do
    local tg = {}
    for i, v in ipairs(x.tagged) do tg[i] = v end
    n.ports[p] = { pvid = x.pvid, tagged = tg }
  end
  return n
end

local function cfg_same(a, b)
  local ka, kb = net.cfg_to_state({}, a), net.cfg_to_state({}, b)
  for k, v in pairs(ka) do if kb[k] ~= v then return false end end
  return true
end

-- old -> new tried (applied, reverted by a timer unless confirmed); in a
-- dry run only shown. { what, changed, id, seconds, deadline, steps,
-- vlans, mode, bond } | nil, err
local function net_try(ctx, live, old, new, secs, what)
  local res = { what = what, mode = new.mode, bond = new.bond, changed = not cfg_same(old, new) }
  if not res.changed then return res end
  if ctx.dry then
    local r, e = net.apply(ctx.ops, new, live)
    if not r then return nil, e end
    res.steps, res.vlans, res.seconds = r.steps, r.vlans, secs
    return res
  end
  local r, e = net.try(ctx.ops, old, new, secs, what)
  if not r then return nil, e end
  res.id, res.seconds, res.deadline = r.id, r.seconds, r.deadline
  res.steps, res.vlans = r.applied.steps, r.applied.vlans
  return res
end

-- req.mode bridge|bond, req.bond (bond mode), req.hash, req.lacp, req.try
-- (seconds until it is reverted, default 120): tried, see net_try
function A.net_set(ctx, req)
  local mode, bond, hash, lacp, e
  if req.mode ~= nil then mode, e = pick(req.mode, { "bridge", "bond" }, "mode"); if not mode then return nil, e end end
  local modes = net.bond_modes(ctx.ops)
  if req.bond ~= nil then bond, e = pick(req.bond, modes, "bond"); if not bond then return nil, e end end
  if req.hash ~= nil then hash, e = pick(req.hash, net.HASHES, "hash"); if not hash then return nil, e end end
  if req.lacp ~= nil then lacp, e = pick(req.lacp, net.LACP_RATES, "lacp"); if not lacp then return nil, e end end
  if not (mode or bond or hash or lacp) then
    return err("network set: give mode bridge|bond, bond " .. table.concat(modes, "|") .. ", hash "
      .. table.concat(net.HASHES, "|") .. " or lacp " .. table.concat(net.LACP_RATES, "|"))
  end
  local secs, se = try_seconds(req.try)
  if not secs then return nil, se end
  return locked(ctx, "board network set", function()
    local live, le = net.live(ctx.ops)
    if not live then return nil, le end
    local old = net.config(state.load_saved(ctx.ops.hal) or {}, live)
    local new = cfg_copy(old)
    new.mode = mode or new.mode
    new.bond.mode, new.bond.hash, new.bond.lacp = bond or new.bond.mode, hash or new.bond.hash, lacp or new.bond.lacp
    if (hash or lacp) and not net.hashed(new.bond.mode) then
      return err(string.format("network set: %s is not for bond %s (no hash, no LACP)", hash and "hash" or "lacp",
        new.bond.mode))
    end
    if lacp and new.bond.mode ~= "802.3ad" then
      return err("network set: lacp is only for bond 802.3ad, not " .. new.bond.mode)
    end
    local words = {}
    if mode then words[#words + 1] = "mode " .. mode end
    if bond then words[#words + 1] = "bond " .. bond end
    if hash then words[#words + 1] = "hash " .. hash end
    if lacp then words[#words + 1] = "lacp " .. lacp end
    return net_try(ctx, live, old, new, secs, table.concat(words, " "))
  end)
end

-- the ports of a request: a list or words ("ge0 ge1", "ge0,ge1")
local function parse_ports(v)
  local list, seen = {}, {}
  local function add(w)
    local p = pick(w, net.UPLINK_PORTS, "ports")
    if not p then return false end
    if not seen[p] then seen[p] = true; list[#list + 1] = p end
    return true
  end
  local words = {}
  if type(v) == "table" then
    for _, x in ipairs(v) do words[#words + 1] = tostring(x) end
  elseif type(v) == "string" then
    for w in v:gmatch("[^,%s]+") do words[#words + 1] = w end
  end
  for _, w in ipairs(words) do
    if not add(w) then return pick(w, net.UPLINK_PORTS, "ports") end
  end
  if #list == 0 then return err("give the ports: " .. table.concat(net.UPLINK_PORTS, ", ")) end
  return list
end

-- req.action add|del|set, req.ports, req.vids, req.pvid, req.try: the
-- VLANs of uplink ports (the ones of the mode: ge0 ge1 | bond0), the rules
-- of node vlan; tried as net_set (+ ports = { { port, pvid, tagged,
-- previous, warnings } })
function A.net_vlan(ctx, req)
  local action = req.action
  if action ~= "add" and action ~= "del" and action ~= "set" then
    return err("network vlan: expected add, del or set, got '" .. tostring(action) .. "'")
  end
  local ports, pe = parse_ports(req.ports)
  if not ports then return nil, pe end
  local vids, pvid
  if req.vids ~= nil then
    local v, ve = net.parse_vids(req.vids)
    if not v then return nil, ve end
    if #v == 0 and action ~= "set" then return err("network vlan " .. action .. ": none only goes with set") end
    vids = v
  end
  if req.pvid ~= nil and req.pvid ~= false then
    if action == "del" then
      pvid = true
    else
      local p, ppe = net.parse_pvid(req.pvid, action == "set")
      if p == nil then return nil, ppe end
      pvid = p
    end
  elseif req.pvid == false and action == "set" then
    pvid = false
  end
  if not vids and pvid == nil then return err("network vlan " .. action .. ": give VIDs or pvid") end
  local secs, se = try_seconds(req.try)
  if not secs then return nil, se end
  return locked(ctx, "board network vlan " .. action, function()
    local live, le = net.live(ctx.ops)
    if not live then return nil, le end
    local old = net.config(state.load_saved(ctx.ops.hal) or {}, live)
    local active = {}
    for _, p in ipairs(net.uplink_ports(old.mode)) do active[p] = true end
    local new, items = cfg_copy(old), {}
    for _, p in ipairs(ports) do
      if not active[p] then
        return err(string.format("network vlan: %s is not in use in %s mode, the uplinks are %s", p, old.mode,
          table.concat(net.uplink_ports(old.mode), " ")))
      end
      local np, w = net.change(old.ports[p], action, vids, pvid, p)
      if not np then return nil, w end
      new.ports[p] = np
      items[#items + 1] = { port = p, pvid = np.pvid, tagged = np.tagged, warnings = w,
        previous = { pvid = old.ports[p].pvid, tagged = old.ports[p].tagged } }
    end
    local res, te = net_try(ctx, live, old, new, secs, "vlan " .. action .. " " .. table.concat(ports, ","))
    if not res then return nil, te end
    res.ports = items
    return res
  end)
end

-- req.id: only this try (nil: the pending one). The tried config into
-- the state: { id, what, saved } | nil, err (state: nothing pending)
function A.net_confirm(ctx, req)
  return locked(ctx, "board network confirm", function()
    local t = state.load_saved(ctx.ops.hal) or {}
    t.board = ctx.ops.p.name
    local r, e = net.confirm(ctx.ops, req.id, t)
    if not r then return nil, e end
    local res = { id = r.id, what = r.what }
    if not ctx.dry then res.saved = state_result(state.save(ctx.ops.hal, t)) end
    return res
  end)
end

-- the timer's call (req.retry): a failed attempt (board lock busy, apply
-- failed) is tried again after a pause, while the try is still pending
A.NET_REVERT_TRIES = 30
A.NET_REVERT_PAUSE_MS = 5000

-- req.id: only this try (a late timer, or a GUI revert of a try that
-- ended meanwhile, finds nothing). req.timer: the try's own timer calls
-- (the CLI sets it from BMCLI_NET_TIMER; the API never passes it): the
-- timer is not killed, the event says "not confirmed in time".
-- { id, what, steps, vlans } | { nothing = true }
function A.net_revert(ctx, req)
  local function once()
    return locked(ctx, "board network revert", function()
      local r, e = net.revert(ctx.ops, req.id, req.timer == true)
      if not r then return nil, e end
      if r.nothing then return { nothing = true } end
      return { id = r.id, what = r.what, steps = r.applied.steps, vlans = r.applied.vlans }
    end)
  end
  local r, e = once()
  if r or not req.retry or ctx.dry then return r, e end
  for n = 2, A.NET_REVERT_TRIES do
    local p = net.pending(ctx.ops)
    if not p or (req.id and p.id ~= req.id) then return { nothing = true } end
    ctx.ops:event("net: revert of %s failed (%s), attempt %d of %d in %d s", p.id,
      type(e) == "table" and tostring(e.errmsg) or tostring(e), n, A.NET_REVERT_TRIES,
      A.NET_REVERT_PAUSE_MS // 1000)
    ctx.ops.hal.sleep_ms(A.NET_REVERT_PAUSE_MS)
    r, e = once()
    if r then return r, e end
  end
  return nil, e
end

--- board ---

-- { board, model, boot = ops:boot_info(), + A.status }
--- images ---

-- the images below the image dirs, as ops:images finds them; req.sbc,
-- req.kind: only these (exact values, as the CLI passes them after its
-- matching; nil: all). { images = { { sbc, kind, comp, size, name, path,
-- shadowed } }, dir (where to put them), sbc, kind } | nil, err (usage)
function A.image_list(ctx, req)
  local p = ctx.ops.p
  local f = {}
  for _, k in ipairs({ "sbc", "kind" }) do
    local v = req[k]
    if v ~= nil then
      local choices = k == "sbc" and (p.image_types or {}) or require("bmcli.ops").IMAGE_KINDS
      local ok = false
      for _, c in ipairs(choices) do if v == c then ok = true end end
      if not ok then
        return err(string.format("%s: expected %s, got '%s'", k, table.concat(choices, ", "), tostring(v)))
      end
      f[k] = v
    end
  end
  return { images = ctx.ops:images(f), dir = (p.gadget_dirs or { "/mmc" })[1], sbc = f.sbc, kind = f.kind }
end

function A.board_status(ctx, req)
  local res = A.status(ctx, req)
  res.board, res.model = ctx.ops.p.name, ctx.ops.p.model
  res.boot = ctx.ops:boot_info()
  -- the network, if it can be read
  if ctx.ops.hal.net_show then res.network = A.net_show(ctx) end
  return res
end

-- the metrics of /metrics as data, read only, no lock (as the endpoint):
-- { families = { { name, type, help, samples = { { labels = { { key,
-- value } }, value } } } } }
function A.board_metrics(ctx)
  return { families = require("bmcli.metrics").data(ctx) }
end

-- { skipped, path, flushed } | res, flush_err
function A.board_save(ctx)
  return locked(ctx, "board save", function()
    local r, e = ctx.ops:save(nil, { force = true })
    if not r then return nil, e end
    local res = { skipped = r.skipped, path = r.path, flushed = r.flushed }
    -- the ifupdown-ng files of the switch (ifaces.lua), if it can be read;
    -- a file that cannot be written (read-only /etc) is a warning
    if ctx.ops.hal.net_show then
      local live, le = net.live(ctx.ops)
      if live then
        local t = state.load_saved(ctx.ops.hal) or {}
        -- a try pending: its old config, not the live one (a reboot must
        -- boot the old config; security audit run-2)
        local pd = net.pending(ctx.ops)
        if pd then
          local t2 = {}
          for k, v in pairs(t) do t2[k] = v end
          net.cfg_to_state(t2, pd.old)
          t = t2
          res.pending = pd.id
        end
        res.ifaces = require("bmcli.ifaces").write(ctx.ops, t, live)
      else
        res.ifaces = { error = le }
      end
    end
    if r.flush_err then return res, r.flush_err end
    return res
  end)
end

-- the cached state to the persistent file, if it differs (bmc service stop)
-- { path, flushed, why }
function A.board_flush(ctx)
  return locked(ctx, "board flush", function()
    local fl, why = state.flush(ctx.ops.hal, { force = true })
    if fl == nil then return nil, why end
    return { path = state.path(), flushed = fl, why = why }
  end)
end

-- req: the options of ops:restore (stagger: ms before each further node
-- switched on); { source, warning, nodes = { r } } (no source: nothing)
function A.board_restore(ctx, req)
  return locked(ctx, "board restore", function()
    local r, re = ctx.ops:restore(req)
    if not r then return nil, re end
    local res = { source = r.source, warning = r.warning, nodes = r.results or {} }
    local changed = false
    for _, x in ipairs(res.nodes) do changed = changed or x.changed end
    if changed and not ctx.dry then
      local s, se = ctx.ops:sync()
      if not s then return res, se end
    end
    return res
  end)
end

-- ops:sync() as it is, then the node consoles (r.serial: ops:serial_sync)
-- then the saved state follows the hardware (state.lua): the files merged,
-- the node power as detected (a node in an undefined state keeps its saved
-- value); not in a dry run, not with BMCLI_AUTOSAVE=0. r.saved as after a
-- switch: { changed, cache, path, flushed, why, flush_error } | { error }
function A.board_sync(ctx)
  return locked(ctx, "board sync", function()
    local r, e = ctx.ops:sync()
    if not r then return nil, e end
    -- the node consoles to their speed (a missing tty: nothing to set)
    r.serial = ctx.ops:serial_sync()
    -- the stored node VLANs (nodes without stored ones: left as they are)
    local t = state.load_saved(ctx.ops.hal) or {}
    r.vlan = net.sync_nodes(ctx.ops, t)
    -- the stored network config (no keys stored: left as it is; a try
    -- pending: left to its confirm or revert)
    local stored = false
    for k in pairs(t) do
      if k:find("^net_") or k:find("^uplink_") then stored = true end
    end
    local pd = stored and net.pending(ctx.ops)
    if pd then
      r.net = { pending = pd.id }
    elseif stored then
      local live, le = net.live(ctx.ops)
      local na, ne
      if live then na, ne = net.apply(ctx.ops, net.config(t, live), live) else ne = le end
      r.net = na and { steps = na.steps, vlans = na.vlans, changed = na.changed } or { error = ne }
    end
    if not ctx.dry and os.getenv("BMCLI_AUTOSAVE") ~= "0" then
      local s, se = ctx.ops:save()
      if s then
        r.saved = { changed = s.changed, cache = s.cache, path = s.path, flushed = s.flushed, why = s.why,
          flush_error = s.flush_err }
      else
        r.saved = { error = se or { errmsg = "?" } }
      end
    end
    return r
  end)
end

return A

-- vim: ts=2 et sw=2 ft=lua
