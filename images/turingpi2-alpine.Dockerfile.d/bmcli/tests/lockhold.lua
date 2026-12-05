-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- holds the board lock (lib/bmcli/lock.lua) for tests/run.sh: creates
-- READY once it has it, then holds it for SECONDS
-- usage: lua5.4 tests/lockhold.lua LOCKFILE READY SECONDS [WHAT]
local dir = (arg[0]:match("^(.*)/[^/]*$") or ".")
package.path = dir .. "/../lib/?.lua;" .. package.path
local lock = require("bmcli.lock")
local path, ready, secs, what = arg[1], arg[2], tonumber(arg[3] or "5"), arg[4] or "test holder"
local l, e = lock.acquire({ path = path, what = what })
if not l then
  io.stderr:write("lockhold: ", e.errmsg, "\n")
  os.exit(1)
end
local f = assert(io.open(ready, "w"))
f:close()
require("posix.time").nanosleep({ tv_sec = math.floor(secs), tv_nsec = math.floor((secs % 1) * 1e9) })
l.release()

-- vim: ts=2 et sw=2 ft=lua
