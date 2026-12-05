-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- actions.lua against the simulated board, for tests/run.sh (which sets
-- up the mock and its environment): results are plain data (the API sends
-- them as JSON), the per node callback, the error kinds.
-- Prints "FAIL: ..." per failed check, "checks: N, failed: M"; exit 1 on
-- a failure. usage: lua5.4 tests/actions.lua   (a fresh mock, nodes off)

local dir = (arg[0]:match("^(.*)/[^/]*$") or ".")
package.path = dir .. "/../lib/?.lua;" .. package.path

local actions = require("bmcli.actions")
local cli = require("bmcli.cli")

local checks, failed = 0, 0
local function check(cond, what)
  checks = checks + 1
  if not cond then
    failed = failed + 1
    print("FAIL: " .. what)
  end
end

-- plain data: tables without metatables or cycles, keys strings or
-- positive integers, values strings, numbers, booleans, tables
local function plain(v, path, seen)
  path, seen = path or "result", seen or {}
  local t = type(v)
  if t == "string" or t == "number" or t == "boolean" then return true end
  if t ~= "table" then return nil, path .. ": " .. t end
  if getmetatable(v) then return nil, path .. ": has a metatable" end
  if seen[v] then return nil, path .. ": cycle" end
  seen[v] = true
  for k, x in pairs(v) do
    local kt = math.type(k)
    if type(k) ~= "string" and not (kt == "integer" and k > 0) then
      return nil, path .. ": key " .. tostring(k)
    end
    local ok, e = plain(x, path .. "." .. tostring(k), seen)
    if not ok then return nil, e end
  end
  seen[v] = nil
  return true
end
local function check_plain(res, what)
  local ok, e = plain(res)
  check(ok, what .. ": not plain data: " .. tostring(e))
end

local ctx, cerr = cli.context({}, "bmcli-test")
if not ctx then
  print("FAIL: context: " .. tostring(cerr and cerr.errmsg))
  os.exit(1)
end
local board = ctx.ops.p.name

-- status, board status, inventory
local res = actions.status(ctx, {})
check_plain(res, "status")
check(#res.nodes == ctx.ops.p.nodes, "status: all nodes without req.nodes")
res = actions.status(ctx, { nodes = { 3, 1, 3 } })
check(#res.nodes == 2 and res.nodes[1] == 1 and res.nodes[2] == 3, "status: nodes sorted, once each")
res = actions.board_status(ctx, {})
check_plain(res, "board status")
check(res.board == board and res.boot and res.boot.kind, "board status: board and boot")
check_plain(actions.inventory_list(ctx, {}), "inventory list")

-- power: per node callback, plain result, saved
local items = {}
local r, e = actions.power(ctx, { action = "on", nodes = { 2 } }, function(x) items[#items + 1] = x end)
check(r and not e, "power on 2: " .. tostring(e and e.errmsg))
check_plain(r, "power on")
check(#items == 1 and items[1].node == 2 and items[1].changed, "power on 2: callback with node2 changed")
check(r and r.saved, "power on 2: saved")
r, e = actions.power(ctx, { action = "on", nodes = { 2 } })
check(r and r.nodes[1].changed == false, "power on 2 again: unchanged")

-- the error kinds
r, e = actions.power(ctx, { action = "on" })
check(not r and actions.kind(e) == "usage" and e.exitcode == 1, "power on without nodes: usage")
r, e = actions.power(ctx, { action = "blink", nodes = { 1 } })
check(not r and actions.kind(e) == "usage", "power blink: usage")
-- a node that is off stays off on reset
r, e = actions.power(ctx, { action = "reset", nodes = { 1 } })
check(r and not e and r.nodes[1].changed == false, "power reset of an off node: unchanged")
r, e = actions.inventory_refresh(ctx, { nodes = { 2 } })
check(r and e and actions.kind(e) == "state", "inventory refresh of a node that is on: state")
r, e = actions.inventory_show(ctx, { nodes = { 1, 2 } })
check(r and e and actions.kind(e) == "notfound" and #r.missing == 2, "inventory show, nothing stored: notfound")
r, e = actions.usb_route(ctx, { nodes = { 1 } })
check(not r and actions.kind(e) == "usage", "usb route without target: usage")
r, e = actions.msd_start(ctx, { nodes = { 1, 2 } })
if (ctx.ops.p.usb.msd_max or 1) == 1 then
  check(not r and actions.kind(e) == "unsupported" and e.limit and e.limit.msd_max == 1,
    "msd start of two nodes on " .. board .. ": unsupported, limit msd_max 1")
else
  check(not (e and actions.kind(e) == "unsupported"), "msd start of two nodes on " .. board .. ": not refused")
end
check(actions.kind({ exitcode = 2 }) == "failed" and actions.kind({ exitcode = 1 }) == "usage",
  "kind by exit code")

r, e = actions.power(ctx, { action = "off", nodes = { 2 } })
check(r and not e, "power off 2")

print(string.format("checks: %d, failed: %d", checks, failed))
os.exit(failed == 0 and 0 or 1)

-- vim: ts=2 et sw=2 ft=lua
