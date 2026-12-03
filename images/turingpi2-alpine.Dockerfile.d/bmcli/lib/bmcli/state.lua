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

-- The state lives in three files, read in this order:
--  * the cache, BMCLI_STATE_CACHE (/run/cache/bmcli/state, tmpfs): every
--    change goes here, no flash wear
--  * the persistent file, BMCLI_STATE (/var/lib/bmcli/state): the cache is
--    copied there ("flush") when it differs and the persistent file is
--    missing, or their mtimes are BMCLI_STATE_FLUSH_S (1800) or more apart
--    (either way, so a clock set late at boot does not hold flushes back);
--    always on "board save", "board flush" and when the bmc service stops
--  * the read-only image default, BMCLI_STATE_DEFAULT (/etc/bmcli/state)

function state.path()
  return os.getenv("BMCLI_STATE") or "/var/lib/bmcli/state"
end

function state.cache_path()
  return os.getenv("BMCLI_STATE_CACHE") or "/run/cache/bmcli/state"
end

-- read-only default shipped with the image, used when there is no saved state
function state.default_path()
  return os.getenv("BMCLI_STATE_DEFAULT") or "/etc/bmcli/state"
end

function state.flush_s()
  return tonumber(os.getenv("BMCLI_STATE_FLUSH_S") or "") or 1800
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

-- a value as the shell reads it back: plain, or in double quotes
local function shell_value(v)
  v = tostring(v)
  if v:find("^[%w_.:,/+%-]*$") then return v end
  return '"' .. v:gsub('["\\$`]', "_") .. '"'
end

function state.format(t, comment)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  local out = { "# bmcli state" .. (comment and (", " .. comment) or "") }
  for _, k in ipairs(keys) do
    out[#out + 1] = k .. "=" .. shell_value(t[k])
  end
  return table.concat(out, "\n") .. "\n"
end

-- the content without the comment line
local function body(text) return (text:gsub("^#[^\n]*\n", "")) end

-- first existing and readable of "paths": table, path | nil | nil, err
local function load_first(hal, paths)
  for _, p in ipairs(paths) do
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

-- first existing file of: cache, persistent file, image default
-- returns table, path | nil (none found) | nil, err
function state.load(hal)
  return load_first(hal, { state.cache_path(), state.path(), state.default_path() })
end

-- the saved state only (cache, persistent file), not the image default
function state.load_saved(hal)
  return load_first(hal, { state.cache_path(), state.path() })
end

-- copies the cache to the persistent file, see above; opts.force: whenever
-- they differ. returns true (copied) | false, reason | nil, err
function state.flush(hal, opts)
  opts = opts or {}
  local cp, pp = state.cache_path(), state.path()
  local text = hal.read(cp)
  if not text then return false, "nothing cached" end
  local old = hal.read(pp)
  if old and body(old) == body(text) then return false, "unchanged" end
  if old and not opts.force then
    local mc, mp = hal.mtime(cp), hal.mtime(pp)
    if mc and mp and math.abs(mc - mp) < state.flush_s() then
      return false, string.format("not due, flushed %ds before the change", mc - mp)
    end
  end
  local ok, err = hal.mkdir_p(pp:match("^(.*)/[^/]*$") or ".")
  if not ok then return nil, err end
  ok, err = hal.write_atomic(pp, text)
  if not ok then return nil, err end
  return true
end

-- writes the cache (only if the content changed), then flushes if due
-- (opts.force: always). returns { cache, changed, flushed, why } | nil, err;
-- a failed flush is r.flush_err, the cache is written anyway
function state.save(hal, t, comment, opts)
  opts = opts or {}
  local cp = state.cache_path()
  local ok, err = hal.mkdir_p(cp:match("^(.*)/[^/]*$") or ".")
  if not ok then return nil, err end
  local old = hal.read(cp)
  local new = state.format(t, comment)
  local changed = not (old and body(old) == body(new))
  if changed then
    ok, err = hal.write_atomic(cp, new)
    if not ok then return nil, err end
  end
  local r = { cache = cp, path = state.path(), changed = changed }
  local fl, why = state.flush(hal, opts)
  if fl == nil then
    r.flush_err = why
  else
    r.flushed, r.why = fl, why
  end
  return r
end

return state

-- vim: ts=2 et sw=2 ft=lua
