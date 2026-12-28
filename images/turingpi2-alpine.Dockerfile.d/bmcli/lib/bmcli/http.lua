-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- A minimal HTTP/1.1 subset over a luaposix socket fd, for the API server
-- and its client: one request per connection (Connection: close), the body
-- by Content-Length only (no chunked transfer), headers as lower case keys.

local socket = require("posix.sys.socket")
local poll = require("posix.poll")

local M = {}

M.REASONS = {
  [100] = "Continue", [200] = "OK", [204] = "No Content", [400] = "Bad Request",
  [401] = "Unauthorized", [403] = "Forbidden", [404] = "Not Found",
  [405] = "Method Not Allowed", [408] = "Request Timeout", [409] = "Conflict",
  [411] = "Length Required", [413] = "Content Too Large", [415] = "Unsupported Media Type",
  [422] = "Unprocessable Content", [429] = "Too Many Requests", [431] = "Request Header Fields Too Large",
  [500] = "Internal Server Error", [501] = "Not Implemented", [503] = "Service Unavailable",
}

-- %XX; plus: "+" is a space (query strings, not paths)
local function decode(s, plus)
  if plus then s = s:gsub("+", " ") end
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end
M.urldecode = decode

function M.urlencode(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

-- "a=1&b=x%20y&c" -> { a = "1", b = "x y", c = "" }
function M.parse_query(q)
  local t = {}
  for part in (q or ""):gmatch("[^&]+") do
    local k, v = part:match("^([^=]*)=?(.*)$")
    t[decode(k, true)] = decode(v, true)
  end
  return t
end

-- reads until "pred(buf)" or timeout; returns buf | nil, why ("timeout",
-- "closed", errmsg)
local function read_until(fd, buf, pred, max, deadline, now_ms)
  while not pred(buf) do
    if #buf > max then return nil, "too large" end
    local left = deadline - now_ms()
    if left <= 0 then return nil, "timeout" end
    local r = poll.rpoll(fd, left)
    if r == 0 then return nil, "timeout" end
    local chunk, e = socket.recv(fd, 16384)
    if not chunk then return nil, tostring(e) end
    if chunk == "" then return nil, "closed" end
    buf = buf .. chunk
  end
  return buf
end

local function now_ms()
  local t = require("posix.time").clock_gettime(require("posix.time").CLOCK_MONOTONIC)
  return t.tv_sec * 1000 + t.tv_nsec // 1000000
end
M.now_ms = now_ms

-- sends all of s
function M.send_all(fd, s)
  local i = 1
  while i <= #s do
    local n, e = socket.send(fd, s:sub(i))
    if not n then return nil, tostring(e) end
    i = i + n
  end
  return true
end

-- the head of a message: start line and headers, "\r\n" or "\n" line ends
-- returns start, headers | nil
local function parse_head(head)
  local lines = {}
  for line in (head .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = (line:gsub("\r$", "")) end
  local start = table.remove(lines, 1)
  local h = {}
  for _, l in ipairs(lines) do
    if l ~= "" then
      -- no "(.-)%s*$": it backtracks, O(n^2) on "X: a<16000 spaces>b"
      -- (20 s CPU before auth; security audit 2026-12-06)
      local k, v = l:match("^([^:%s]+):(.*)$")
      if not k then return nil end
      v = v:gsub("^%s+", "")
      local e = #v
      while e > 0 and v:find("^%s", e) do e = e - 1 end
      v = v:sub(1, e)
      k = k:lower()
      h[k] = h[k] and (h[k] .. ", " .. v) or v
    end
  end
  return start, h
end

local function head_end(buf) return buf:find("\r?\n\r?\n") end

-- reads one request from fd
-- opts: max_header (16384), max_body (65536), timeout_ms (10000)
-- returns req { method, target, path, query, version, headers, body }
--       | nil, status, message (the error answer to send)
function M.read_request(fd, opts)
  opts = opts or {}
  local deadline = now_ms() + (opts.timeout_ms or 10000)
  local buf, why = read_until(fd, "", head_end, opts.max_header or 16384, deadline, now_ms)
  if not buf then
    if why == "too large" then return nil, 431, "request head too large" end
    if why == "timeout" then return nil, 408, "request timeout" end
    return nil, nil, why -- closed: nothing to answer
  end
  local s, e = head_end(buf)
  if s > (opts.max_header or 16384) then return nil, 431, "request head too large" end
  local start, headers = parse_head(buf:sub(1, s - 1))
  local rest = buf:sub(e + 1)
  if not start or not headers then return nil, 400, "malformed header" end
  local method, target, version = start:match("^(%u+) (%S+) HTTP/(%d%.%d)$")
  if not method then return nil, 400, "malformed request line" end
  local path, q = target:match("^([^?]*)%??(.*)$")
  local req = { method = method, target = target, path = decode(path), query = M.parse_query(q),
    version = version, headers = headers, body = "" }
  if headers["transfer-encoding"] then return nil, 501, "transfer-encoding not supported, send Content-Length" end
  -- digits only (Lua's tonumber takes "0x10", "1e3")
  local cl = headers["content-length"] or "0"
  local len = cl:find("^%d+$") and #cl <= 12 and tonumber(cl) or nil
  if not len then return nil, 400, "bad Content-Length" end
  if len > (opts.max_body or 65536) then return nil, 413, "body too large" end
  if len > #rest and (headers.expect or ""):lower() == "100-continue" then
    M.send_all(fd, "HTTP/1.1 100 Continue\r\n\r\n")
  end
  local body, berr = read_until(fd, rest, function(b) return #b >= len end, len + 1, deadline, now_ms)
  if not body then
    if berr == "timeout" then return nil, 408, "request timeout" end
    return nil, nil, berr
  end
  req.body = body:sub(1, len)
  return req
end

--- PROXY protocol (HAProxy's, v1 text and v2 binary), sent first by a TLS
--- proxy (hitch write-proxy-v2) on a proxy: listener ---

-- exactly n bytes (a short read is retried) | nil, why
local function read_exact(fd, n, deadline)
  local buf = ""
  while #buf < n do
    local left = deadline - now_ms()
    if left <= 0 or poll.rpoll(fd, left) == 0 then return nil, "timeout" end
    local chunk, e = socket.recv(fd, n - #buf)
    if not chunk then return nil, tostring(e) end
    if chunk == "" then return nil, "closed" end
    buf = buf .. chunk
  end
  return buf
end

-- 16 bytes -> RFC 5952 text: lower case, the longest run of two or more
-- zero groups as "::" (the first of equal runs), v4 mapped as ::ffff:a.b.c.d
function M.ipv6_text(b)
  if b:sub(1, 12) == ("\0"):rep(10) .. "\255\255" then
    return string.format("::ffff:%d.%d.%d.%d", b:byte(13, 16))
  end
  local g = {}
  for i = 1, 16, 2 do g[#g + 1] = (b:byte(i) << 8) | b:byte(i + 1) end
  local best, blen, cur, clen = 0, 0, 0, 0
  for i = 1, 8 do
    if g[i] == 0 then
      if clen == 0 then cur = i end
      clen = clen + 1
      if clen > blen then best, blen = cur, clen end
    else
      clen = 0
    end
  end
  local function hex(from, to)
    local t = {}
    for i = from, to do t[#t + 1] = string.format("%x", g[i]) end
    return table.concat(t, ":")
  end
  if blen < 2 then return hex(1, 8) end
  return hex(1, best - 1) .. "::" .. hex(best + blen, 8)
end

local V2_SIG = "\r\n\r\n\0\r\nQUIT\n"

-- the client of a proxied connection, read before the request (only the
-- header's own bytes: the request stays unread); timeout_ms default 2000.
-- returns its peer as api.lua names one ("a.b.c.d:port", "[v6]:port")
--       | nil, why (no or a broken header, LOCAL / UNKNOWN: no client)
function M.read_proxy(fd, timeout_ms)
  local deadline = now_ms() + (timeout_ms or 2000)
  -- 12 bytes: the v2 signature, less than the shortest v1 line
  local head, why = read_exact(fd, 12, deadline)
  if not head then return nil, why end
  if head == V2_SIG then
    local more
    more, why = read_exact(fd, 4, deadline)
    if not more then return nil, why end
    head = head .. more
    local vc, fam, len = head:byte(13), head:byte(14), (head:byte(15) << 8) | head:byte(16)
    if vc >> 4 ~= 2 then return nil, "PROXY v2: version " .. (vc >> 4) end
    local body = ""
    if len > 0 then
      if len > 512 then return nil, "PROXY v2: header too large" end
      body, why = read_exact(fd, len, deadline)
      if not body then return nil, why end
    end
    if vc & 15 == 0 then return nil, "PROXY v2: LOCAL, no client" end
    if vc & 15 ~= 1 then return nil, "PROXY v2: command " .. (vc & 15) end
    if fam == 0x11 and len >= 12 then
      local a, b, c, d = body:byte(1, 4)
      return string.format("%d.%d.%d.%d:%d", a, b, c, d, (body:byte(9) << 8) | body:byte(10))
    elseif fam == 0x21 and len >= 36 then
      return "[" .. M.ipv6_text(body:sub(1, 16)) .. "]:" .. ((body:byte(33) << 8) | body:byte(34))
    end
    return nil, string.format("PROXY v2: family 0x%02x, not TCP", fam)
  end
  if head:sub(1, 6) ~= "PROXY " then return nil, "no PROXY header" end
  -- v1: one line, 107 bytes at most with its CRLF
  local line = head
  while not line:find("\r\n", 1, true) do
    if #line >= 107 then return nil, "PROXY v1: line too long" end
    local c
    c, why = read_exact(fd, 1, deadline)
    if not c then return nil, why end
    line = line .. c
  end
  line = line:sub(1, -3)
  if line:find("\r\n", 1, true) or line:find("\n", 1, true) then return nil, "PROXY v1: malformed" end
  local proto, src, _, sport = line:match("^PROXY (TCP[46]) (%S+) (%S+) (%d+) (%d+)$")
  if not proto then
    if line:match("^PROXY UNKNOWN") then return nil, "PROXY v1: UNKNOWN, no client" end
    return nil, "PROXY v1: malformed"
  end
  if tonumber(sport) > 65535 then return nil, "PROXY v1: malformed port" end
  if proto == "TCP4" then
    if not src:match("^%d+%.%d+%.%d+%.%d+$") then return nil, "PROXY v1: malformed address" end
    return src .. ":" .. sport
  end
  if not src:match("^[%x:.]+$") or not src:find(":", 1, true) then return nil, "PROXY v1: malformed address" end
  return "[" .. src:lower() .. "]:" .. sport
end

-- the bytes of a response
function M.response(status, headers, body)
  body = body or ""
  local t = { string.format("HTTP/1.1 %d %s", status, M.REASONS[status] or "Status") }
  local h = { ["content-length"] = tostring(#body), connection = "close" }
  for k, v in pairs(headers or {}) do h[k:lower()] = v end
  local keys = {}
  for k in pairs(h) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local name = k:gsub("^%l", string.upper):gsub("%-%l", string.upper)
    t[#t + 1] = name .. ": " .. h[k]
  end
  return table.concat(t, "\r\n") .. "\r\n\r\n" .. body
end

function M.write_response(fd, status, headers, body)
  return M.send_all(fd, M.response(status, headers, body))
end

-- client side: sends a request on a connected fd and reads the answer
-- (until the server closes); returns status, headers, body | nil, err
function M.request(fd, method, target, headers, body, timeout_ms)
  body = body or ""
  local t = { string.format("%s %s HTTP/1.1", method, target) }
  local h = { ["content-length"] = tostring(#body), connection = "close" }
  for k, v in pairs(headers or {}) do h[k:lower()] = v end
  for k, v in pairs(h) do t[#t + 1] = k .. ": " .. v end
  local ok, e = M.send_all(fd, table.concat(t, "\r\n") .. "\r\n\r\n" .. body)
  if not ok then return nil, e end
  local deadline = now_ms() + (timeout_ms or 600000)
  local buf = ""
  while true do
    local left = deadline - now_ms()
    if left <= 0 then return nil, "timeout" end
    if poll.rpoll(fd, left) == 0 then return nil, "timeout" end
    local chunk, re = socket.recv(fd, 65536)
    if not chunk then return nil, tostring(re) end
    if chunk == "" then break end
    buf = buf .. chunk
  end
  local s, e2 = head_end(buf)
  if not s then return nil, "malformed answer" end
  local start, rh = parse_head(buf:sub(1, s - 1))
  local status = start and tonumber(start:match("^HTTP/%d%.%d (%d%d%d)"))
  if not status or not rh then return nil, "malformed answer" end
  local rb = buf:sub(e2 + 1)
  local len = tonumber(rh["content-length"] or "")
  if len then rb = rb:sub(1, len) end
  return status, rh, rb
end

return M

-- vim: ts=2 et sw=2 ft=lua
