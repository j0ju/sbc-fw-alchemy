-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- bmcli command table, argument parsing and text output.
-- All hardware work is done by ops.lua.

local CLI = require("bmcli.CLI")
local board = require("bmcli.board")
local config = require("bmcli.config")
local ops_mod = require("bmcli.ops")
local log = require("bmcli.log")
local state = require("bmcli.state")
local syslog = require("bmcli.syslog")

local M = {}

local function out(fmt, ...) io.stdout:write(string.format(fmt, ...), "\n") end
-- details only -v asks for, at info
local function info(ctx, fmt, ...)
  if ctx.verbose then ctx.log:info(fmt, ...) end
end

-- "@@@@" stands for the node command: "bmcli node" or, called as Node, "Node"
local USAGE_NODE = [[
  @@@@ [status] [NODES]       the nodes: power, USB routing (v2.4: to the BMC
                              or the USB-A port, the node selected; v2.5: the
                              hub to the BMC or the USB-C port, node 1 to the
                              hub or its USB-A port), per node USB mode and
                              boot pin, the nodes in msd with their USB
                              device (id, strings) and disks (device, the name
                              the node gives it, size, /dev/nodeN link);
                              -v: rail and enable line (v2.5: latch) too
  @@@@ power [status] [NODES]
                              same
  @@@@ power on|off NODES     switch nodes, idempotent, saves the state
  @@@@ power reset [delay S] NODES
                              hard reset by power cycling: rail off, wait S
                              seconds (default 2), on again; a node that is
                              off stays off
  @@@@ power shutdown [timeout S] NODES
                              clean power off of an RK1: press its power
                              button (en), wait until its switch port link
                              drops (at most S seconds, default 60), then off
  @@@@ msd                    same as msd status
  @@@@ msd NODE               same as msd start
  @@@@ msd status [NODES]     same as status
  @@@@ msd start NODES        the node's storage as block devices on the BMC
                              (RK1, CM4, CM5): USB to the BMC, boot from USB
                              the storage gadget if it exists (/mmc/TP2/
                              TYPE.storage-gadget.usbboot.bin, else in
                              /opt/bmcli/lib; TYPE RK1, CM4, CM5), else RK1: usbplug + rockusb,
                              CM4: the legacy msd firmware, CM5: fails; waits
                              for all its disks (eMMC, NVMe, SATA), each
                              linked as /dev/nodeN/<name>. v2.4: one node at a time
                              (USB mux), fails if another node is in msd or
                              starting it; v2.5: several nodes (USB hub), one
                              after the other, RK1s without their gadget
                              (usbplug) one at a time (rkdeveloptool)
  @@@@ msd stop NODES         nodes off, USB boot released
  @@@@ usb [status] [NODES]   same as status
  @@@@ usb route bmc NODES    the node's USB to the BMC as USB device (its
                              running OS may offer a gadget), the BMC host;
                              power and boot pin untouched. v2.4: one node
                              (USB mux), refused while another is in msd;
                              v2.5: the hub to the BMC, all nodes move
  @@@@ usb release NODES      v2.4: the node's USB link off (mux off, USB-A
                              port power off), the node stays on; a node in
                              msd keeps running without USB (refused while
                              one of its disks is mounted); v2.5: not
                              available yet
  @@@@ inventory [status] [NODES]
                              the stored inventory, a table: type, RAM, disks
                              of the modules (state, /run/cache/bmcli)
  @@@@ inventory list [NODES] same as inventory status
  @@@@ inventory show NODES   all of a node's stored inventory, one line per
                              key: type, chip, model, revision, RAM, serial,
                              MAC, flash, each disk, time of collection
  @@@@ inventory NODES        same as inventory show
  @@@@ inventory refresh|up NODES
                              collect it: boots each node that is off into
                              msd, reads the module (its storage gadget's
                              USB strings; RK1 without the gadget:
                              rkdeveloptool, no RAM, serial), switches it off
                              again; a node in msd stays there, one on is
                              refused

  NODES: 1..4, all, lists and ranges like 1,3 or 2-4, several words allowed.
  DATA and NODES go in any order after the action. Names can be abbreviated
  if unique, eg. '@@@@ p of 2' for '@@@@ power off 2'.
  EN column: 1* or 0* = the line reads so, but is not driven (input)
  RAIL column: on* = on by the latch, the regulator does not know it yet
  (v2.5 after a BMC reset; board sync adopts it)]]

local USAGE_BOARD = [[
  board [status]              show board and node state, the known
                              inventory (bmcli alone does this too; help,
                              -h, --help, -: this help)
  board save                  save current state to $BMCLI_STATE
                              (default /var/lib/bmcli/state)
  board flush                 copy the cached state ($BMCLI_STATE_CACHE,
                              default /run/cache/bmcli/state) to $BMCLI_STATE
                              if it differs; changes go to the cache and are
                              copied when the two files are 1800 s
                              ($BMCLI_STATE_FLUSH_S) or more apart
  board restore [stagger MS]  apply saved state, falls back to /etc/bmcli/state,
                              no state file: nothing is touched
                              (stagger: wait before each further node switched on,
                              default 1000)
  board sync                  drive the en lines to match the rails, set the
                              front panel LEDs from the actual node state
  help                        this text]]

local USAGE_ENV = [[
Environment: BMCLI_BOARD=v2_4|v2_5 (override detection), BMCLI_AUTOSAVE=0,
             BMCLI_STATE, BMCLI_STATE_CACHE, BMCLI_STATE_FLUSH_S,
             BMCLI_STATE_DEFAULT, BMCLI_HAL=linux|mock,
             BMCLI_CONF (default /etc/bmcli/bmcli.conf: hal=, board=;
             the environment wins),
             BMCLI_RK_LOADER, BMCLI_RPIBOOT_DIR (msd boot files),
             BMCLI_CM4_MSG64 (CM4 storage gadget file, "" = legacy msd),
             BMCLI_CM5_MSG64 (CM5 storage gadget file),
             BMCLI_RUN_DIR (default /run/bmcli),
             BMCLI_PROGRESS=1|0 (what bmcli is doing on stderr: "N: ..."
             the changes, "power:", "usb:", "usbboot:", "I: ..." the
             waits; default: on if stdout is a terminal),
             BMCLI_LOG_LEVEL=emerg|alert|crit|err|warning|notice|info|debug
             (stderr; default warning, info with progress or -v),
             BMCLI_SYSLOG=yes|no (the changes, warnings and errors to
             syslog; default yes with the linux hal), BMCLI_SYSLOG_SOCKET
             (default /dev/log), BMCLI_SYSLOG_FACILITY=FACILITY[.LEVEL]
             (default local0.notice); in the config file: log_level=,
             syslog=, syslog_socket=, syslog_facility=]]

local OPTIONS = "[-n|--dry-run] [-v|--verbose] [-t|--timing]"

-- multicall: called by this name, bmcli works on that subtree only
M.MULTICALL = { Node = "node" }

local function usage(prog)
  local sub = M.MULTICALL[prog]
  if sub == "node" then
    return string.format("Usage: %s %s CLASS ACTION [DATA|NODES]\n\n%s\n\n%s",
      prog, OPTIONS, (USAGE_NODE:gsub("@@@@", prog)), USAGE_ENV)
  end
  return string.format("Usage: bmcli %s OBJECT [CLASS] [ACTION] [DATA|NODES]\n\n%s\n\n%s\n\n%s",
    OPTIONS, (USAGE_NODE:gsub("@@@@", "node")), USAGE_BOARD, USAGE_ENV)
end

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

local function human(bytes)
  if not bytes then return "?" end
  return string.format("%.1f GB", bytes / 1e9)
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
      ctx.log:warning("state not saved: %s", se and se.errmsg or "?")
    else
      if r.changed then info(ctx, "state saved to %s", r.cache) end
      if r.flush_err then
        ctx.log:warning("state not saved: %s", r.flush_err.errmsg or "?")
      elseif r.flushed then
        info(ctx, "state flushed to %s", r.path)
      elseif r.why and r.why ~= "unchanged" then
        info(ctx, "state not flushed to %s: %s", r.path, r.why)
      end
    end
  end
  return true
end

--- command table ---

-- NODES and DATA after an action: node ids, and the words of "spec":
-- spec.values (a word followed by seconds, stored as <word>_ms), spec.flags
-- returns opts | nil, err
local function parse_args(argv, i, ctx, spec)
  spec = spec or {}
  local words, opts = {}, {}
  for _, w in ipairs(spec.values or {}) do words[#words + 1] = w end
  for _, w in ipairs(spec.flags or {}) do words[#words + 1] = w end
  while argv[i] do
    local ok, e = parse_ids(argv[i], ctx, ctx.ops.p.nodes)
    if e then return nil, e end
    if not ok then
      local w, me = CLI.match(words, argv[i])
      if me then return nil, me end
      if not w then
        -- a word of the same table: another action, or DATA of another one
        local t, act = spec.table, spec.action
        if t then
          local other = CLI.match(CLI.keys(t), argv[i], t.PRIORITY)
          if other and other ~= act and type(t[other]) == "function" then
            return err("both " .. act .. " and " .. other .. " given")
          end
          for a2, ws2 in pairs(t.ARGS or {}) do
            local d = CLI.match(ws2, argv[i])
            if d and a2 ~= act then return err(d .. " only goes with " .. a2) end
          end
        end
        local expected = #words > 0 and (table.concat(words, ", ") .. " or nodes") or "nodes"
        return err("unexpected '" .. argv[i] .. "', expected " .. expected)
      end
      local is_value = false
      for _, v in ipairs(spec.values or {}) do is_value = is_value or v == w end
      if is_value then
        local sec = tonumber(argv[i + 1] or "")
        if not sec or sec < 0 then return err(w .. ": expected seconds") end
        opts[w .. "_ms"] = math.floor(sec * 1000)
        i = i + 1
      else
        opts[w] = true
      end
    end
    i = i + 1
  end
  return opts
end

-- the nodes an action switches: given explicitly, "all" included
local function nodes_given(ctx, what)
  if not ctx.nodes or #ctx.nodes == 0 then
    return nil, { errmsg = what .. ": give the nodes, eg. 2, 1,3, 2-4 or all", exitcode = 1 }
  end
  return nodes_of(ctx)
end

local print_status -- below, with the msd view

local print_inventory

-- the stored inventory of the nodes in "list" that have one, after a blank
-- line; nothing if none has
local function print_known_inventory(ctx, list)
  local inv = ctx.ops:inventory_list()
  local known = {}
  for _, n in ipairs(list) do
    if inv[n] then known[#known + 1] = n end
  end
  if #known == 0 then return end
  out("")
  print_inventory(ctx, known, inv)
end

local function show_status(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  local list = nodes_of(ctx)
  print_status(ctx, list)
  print_known_inventory(ctx, list)
  return true
end

-- switches "list" by fn(n) -> r, e; prints, syncs, saves
local function switch(ctx, list, what, fn)
  local changed, first_err, touched = false, nil, {}
  for _, n in ipairs(list) do
    local r, e = fn(n)
    if r then
      print_power(ctx, r)
      changed = changed or r.changed
      if r.changed then touched[#touched + 1] = n end
    else
      ctx.log:err("%s", e.errmsg)
      first_err = first_err or e
      changed = true
    end
  end
  if changed then
    local ok, e = after_change(ctx, touched)
    if not ok then return nil, e end
  end
  if first_err then return nil, { errmsg = "not all nodes reached '" .. what .. "'", exitcode = first_err.exitcode } end
  return true
end

local power = {
  -- only status: an ambiguous abbreviation must never pick a switch
  PRIORITY = { "status" },
  -- completion: DATA words per action, the ones taking a value, NODES
  ARGS = { reset = { "delay" }, shutdown = { "timeout" } },
  VALUES = { delay = true, timeout = true },
  NODES = true,
}
power.status = show_status
power.DEFAULT = show_status

local function power_onoff(want)
  return function(argv, i, ctx)
    local opts, e = parse_args(argv, i, ctx, { table = power, action = want })
    if not opts then return nil, e end
    local list, le = nodes_given(ctx, "power " .. want)
    if not list then return nil, le end
    return switch(ctx, list, want, function(n) return ctx.ops:power_set(n, want) end)
  end
end
power.on = power_onoff("on")
power.off = power_onoff("off")

function power.reset(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { values = { "delay" }, table = power, action = "reset" })
  if not opts then return nil, e end
  local list, le = nodes_given(ctx, "power reset")
  if not list then return nil, le end
  return switch(ctx, list, "reset", function(n) return ctx.ops:reset(n, { off_ms = opts.delay_ms }) end)
end

function power.shutdown(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { values = { "timeout" }, table = power, action = "shutdown" })
  if not opts then return nil, e end
  local list, le = nodes_given(ctx, "power shutdown")
  if not list then return nil, le end
  return switch(ctx, list, "shutdown", function(n)
    local r, se = ctx.ops:shutdown(n, opts)
    if r and r.forced then ctx.log:warning("node%s: did not go off in time, power cut", n) end
    return r, se
  end)
end


-- the status of the nodes: the USB routing, per node power, USB mode and
-- boot pin, the USB boot device of the node in msd, then its USB device and
-- disks (storage gadgets: one per block device); verbose: rail, enable
-- line (and latch) too
function print_status(ctx, list)
  local st = ctx.ops:status()
  local r = st.usb
  local v = ctx.verbose
  local latch = st.latch ~= nil
  local PORTS = { bmc = "the BMC", ["usb-a"] = "the USB-A port", ["usb-c"] = "the USB-C port" }
  if not r then
    out("USB: routing not known on %s", ctx.ops.p.model)
    r = { nodes = {} }
  elseif r.hub ~= nil or r.node1 then
    -- v2.5: the hub with all nodes, node 1 maybe on its own USB-A port
    -- the hub enumerates only while it is routed to the BMC
    out("USB: hub%s to %s%s", r.hub and (" " .. r.hub) or (r.to == "bmc" and " (not found)" or ""),
      PORTS[r.to] or r.to, r.node1 and (", node 1 on " .. (r.node1 == "hub" and "the hub" or "its USB-A port")) or "")
  else
    out("USB: to %s, %s (USB-A port power %s)", PORTS[r.to] or r.to,
      r.node and ("node" .. r.node .. " selected") or "no node selected", fmt(r.port_power))
  end
  out("")
  local function usbmode(x) if x == 1 then return "device" elseif x == 0 then return "host" end return "-" end
  local function row(n, power, rail, en, lt, usb, boot, msd)
    local mid = v and string.format("%-5s %-3s %s", rail, en, latch and string.format("%-5s ", lt) or "") or ""
    return string.format("%-5s %-8s %s%-6s %-4s %s", n, power, mid, usb, boot, msd)
  end
  local all = st.msd or {}
  out("%s", (row("NODE", "POWER", "RAIL", "EN", "LATCH", "USB", "BOOT", "MSD"):gsub("%s+$", "")))
  for _, n in ipairs(list) do
    local s = st.nodes[n]
    local u = r.nodes[n] or {}
    local m = all[n]
    local note = "-"
    if m then
      note = string.format("%s %s, %d disk%s", m.driver, fmt(m.id), #m.disks, #m.disks == 1 and "" or "s")
    elseif r.node == n and r.to == "bmc" then
      note = "routed, no USB boot device"
    end
    if s.mismatch then note = note .. "  ! " .. s.mismatch end
    local en = fmt(s.en) .. ((s.en ~= nil and not s.en_driven) and "*" or "")
    local rail = fmt(s.rail) .. (s.inherited and "*" or "")
    out("%s", row("node" .. n, s.power, rail, en, fmt(s.latch), usbmode(u.device), fmt(u.boot), note))
    if s.en_err and v then ctx.log:warning("node%s: %s", n, s.en_err) end
  end
  if v then
    info(ctx, "board %s, hal %s, power LED %s", st.board, ctx.ops.hal.name, fmt(st.power_led and st.power_led:gsub("%s+$", "")))
    if st.latch then info(ctx, "latch shadow %s valid %s", st.latch.shadow, st.latch.valid) end
  end
  for _, n in ipairs(list) do
    local m = all[n]
    if m then
      out("")
      local us = m.usb or {}
      out("node%d: USB %s, %s / %s%s%s", m.node, fmt(m.id), us.manufacturer or "?", us.product or "?",
        us.serial and (", serial " .. us.serial) or "", us.configuration and (", config " .. us.configuration) or "")
      if #m.disks == 0 then
        out("node%d: no disk yet", m.node)
      else
        out("%-5s %-9s %-10s %-4s %-9s %-10s %-20s %s", "NODE", "DEV", "NAME", "BUS", "SIZE", "USB ID", "LINK", "MODEL")
        for _, d in ipairs(m.disks) do
          local link = d.node_name and string.format("/dev/node%d/%s", m.node, d.node_name)
          if link and not ctx.ops.hal.exists(link) then link = nil end
          out("%-5s %-9s %-10s %-4s %-9s %-10s %-20s %s", "node" .. m.node, d.dev, fmt(d.node_name),
            fmt(d.bus), human(d.size), d.id, fmt(link), fmt(d.model))
        end
      end
    end
  end
  return st
end

local msd = {
  PRIORITY = { "status" },
  ARGS = {},
  VALUES = {},
  NODES = true,
  -- completion: node ids right after "msd" (msd NODE starts it)
  DEFAULT_NODES = true,
}
msd.status = show_status

local function disk_list(disks)
  local t = {}
  for _, d in ipairs(disks or {}) do
    t[#t + 1] = string.format("%s %s %s", d.dev, d.node_name or "?", human(d.size))
  end
  return #t > 0 and table.concat(t, ", ") or "no disk"
end

local function msd_start(argv, i, ctx)
  -- several nodes: not on a board whose USB mux routes one node at a time
  -- to the BMC (v2.4, usb.msd_max = 1); on a hub one after the other
  local u = ctx.ops.p.usb
  local list = nodes_of(ctx)
  if not ctx.nodes or #list == 0 then return nil, { errmsg = "msd start: give the nodes", exitcode = 1 } end
  if u and (u.msd_max or 1) == 1 and #list > 1 then
    return nil, { errmsg = string.format("msd start: %s routes one node at a time to the BMC (USB mux), "
      .. "give one node", ctx.ops.p.model), exitcode = 1 }
  end
  for _, n in ipairs(list) do
    local r, me = ctx.ops:msd(n)
    if not r then
      if not ctx.dry then ctx.ops:sync() end
      return nil, me
    end
    if ctx.dry then
      out("node%d: msd (dry run)", n)
    else
      local line = string.format("node%d: msd %s%s (%s)", n, r.already and "already, " or "", disk_list(r.disks), r.driver)
      if ctx.timing then line = line .. string.format(" %dms", r.ms or 0) end
      out("%s", line)
    end
    info(ctx, "node%d: %s", n, table.concat(r.actions, ", "))
  end
  if not ctx.dry then
    local s, se = ctx.ops:sync()
    if not s then return nil, se end
  end
  return true
end

function msd.start(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = msd, action = "start" })
  if not opts then return nil, e end
  return msd_start(argv, i, ctx)
end

-- "msd": status; "msd NODE": start
function msd.DEFAULT(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = msd, action = "start" })
  if not opts then return nil, e end
  if ctx.nodes and #ctx.nodes > 0 then return msd_start(argv, i, ctx) end
  print_status(ctx, nodes_of(ctx))
  return true
end

function msd.stop(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = msd, action = "stop" })
  if not opts then return nil, e end
  local list = nodes_of(ctx)
  if not ctx.nodes or #list == 0 then return nil, { errmsg = "msd stop: give the nodes", exitcode = 1 } end
  for _, n in ipairs(list) do
    local r, se = ctx.ops:msd_stop(n)
    if not r then return nil, se end
    out("node%d: msd stopped%s", n, #r.actions > 0 and (" (" .. table.concat(r.actions, ", ") .. ")") or "")
  end
  if not ctx.dry then
    local s, ye = ctx.ops:sync()
    if not s then return nil, ye end
  end
  return true
end

local usb = {
  PRIORITY = { "status" },
  ARGS = { route = { "bmc" } },
  VALUES = {},
  NODES = true,
}
usb.status = show_status
usb.DEFAULT = show_status

-- one node after the other, stops at the first error
local function usb_switch(ctx, list, fn, say)
  for _, n in ipairs(list) do
    local r, e = fn(n)
    if not r then return nil, e end
    out("%s%s", say(r), ctx.dry and r.changed and " (dry run)" or "")
  end
  return true
end

function usb.route(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { flags = { "bmc" }, table = usb, action = "route" })
  if not opts then return nil, e end
  if not opts.bmc then return err("usb route: give the target: bmc") end
  local list, le = nodes_given(ctx, "usb route")
  if not list then return nil, le end
  local u = ctx.ops.p.usb
  if u and u.mux and #list > 1 then
    return err(string.format("usb route: %s routes one node at a time (USB mux), give one node",
      ctx.ops.p.model))
  end
  return usb_switch(ctx, list, function(n) return ctx.ops:usb_route(n, "bmc") end, function(r)
    local what = r.hub and " (the hub: nodes 1-4)" or ""
    if not r.changed then return string.format("node%d: usb to bmc%s (unchanged)", r.node, what) end
    return string.format("node%d: usb to bmc%s (%s)", r.node, what, table.concat(r.actions, ", "))
  end)
end

function usb.release(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = usb, action = "release" })
  if not opts then return nil, e end
  local list, le = nodes_given(ctx, "usb release")
  if not list then return nil, le end
  return usb_switch(ctx, list, function(n) return ctx.ops:usb_release(n) end, function(r)
    if r.changed then
      return string.format("node%d: usb released (%s)", r.node, table.concat(r.actions, ", "))
    end
    if r.other then return string.format("node%d: not routed, node%d is (unchanged)", r.node, r.other) end
    return string.format("node%d: not routed (unchanged)", r.node)
  end)
end

local inventory = {
  -- "s" is status, never show
  PRIORITY = { "status" },
  ARGS = {},
  VALUES = {},
  NODES = true,
  DEFAULT_NODES = true,
}

-- the disks of an inventory: { { name, kind, size } }, "-" for a part not
-- known. A disk is "name:size[:kind]" in the state
local function inv_disks(x)
  local disks = {}
  for d in (x.disks or ""):gmatch("[^,]+") do
    local name, size, kind = d:match("^([^:]*):?([^:]*):?([^:]*)")
    disks[#disks + 1] = { name, kind ~= "" and kind or "-", size ~= "" and size or "-" }
  end
  return disks
end

-- one line per disk: the first with all columns, the next ones "-" but the
-- node and the disk, its columns DISK, KIND, SIZE; all keys: inventory show
function print_inventory(ctx, list, inv)
  inv = inv or ctx.ops:inventory_list()
  local function row(node, typ, ram, disk, kind, size, collected)
    out("%-5s %-6s %-6s %-8s %-4s %-8s %s", node, typ, ram, disk, kind, size, collected)
  end
  row("NODE", "TYPE", "RAM", "DISK", "KIND", "SIZE", "COLLECTED")
  for _, n in ipairs(list) do
    local x = inv[n] or {}
    local disks = inv_disks(x)
    local d1 = disks[1] or { "-", "-", "-" }
    row("node" .. n, fmt(x.type), fmt(x.ram), d1[1], d1[2], d1[3], fmt(x.inventory))
    for k = 2, #disks do
      row("node" .. n, "-", "-", disks[k][1], disks[k][2], disks[k][3], "-")
    end
  end
  return true
end

local function inventory_status(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  return print_inventory(ctx, nodes_of(ctx))
end
inventory.status = inventory_status
inventory.list = inventory_status

-- the order of "inventory show", every disk on a line; the key "inventory"
-- (the time of collection) goes into the headline
local SHOW_KEYS = { "type", "chip", "model", "revision", "ram", "serial", "mac", "flash", "disks" }

-- all of a node's stored inventory: "nodeN:" and the time of collection,
-- then one key per line,
-- indented; several nodes one block each, a blank line between them
function inventory.show(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  local list, le = nodes_given(ctx, "inventory show")
  if not list then return nil, le end
  local inv = ctx.ops:inventory_list()
  local shown, missing = 0, {}
  for _, n in ipairs(list) do
    local x = inv[n]
    if not x then
      missing[#missing + 1] = n
    else
      if shown > 0 then out("") end
      shown = shown + 1
      local function row(k, v) out("    %-10s %s", k:upper(), v) end
      -- the time of collection after the node, aligned to the DATA column
      local head = string.format("node%d:", n)
      if x.inventory then head = string.format("%-15s# -- updated last: %s --", head, x.inventory) end
      out("%s", head)
      for _, k in ipairs(SHOW_KEYS) do
        if k == "disks" then
          local disks = inv_disks(x)
          if #disks == 0 then row("disk", "-") end
          -- shortest name first (same length: as stored); name, size right
          -- aligned to the node's widest, kind
          for k, d in ipairs(disks) do d.k = k end
          table.sort(disks, function(a, b)
            if #a[1] ~= #b[1] then return #a[1] < #b[1] end
            return a.k < b.k
          end)
          local w = 0
          for _, d in ipairs(disks) do w = math.max(w, #d[3]) end
          for _, d in ipairs(disks) do row("disk", string.format("%-8s %" .. w .. "s %s", d[1], d[3], d[2])) end
        else
          row(k, fmt(x[k]))
        end
      end
    end
  end
  io.stdout:flush()
  for _, n in ipairs(missing) do
    ctx.log:warning("node%d: no inventory stored ('inventory refresh %d' collects it)", n, n)
  end
  if shown == 0 then return err("inventory show: nothing stored for the nodes given") end
  return true
end

-- "inventory": status; "inventory NODES": show
function inventory.DEFAULT(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  if not ctx.nodes or #ctx.nodes == 0 then return print_inventory(ctx, nodes_of(ctx)) end
  return inventory.show({}, 1, ctx)
end

-- "inventory refresh|up NODES": collect, node by node
function inventory.refresh(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = inventory, action = "refresh" })
  if not opts then return nil, e end
  local list, le = nodes_given(ctx, "inventory refresh")
  if not list then return nil, le end
  if ctx.dry then return err("inventory refresh: no dry run, it boots the nodes") end
  local first_err
  for _, n in ipairs(list) do
    local inv, saved = ctx.ops:inventory(n)
    if inv then
      out("node%d: %s%s%s%s%s, disks %s", n, inv.type or "unknown",
        inv.chip and (" " .. inv.chip) or "", inv.ram and (", RAM " .. inv.ram) or "",
        inv.serial and (", serial " .. inv.serial) or "", inv.mac and (", MAC " .. inv.mac) or "",
        inv.disks ~= "" and inv.disks or "-")
      if inv.model or inv.flash then info(ctx, "node%d: %s", n, inv.model or inv.flash) end
      if inv.warning then ctx.log:warning("node%s: %s", n, inv.warning) end
      if saved and saved.flush_err then
        ctx.log:warning("state not saved: %s", saved.flush_err.errmsg or "?")
      end
    else
      ctx.log:err("%s", saved.errmsg)
      if saved.forgot then
        ctx.log:warning("node%s: stale %s removed from the state", n, saved.forgot)
      end
      first_err = first_err or saved
    end
  end
  if not ctx.dry then ctx.ops:sync() end
  if first_err then return nil, { errmsg = "inventory incomplete", exitcode = first_err.exitcode } end
  return true
end
inventory.up = inventory.refresh

local node = {
  PRIORITY = { "status", "power", "msd", "inventory", "usb" },
  NODES = true,
  DEFAULT_NODES = true,
  power = power,
  msd = msd,
  inventory = inventory,
  usb = usb,
}
node.status = show_status

-- "node", "node 2", "node 1-3": status; "node 2 power on" is the old form
function node.DEFAULT(argv, i, ctx)
  local j = i
  while argv[j] do
    local ok, e = parse_ids(argv[j], ctx, ctx.ops.p.nodes)
    if e then return nil, e end
    if not ok then
      local class = CLI.match(CLI.keys(node), argv[j], node.PRIORITY)
      if class and j > i then
        local rest = {}
        for k = j, #argv do rest[#rest + 1] = argv[k] end
        local ids = {}
        for k = i, j - 1 do ids[#ids + 1] = argv[k] end
        return err(string.format("the nodes go last now: '%s %s %s'",
          ctx.prog_node or "node", table.concat(rest, " "), table.concat(ids, " ")))
      end
      return err(string.format("unknown class '%s', expected status, power, msd, inventory or nodes", argv[j]))
    end
    j = j + 1
  end
  local list = nodes_of(ctx)
  print_status(ctx, list)
  print_known_inventory(ctx, list)
  return true
end

function node.help(_, _, ctx)
  out("%s", usage(ctx.prog_node == "node" and "bmcli" or ctx.prog_node))
  return true
end

local boardcmd = {}

function boardcmd.status(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  out("board: %s (%s)", ctx.ops.p.name, ctx.ops.p.model)
  local b = ctx.ops:boot_info()
  out("boot: %s%s%s", b.kind == "kexec" and "kexec" or "u-boot (no kexec marker)",
    b.loaded and os.date("!, loaded %Y-%m-%dT%H:%M:%SZ", b.loaded) or "",
    b.uptime_s and string.format(", up %ds", b.uptime_s) or "")
  local list = nodes_of(ctx)
  print_status(ctx, list)
  print_known_inventory(ctx, list)
  return true
end
boardcmd.DEFAULT = boardcmd.status

function boardcmd.save(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local r, e = ctx.ops:save(nil, { force = true })
  if not r then return nil, e end
  for _, s in ipairs(r.skipped) do ctx.log:warning("not saved, undefined state: %s", s) end
  if r.flush_err then return nil, r.flush_err end
  out("saved to %s%s", r.path, r.flushed and "" or " (unchanged)")
  return true
end

-- the cached state to the persistent file, if it differs (bmc service stop)
function boardcmd.flush(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local fl, why = state.flush(ctx.ops.hal, { force = true })
  if fl == nil then return nil, why end
  out("%s%s", state.path(), fl and ": flushed" or (" (" .. why .. ")"))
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
  if r.warning then ctx.log:warning("%s", r.warning) end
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
  if r.warning then ctx.log:warning("%s", r.warning) end
  for _, n in ipairs(r.adopted or {}) do out("node%d: rail on by the latch, regulator enabled (adopted)", n) end
  for _, x in ipairs(r.en) do out("node%d: en=%d (driven)", x.node, x.en) end
  for _, n in ipairs(r.boot or {}) do out("node%d: boot=0 (driven, was undriven)", n) end
  out("power LED %s%s", r.power_led, r.led_changed and " (set)" or " (unchanged)")
  -- the saved state follows the hardware: the files merged, the node power
  -- as detected (nodes in an undefined state keep the saved value)
  if not ctx.dry and os.getenv("BMCLI_AUTOSAVE") ~= "0" then
    local s, se = ctx.ops:save()
    if not s then
      ctx.log:warning("state not saved: %s", se and se.errmsg or "?")
    else
      if s.changed then info(ctx, "state saved to %s", s.cache) end
      if s.flush_err then ctx.log:warning("state not saved: %s", s.flush_err.errmsg or "?") end
    end
  end
  for _, s in ipairs(r.status.nodes) do
    if s.power ~= "on" and s.power ~= "off" then
      ctx.log:warning("node%d is %s", s.node, s.power)
    end
    if s.mismatch then
      ctx.log:warning("node%d %s", s.node, s.mismatch)
    end
  end
  return true
end

boardcmd.ARGS = { restore = { "stagger" } }
boardcmd.VALUES = { stagger = true }

local function help(_, _, ctx)
  out("%s", usage(ctx and ctx.prog or "bmcli"))
  return true
end

M.commands = {
  PRIORITY = { "node", "board" },
  node = node,
  board = boardcmd,
  help = help,
  DEFAULT = function(argv, i, ctx)
    if argv[i] then return err("unknown object '" .. argv[i] .. "', try 'help'") end
    return boardcmd.status(argv, i, ctx)
  end,
}

--- completion ---

-- node ids offered (both board profiles have 4 nodes; no hardware access here)
local COMPLETE_IDS = { "1", "2", "3", "4", "all" }

-- candidates for the word after "words" (the words typed so far, options
-- dropped), walking the command tables like CLI.action does
function M.complete(words)
  local ws = {}
  for _, w in ipairs(words) do
    if not w:find("^%-") then ws[#ws + 1] = w end
  end
  local t, i = M.commands, 1
  local action
  while ws[i] do
    local k = CLI.match(CLI.keys(t), ws[i], t.PRIORITY)
    if not k then break end
    local obj = t[k]
    i = i + 1
    if type(obj) == "table" then
      t = obj
    else
      action = k
      break
    end
  end
  if action == "help" then return {} end
  local c = {}
  if not action then
    -- at a table: its objects and actions, at "node" also node ids
    -- (node [NODES] is the status); after a node id only more ids
    local only_ids = false
    for j = i, #ws do
      if ws[j]:find("^%d[%d,%-]*$") or ws[j] == "all" then only_ids = true
      else return {} end
    end
    if not only_ids then
      for _, k in ipairs(CLI.keys(t)) do c[#c + 1] = k end
    elseif t.ARGS and t.ARGS.DEFAULT then
      for _, w in ipairs(t.ARGS.DEFAULT) do c[#c + 1] = w end
    end
    if t.NODES and (t.DEFAULT_NODES or only_ids) then
      for _, id in ipairs(COMPLETE_IDS) do c[#c + 1] = id end
    end
    return c
  end
  -- after an action: its DATA words not given yet, and node ids
  local args = (t.ARGS and t.ARGS[action]) or {}
  local values = t.VALUES or {}
  local last = ws[#ws]
  if #ws >= i and last then
    local w = CLI.match(args, last)
    if w and values[w] then return {} end -- a value follows
  end
  local given = {}
  for j = i, #ws do
    local w = CLI.match(args, ws[j])
    if w then given[w] = true end
  end
  for _, w in ipairs(args) do
    if not given[w] then c[#c + 1] = w end
  end
  if t.NODES then
    for _, id in ipairs(COMPLETE_IDS) do c[#c + 1] = id end
  end
  return c
end

--- logging ---

-- the logger (bmcli.log) of a CLI run:
--  * stderr from warning on; from info on (what a long operation is doing,
--    as it goes) on a terminal, with BMCLI_PROGRESS=1 (0: as no terminal)
--    or with -v; BMCLI_LOG_LEVEL / log_level= set it instead (-v still
--    raises it to info)
--  * syslog: on by default with the linux hal (syslog=, BMCLI_SYSLOG),
--    from notice on (the changes: "power:", "usb:", "usbboot:"; warnings,
--    errors), syslog_facility=FACILITY[.LEVEL] (BMCLI_SYSLOG_FACILITY,
--    default local0.notice), syslog_socket= (BMCLI_SYSLOG_SOCKET, default
--    /dev/log); without luaposix every command is refused, no syslogd
--    listening is one warning per run
-- returns logger | nil, err
function M.logger(conf, hal_name, prog, verbose)
  local lg = log.new()
  local lvl, lsrc = config.get(conf, "log_level", "BMCLI_LOG_LEVEL", nil)
  local level
  if lvl then
    local le
    level, le = log.level(lvl)
    if not level then
      le.errmsg = le.errmsg .. " (" .. lsrc .. ")"
      return nil, le
    end
  else
    local progress = os.getenv("BMCLI_PROGRESS")
    local show = progress == "1" or (progress ~= "0" and os.execute("test -t 1"))
    level = show and log.SEVERITIES.info or log.SEVERITIES.warning
  end
  if verbose and level < log.SEVERITIES.info then level = log.SEVERITIES.info end
  local stderr = lg:add(log.stderr(level))

  local use_syslog = config.get(conf, "syslog", "BMCLI_SYSLOG", hal_name == "linux" and "yes" or "no")
  if use_syslog == "yes" then
    local fac, slevel = syslog.parse(config.get(conf, "syslog_facility", "BMCLI_SYSLOG_FACILITY", "local0.notice"))
    if not fac then return nil, slevel end
    local av, aerr = syslog.available()
    if not av then return nil, aerr end
    lg:add(log.syslog(slevel or log.SEVERITIES.notice, {
      path = config.get(conf, "syslog_socket", "BMCLI_SYSLOG_SOCKET", "/dev/log"),
      facility = fac,
      ident = prog,
      -- to stderr only, whatever its level: syslog is lost for this run
      on_error = function(msg) stderr.write(log.SEVERITIES.warning, msg) end,
    }))
  elseif use_syslog ~= "no" then
    return nil, { errmsg = string.format("syslog=%s, expected yes or no", use_syslog), exitcode = 2 }
  end
  return lg
end

--- entry ---

-- argv: the arguments; prog: the name bmcli was called by (multicall)
function M.main(argv, prog)
  prog = prog or "bmcli"
  local sub = M.MULTICALL[prog]
  local ctx = { prog = sub and prog or "bmcli", prog_node = sub == "node" and prog or "node" }
  local rest = {}
  for _, a in ipairs(argv) do
    if #rest == 0 and (a == "-n" or a == "--dry-run") then ctx.dry = true
    elseif #rest == 0 and (a == "-v" or a == "--verbose") then ctx.verbose = true
    elseif #rest == 0 and (a == "-t" or a == "--timing") then ctx.timing = true
    elseif #rest == 0 and (a == "-h" or a == "--help" or a == "-") then rest[#rest + 1] = "help"
    elseif #rest == 0 and a:find("^%-") then return nil, { errmsg = "unknown option '" .. a .. "'", exitcode = 1 }
    else rest[#rest + 1] = a end
  end

  -- shell completion: bmcli __complete WORDS... prints the candidates for
  -- the next word, one per line; no hardware access
  if rest[1] == "__complete" then
    local words = {}
    if sub then words[1] = sub end
    for k = 2, #rest do words[#words + 1] = rest[k] end
    for _, c in ipairs(M.complete(words)) do out("%s", c) end
    return true
  end

  if rest[1] == "help" then return help(nil, nil, ctx) end
  if sub then
    table.insert(rest, 1, sub)
  elseif #rest == 0 then
    -- bmcli alone: the board status
    rest[1] = "board"
  end

  -- HAL (how the board is reached) and board (which revision): the
  -- environment, else the config file, else linux and detected
  local conf, cerr = config.load()
  if not conf then return nil, cerr end
  local hal_name, hal_src = config.get(conf, "hal", "BMCLI_HAL", "linux")
  if not hal_name:match("^[%w_]+$") or hal_name == "dryrun" then
    return nil, { errmsg = string.format("unknown hal '%s' (%s), use linux or mock", hal_name, hal_src), exitcode = 2 }
  end
  local hok, hal = pcall(require, "bmcli.hal." .. hal_name)
  if not hok then
    return nil, { errmsg = string.format("unknown hal '%s' (%s), use linux or mock", hal_name, hal_src), exitcode = 2 }
  end
  local forced, bsrc = config.get(conf, "board", "BMCLI_BOARD", nil)
  local profile, perr = board.detect(hal, forced or "", bsrc)
  if not profile then return nil, perr end
  if ctx.dry then hal = require("bmcli.hal.dryrun")(hal) end
  ctx.ops = ops_mod.new(hal, profile)
  local lg, lerr = M.logger(conf, hal_name, prog, ctx.verbose)
  if not lg then return nil, lerr end
  ctx.log, ctx.ops.log = lg, lg
  return CLI.action(M.commands, rest, 1, ctx)
end

return M

-- vim: ts=2 et sw=2 ft=lua
