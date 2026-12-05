-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- bmcli's config file, $BMCLI_CONF (default /etc/bmcli/bmcli.conf):
-- "key=value" lines, "#" comments, blanks ignored, values without quotes
-- or in "..." / '...'. Read before the HAL is chosen, so plain io.
--   hal=linux|mock         how bmcli reaches the board (BMCLI_HAL wins)
--   board=v2_4|v2_5        the revision, instead of detecting it
--                          (BMCLI_BOARD wins)
--   log_level=LEVEL        stderr from this syslog severity on (emerg ..
--                          debug), default warning, info on a terminal
--                          (BMCLI_LOG_LEVEL wins)
--   syslog=yes|no          the changes (power:, usb:, usbboot:), warnings
--                          and errors to syslog, default yes with
--                          hal=linux (BMCLI_SYSLOG wins)
--   syslog_socket=PATH     default /dev/log (BMCLI_SYSLOG_SOCKET wins)
--   syslog_facility=F[.L]  facility, and from which severity on, default
--                          local0.notice (BMCLI_SYSLOG_FACILITY wins)
-- A missing file is no error.

local config = {}

config.DEFAULT = "/etc/bmcli/bmcli.conf"

-- returns { key = value }, path | nil, err
function config.load(path)
  path = path or os.getenv("BMCLI_CONF") or config.DEFAULT
  local t = {}
  local f = io.open(path, "r")
  if not f then return t, path end
  local n = 0
  for line in f:lines() do
    n = n + 1
    line = line:gsub("^%s+", ""):gsub("%s+$", "")
    if line ~= "" and not line:find("^#") then
      local k, v = line:match("^([%w_]+)%s*=%s*(.-)$")
      if not k then
        f:close()
        return nil, { errmsg = string.format("%s:%d: expected key=value", path, n), exitcode = 2 }
      end
      v = v:match('^"(.*)"$') or v:match("^'(.*)'$") or v
      t[k] = v
    end
  end
  f:close()
  return t, path
end

-- the value of key: environment (env name), else the config file, else def
function config.get(conf, key, env, def)
  local v = env and os.getenv(env)
  if v and v ~= "" then return v, "env " .. env end
  if conf and conf[key] and conf[key] ~= "" then return conf[key], "config" end
  return def, "default"
end

return config

-- vim: ts=2 et sw=2 ft=lua
