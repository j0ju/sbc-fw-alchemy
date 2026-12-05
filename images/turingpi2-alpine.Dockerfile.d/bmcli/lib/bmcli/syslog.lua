-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- syslog over the local socket (default /dev/log), one datagram per
-- message, BSD format: "<PRI>Mmm dd hh:mm:ss ident[pid]: msg". Plain Lua
-- has no sockets: needs luaposix (Alpine lua5.4-posix), without it open()
-- fails and nothing is logged.

local M = {}

local FACILITIES = {
  kern = 0, user = 1, mail = 2, daemon = 3, auth = 4, syslog = 5, lpr = 6, news = 7,
  uucp = 8, cron = 9, authpriv = 10, ftp = 11,
  local0 = 16, local1 = 17, local2 = 18, local3 = 19,
  local4 = 20, local5 = 21, local6 = 22, local7 = 23,
}
local SEVERITIES = {
  emerg = 0, alert = 1, crit = 2, err = 3, warning = 4, notice = 5, info = 6, informational = 6, debug = 7,
}

-- "local0.info" | "local0" (severity info) -> priority | nil, err
function M.priority(spec)
  local fac, sev = (spec or ""):match("^([%w]+)%.?([%w]*)$")
  local f, s = FACILITIES[fac or ""], SEVERITIES[sev ~= "" and sev or "info"]
  if not f or not s then
    return nil, { errmsg = string.format("syslog: unknown facility.severity '%s', eg. local0.info", spec or ""),
      exitcode = 2 }
  end
  return f * 8 + s
end

-- whether luaposix is there: true | nil, err
function M.available()
  local okp = pcall(require, "posix.sys.socket")
  local oku = pcall(require, "posix.unistd")
  if not okp or not oku then
    return nil, { errmsg = "syslog is on, but luaposix is missing: install lua5.4-posix, "
      .. "or set syslog=no in the config file (BMCLI_CONF, default /etc/bmcli/bmcli.conf)", exitcode = 2 }
  end
  return true
end

-- opts: path (default /dev/log), priority (default local0.info), ident
-- returns log(msg) | nil, err
function M.open(opts)
  local av, aerr = M.available()
  if not av then return nil, aerr end
  local socket, unistd = require("posix.sys.socket"), require("posix.unistd")
  local path = opts.path or "/dev/log"
  local pri = opts.priority or M.priority("local0.info")
  local tag = string.format("%s[%d]", opts.ident or "bmcli", unistd.getpid())
  local fd, err = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM, 0)
  if not fd then return nil, { errmsg = "syslog: " .. tostring(err), exitcode = 2 } end
  local addr = { family = socket.AF_UNIX, path = path }
  return function(msg)
    local line = string.format("<%d>%s %s: %s", pri, os.date("%b %e %H:%M:%S"), tag, msg)
    local ok, serr = socket.sendto(fd, line, addr)
    if not ok then return nil, { errmsg = "syslog: " .. path .. ": " .. tostring(serr), exitcode = 2 } end
    return true
  end
end

return M

-- vim: ts=2 et sw=2 ft=lua
