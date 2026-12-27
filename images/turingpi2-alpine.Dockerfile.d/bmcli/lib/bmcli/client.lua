-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- The API client of a local bmcli: when an API server answers on
-- $BMCLI_RUN_DIR/api.sock (default /run/bmcli/api.sock), cli.lua runs the
-- routed actions through it (the server serialises the switches), with
-- the same renderers: an actions.lua look-alike, A.x(ctx, req, each) ->
-- result | result, err | nil, err. Actions without a route (board save,
-- flush, restore, sync) stay local (the board lock keeps them apart).
--  * the answer's log: dry run lines ("would: ...") to stdout, as a local
--    dry run prints them; the other lines to the local stderr backend at
--    their severity (the server has sent them to syslog already)
--  * each(item) per node item of the result, after the answer
--  * what the server reported (its log, its errors) is marked "api: ";
--    cli.lua marks the warnings it renders from the server's results
--    (state save problems, node errors) the same way (ctx.via_api)
--  * JSON undone: integral numbers back to integers, object keys "1".."n"
--    back to integer keys (node maps)

local api = require("bmcli.api")
local http = require("bmcli.http")
local log = require("bmcli.log")

local M = {}

-- one hour: a request runs as long as its action (inventory refresh,
-- power shutdown timeout S)
M.TIMEOUT_MS = 3600000

function M.socket_path()
  return (os.getenv("BMCLI_RUN_DIR") or "/run/bmcli") .. "/api.sock"
end

local function connect(path)
  local socket = require("posix.sys.socket")
  local unistd = require("posix.unistd")
  local fd, se = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0)
  if not fd then return nil, tostring(se) end
  local ok, ce, errnum = socket.connect(fd, { family = socket.AF_UNIX, path = path })
  if not ok then
    unistd.close(fd)
    return nil, tostring(ce), errnum
  end
  return fd
end

-- "none" (no socket, or not ours to open: run locally, quietly) | "stale"
-- (a socket nobody answers on) | "up"
function M.probe(path)
  local stat = require("posix.sys.stat")
  local st = stat.lstat(path)
  if not st or stat.S_ISSOCK(st.st_mode) == 0 then return "none" end
  local fd, ce, errnum = connect(path)
  if fd then
    require("posix.unistd").close(fd)
    return "up"
  end
  if errnum == require("posix.errno").ECONNREFUSED then return "stale" end
  return "none", tostring(ce)
end

-- JSON back to the data actions.lua returns
local function undo(v)
  if type(v) == "number" then return math.tointeger(v) or v end
  if type(v) ~= "table" then return v end
  local t = {}
  for k, x in pairs(v) do
    if type(k) == "string" and k:find("^%d+$") then k = math.tointeger(tonumber(k)) end
    t[k] = undo(x)
  end
  return t
end
M.undo = undo

-- the route of an action call with fixed fields matching req: the
-- shortest path (status: /api/v1/node)
local function find_route(routes, call, req)
  local best, bpath
  for path, r in pairs(routes) do
    if r.call == call then
      local fits = true
      for k, v in pairs(r.req or {}) do
        if req[k] ~= v then fits = false end
      end
      if fits and (not bpath or #path < #bpath or (#path == #bpath and path < bpath)) then
        best, bpath = r, path
      end
    end
  end
  return best, bpath
end

-- the request: query (GET) or JSON body (POST)
local function build(route, path, ctx, req)
  local p = {}
  if req.nodes and #req.nodes > 0 then p.nodes = req.nodes end
  if ctx.dry then p.dry = true end
  for _, w in ipairs(route.seconds or {}) do
    if req[w .. "_ms"] then p[w] = req[w .. "_ms"] / 1000 end
  end
  for _, f in ipairs(route.fields or {}) do p[f] = req[f] end
  if route.method == "GET" then
    local q = {}
    if p.nodes then
      local ids = {}
      for _, n in ipairs(p.nodes) do ids[#ids + 1] = tostring(n) end
      q[#q + 1] = "nodes=" .. table.concat(ids, ",")
    end
    if p.dry then q[#q + 1] = "dry=1" end
    for _, f in ipairs(route.fields or {}) do
      if p[f] ~= nil then
        q[#q + 1] = f .. "=" .. tostring(p[f]):gsub("[^%w%-._~]", function(c)
          return string.format("%%%02X", c:byte())
        end)
      end
    end
    return path .. (#q > 0 and ("?" .. table.concat(q, "&")) or ""), {}, ""
  end
  return path, { ["content-type"] = "application/json" }, api.encode(p)
end

-- what the server reported is marked so: "W: api: ..."
M.MARK = "api: "

-- the answer's log, as a local run shows it, marked as the server's (the
-- dry run lines go to stdout as they are)
local function replay(ctx, lines)
  local stderr = ctx.log and ctx.log:backend("stderr")
  for _, l in ipairs(lines or {}) do
    if l.dry then
      io.stdout:write(l.message, "\n")
    elseif stderr then
      local sev = log.SEVERITIES[l.level] or log.SEVERITIES.info
      if sev <= stderr.level then stderr.write(sev, M.MARK .. l.message) end
    end
  end
end

function M:request(method, target, headers, body)
  local fd, ce = connect(self.path)
  if not fd then
    return nil, { errmsg = string.format("api %s: %s", self.path, ce), exitcode = 1, kind = "failed" }
  end
  local st, _, b = http.request(fd, method, target, headers, body, M.TIMEOUT_MS)
  require("posix.unistd").close(fd)
  if not st then
    return nil, { errmsg = string.format("api %s: %s", self.path, tostring(b or "no answer")), exitcode = 1,
      kind = "failed" }
  end
  local a, de = api.decode(b or "")
  if type(a) ~= "table" then
    return nil, { errmsg = string.format("api: HTTP %d, %s", st, tostring(de or "no JSON")), exitcode = 1,
      kind = "failed" }
  end
  return st, undo(a)
end

-- an action through the API
function M:call(name, ctx, req, each)
  req = req or {}
  local route, path = find_route(self.routes, name, req)
  if not route then return nil, { errmsg = "api: no route for " .. name, exitcode = 1, kind = "usage" } end
  local target, headers, body = build(route, path, ctx, req)
  local st, a = self:request(route.method, target, headers, body)
  if not st then return nil, a end
  replay(ctx, a.log)
  local res = a.result
  if each and type(res) == "table" and type(res.nodes) == "table" then
    for _, item in ipairs(res.nodes) do
      if type(item) == "table" then each(item) end
    end
  end
  if a.ok then return res end
  local e = a.error or {}
  return res, { errmsg = M.MARK .. (e.message or ("HTTP " .. st)), kind = e.kind, exitcode = e.exitcode or 1,
    limit = e.limit, holder = e.holder }
end

-- an actions.lua look-alike: the routed calls through the API, the others
-- from local (actions.lua)
function M.new(path, commands, local_actions)
  local self = setmetatable({ path = path, routes = api.routes(commands) }, { __index = M })
  local routed = {}
  for _, r in pairs(self.routes) do routed[r.call] = true end
  local A = setmetatable({}, { __index = local_actions })
  for name in pairs(routed) do
    A[name] = function(ctx, req, each) return self:call(name, ctx, req, each) end
  end
  A.client = self
  return A
end

return M

-- vim: ts=2 et sw=2 ft=lua
