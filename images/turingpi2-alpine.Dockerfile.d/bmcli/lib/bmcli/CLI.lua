-- LICENSE: GPL v2, see LICENSE
-- (C) 2023-2026 Joerg Jungermann
--
-- Command line dispatcher, derived from fbcli (lua/CLI.lua).
-- Changes against fbcli:
--  * a pure module: no globals, no os.exit, errors are returned
--  * PRIORITY: an ordered key list per table, resolves ambiguous
--    abbreviations to the first listed key (like iproute2: "ip a" is "addr")
--  * SELECT: a hook per table that may consume a token (eg. a node id)
--    before dispatching goes on
--  * actions get a third argument "ctx", shared over the whole call
--
-- Command table conventions (as in fbcli):
--  * a table key is an object, a function is an action
--  * DEFAULT is called when nothing else matches
--  * keys starting with an uppercase letter are internal, never matched

local CLI = {}

-- keys that are only selected by their full name
CLI.exact = { help = true }

-- true if "abbrev" is an abbreviation of "key": same first character, the
-- remaining characters appear in "key" in the same order (eg. "lst" for "list")
local function is_abbrev(abbrev, key)
  if abbrev == "" or abbrev:sub(1, 1) ~= key:sub(1, 1) then
    return false
  end
  local pos = 2
  for c in abbrev:sub(2):gmatch(".") do
    pos = key:find(c, pos, true)
    if pos == nil then
      return false
    end
    pos = pos + 1
  end
  return true
end

-- selects "input" out of the list of names "keys"
--  * an exact match always wins
--  * otherwise "input" has to be an abbreviation of exactly one key, or of
--    several keys of which one is listed first in "priority"
-- returns: key | nil, nil (no match) | nil, err (ambiguous)
function CLI.match(keys, input, priority)
  if type(input) ~= "string" then
    return nil, nil
  end
  local matches = {}
  for _, k in ipairs(keys) do
    if k == input then
      return k, nil
    end
    if not CLI.exact[k] and is_abbrev(input, k) then
      matches[#matches + 1] = k
    end
  end
  if #matches == 1 then
    return matches[1], nil
  elseif #matches == 0 then
    return nil, nil
  end
  if priority then
    for _, p in ipairs(priority) do
      for _, m in ipairs(matches) do
        if p == m then
          return m, nil
        end
      end
    end
  end
  table.sort(matches)
  return nil, {
    errmsg = string.format("'%s' is ambiguous, could be: %s", input, table.concat(matches, ", ")),
    exitcode = 1,
  }
end

-- names in a command table usable on the command line
function CLI.keys(t)
  local keys = {}
  for k, _ in pairs(t) do
    if type(k) == "string" and not k:find("^%u") then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)
  return keys
end

local function select(t, input)
  local k, err = CLI.match(CLI.keys(t), input, t.PRIORITY)
  if k then
    return t[k], nil
  end
  return nil, err
end

-- dispatches argv[start..] over the command table "t"
-- returns what the action returns: rs, err
function CLI.action(t, argv, start, ctx)
  local i = start or 1
  ctx = ctx or {}
  ctx.path = ctx.path or {}
  while argv[i] do
    local consumed = false
    if t.SELECT then
      local ok, err = t.SELECT(argv[i], ctx)
      if err then
        return nil, err
      end
      consumed = ok
    end
    if not consumed then
      local obj, err = select(t, argv[i])
      if err then
        return nil, err
      end
      if type(obj) == "table" then
        ctx.path[#ctx.path + 1] = argv[i]
        t = obj
      elseif type(obj) == "function" then
        return obj(argv, i + 1, ctx)
      else
        -- no object or action matched, the rest are options for DEFAULT
        break
      end
    end
    i = i + 1
  end
  if t.DEFAULT then
    return t.DEFAULT(argv, i, ctx)
  end
  return nil, {
    errmsg = string.format("unknown command '%s', try 'help'", argv[i] or table.concat(ctx.path, " ")),
    exitcode = 1,
  }
end

local toboolean_map = {
  yes = true, ["1"] = true, ["true"] = true, enable = true, on = true,
  no = false, ["0"] = false, ["false"] = false, disable = false, off = false,
}
local boolean_words = { "yes", "no", "true", "false", "enable", "disable", "on", "off" }

-- parses options into "opts", their types are inferred from the defaults:
-- string, number, boolean (value optional), table (repeatable)
function CLI.parse_into_table(opts, argv, start)
  local i = start or 1
  local keys = CLI.keys(opts)
  while argv[i] do
    local k, err = CLI.match(keys, argv[i])
    if err then
      return nil, err
    end
    if k == nil then
      return nil, { errmsg = string.format("unknown option '%s'", argv[i]), exitcode = 1 }
    end
    local t = type(opts[k])
    local v = argv[i + 1]
    if t == "boolean" then
      local val = v and toboolean_map[v]
      if val == nil and v then
        local word = CLI.match(boolean_words, v)
        local opt, opt_err = CLI.match(keys, v)
        if word and opt == nil and opt_err == nil then
          val = toboolean_map[word]
        end
      end
      if val == nil then
        opts[k] = true
      else
        opts[k] = val
        i = i + 1
      end
    else
      if v == nil then
        return nil, { errmsg = string.format("missing argument for '%s'", k), exitcode = 1 }
      end
      if t == "number" then
        if tonumber(v) == nil then
          return nil, { errmsg = string.format("expected a number for '%s', got '%s'", k, v), exitcode = 1 }
        end
        opts[k] = tonumber(v)
      elseif t == "table" then
        opts[k][#opts[k] + 1] = v
      else
        opts[k] = v
      end
      i = i + 1
    end
    i = i + 1
  end
  return opts, nil
end

return CLI

-- vim: ts=2 et sw=2 ft=lua
