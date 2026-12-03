-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- bmcli command table, argument parsing and text output.
-- All hardware work is done by ops.lua.

local CLI = require("bmcli.CLI")
local board = require("bmcli.board")
local ops_mod = require("bmcli.ops")

local M = {}

local function out(fmt, ...) io.stdout:write(string.format(fmt, ...), "\n") end
local function info(ctx, fmt, ...)
  if ctx.verbose then io.stderr:write("I: ", string.format(fmt, ...), "\n") end
end

local USAGE = [[
Usage: bmcli [-n|--dry-run] [-v|--verbose] [-t|--timing] OBJECT [ID] [VERB] [ARGS]

  Names can be abbreviated if unique, eg. 'n 2 p of' for 'node 2 power off'.
  IDs: 1..4, all, lists and ranges like 1,3 or 2-4 (default: all).

  node [ID] [status]          show node power state (rail, enable line, latch)
  node [ID] power             same
  node [ID] power on|off      switch nodes, idempotent, saves the state
  node [ID] power reset [delay S]
                              hard reset by power cycling: rail off, wait S
                              seconds (default 2), on again; a node that is
                              off stays off
  node [ID] power shutdown [timeout S]
                              clean power off of an RK1: press its power
                              button (en), wait until its switch port link
                              drops (at most S seconds, default 60), then off
  node ID msd [noexport]      the node's storage as a block device on the BMC
                              (RK1, CM4; v2.4): USB to the BMC, boot from USB,
                              RK1: usbplug + rockusb, CM4: rpiboot mass-storage-
                              gadget64 if /mmc/CM4/turingpi2-alpine.CM4.mass-
                              storage-gadget64.bin exists, else msd; then exported as
                              mass storage on the BMC USB OTG port (gadget)
  node ID msd stop            gadget released, node off, USB boot released
  node set ID power on|off    same, iproute2 style
  board [status]              show board and node state
  board save                  save current state to $BMCLI_STATE
                              (default /var/lib/bmcli/state)
  board restore [stagger MS]  apply saved state, falls back to /etc/bmcli/state,
                              no state file: nothing is touched
                              (stagger: wait before each further node switched on,
                              default 1000)
  board sync                  drive the en lines to match the rails, set the
                              front panel LEDs from the actual node state

  EN column: 1* or 0* = the line reads so, but is not driven (input)
  help                        this text

Environment: BMCLI_BOARD=v2_4|v2_5 (override detection), BMCLI_AUTOSAVE=0,
             BMCLI_STATE, BMCLI_STATE_DEFAULT, BMCLI_HAL=linux|mock,
             BMCLI_RK_LOADER, BMCLI_RPIBOOT_DIR (msd boot files),
             BMCLI_CM4_MSG64 (mass-storage-gadget64 file, "" = legacy msd),
             BMCLI_RUN_DIR (default /run/bmcli)]]

local function err(msg, code) return nil, { errmsg = msg, exitcode = code or 1 } end

-- "2", "1,3", "2-4", "all" -> appends to ctx.nodes; true if it was an id
local function parse_ids(tok, ctx, max)
  if tok == "all" then
    ctx.nodes = ctx.nodes or {}
    for n = 1, max do ctx.nodes[#ctx.nodes + 1] = n end
    return true
  end
  if not tok:find("^%d[%d,%-]*$") then return false end
  ctx.nodes = ctx.nodes or {}
  for part in tok:gmatch("[^,]+") do
    local a, b = part:match("^(%d+)%-(%d+)$")
    a, b = tonumber(a or part), tonumber(b or a or part)
    if not a or not b or a < 1 or b > max or a > b then
      return nil, { errmsg = string.format("invalid node '%s', expected 1..%d", part, max), exitcode = 1 }
    end
    for n = a, b do ctx.nodes[#ctx.nodes + 1] = n end
  end
  return true
end

local function nodes_of(ctx)
  local seen, list = {}, {}
  for _, n in ipairs(ctx.nodes or {}) do
    if not seen[n] then seen[n] = true; list[#list + 1] = n end
  end
  if #list == 0 then
    for n = 1, ctx.ops.p.nodes do list[#list + 1] = n end
  end
  table.sort(list)
  return list
end

local function fmt(v) if v == nil then return "-" end return tostring(v) end

local function print_status(ctx, list)
  local st = ctx.ops:status()
  local latch = st.latch ~= nil
  out("%-5s %-8s %-5s %-3s%s", "NODE", "POWER", "RAIL", "EN", latch and " LATCH" or "")
  for _, n in ipairs(list) do
    local s = st.nodes[n]
    local en = fmt(s.en) .. ((s.en ~= nil and not s.en_driven) and "*" or "")
    local note = s.mismatch and ("  ! " .. s.mismatch) or ""
    if s.msd then
      note = note .. string.format("  msd %s (%s)%s", s.msd.disk and s.msd.disk.dev or "no disk yet",
        s.msd.driver, s.msd.exported and ", exported" or "")
    end
    out("%-5s %-8s %-5s %-3s%s%s", "node" .. n, s.power, fmt(s.rail), en,
      latch and (" " .. fmt(s.latch)) or "", note)
    if s.en_err and ctx.verbose then io.stderr:write("W: node", n, ": ", s.en_err, "\n") end
  end
  if ctx.verbose then
    info(ctx, "board %s, hal %s, power LED %s", st.board, ctx.ops.hal.name, fmt(st.power_led and st.power_led:gsub("%s+$", "")))
    if st.latch then info(ctx, "latch shadow %s valid %s", st.latch.shadow, st.latch.valid) end
  end
  return st
end

local function print_power(ctx, r)
  local line
  if r.changed then
    line = string.format("node%d: %s -> %s (%s)", r.node, r.before, r.after, table.concat(r.actions, ", "))
  else
    line = string.format("node%d: %s (unchanged)", r.node, r.after)
  end
  if ctx.timing then line = line .. string.format(" %dms", r.ms or 0) end
  out("%s", line)
end

-- after a change: keep LEDs and the saved state in line
local function after_change(ctx, nodes)
  if ctx.dry then return true end
  local s, e = ctx.ops:sync()
  if not s then return nil, e end
  if os.getenv("BMCLI_AUTOSAVE") ~= "0" then
    -- the nodes are switched already: a state that cannot be saved (eg. a
    -- read-only overlay) is only a warning, the exit code is the switch's
    local r, se = ctx.ops:save(nodes)
    if not r then
      io.stderr:write("W: state not saved: ", se and se.errmsg or "?", "\n")
    elseif r.changed then
      info(ctx, "state saved to %s", r.path)
    end
  end
  return true
end

--- command table ---

local node = { PRIORITY = { "power", "status", "set", "msd" } }
node.SELECT = function(tok, ctx) return parse_ids(tok, ctx, ctx.ops.p.nodes) end

function node.status(argv, i, ctx)
  while argv[i] do
    local ok, e = parse_ids(argv[i], ctx, ctx.ops.p.nodes)
    if e then return nil, e end
    if not ok then return err("unexpected '" .. argv[i] .. "'") end
    i = i + 1
  end
  print_status(ctx, nodes_of(ctx))
  return true
end
node.DEFAULT = node.status

function node.power(argv, i, ctx)
  local want
  local opts = {}
  while argv[i] do
    local ok, e = parse_ids(argv[i], ctx, ctx.ops.p.nodes)
    if e then return nil, e end
    if not ok then
      local w, me = CLI.match({ "on", "off", "reset", "shutdown", "timeout", "delay" }, argv[i])
      if me then return nil, me end
      if not w then return err("unexpected '" .. argv[i] .. "', expected on, off, reset, shutdown or a node id") end
      if w == "timeout" or w == "delay" then
        local s = tonumber(argv[i + 1] or "")
        if not s or s < 0 then return err(w .. ": expected seconds") end
        opts[w .. "_ms"] = math.floor(s * 1000)
        i = i + 1
      else
        if want and want ~= w then return err("both " .. want .. " and " .. w .. " given") end
        want = w
      end
    end
    i = i + 1
  end
  if opts.timeout_ms and want ~= "shutdown" then return err("timeout only goes with shutdown") end
  if opts.delay_ms and want ~= "reset" then return err("delay only goes with reset") end
  if not want then
    print_status(ctx, nodes_of(ctx))
    return true
  end
  local changed = false
  local first_err
  local touched = {}
  for _, n in ipairs(nodes_of(ctx)) do
    local r, e
    if want == "shutdown" then
      r, e = ctx.ops:shutdown(n, opts)
      if r and r.forced then io.stderr:write("W: node", n, ": did not go off in time, power cut\n") end
    elseif want == "reset" then
      r, e = ctx.ops:reset(n, { off_ms = opts.delay_ms })
    else
      r, e = ctx.ops:power_set(n, want)
    end
    if r then
      print_power(ctx, r)
      changed = changed or r.changed
      if r.changed then touched[#touched + 1] = n end
    else
      io.stderr:write("E: ", e.errmsg, "\n")
      first_err = first_err or e
      changed = true
    end
  end
  if changed then
    local ok, e = after_change(ctx, touched)
    if not ok then return nil, e end
  end
  if first_err then return nil, { errmsg = "not all nodes reached '" .. want .. "'", exitcode = first_err.exitcode } end
  return true
end

local function human(bytes)
  if not bytes then return "?" end
  return string.format("%.1f GB", bytes / 1e9)
end

function node.msd(argv, i, ctx)
  local stop, export = false, true
  while argv[i] do
    local ok, e = parse_ids(argv[i], ctx, ctx.ops.p.nodes)
    if e then return nil, e end
    if not ok then
      local w, me = CLI.match({ "stop", "noexport" }, argv[i])
      if me then return nil, me end
      if not w then return err("unexpected '" .. argv[i] .. "', expected stop, noexport or a node id") end
      if w == "stop" then stop = true else export = false end
    end
    i = i + 1
  end
  local list = nodes_of(ctx)
  if not ctx.nodes or #list ~= 1 then return err("msd: give exactly one node") end
  local n = list[1]
  local r, e
  if stop then
    r, e = ctx.ops:msd_stop(n)
    if not r then return nil, e end
    out("node%d: msd stopped%s", n, #r.actions > 0 and (" (" .. table.concat(r.actions, ", ") .. ")") or "")
  else
    r, e = ctx.ops:msd(n, { export = export })
    if not r then
      if not ctx.dry then ctx.ops:sync() end
      return nil, e
    end
    if ctx.dry then
      out("node%d: msd (dry run)", n)
    else
      local line = string.format("node%d: msd %s (%s, %s, %s)", n, r.disk.dev, human(r.disk.size),
        r.disk.model or "?", r.driver)
      if r.export then
        line = line .. string.format(", exported on %s", r.export.udc)
      elseif export then
        io.stderr:write("W: not exported: ", r.export_err or "?", "\n")
      end
      if ctx.timing then line = line .. string.format(" %dms", r.ms or 0) end
      out("%s", line)
    end
    info(ctx, "%s", table.concat(r.actions, ", "))
  end
  if not ctx.dry then
    local s, se = ctx.ops:sync()
    if not s then return nil, se end
  end
  return true
end

node.set = node -- "node set 2 power on" == "node 2 power on"

local boardcmd = {}

function boardcmd.status(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  out("board: %s (%s)", ctx.ops.p.name, ctx.ops.p.model)
  print_status(ctx, nodes_of(ctx))
  return true
end
boardcmd.DEFAULT = boardcmd.status

function boardcmd.save(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local r, e = ctx.ops:save()
  if not r then return nil, e end
  for _, s in ipairs(r.skipped) do io.stderr:write("W: not saved, undefined state: ", s, "\n") end
  out("saved to %s%s", r.path, r.changed and "" or " (unchanged)")
  return true
end

function boardcmd.restore(argv, i, ctx)
  local opts, e = CLI.parse_into_table({ stagger = tonumber(os.getenv("BMCLI_STAGGER_MS") or "") or 1000 }, argv, i)
  if not opts then return nil, e end
  local r, re = ctx.ops:restore(opts)
  if not r then return nil, re end
  if not r.source then
    out("no state file, nothing restored")
    return true
  end
  info(ctx, "restoring from %s", r.source)
  if r.warning then io.stderr:write("W: ", r.warning, "\n") end
  local changed = false
  for _, res in ipairs(r.results) do
    print_power(ctx, res)
    changed = changed or res.changed
  end
  if changed and not ctx.dry then
    local s, se = ctx.ops:sync()
    if not s then return nil, se end
  end
  return true
end

function boardcmd.sync(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local r, e = ctx.ops:sync()
  if not r then return nil, e end
  if r.warning then io.stderr:write("W: ", r.warning, "\n") end
  for _, x in ipairs(r.en) do out("node%d: en=%d (driven)", x.node, x.en) end
  out("power LED %s%s", r.power_led, r.led_changed and " (set)" or " (unchanged)")
  for _, s in ipairs(r.status.nodes) do
    if s.power ~= "on" and s.power ~= "off" then
      io.stderr:write(string.format("W: node%d is %s\n", s.node, s.power))
    end
    if s.mismatch then
      io.stderr:write(string.format("W: node%d %s\n", s.node, s.mismatch))
    end
  end
  return true
end

local function help() out("%s", USAGE) return true end

M.commands = {
  PRIORITY = { "node", "board" },
  node = node,
  board = boardcmd,
  help = help,
  DEFAULT = function(argv, i)
    if argv[i] then return err("unknown object '" .. argv[i] .. "', try 'help'") end
    return help()
  end,
}

--- entry ---

function M.main(argv)
  local ctx = {}
  local rest = {}
  for _, a in ipairs(argv) do
    if #rest == 0 and (a == "-n" or a == "--dry-run") then ctx.dry = true
    elseif #rest == 0 and (a == "-v" or a == "--verbose") then ctx.verbose = true
    elseif #rest == 0 and (a == "-t" or a == "--timing") then ctx.timing = true
    elseif #rest == 0 and (a == "-h" or a == "--help") then rest[#rest + 1] = "help"
    elseif #rest == 0 and a:find("^%-") then return nil, { errmsg = "unknown option '" .. a .. "'", exitcode = 1 }
    else rest[#rest + 1] = a end
  end
  if rest[1] == "help" or #rest == 0 then return help() end

  local hal = require("bmcli.hal." .. (os.getenv("BMCLI_HAL") or "linux"))
  local profile, perr = board.detect(hal)
  if not profile then return nil, perr end
  if ctx.dry then hal = require("bmcli.hal.dryrun")(hal) end
  ctx.ops = ops_mod.new(hal, profile)
  return CLI.action(M.commands, rest, 1, ctx)
end

return M

-- vim: ts=2 et sw=2 ft=lua
