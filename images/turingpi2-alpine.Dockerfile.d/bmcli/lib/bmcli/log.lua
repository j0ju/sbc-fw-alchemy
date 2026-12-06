-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Logger for the CLI and the API server: messages with the syslog
-- severities (RFC 5424: emerg 0, alert 1, crit 2, err 3, warning 4,
-- notice 5, info 6, debug 7) to backends, each with its own threshold: a
-- message goes to a backend when its severity <= the backend's level.
-- Backends: stderr ("E: msg", prefixes below) and syslog (bmcli.syslog).
--
-- What gets which severity: switches (ops events: "power:", "usb:",
-- "usbboot:") notice, waits and steps (ops notes) info, refusals and
-- warnings warning, failures err, details debug.

local log = {}
log.__index = log

log.SEVERITIES = { emerg = 0, alert = 1, crit = 2, err = 3, warning = 4, notice = 5, info = 6, debug = 7 }
log.NAMES = { [0] = "emerg", "alert", "crit", "err", "warning", "notice", "info", "debug" }
local ALIASES = { emergency = "emerg", critical = "crit", error = "err", warn = "warning", informational = "info" }
-- stderr prefixes: "E:" for err and worse
local PREFIX = { [0] = "E", "E", "E", "E", "W", "N", "I", "D" }

-- "warning" | "warn" | "4" | 4 -> 4 | nil, err
function log.level(spec)
  local s = tostring(spec or ""):lower()
  local n = tonumber(s)
  if n and n >= 0 and n <= 7 and n == math.floor(n) then return math.floor(n) end
  local v = log.SEVERITIES[ALIASES[s] or s]
  if v then return v end
  return nil, { errmsg = string.format("unknown log level '%s', use emerg, alert, crit, err, "
    .. "warning, notice, info or debug (or 0-7)", tostring(spec or "")), exitcode = 2 }
end

function log.new()
  return setmetatable({ backends = {} }, log)
end

-- backend: { name = "...", level = N, write = function(severity, msg) }
function log:add(backend)
  self.backends[#self.backends + 1] = backend
  return backend
end

function log:backend(name)
  for _, b in ipairs(self.backends) do
    if b.name == name then return b end
  end
end

-- whether any backend takes messages of this severity (to skip costly
-- message building)
function log:enabled(severity)
  for _, b in ipairs(self.backends) do
    if severity <= b.level then return true end
  end
  return false
end

-- fmt is always a format string (as string.format): a message of its own
-- goes as log:info("%s", msg)
function log:log(severity, fmt, ...)
  local msg = string.format(fmt, ...)
  for _, b in ipairs(self.backends) do
    if severity <= b.level then b.write(severity, msg) end
  end
end

for name, n in pairs(log.SEVERITIES) do
  log[name] = function(self, fmt, ...) return self:log(n, fmt, ...) end
end

-- stderr: "E: msg"; stdout is flushed first, so the lines stay in order
-- with the regular output on a terminal
function log.stderr(level)
  return {
    name = "stderr",
    level = level,
    write = function(severity, msg)
      io.stdout:flush()
      io.stderr:write(PREFIX[severity] or "?", ": ", msg, "\n")
    end,
  }
end

-- syslog: opened at the first message; opts: path, facility (number),
-- ident, on_error(msg) (called once, then the backend stays quiet)
function log.syslog(level, opts)
  local syslog = require("bmcli.syslog")
  local send, failed
  return {
    name = "syslog",
    level = level,
    write = function(severity, msg)
      if failed then return end
      local ok, e
      if not send then
        send, e = syslog.open({ path = opts.path, facility = opts.facility, ident = opts.ident })
      end
      if send then ok, e = send(msg, severity) end
      if not ok then
        failed = true
        if opts.on_error then opts.on_error(e and e.errmsg or "syslog failed") end
      end
    end,
  }
end

return log

-- vim: ts=2 et sw=2 ft=lua
