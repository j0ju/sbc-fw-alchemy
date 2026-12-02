-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Desired board state, a shell-sourceable key=value file:
--
--   # bmcli state
--   board=v2_5
--   node1_power=on
--   node2_power=off
--
-- Keys that are missing are left alone on restore.

local state = {}

-- where "save" writes and "restore" reads first
function state.path()
  return os.getenv("BMCLI_STATE") or "/var/lib/bmcli/state"
end

-- read-only default shipped with the image, used when there is no saved state
function state.default_path()
  return os.getenv("BMCLI_STATE_DEFAULT") or "/etc/bmcli/state"
end

function state.parse(text)
  local t = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("^%s+", ""):gsub("%s+$", "")
    if line ~= "" and not line:find("^#") then
      local k, v = line:match("^([%w_]+)%s*=%s*(.-)$")
      if not k then
        return nil, { errmsg = "malformed state line: '" .. line .. "'", exitcode = 2 }
      end
      v = v:gsub("^[\"'](.*)[\"']$", "%1")
      t[k] = v
    end
  end
  return t
end

function state.format(t, comment)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  local out = { "# bmcli state" .. (comment and (", " .. comment) or "") }
  for _, k in ipairs(keys) do
    out[#out + 1] = k .. "=" .. tostring(t[k])
  end
  return table.concat(out, "\n") .. "\n"
end

-- first existing file of: saved state, image default
-- returns table, path | nil (none found) | nil, err
function state.load(hal)
  for _, p in ipairs({ state.path(), state.default_path() }) do
    local text = hal.read(p)
    if text then
      local t, err = state.parse(text)
      if not t then
        err.errmsg = p .. ": " .. err.errmsg
        return nil, err
      end
      return t, p
    end
  end
  return nil
end

function state.save(hal, t, comment)
  local p = state.path()
  local ok, err = hal.mkdir_p(p:match("^(.*)/[^/]*$") or ".")
  if not ok then return nil, err end
  -- unchanged content: do not write (flash wear)
  local old = hal.read(p)
  local new = state.format(t, comment)
  if old and old:gsub("^[^\n]*\n", "") == new:gsub("^[^\n]*\n", "") then
    return p, false
  end
  ok, err = hal.write_atomic(p, new)
  if not ok then return nil, err end
  return p, true
end

return state

-- vim: ts=2 et sw=2 ft=lua
