-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- A minimal HTTP/1.1 subset over a luaposix socket fd, for the API server
-- and its client: one request per connection (Connection: close), the body
-- by Content-Length only (no chunked transfer), headers as lower case keys.
-- The server side also takes a connection object in place of the fd (TLS,
-- tls.lua): c:recv(max, left_ms) -> data | "" (closed) | nil, why;
-- c:send(s) -> true | nil, err.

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

-- reads until the end of the head (stop "head": a blank line) or until
-- `stop` bytes (a number), or timeout; returns buf | nil, why ("timeout",
-- "closed", "too large", errmsg). Linear in the bytes received, however a
-- peer splits them: chunks go into a table, and only new bytes (with 3 of
-- the old for a split blank line) are searched; buf .. chunk and a find on
-- all of buf per recv cost 3 s CPU for a 16 KiB head sent in 1-byte
-- records, before auth (security audit run-2)
local function read_until(fd, buf, stop, max, deadline, now_ms)
  local parts, total = { buf }, #buf
  local window = buf
  while true do
    if stop == "head" then
      if window:find("\r?\n\r?\n") then return table.concat(parts) end
      window = window:sub(-3)
    elseif total >= stop then
      return table.concat(parts)
    end
    if total > max then return nil, "too large" end
    local left = deadline - now_ms()
    if left <= 0 then return nil, "timeout" end
    local chunk, e
    if type(fd) == "table" then
      chunk, e = fd:recv(16384, left)
    else
      if poll.rpoll(fd, left) == 0 then return nil, "timeout" end
      chunk, e = socket.recv(fd, 16384)
    end
    if not chunk then return nil, tostring(e) end
    if chunk == "" then return nil, "closed" end
    parts[#parts + 1] = chunk
    total = total + #chunk
    if stop == "head" then window = window .. chunk end
  end
end

local function now_ms()
  local t = require("posix.time").clock_gettime(require("posix.time").CLOCK_MONOTONIC)
  return t.tv_sec * 1000 + t.tv_nsec // 1000000
end
M.now_ms = now_ms

-- sends all of s, within timeout_ms (default 10000) on a plain fd: each
-- send waits at most the time left (SO_SNDTIMEO), so a peer that stops
-- reading cannot hold a request process (and its TCP slot) forever; it
-- did on the plain listener (security audit run-2). A TLS connection
-- bounds each send itself (tls.lua). returns true | nil, err ("timeout")
function M.send_all(fd, s, timeout_ms)
  if type(fd) == "table" then return fd:send(s) end
  local deadline = now_ms() + (timeout_ms or 10000)
  local i = 1
  while i <= #s do
    local left = deadline - now_ms()
    if left <= 0 then return nil, "timeout" end
    socket.setsockopt(fd, socket.SOL_SOCKET, socket.SO_SNDTIMEO, left // 1000, (left % 1000) * 1000)
    local n, e, code = socket.send(fd, s:sub(i))
    if not n then
      if code == require("posix.errno").EAGAIN then return nil, "timeout" end
      return nil, tostring(e)
    end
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
  local buf, why = read_until(fd, "", "head", opts.max_header or 16384, deadline, now_ms)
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
  local body, berr = read_until(fd, rest, len, len + 1, deadline, now_ms)
  if not body then
    if berr == "timeout" then return nil, 408, "request timeout" end
    return nil, nil, berr
  end
  req.body = body:sub(1, len)
  return req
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
  local parts = {}
  while true do
    local left = deadline - now_ms()
    if left <= 0 then return nil, "timeout" end
    if poll.rpoll(fd, left) == 0 then return nil, "timeout" end
    local chunk, re = socket.recv(fd, 65536)
    if not chunk then return nil, tostring(re) end
    if chunk == "" then break end
    parts[#parts + 1] = chunk
  end
  local buf = table.concat(parts)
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
