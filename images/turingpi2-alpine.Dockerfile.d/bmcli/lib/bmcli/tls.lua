-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- TLS for the API server's tls: listeners, through luasec (lua5.4-sec, its
-- module "ssl"; luasocket is not needed): the context is made once by the
-- server (the key read as root, before any fork), the handshake runs in the
-- request process. TLS 1.3 only; its cipher suites and groups are OpenSSL's
-- defaults (X25519MLKEM768 first with OpenSSL >= 3.5). The children share
-- the context's session ticket keys: resumption works across the forks.

local poll = require("posix.poll")

local M = {}

-- luasec | nil, why (not installed)
function M.lib()
  local ok, ssl = pcall(require, "ssl")
  if not ok or type(ssl) ~= "table" or not ssl.newcontext then
    return nil, "TLS needs luasec (lua5.4-sec, Lua module ssl)"
  end
  return ssl
end

-- o: cert (PEM, the chain), key (PEM, default: cert, both in one file)
-- returns ctx | nil, err
function M.context(o)
  local ssl, why = M.lib()
  if not ssl then return nil, why end
  local ctx, e = ssl.newcontext({
    mode = "server",
    protocol = "tlsv1_3",
    certificate = o.cert,
    key = o.key or o.cert,
  })
  if not ctx then return nil, "TLS: " .. tostring(o.cert) .. ": " .. tostring(e) end
  return ctx
end

local conn = {}
conn.__index = conn

-- data (at most max bytes) | "" (closed by the peer) | nil, why; waits at
-- most left_ms, on the fd only when OpenSSL holds no data already
function conn:recv(max, left_ms)
  local deadline = require("bmcli.http").now_ms() + left_ms
  while true do
    self.s:settimeout(0)
    local d, e, part = self.s:receive(max)
    local got = d or part
    if got and #got > 0 then return got end
    if e == "closed" then return "" end
    if e ~= "wantread" and e ~= "timeout" and e ~= "wantwrite" then return nil, tostring(e) end
    if not self.s:dirty() then
      local left = deadline - require("bmcli.http").now_ms()
      if left <= 0 or poll.rpoll(self.fd, left) == 0 then return nil, "timeout" end
    end
  end
end

-- all of data | nil, err (10 s at most)
function conn:send(data)
  self.s:settimeout(10)
  local n, e = self.s:send(data)
  if n ~= #data then return nil, tostring(e) end
  return true
end

-- close_notify, the fd closed
function conn:close()
  self.s:settimeout(1)
  self.s:close()
end

-- the TLS side of the accepted fd: handshake within timeout_ms (default
-- 5000); returns a connection for http.lua (recv, send, close) | nil, why
function M.accept(ctx, fd, timeout_ms)
  local ssl, why = M.lib()
  if not ssl then return nil, why end
  -- luasec takes the fd of a luasocket like object
  local s, e = ssl.wrap({ getfd = function() return fd end, setfd = function() end }, ctx)
  if not s then return nil, tostring(e) end
  s:settimeout((timeout_ms or 5000) / 1000)
  local ok, he = s:dohandshake()
  if not ok then
    s:close()
    return nil, "handshake: " .. tostring(he)
  end
  return setmetatable({ s = s, fd = fd }, conn)
end

return M

-- vim: ts=2 et sw=2 ft=lua
