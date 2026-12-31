-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- Hardware access on the BMC: sysfs files and libgpiod v2 tools.
-- Lines are addressed by name (gpio-line-names of the "nodes" aggregator),
-- never by chip number, which differs between v2.4 and v2.5.

local hal = { name = "linux" }

local function shquote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- runs a shell command, returns rc, combined output (portable 5.1 .. 5.4)
local function run(cmd)
  local p = io.popen(cmd .. " 2>&1; echo \"@rc=$?\"")
  local out = p:read("*a")
  p:close()
  local rc = tonumber(out:match("@rc=(%d+)%s*$")) or 255
  out = out:gsub("@rc=%d+%s*$", "")
  return rc, out
end
hal.run = run

function hal.read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

-- the size of a file in bytes (open and seek, no fork), nil if it cannot
-- be opened
function hal.size(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local n = f:seek("end")
  f:close()
  return n
end

function hal.exists(path)
  local f = io.open(path, "rb")
  if f then f:close() return true end
  return false
end

function hal.write(path, value)
  local f, err = io.open(path, "wb")
  if not f then
    return nil, { errmsg = "cannot open " .. path .. ": " .. tostring(err), exitcode = 2 }
  end
  local ok, werr = f:write(value)
  local cok, cerr = f:close()
  if not ok or not cok then
    return nil, { errmsg = "cannot write " .. path .. ": " .. tostring(werr or cerr), exitcode = 2 }
  end
  return true
end

-- the line settings of a tty (busybox stty -F DEV -a): { speed (baud),
-- raw (no line discipline: -icanon, -isig, -echo, -opost) } | nil, err
function hal.tty_get(dev)
  local rc, out = run("stty -F " .. shquote(dev) .. " -a")
  local speed = rc == 0 and tonumber(out:match("speed (%d+) baud") or "")
  if not speed then
    return nil, { errmsg = "stty " .. dev .. ": " .. (out:gsub("%s+$", "")), exitcode = 2 }
  end
  local f = {}
  for w in out:gmatch("[^%s;]+") do f[w] = true end
  return { speed = speed, raw = (f["-icanon"] and f["-isig"] and f["-echo"] and f["-opost"]) or false }
end

-- sets a tty to baud, raw, no echo (a node console: the node echoes)
function hal.tty_set(dev, baud)
  local rc, out = run("stty -F " .. shquote(dev) .. " " .. shquote(baud) .. " raw -echo")
  if rc ~= 0 then
    return nil, { errmsg = "stty " .. dev .. " " .. tostring(baud) .. ": " .. (out:gsub("%s+$", "")), exitcode = 2 }
  end
  return true
end

-- logical value of a line, without changing its direction (--as-is)
function hal.gpio_get(line)
  local rc, out = run("gpioget --as-is --numeric --strict " .. shquote(line))
  local v = tonumber(out:match("^%s*([01])%s*$") or "")
  if rc ~= 0 or v == nil then
    return nil, { errmsg = "gpioget " .. line .. ": " .. out:gsub("%s+$", ""), exitcode = 2 }
  end
  return v
end

-- true if the line is an output (driven by the BMC), false if it is an
-- input: after a BMC boot the en lines are undriven inputs that read 1
-- through their pull-up, which is not the same as driven high
function hal.gpio_driven(line)
  local rc, out = run("gpioinfo --strict " .. shquote(line))
  if rc ~= 0 then
    return nil, { errmsg = "gpioinfo " .. line .. ": " .. out:gsub("%s+$", ""), exitcode = 2 }
  end
  if out:find("%soutput") then return true end
  if out:find("%sinput") then return false end
  return nil, { errmsg = "gpioinfo " .. line .. ": no direction in '" .. out:gsub("%s+$", "") .. "'", exitcode = 2 }
end

-- sets a line and releases it again (-t0): the value has to be kept by the
-- driver / the latch. Whether it is, is exactly what the PoC measures.
-- consumers of the lines of a chip, read only (gpioinfo does not request
-- them): { [offset] = "regulator-slot3", ... }, unused lines left out
function hal.gpio_consumers(chip)
  local rc, out = run("gpioinfo -c " .. shquote(chip))
  if rc ~= 0 then
    return nil, { errmsg = "gpioinfo " .. chip .. ": " .. out:gsub("%s+$", ""), exitcode = 2 }
  end
  local t = {}
  for off, rest in out:gmatch("line%s+(%d+):([^\n]*)") do
    local c = rest:match('consumer="([^"]*)"')
    if c then t[tonumber(off)] = c end
  end
  return t
end

function hal.gpio_set(line, value)
  local rc, out = run("gpioset --strict -t0 " .. shquote(line .. "=" .. tostring(value)))
  if rc ~= 0 then
    return nil, { errmsg = "gpioset " .. line .. ": " .. out:gsub("%s+$", ""), exitcode = 2 }
  end
  return true
end

-- values of several lines (offsets on chip), as they are (--as-is);
-- returns { [line] = 0|1 }
function hal.gpio_get_lines(chip, lines)
  local q = {}
  for i, l in ipairs(lines) do q[i] = shquote(l) end
  local rc, out = run("gpioget --as-is --numeric --strict -c " .. shquote(chip) .. " " .. table.concat(q, " "))
  if rc ~= 0 then
    return nil, { errmsg = "gpioget " .. chip .. ": " .. out:gsub("%s+$", ""), exitcode = 2 }
  end
  local t, i = {}, 1
  for v in out:gmatch("[01]") do t[lines[i]] = tonumber(v); i = i + 1 end
  if i - 1 ~= #lines then
    return nil, { errmsg = "gpioget " .. chip .. ": unexpected '" .. out:gsub("%s+$", "") .. "'", exitcode = 2 }
  end
  return t
end

-- several lines in one go; chip nil: lines by name, else offsets on chip
-- list: { { line, value }, ... }
function hal.gpio_set_lines(chip, list)
  local cmd = "gpioset --strict -t0" .. (chip and (" -c " .. shquote(chip)) or "")
  local desc = {}
  for _, lv in ipairs(list) do
    cmd = cmd .. " " .. shquote(lv[1] .. "=" .. tostring(lv[2]))
    desc[#desc + 1] = lv[1] .. "=" .. tostring(lv[2])
  end
  local rc, out = run(cmd)
  if rc ~= 0 then
    return nil, { errmsg = "gpioset " .. (chip and (chip .. " ") or "") .. table.concat(desc, " ") .. ": "
      .. out:gsub("%s+$", ""), exitcode = 2 }
  end
  return true
end

-- names in a directory, sorted; {} if it does not exist
function hal.listdir(path)
  local rc, out = run("ls -1A " .. shquote(path))
  local t = {}
  if rc ~= 0 then return t end
  for l in out:gmatch("[^\n]+") do t[#t + 1] = l end
  return t
end

-- the regular files in a directory and below (symlinks followed), sorted
-- by name, the path relative to the directory (sub/x.img):
-- { { name =, size = bytes }, ... }; {} if it does not exist
function hal.files(path)
  local rc, out = run("(find -L " .. shquote(path) .. " -mindepth 1 -type f"
    .. " -exec stat -L -c '%s %n' {} + 2> /dev/null)")
  local t = {}
  if rc ~= 0 then return t end
  local prefix = path:gsub("/+$", "") .. "/"
  for l in out:gmatch("[^\n]+") do
    local size, p = l:match("^(%d+) (.+)$")
    if size and p:sub(1, #prefix) == prefix then
      t[#t + 1] = { name = p:sub(#prefix + 1), size = tonumber(size) }
    end
  end
  table.sort(t, function(a, b) return a.name < b.name end)
  return t
end

-- runs a command (argv table), returns rc, combined output
function hal.exec(argv)
  local q = {}
  for i, a in ipairs(argv) do q[i] = shquote(a) end
  return run(table.concat(q, " "))
end

-- the shell options of the fragments hal.pipe and hal.spawn run (user,
-- 12/2026): exit on an error, trace (to stderr, part of the output),
-- unset variables are errors, a pipeline fails with any of its commands
-- (busybox ash has pipefail too)
local SET = "set -exu -o pipefail; "

-- runs a pipeline: cmds a list of argv tables, the first one's stdout
-- into the next; returns rc (the first failing one, pipefail), the
-- combined stderr (the set -x trace included) and last stdout
function hal.pipe(cmds)
  local parts = {}
  for i, argv in ipairs(cmds) do
    local q = {}
    for j, a in ipairs(argv) do q[j] = shquote(a) end
    parts[i] = table.concat(q, " ")
  end
  -- a subshell: set -e must not end the shell before run's "echo @rc"
  return run("(" .. SET .. table.concat(parts, " | ") .. ")")
end

-- the sectors written of a block device's sysfs stat file (7th field)
local function stat_written(path)
  local f = path and io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a") or ""
  f:close()
  local n = 0
  for v in s:gmatch("%d+") do
    n = n + 1
    if n == 7 then return tonumber(v) * 512 end
  end
  return nil
end

-- starts a pipeline (as hal.pipe) without waiting for it; opts.input: the
-- first command's stdin (a file), opts.dir: a dir for its files (pid, rc,
-- output), opts.stat: a block device's sysfs stat file. Not an "&" job: a
-- child of io.popen, so Ctrl-C (the process group) stops it too. Returns a
-- handle for spawn_status | nil, err
function hal.spawn(cmds, opts)
  local d = opts.dir
  local ok, err = hal.mkdir_p(d)
  if not ok then return nil, err end
  for _, f in ipairs({ "pid", "rc", "rc.tmp", "out" }) do os.remove(d .. "/" .. f) end
  local parts = {}
  for i, argv in ipairs(cmds) do
    local q = {}
    for j, a in ipairs(argv) do q[j] = shquote(a) end
    parts[i] = table.concat(q, " ")
  end
  -- the first command writes its pid (its stdin position is the progress)
  parts[1] = "sh -c 'set -exu; echo $$ > \"$1\"; shift; exec \"$@\"' sh " .. shquote(d .. "/pid") .. " " .. parts[1]
    .. (opts.input and (" < " .. shquote(opts.input)) or "")
  -- the pipeline in a subshell with SET; its rc written outside of it
  local cmd = "((" .. SET .. table.concat(parts, " | ") .. "); echo $? > " .. shquote(d .. "/rc.tmp")
    .. "; mv " .. shquote(d .. "/rc.tmp") .. " " .. shquote(d .. "/rc") .. ") > " .. shquote(d .. "/out") .. " 2>&1"
  local p = io.popen(cmd, "r")
  if not p then return nil, { errmsg = "cannot start: " .. cmd, exitcode = 2 } end
  return { p = p, dir = d, stat = opts.stat, pos = 0 }
end

-- the state of a spawned pipeline: { pos (bytes the first command read of
-- its input), written (bytes written to the stat's device since boot, nil
-- without), done, rc, out (when done) }
function hal.spawn_status(h)
  local r = {}
  local pid = (hal.read(h.dir .. "/pid") or ""):match("%d+")
  if pid then
    local pos = (hal.read("/proc/" .. pid .. "/fdinfo/0") or ""):match("pos:%s*(%d+)")
    if pos then h.pos = tonumber(pos) end
  end
  r.pos = h.pos
  r.written = stat_written(h.stat)
  local rc = hal.read(h.dir .. "/rc")
  if rc then
    h.p:read("*a")
    h.p:close()
    r.done, r.rc, r.out = true, tonumber(rc:match("%d+")) or 255, hal.read(h.dir .. "/out") or ""
    for _, f in ipairs({ "pid", "rc", "out" }) do os.remove(h.dir .. "/" .. f) end
    os.remove(h.dir)
  end
  return r
end

-- the target of a symlink as it is written, nil if path is none; by
-- luaposix (no fork), else readlink
function hal.readlink(path)
  local ok, unistd = pcall(require, "posix.unistd")
  if ok and unistd.readlink then return (unistd.readlink(path)) end
  local rc, out = run("readlink " .. shquote(path))
  out = out:gsub("%s+$", "")
  if rc ~= 0 or out == "" then return nil end
  return out
end

-- canonical path (symlinks resolved), nil if it does not exist
function hal.realpath(path)
  local rc, out = run("readlink -f " .. shquote(path))
  out = out:gsub("%s+$", "")
  if rc ~= 0 or out == "" then return nil end
  return out
end

function hal.symlink(target, link)
  local rc, out = run("ln -s " .. shquote(target) .. " " .. shquote(link))
  if rc ~= 0 then
    return nil, { errmsg = "ln -s " .. link .. ": " .. out:gsub("%s+$", ""), exitcode = 2 }
  end
  return true
end

--- the switch (net.lua): iproute2 ip and bridge, JSON read by cjson ---

-- ip -j -d link show, bridge -j vlan show (decoded) -> { links = { [name] =
-- { master, kind, up, bond = { mode, hash, lacp_rate, miimon, active } } }, vlans =
-- { [port] = { { vid, pvid, untagged } } } }; ports of the bridge only
function hal.parse_net(links, vlans)
  local r = { links = {}, vlans = {} }
  for _, l in ipairs(links or {}) do
    local li = l.linkinfo or {}
    local x = { master = l.master, kind = li.info_kind, up = l.operstate == "UP" or nil }
    if li.info_kind == "bond" then
      local d = li.info_data or {}
      x.bond = { mode = d.mode, hash = d.xmit_hash_policy, lacp_rate = d.ad_lacp_rate,
        miimon = d.miimon and math.tointeger(d.miimon) or d.miimon, active = d.active_slave }
    end
    if l.ifname then r.links[l.ifname] = x end
  end
  for _, p in ipairs(vlans or {}) do
    local list = {}
    for _, v in ipairs(p.vlans or {}) do
      local pvid, untagged = false, false
      for _, f in ipairs(v.flags or {}) do
        if f == "PVID" then pvid = true elseif f == "Egress Untagged" then untagged = true end
      end
      local a = math.tointeger(v.vlan)
      local b = math.tointeger(v.vlanEnd or v.vlan)
      if a and b then
        for vid = a, b do list[#list + 1] = { vid = vid, pvid = pvid or nil, untagged = untagged or nil } end
      end
    end
    -- the bridge itself (its own VLANs, eg. mgmt's 4094) is no port
    if p.ifname and not (r.links[p.ifname] and r.links[p.ifname].kind == "bridge") then
      r.vlans[p.ifname] = list
    end
  end
  return r
end

function hal.net_show()
  local ok, cjson = pcall(require, "cjson")
  if not ok then return nil, { errmsg = "network: lua5.4-cjson is missing", exitcode = 2 } end
  local rc1, links = run("(ip -j -d link show 2> /dev/null)")
  local rc2, vlans = run("(bridge -j vlan show 2> /dev/null)")
  if rc1 ~= 0 or rc2 ~= 0 then
    return nil, { errmsg = "network: ip/bridge (iproute2) failed: " .. (rc1 ~= 0 and links or vlans):gsub("%s+$", ""),
      exitcode = 2 }
  end
  local ok1, l = pcall(cjson.decode, links)
  local ok2, v = pcall(cjson.decode, vlans ~= "" and vlans or "[]")
  if not ok1 or not ok2 then return nil, { errmsg = "network: unreadable ip/bridge JSON", exitcode = 2 } end
  return hal.parse_net(l, v)
end

-- ip ... | bridge ... (argv): rc, output
function hal.net(argv)
  if argv[1] ~= "ip" and argv[1] ~= "bridge" then return 2, "hal.net: only ip and bridge" end
  return hal.exec(argv)
end

-- marks every fd above 2 of this process close-on-exec: a shell started
-- after it (io.popen) inherits none of them. An API request process holds
-- the client's socket and the listening one: a timer holding them kept
-- the client from its answer until the timer ran (the try could not be
-- confirmed from it) and the port bound after the server ended
local function cloexec_all()
  local okd, dirent = pcall(require, "posix.dirent")
  local okf, fcntl = pcall(require, "posix.fcntl")
  if not okd or not okf or not fcntl.F_SETFD or not fcntl.FD_CLOEXEC then return end
  local ok, names = pcall(dirent.dir, "/proc/self/fd")
  if not ok or type(names) ~= "table" then return end
  for _, n in ipairs(names) do
    local fd = tonumber(n)
    if fd and fd > 2 then
      local fl = fcntl.fcntl(fd, fcntl.F_GETFD)
      if fl then fcntl.fcntl(fd, fcntl.F_SETFD, fl | fcntl.FD_CLOEXEC) end
    end
  end
end
hal.cloexec_all = cloexec_all

-- argv run after delay_s seconds, detached (own session, so neither the
-- caller's exit nor a closed terminal stops it): its pid | nil, err.
-- env: extra variables for argv. Inherits no fd above 2 (cloexec_all)
function hal.spawn_detached(argv, delay_s, env)
  cloexec_all()
  local q = {}
  for i, a in ipairs(argv) do q[i] = shquote(a) end
  local e = {}
  for k, v in pairs(env or {}) do
    if k:match("^[%w_]+$") then e[#e + 1] = k .. "=" .. tostring(v):gsub("[^%w_.:/-]", "") end
  end
  table.sort(e)
  local rc, out = run(string.format("setsid sh -c 'sleep %d; %s exec \"$@\"' sh %s < /dev/null > /dev/null 2>&1 & echo $!",
    math.floor(delay_s), table.concat(e, " "), table.concat(q, " ")))
  local pid = tonumber(out:match("(%d+)%s*$") or "")
  if rc ~= 0 or not pid then
    return nil, { errmsg = "timer: " .. out:gsub("%s+$", ""), exitcode = 2 }
  end
  return pid
end

-- stops a timer of spawn_detached: only if pid still is one waiting with
-- mark in its command line (a pid reused by another process is left alone)
function hal.kill_timer(pid, mark)
  pid = math.floor(pid)
  local cl = hal.read("/proc/" .. pid .. "/cmdline")
  if not cl or not cl:find(tostring(mark), 1, true) then return false end
  run("kill -TERM -- -" .. pid .. " 2> /dev/null || kill -TERM " .. pid)
  return true
end

-- a file or symlink
function hal.remove(path)
  local ok, err = os.remove(path)
  if not ok then return nil, { errmsg = "rm " .. path .. ": " .. tostring(err), exitcode = 2 } end
  return true
end

-- modification time in seconds since the epoch, nil if there is no file
function hal.mtime(path)
  local rc, out = run("stat -c %Y " .. shquote(path) .. " 2> /dev/null")
  if rc ~= 0 then return nil end
  return tonumber(out:match("^%s*(%d+)"))
end

function hal.sleep_ms(ms)
  if ms and ms > 0 then
    os.execute(string.format("sleep %.3f", ms / 1000))
  end
end

-- monotonic milliseconds, 10ms resolution
function hal.now_ms()
  local s = hal.read("/proc/uptime") or "0"
  return math.floor((tonumber(s:match("^(%S+)")) or 0) * 1000 + 0.5)
end

function hal.mkdir_p(dir)
  local rc, out = run("mkdir -p " .. shquote(dir))
  if rc ~= 0 then
    return nil, { errmsg = "mkdir " .. dir .. ": " .. (out:gsub("%s+$", "")), exitcode = 2 }
  end
  return true
end

-- atomic replace: write a temp file next to it, then rename
function hal.write_atomic(path, content)
  local tmp = path .. ".tmp"
  local ok, err = hal.write(tmp, content)
  if not ok then return nil, err end
  local rok, rerr = os.rename(tmp, path)
  if not rok then
    return nil, { errmsg = "rename " .. tmp .. ": " .. tostring(rerr), exitcode = 2 }
  end
  return true
end

return hal

-- vim: ts=2 et sw=2 ft=lua
