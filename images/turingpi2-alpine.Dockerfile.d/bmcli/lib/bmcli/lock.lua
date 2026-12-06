-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- One lock for switching the board: every bmcli run (and later every API
-- request) that changes something takes it, reads (status, inventory
-- show) do not. A second one is refused (kind busy, with the holder) or
-- waits up to wait_ms. A POSIX record lock (fcntl F_SETLK) on a file in the
-- run dir: released by the kernel when the process ends, also on a crash;
-- not inherited by fork (each API request process takes its own). The
-- holder writes "PID WHAT" into the file, for the message of the refused.
--
-- POSIX locks belong to the process and go away when it closes any fd of
-- the file: the lock file is opened once per process, and acquire is
-- reentrant (counted). Without luaposix there is no lock (a no-op handle,
-- .none = true); the image has it (lua5.4-posix).

local M = {}

local held = { count = 0 }

local function mkdir_p(stat, dir)
  if dir == "" or stat.stat(dir) then return true end
  local parent = dir:match("^(.*)/[^/]*$")
  if parent and parent ~= "" then mkdir_p(stat, parent) end
  local ok, e = stat.mkdir(dir, tonumber("755", 8))
  if not ok and not stat.stat(dir) then return nil, e end
  return true
end

-- who holds the lock at path: { pid, what } | nil
function M.holder(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*l") or ""
  f:close()
  local pid, what = s:match("^(%d+)%s*(.*)$")
  if not pid then return nil end
  return { pid = tonumber(pid), what = what ~= "" and what or nil }
end

-- opts: path, what (written for the others), wait_ms (default 0: refuse at
-- once), poll_ms (default 100), now_ms / sleep_ms (for tests)
-- returns handle (handle:release()) | nil, err (kind busy, holder; or
-- failed)
function M.acquire(opts)
  local okf, fcntl = pcall(require, "posix.fcntl")
  local oku, unistd = pcall(require, "posix.unistd")
  local oks, stat = pcall(require, "posix.sys.stat")
  if not (okf and oku and oks) then
    return { none = true, release = function() end }
  end
  if held.count > 0 then
    held.count = held.count + 1
    return { path = held.path, release = M.release }
  end
  local path = opts.path
  local dir = path:match("^(.*)/[^/]*$")
  if dir then
    local ok, e = mkdir_p(stat, dir)
    if not ok then return nil, { errmsg = "lock: " .. dir .. ": " .. tostring(e), exitcode = 2, kind = "failed" } end
  end
  local fd, oerr = fcntl.open(path, fcntl.O_RDWR | fcntl.O_CREAT | (fcntl.O_CLOEXEC or 0), tonumber("644", 8))
  if not fd then return nil, { errmsg = "lock: " .. tostring(oerr), exitcode = 2, kind = "failed" } end
  local lk = { l_type = fcntl.F_WRLCK, l_whence = unistd.SEEK_SET, l_start = 0, l_len = 0 }
  local wait = opts.wait_ms or 0
  local poll = opts.poll_ms or 100
  local clock = opts.now_ms or function()
    local t = require("posix.time").clock_gettime(require("posix.time").CLOCK_MONOTONIC)
    return t.tv_sec * 1000 + t.tv_nsec // 1000000
  end
  local sleep = opts.sleep_ms or function(ms) require("posix.time").nanosleep({ tv_sec = ms // 1000,
    tv_nsec = (ms % 1000) * 1000000 }) end
  local t0 = clock()
  while true do
    if fcntl.fcntl(fd, fcntl.F_SETLK, lk) then break end
    if clock() - t0 >= wait then
      unistd.close(fd)
      local h = M.holder(path) or {}
      local by = h.what and ("'" .. h.what .. "'") or "another bmcli"
      return nil, {
        errmsg = string.format("busy: %s%s is switching the board, try again%s", by,
          h.pid and string.format(" (pid %d)", h.pid) or "",
          wait > 0 and string.format(" (waited %ds)", wait // 1000) or ""),
        exitcode = 2, kind = "busy", holder = h.pid and h or nil,
      }
    end
    sleep(poll)
  end
  -- ours: who we are, for the message of the refused
  unistd.ftruncate(fd, 0)
  unistd.lseek(fd, 0, unistd.SEEK_SET)
  unistd.write(fd, string.format("%d %s\n", unistd.getpid(), opts.what or ""))
  held.count, held.fd, held.path, held.unistd = 1, fd, path, unistd
  return { path = path, release = M.release }
end

-- releases one acquire; the last one closes the file (the kernel drops the
-- lock). The holder line stays: holder() is only asked when a lock is
-- refused, then it names the current holder.
function M.release()
  if held.count == 0 then return end
  held.count = held.count - 1
  if held.count > 0 then return end
  held.unistd.close(held.fd)
  held.fd, held.path = nil, nil
end

return M

-- vim: ts=2 et sw=2 ft=lua
