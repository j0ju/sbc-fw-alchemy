-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- a minimal syslog receiver for tests/run.sh: binds a unix datagram socket
-- and appends every message as a line to a file, for at most N seconds
-- usage: lua5.4 syslogd.lua SOCKET FILE [SECONDS]
local socket = require("posix.sys.socket")
local poll = require("posix.poll")
local path, file, secs = arg[1], arg[2], tonumber(arg[3] or "10")
local fd = assert(socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM, 0))
assert(socket.bind(fd, { family = socket.AF_UNIX, path = path }))
local out = assert(io.open(file, "a"))
out:setvbuf("line")
local t0 = os.time()
while os.time() - t0 < secs do
  if poll.rpoll(fd, 200) == 1 then
    local msg = socket.recv(fd, 2048)
    if msg then out:write(msg, "\n") end
  end
end
out:close()
os.remove(path)
