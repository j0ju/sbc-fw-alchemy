-- LICENSE: GPL v2, see LICENSE
-- (C) 2026 Joerg Jungermann
--
-- bmcli command table, argument parsing and text output. The commands
-- themselves are in actions.lua (data in, data out), the hardware work in
-- ops.lua.

local CLI = require("bmcli.dispatch")
local actions = require("bmcli.actions")
local board = require("bmcli.board")
local board_common = require("bmcli.board.common").common
local config = require("bmcli.config")
local ops_mod = require("bmcli.ops")
local log = require("bmcli.log")
local syslog = require("bmcli.syslog")
local state = require("bmcli.state")
local net = require("bmcli.net")

local M = {}

local function out(fmt, ...) io.stdout:write(string.format(fmt, ...), "\n") end
-- details only -v asks for, at info
local function info(ctx, fmt, ...)
  if ctx.verbose then ctx.log:info(fmt, ...) end
end

-- "@@@@" stands for the node command: "bmcli node" or, called as Node, "Node"
local USAGE_NODE = [[
  @@@@ [status] [NODES]       the nodes: power, USB routing (v2.4: to the BMC
                              or the USB-A port, the node selected; v2.5: the
                              hub to the BMC or the USB-C port, node 1 to the
                              hub or its USB-A port), per node USB mode and
                              boot pin, the nodes in msd with their USB
                              device (id, strings) and disks (device, the name
                              the node gives it, size, /dev/nodeN link);
                              -v: rail and enable line (v2.5: latch) too
  @@@@ power [status] [NODES]
                              same
  @@@@ power on|off NODES     switch nodes, idempotent, saves the state
  @@@@ power reset [delay S] NODES
                              hard reset by power cycling: rail off, wait S
                              seconds (default 2), on again; a node that is
                              off stays off
  @@@@ power shutdown [timeout S] NODES
                              clean power off of an RK1: press its power
                              button (en), wait until its switch port link
                              drops (at most S seconds, default 60), then off
  @@@@ msd                    same as msd status
  @@@@ msd NODE               same as msd start
  @@@@ msd status [NODES]     same as status
  @@@@ msd start NODES        the node's storage as block devices on the BMC
                              (RK1, CM4, CM5, ORIN): USB to the BMC, boot from USB
                              the storage gadget if it exists (/mmc/TYPE/
                              storage-gadget.usbboot.bin, else in
                              /opt/bmcli/lib/TYPE; TYPE RK1, CM4, CM5), else RK1: usbplug + rockusb,
                              CM4: the legacy msd firmware, CM5: fails;
                              ORIN (Jetson Orin NX/Nano, RCM): l4tboot with
                              /mmc/ORIN/storage-gadget.VARIANT.usbboot/
                              (VARIANT NX16, NX8, NANO8, NANO4 by the RCM
                              USB id), else fails; on a failure the Orin is
                              switched off (it would boot its own OS); waits
                              for all its disks (eMMC, NVMe, SATA), each
                              linked as /dev/nodeN/<name>. v2.4: one node at a time
                              (USB mux), fails if another node is in msd or
                              starting it; v2.5: several nodes (USB hub), one
                              after the other, RK1s without their gadget
                              (usbplug) one at a time (rkdeveloptool); reads
                              and stores the inventory as inventory refresh
                              does (-v shows it)
  @@@@ msd stop NODES         nodes off, USB boot released
  @@@@ boot [sbc SBC] IMG NODES
                              boot a USB boot image from RAM: the node boots
                              from USB (as msd start) and loads
                              /mmc/SBC/IMG.usbboot.bin (else in
                              /opt/bmcli/lib/SBC; bmcli image list kind
                              usbboot), then the node's USB is released
                              (v2.4), the node stays on. SBC: RK1, CM4, CM5,
                              ORIN (only storage-gadget, the ORIN dirs),
                              the node has to present that type, else it is
                              switched off again; without sbc: the type the
                              node presents. IMG: eg. netgrub (U-Boot in RAM:
                              DHCP, TFTP, starts the boot file, a netgrub);
                              storage-gadget too, but without what msd start
                              adds (waiting for the disks, the msd mark;
                              v2.4: its USB released, the disks go). v2.4:
                              one node at a time, fails if another node is
                              in msd; a node in msd is switched off first
  @@@@ flash [-k] image IMAGE dev DEV NODES
                              write IMAGE to the disk DEV of a node in msd
                              (a node not in msd is put into it first, as
                              msd start does), through /dev/nodeN/DEV; then
                              the node is off again (msd stop), with -k
                              (--keep-msd) it stays in msd (DEV: the node's name of
                              the disk, eg. mmcblk0, nvme0n1, sda, as msd and
                              inventory show it). IMAGE: SBC/NAME or NAME of
                              bmcli image list kind img (exact, a NAME of the
                              node's type first); .gz, .xz, .zst, .bz2, .lz4,
                              .lzma are unpacked while written. Fails if the
                              image or, with the node in msd,
                              /dev/nodeN/DEV does not exist, the
                              image is of another type than the node, a
                              partition of the disk is mounted on the BMC.
                              On a terminal (BMCLI_PROGRESS) a progress bar
                              of the image read, bytes written, throughput
                              now and on average, the time left
  @@@@ erase [-k] dev DEV NODES
                              wipe the disk DEV of a node in msd (put into
                              it first, off again after, -k: kept in msd,
                              as flash), through
                              /dev/nodeN/DEV: wipefs -af on each partition,
                              then on the disk, then 16 KiB of zeroes at its
                              start and its end; fails as flash does
  @@@@ usb [status] [NODES]   same as status
  @@@@ usb route bmc NODES    the node's USB to the BMC as USB device (its
                              running OS may offer a gadget), the BMC host;
                              power and boot pin untouched. v2.4: one node
                              (USB mux), refused while another is in msd;
                              v2.5: the hub to the BMC, all nodes move
  @@@@ usb release NODES      v2.4: the node's USB link off (mux off, USB-A
                              port power off), the node stays on; a node in
                              msd keeps running without USB (refused while
                              one of its disks is mounted); v2.5: not
                              available yet
  @@@@ inventory [status] [NODES]
                              the stored inventory, a table: type, RAM, disks
                              of the modules (state, /run/cache/bmcli)
  @@@@ inventory list [NODES] same as inventory status
  @@@@ inventory show NODES   all of a node's stored inventory, one line per
                              key: type, chip, model, revision, RAM, serial,
                              MAC, flash, each disk, time of collection
  @@@@ inventory NODES        same as inventory show
  @@@@ inventory refresh|up NODES
                              collect it: boots each node that is off into
                              msd, reads the module (its storage gadget's
                              USB strings; RK1 without the gadget:
                              rkdeveloptool, no RAM, serial), switches it off
                              again; a node in msd stays there, one on is
                              refused
  @@@@ serial [speed] [status] [NODES]
                              the node consoles on the BMC (/dev/ttyS1..4):
                              the speed stored (default 115200) and the tty
                              as it is now
  @@@@ serial speed set SPEED|default NODES
                              store the console speed of the nodes (state
                              nodeN_serial_speed, kept as part of the
                              inventory) and set their ttys to it, raw, no
                              echo; board sync sets them all (BMC start).
                              SPEED: 300 .. 3000000, the standard rates
  @@@@ vlan [list] [NODES]      the VLANs of the node ports on the switch:
                              PVID (untagged) and tagged VIDs, stored or as
                              the switch has them
  @@@@ vlan add [pvid VID] VIDS NODES
                              add tagged VIDs (10,20-23); pvid VID only on a
                              port without a PVID (else set or del it first)
  @@@@ vlan del|remove|rm [pvid] [VIDS] NODES
                              remove tagged VIDs, pvid: the PVID
  @@@@ vlan set [pvid VID|none] [VIDS|none] NODES
                              replace them (what is not given is kept);
                              applied at once and stored (state
                              nodeN_vlan_pvid, nodeN_vlan_tagged), board
                              sync applies the stored ones. VIDS and NODES:
                              the last words that are node ids are the
                              nodes ('vlan add 3 2': VID 3 on node 2)

  NODES: 1..4, all, lists and ranges like 1,3 or 2-4, several words allowed.
  DATA and NODES go in any order after the action. Names can be abbreviated
  if unique, eg. '@@@@ p of 2' for '@@@@ power off 2'.
  EN column: 1* or 0* = the line reads so, but is not driven (input)
  RAIL column: on* = on by the latch, the regulator does not know it yet
  (v2.5 after a BMC reset; board sync adopts it)]]

local USAGE_BOARD = [[
  board [status]              show board and node state, the known
                              inventory (bmcli alone does this too; help,
                              -h, --help, -: this help)
  board save                  save current state to $BMCLI_STATE
                              (default /var/lib/bmcli/state), the VLANs and
                              the network mode also to the ifupdown-ng files
                              ($BMCLI_IFACES_DIR, default
                              /etc/network/interfaces.d: node1..4, ge0, ge1,
                              bond0, sw0), if writable
  board flush                 copy the cached state ($BMCLI_STATE_CACHE,
                              default /run/cache/bmcli/state) to $BMCLI_STATE
                              if it differs; changes go to the cache and are
                              copied when the two files are 1800 s
                              ($BMCLI_STATE_FLUSH_S) or more apart
  board restore [stagger MS]  apply saved state, falls back to /etc/bmcli/state,
                              no state file: nothing is touched
                              (stagger: wait before each further node switched on,
                              default 1000)
  board sync                  drive the en lines to match the rails, set the
                              front panel LEDs from the actual node state,
                              the node consoles to their speed (node serial),
                              the stored VLANs and network mode
  board network [show]        the uplinks of the switch: bridge mode (ge0,
                              ge1 one by one in sw0) or bond mode (both in
                              bond0, bond0 in sw0), their VLANs, a pending try
  board network set [mode bridge|bond]
          [bond 802.3ad|balance-xor|active-backup]
          [hash layer2+3|layer2] [lacp slow|fast] [try SECONDS]
                              change it: applied at once, reverted after
                              SECONDS (default 120, 10..3600) unless
                              confirmed; only these bond modes and hashes are
                              offloaded to the switch (active-backup: only
                              with a kernel that has tp2_active_backup)
  board network vlan add|del|rm|set [pvid VID|none] [VIDS] PORTS [try SECONDS]
                              the VLANs of the uplinks (PORTS: ge0 ge1 in
                              bridge mode, bond0 in bond mode), rules as node
                              vlan, tried as set
  board network confirm [ID]  keep the tried change (stored in the state)
  board network revert [ID]   undo it now
  board metrics [-y]          what GET /metrics reports (bmcd's names): a
                              table on a terminal, else JSON; -y, --yaml
                              (before or after the command): YAML
  help                        this text]]

local USAGE_IMAGE = [[
  image|img [list] [-v] [sbc SBC] [kind KIND]
                              the images below /mmc/SBC/ (then the image's
                              /opt/bmcli/lib/SBC/), subfolders too: SBC, kind,
                              compressor, size, name in the SBC dir (-v: the
                              path too); SBC: RK1, CM4, CM5, ORIN (default all);
                              KIND: img (NAME.img, a disk image), tar
                              (NAME.tar, a rootfs tarball), usbboot
                              (NAME.usbboot.bin, a USB boot image; one
                              hidden by the same name in /mmc: "shadowed");
                              img and tar also compressed (.img.xz, .tar.gz,
                              .tgz, ...: gzip, xz, zstd, bzip2, lz4, lzma)]]

local USAGE_API = [[
  api start [listen SPEC]... [log stderr|syslog] [loglevel LEVEL] [nosync]
                              board sync (not with nosync), then serve the
                              REST API (JSON, /api/v1/...) until SIGTERM
                              (SIGUSR1: execute itself again, sync
                              included); SPEC: unix:PATH (default
                              unix:$BMCLI_RUN_DIR/api.sock, mode 0600, no
                              login) or ADDR:PORT, [ADDR6]:PORT, :PORT
                              (login: Basic or session via PAM, or a static
                              token; from loopback also the local token,
                              new at every start, in
                              /var/run/bmcli/local-token, root only), with
                              tls: before them HTTPS (TLS 1.3, luasec;
                              api_tls_cert=, api_tls_key=, default
                              /etc/ssl/bmcli/bmcli.pem, key and chain);
                              log: default stderr (syslog: ident
                              bmcli-api); loglevel: default notice (info: a
                              line per request); config: api_listen=,
                              api_log=, api_log_level=, api_tokens_file=,
                              api_local_token= (file or no),
                              api_auth_cmd=, api_cookie_secure= (default
                              yes with a tls: listener),
                              api_max_conn= (16 TCP requests at once),
                              api_max_conn_host= (4 of them from one
                              address, IPv6: one /64),
                              api_max_fail= (10 failed logins per address
                              (IPv6: /64) and minute, then 429 for that
                              minute), api_max_fail_all= (60 of all
                              addresses per minute, then an address
                              with one of them gets 429),
                              api_www= (/opt/bmcli/www: /gui/, /docs/,
                              no login; / leads to /gui/)]]

local USAGE_CLIENT = [[
When an API server answers on $BMCLI_RUN_DIR/api.sock (bmcli api start,
BMC_API=yes), the node and board status commands go through it (it runs
one switch at a time); board save, flush, restore and sync stay local.
What the server reported is marked "api: " (eg. "W: api: state not
flushed to ..."); -v names the route first ("hal linux, board v2_4 (...),
through the API unix:..."). -L, --local (or BMCLI_LOCAL=1): never through
the API. A socket nobody answers on: a warning, then local.]]

local USAGE_ENV = [[
Environment: BMCLI_BOARD=v2_4|v2_5 (override detection), BMCLI_AUTOSAVE=0,
             BMCLI_STATE, BMCLI_STATE_CACHE, BMCLI_STATE_FLUSH_S,
             BMCLI_STATE_DEFAULT, BMCLI_HAL=linux|mock,
             BMCLI_CONF (default /etc/bmcli/bmcli.conf: hal=, board=;
             the environment wins),
             BMCLI_RK_LOADER, BMCLI_RPIBOOT_DIR (msd boot files),
             BMCLI_CM4_MSG64 (CM4 storage gadget file, "" = legacy msd),
             BMCLI_CM5_MSG64 (CM5 storage gadget file),
             BMCLI_ORIN_GADGET (ORIN storage gadget dir, its rcmbootcmd.txt),
             BMCLI_RUN_DIR (default /run/bmcli; the board lock is
             its file "lock": one switching command at a time),
             BMCLI_LOCK_WAIT=S (wait up to S seconds for the lock;
             default 0: refused at once, "busy"),
             BMCLI_PROGRESS=1|0 (what bmcli is doing on stderr: "N: ..."
             the changes, "power:", "usb:", "usbboot:", "I: ..." the
             waits; default: on if stdout is a terminal),
             BMCLI_LOG_LEVEL=emerg|alert|crit|err|warning|notice|info|debug
             (stderr; default warning, info with progress or -v),
             BMCLI_SYSLOG=yes|no (the changes, warnings and errors to
             syslog; default yes with the linux hal), BMCLI_SYSLOG_SOCKET
             (default /dev/log), BMCLI_SYSLOG_FACILITY=FACILITY[.LEVEL]
             (default local0.notice); in the config file: log_level=,
             syslog=, syslog_socket=, syslog_facility=]]

local OPTIONS = "[-n|--dry-run] [-v|--verbose] [-t|--timing] [-L|--local] [-k|--keep-msd] [-y|--yaml]"

-- multicall: called by this name, bmcli works on that subtree only
M.MULTICALL = { Node = "node" }

local function usage(prog)
  local sub = M.MULTICALL[prog]
  if sub == "node" then
    return string.format("Usage: %s %s CLASS ACTION [DATA|NODES]\n\n%s\n\n%s",
      prog, OPTIONS, (USAGE_NODE:gsub("@@@@", prog)), USAGE_ENV)
  end
  return string.format("Usage: bmcli %s OBJECT [CLASS] [ACTION] [DATA|NODES]\n\n%s\n\n%s\n\n%s\n\n%s\n\n%s\n\n%s",
    OPTIONS, (USAGE_NODE:gsub("@@@@", "node")), USAGE_BOARD, USAGE_IMAGE, USAGE_API, USAGE_CLIENT, USAGE_ENV)
end

local function err(msg, code) return nil, { errmsg = msg, exitcode = code or 1 } end

-- "2", "1,3", "2-4", "all" -> appends to ctx.nodes; true if it was an id
local function parse_ids(tok, ctx, max)
  if tok == "all" then
    ctx.nodes = ctx.nodes or {}
    for n = 1, max do ctx.nodes[#ctx.nodes + 1] = n end
    return true
  end
  if not tok:find("^%d[%d,%-]*$") then return false end
  ctx.nodes = ctx.nodes or {}
  for part in tok:gmatch("[^,]+") do
    local a, b = part:match("^(%d+)%-(%d+)$")
    a, b = tonumber(a or part), tonumber(b or a or part)
    if not a or not b or a < 1 or b > max or a > b then
      return nil, { errmsg = string.format("invalid node '%s', expected 1..%d", part, max), exitcode = 1 }
    end
    for n = a, b do ctx.nodes[#ctx.nodes + 1] = n end
  end
  return true
end

local function fmt(v) if v == nil then return "-" end return tostring(v) end

local function human(bytes)
  if not bytes then return "?" end
  return ops_mod.disk_size(bytes, " ")
end

-- the request of an action: the nodes given, plus its options
local function request(ctx, t)
  t = t or {}
  t.nodes = ctx.nodes
  return t
end

-- an action's (result, err) to the CLI's (true | nil, err): the result is
-- rendered already
local function done(_, e)
  if e then return nil, e end
  return true
end

--- renderers: results of actions.lua as text ---

local function print_power(ctx, r)
  -- a block per node: the state (and the one before, if it changed),
  -- whether it changed; -v: what was done, -t: how long it took
  out("node%d:", r.node)
  if r.changed then
    out("  STATE: %s # < %s", r.after, r.before)
  else
    out("  STATE: %s", r.after)
  end
  out("  CHANGED: %s", r.changed and "YES" or "NO")
  if ctx.verbose and r.changed and #(r.actions or {}) > 0 then out("  ACTIONS: %s", table.concat(r.actions, ", ")) end
  if ctx.timing then out("  TIME: %dms", r.ms or 0) end
end

-- "api: " before what the server reported (through the API: its state,
-- its node errors), "" for a local run
local function srv(ctx) return ctx.via_api and "api: " or "" end

-- what after_change saved (actions.lua): warnings, -v details
local function print_saved(ctx, s)
  if not s then return end
  local m = srv(ctx)
  if s.error then
    ctx.log:warning("%sstate not saved: %s", m, s.error.errmsg or "?")
    return
  end
  if s.changed then info(ctx, "%sstate saved to %s", m, s.cache) end
  if s.flush_error then
    -- the cache has it, the copy to the persistent file failed
    ctx.log:warning("%sstate not flushed to %s: %s", m, s.path or "?", s.flush_error.errmsg or "?")
  elseif s.flushed then
    info(ctx, "%sstate flushed to %s", m, s.path)
  elseif s.why and s.why ~= "unchanged" then
    info(ctx, "%sstate not flushed to %s: %s", m, s.path, s.why)
  end
end

-- one node of a switch, as it is done
local function print_switched(ctx)
  return function(item)
    if item.error then
      ctx.log:err("%s%s", srv(ctx), item.error.errmsg)
      return
    end
    if item.forced then ctx.log:warning("node%s: did not go off in time, power cut", item.node) end
    print_power(ctx, item)
  end
end

-- the stored inventory, one line per disk: the first with all columns, the
-- next ones "-" but the node and the disk, its columns DISK, KIND, SIZE;
-- all keys: inventory show

-- the disks of an inventory: { { name, kind, size } }, "-" for a part not
-- known. A disk is "name:size[:kind]" in the state
local function inv_disks(x)
  local disks = {}
  for d in (x.disks or ""):gmatch("[^,]+") do
    local name, size, kind = d:match("^([^:]*):?([^:]*):?([^:]*)")
    disks[#disks + 1] = { name, kind ~= "" and kind or "-", size ~= "" and size or "-" }
  end
  return disks
end

local function print_inventory(list, inv)
  local function row(node, typ, ram, disk, kind, size, collected)
    out("%-5s %-6s %-6s %-9s %-4s %-9s %s", node, typ, ram, disk, kind, size, collected)
  end
  row("NODE", "TYPE", "RAM", "DISK", "KIND", "SIZE", "COLLECTED")
  for _, n in ipairs(list) do
    local x = inv[n] or {}
    local disks = inv_disks(x)
    local d1 = disks[1] or { "-", "-", "-" }
    row("node" .. n, fmt(x.type), fmt(x.ram), d1[1], d1[2], d1[3], fmt(x.inventory))
    for k = 2, #disks do
      row("node" .. n, "-", "-", disks[k][1], disks[k][2], disks[k][3], "-")
    end
  end
end

-- the status of the nodes (actions.status): the USB routing, per node
-- power, USB mode and boot pin, the USB boot device of the node in msd,
-- then its USB device and disks (storage gadgets: one per block device);
-- verbose: rail, enable line (and latch) too; then the stored inventory
-- of the nodes that have one, after a blank line
local function print_status(ctx, res)
  local st, list = res.status, res.nodes
  local r = st.usb
  local v = ctx.verbose
  local latch = st.latch ~= nil
  local PORTS = { bmc = "the BMC", ["usb-a"] = "the USB-A port", ["usb-c"] = "the USB-C port" }
  if not r then
    out("USB: routing not known on %s", ctx.ops.p.model)
    r = { nodes = {} }
  elseif r.hub ~= nil or r.node1 then
    -- v2.5: the hub with all nodes, node 1 maybe on its own USB-A port
    -- the hub enumerates only while it is routed to the BMC
    out("USB: hub%s to %s%s", r.hub and (" " .. r.hub) or (r.to == "bmc" and " (not found)" or ""),
      PORTS[r.to] or r.to, r.node1 and (", node 1 on " .. (r.node1 == "hub" and "the hub" or "its USB-A port")) or "")
  else
    out("USB: to %s, %s (USB-A port power %s)", PORTS[r.to] or r.to,
      r.node and ("node" .. r.node .. " selected") or "no node selected", fmt(r.port_power))
  end
  out("")
  local function usbmode(x) if x == 1 then return "device" elseif x == 0 then return "host" end return "-" end
  local function row(n, power, rail, en, lt, usb, boot, baud, pvid, vlans, msd)
    local mid = v and string.format("%-5s %-3s %s", rail, en, latch and string.format("%-5s ", lt) or "") or ""
    return string.format("%-5s %-8s %s%-6s %-4s %-7s %-4s %-9s %s", n, power, mid, usb, boot, baud, pvid, vlans, msd)
  end
  local all = st.msd or {}
  local serial = res.serial or {}
  local vl = res.vlan or {}
  out("%s", (row("NODE", "POWER", "RAIL", "EN", "LATCH", "USB", "BOOT", "BAUD", "PVID", "VLANS", "MSD"):gsub("%s+$", "")))
  for _, n in ipairs(list) do
    local s = st.nodes[n]
    local u = r.nodes[n] or {}
    local m = all[n]
    local note = "-"
    if m then
      note = string.format("%s %s, %d disk%s", m.driver, fmt(m.id), #m.disks, #m.disks == 1 and "" or "s")
    elseif r.node == n and r.to == "bmc" then
      note = "routed, no USB boot device"
    end
    if s.mismatch then note = note .. "  ! " .. s.mismatch end
    -- the VLANs as the switch has them, a note when not as stored
    local x, pvid, vlans = vl[n], "-", "-"
    if x and x.live then
      pvid = x.live.pvid and tostring(x.live.pvid) or "none"
      vlans = #x.live.tagged > 0 and net.format_vids(x.live.tagged) or "-"
      if x.differs then note = note .. "  ! vlan not as set ('board sync' sets it)" end
    end
    local en = fmt(s.en) .. ((s.en ~= nil and not s.en_driven) and "*" or "")
    local rail = fmt(s.rail) .. (s.inherited and "*" or "")
    out("%s", row("node" .. n, s.power, rail, en, fmt(s.latch), usbmode(u.device), fmt(u.boot),
      fmt(serial[n] and serial[n].baud), pvid, vlans, note))
    if s.en_err and v then ctx.log:warning("node%s: %s", n, s.en_err) end
  end
  if v then
    info(ctx, "board %s, hal %s, power LED %s", st.board, ctx.ops.hal.name, fmt(st.power_led and st.power_led:gsub("%s+$", "")))
    if st.latch then info(ctx, "latch shadow %s valid %s", st.latch.shadow, st.latch.valid) end
  end
  for _, n in ipairs(list) do
    local m = all[n]
    if m then
      out("")
      local us = m.usb or {}
      out("node%d: USB %s, %s / %s%s%s", m.node, fmt(m.id), us.manufacturer or "?", us.product or "?",
        us.serial and (", serial " .. us.serial) or "", us.configuration and (", config " .. us.configuration) or "")
      if #m.disks == 0 then
        out("node%d: no disk yet", m.node)
      else
        out("%-5s %-9s %-10s %-4s %-10s %-10s %-20s %s", "NODE", "DEV", "NAME", "BUS", "SIZE", "USB ID", "LINK", "MODEL")
        for _, d in ipairs(m.disks) do
          out("%-5s %-9s %-10s %-4s %-10s %-10s %-20s %s", "node" .. m.node, d.dev, fmt(d.node_name),
            fmt(d.bus), human(d.size), d.id, fmt(d.link), fmt(d.model))
        end
      end
    end
  end
  if res.inventory then
    local known = {}
    for _, n in ipairs(list) do
      if res.inventory[n] then known[#known + 1] = n end
    end
    if #known > 0 then
      out("")
      print_inventory(known, res.inventory)
    end
  end
end

--- command table ---

-- NODES and DATA after an action: node ids, and the words of "spec":
-- spec.values (a word followed by seconds, stored as <word>_ms), spec.flags
-- returns opts | nil, err
local function parse_args(argv, i, ctx, spec)
  spec = spec or {}
  local words, opts = {}, {}
  for _, w in ipairs(spec.values or {}) do words[#words + 1] = w end
  for _, w in ipairs(spec.flags or {}) do words[#words + 1] = w end
  while argv[i] do
    local ok, e = parse_ids(argv[i], ctx, ctx.ops.p.nodes)
    if e then return nil, e end
    if not ok then
      local w, me = CLI.match(words, argv[i])
      if me then return nil, me end
      if not w then
        -- a word of the same table: another action, or DATA of another one
        local t, act = spec.table, spec.action
        if t then
          local other = CLI.match(CLI.keys(t), argv[i], t.PRIORITY)
          if other and other ~= act and type(t[other]) == "function" then
            return err("both " .. act .. " and " .. other .. " given")
          end
          for a2, ws2 in pairs(t.ARGS or {}) do
            local d = CLI.match(ws2, argv[i])
            if d and a2 ~= act then return err(d .. " only goes with " .. a2) end
          end
        end
        local expected = #words > 0 and (table.concat(words, ", ") .. " or nodes") or "nodes"
        return err("unexpected '" .. argv[i] .. "', expected " .. expected)
      end
      local is_value = false
      for _, v in ipairs(spec.values or {}) do is_value = is_value or v == w end
      if is_value then
        local sec = tonumber(argv[i + 1] or "")
        if not sec or sec < 0 then return err(w .. ": expected seconds") end
        opts[w .. "_ms"] = math.floor(sec * 1000)
        i = i + 1
      else
        opts[w] = true
      end
    end
    i = i + 1
  end
  return opts
end

local function show_status(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  print_status(ctx, ctx.actions.status(ctx, request(ctx)))
  return true
end

local power = {
  -- only status: an ambiguous abbreviation must never pick a switch
  PRIORITY = { "status" },
  -- completion: DATA words per action, the ones taking a value, NODES
  ARGS = { reset = { "delay" }, shutdown = { "timeout" } },
  VALUES = { delay = true, timeout = true },
  NODES = true,
}
power.status = show_status
power.DEFAULT = show_status

-- on, off, reset (delay S), shutdown (timeout S)
local function power_action(want, values)
  return function(argv, i, ctx)
    local opts, e = parse_args(argv, i, ctx, { values = values, table = power, action = want })
    if not opts then return nil, e end
    local res, ae = ctx.actions.power(ctx, request(ctx, { action = want, delay_ms = opts.delay_ms,
      timeout_ms = opts.timeout_ms }), print_switched(ctx))
    if res then print_saved(ctx, res.saved) end
    return done(res, ae)
  end
end
power.on = power_action("on")
power.off = power_action("off")
power.reset = power_action("reset", { "delay" })
power.shutdown = power_action("shutdown", { "timeout" })

local msd = {
  PRIORITY = { "status" },
  ARGS = {},
  VALUES = {},
  NODES = true,
  -- completion: node ids right after "msd" (msd NODE starts it)
  DEFAULT_NODES = true,
}
msd.status = show_status

local function disk_list(disks)
  local t = {}
  for _, d in ipairs(disks or {}) do
    t[#t + 1] = string.format("%s %s %s", d.dev, d.node_name or "?", human(d.size))
  end
  return #t > 0 and table.concat(t, ", ") or "no disk"
end

-- an inventory in one line: type, chip, RAM, serial, MAC, disks
local function inv_line(n, inv)
  return string.format("node%d: %s%s%s%s%s, disks %s", n, inv.type or "unknown",
    inv.chip and (" " .. inv.chip) or "", inv.ram and (", RAM " .. inv.ram) or "",
    inv.serial and (", serial " .. inv.serial) or "", inv.mac and (", MAC " .. inv.mac) or "",
    inv.disks ~= "" and inv.disks or "-")
end

local function msd_start(ctx)
  return done(ctx.actions.msd_start(ctx, request(ctx), function(r)
    if r.dry then
      out("node%d: msd (dry run)", r.node)
    else
      local line = string.format("node%d: msd %s%s (%s)", r.node, r.already and "already, " or "", disk_list(r.disks), r.driver)
      if ctx.timing then line = line .. string.format(" %dms", r.ms or 0) end
      out("%s", line)
    end
    info(ctx, "node%d: %s", r.node, table.concat(r.actions, ", "))
    -- the inventory it stored
    local inv = r.inventory
    if inv then
      info(ctx, "inventory %s", inv_line(r.node, inv))
      if inv.warning then ctx.log:warning("%snode%s: %s", srv(ctx), r.node, inv.warning) end
    end
    if r.inventory_flush_error then
      ctx.log:warning("%sstate not flushed: %s", srv(ctx), r.inventory_flush_error.errmsg or "?")
    end
  end))
end

function msd.start(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = msd, action = "start" })
  if not opts then return nil, e end
  return msd_start(ctx)
end

-- "msd": status; "msd NODE": start
function msd.DEFAULT(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = msd, action = "start" })
  if not opts then return nil, e end
  if ctx.nodes and #ctx.nodes > 0 then return msd_start(ctx) end
  local res = ctx.actions.status(ctx, request(ctx))
  res.inventory = nil
  print_status(ctx, res)
  return true
end

function msd.stop(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = msd, action = "stop" })
  if not opts then return nil, e end
  return done(ctx.actions.msd_stop(ctx, request(ctx), function(r)
    out("node%d: msd stopped%s", r.node, #r.actions > 0 and (" (" .. table.concat(r.actions, ", ") .. ")") or "")
  end))
end

-- boot [sbc SBC] IMG NODES: any USB boot image (<dir>/<SBC>/IMG.usbboot.bin); SBC: that type's image, the node has to
-- present it; else the type the node presents. IMG: a name of the images
-- there (also with .usbboot.bin, abbreviated if unique), else as given
local BOOT_SBC = { "sbc" }

-- the nodes given, each once, sorted
local function nodes_given(ctx)
  local seen, list = {}, {}
  for _, n in ipairs(ctx.nodes or {}) do
    if not seen[n] then seen[n] = true; list[#list + 1] = n end
  end
  table.sort(list)
  return list
end

-- the image word: as given, without .usbboot.bin; an exact name of the
-- images there wins, then a unique abbreviation; returns name | nil, err
local function boot_image_name(ctx, word, sbc)
  word = word:gsub("%.usbboot%.bin$", "")
  local names = ops_mod.usbboot_names(ctx.ops.hal, ctx.ops.p, sbc)
  local name, me = CLI.match(names, word)
  if me then return nil, me end
  return name or word
end

local function boot(argv, i, ctx)
  local sbc, word
  while argv[i] do
    local ok, e = parse_ids(argv[i], ctx, ctx.ops.p.nodes)
    if e then return nil, e end
    if not ok then
      local names = ops_mod.usbboot_names(ctx.ops.hal, ctx.ops.p, nil)
      local is_name = false
      for _, nm in ipairs(names) do is_name = is_name or nm == argv[i] end
      if not is_name and CLI.match(BOOT_SBC, argv[i]) then
        local v = argv[i + 1]
        local val, ve = CLI.match(ctx.ops.p.image_types, (v or ""):upper())
        if ve then return nil, ve end
        if not val then
          return err(string.format("sbc: expected %s%s", table.concat(ctx.ops.p.image_types, ", "),
            v and (", got '" .. v .. "'") or ""))
        end
        if sbc and sbc ~= val then return err("sbc given twice") end
        sbc = val
        i = i + 1
      elseif word then
        return err(string.format("boot: two images given, '%s' and '%s'", word, argv[i]))
      else
        word = argv[i]
      end
    end
    i = i + 1
  end
  if not word then
    local names = ops_mod.usbboot_names(ctx.ops.hal, ctx.ops.p, sbc)
    return err(string.format("boot: give the image (%s) and the nodes",
      #names > 0 and table.concat(names, ", ") or "none in " .. table.concat(ctx.ops.p.gadget_dirs, ", ")))
  end
  local name, ne = boot_image_name(ctx, word, sbc)
  if not name then return nil, ne end
  local u = ctx.ops.p.usb
  local list = nodes_given(ctx)
  if #list == 0 then return nil, { errmsg = "boot " .. name .. ": give the nodes", exitcode = 1 } end
  if u and (u.msd_max or 1) == 1 and #list > 1 then
    return nil, { errmsg = string.format("boot %s: %s routes one node at a time to the BMC (USB mux), "
      .. "give one node", name, ctx.ops.p.model), exitcode = 1 }
  end
  for _, n in ipairs(list) do
    local r, be = ctx.ops:boot(n, name, sbc)
    if not r then
      if not ctx.dry then ctx.ops:sync() end
      return nil, be
    end
    if ctx.dry then
      out("node%d: boot %s (dry run)", n, name)
    else
      local line = string.format("node%d: %s booted (%s, %s)", n, name, r.type or "?", r.driver or "?")
      if ctx.timing then line = line .. string.format(" %dms", r.ms or 0) end
      out("%s", line)
    end
    info(ctx, "node%d: %s", n, table.concat(r.actions, ", "))
  end
  if not ctx.dry then
    local synced, se = ctx.ops:sync()
    if not synced then return nil, se end
  end
  return true
end

-- flash image IMAGE dev DEV NODES, erase dev DEV NODES: the DATA words
-- (abbreviations allowed) each with its value, in any order with the
-- nodes; returns { image =, dev = } | nil, err
local DISK_WORDS = { flash = { "image", "dev" }, erase = { "dev" } }
local function disk_args(argv, i, ctx, action)
  local words, v = DISK_WORDS[action], { keep = ctx.keep_msd }
  while argv[i] do
    local ok, e
    if argv[i] == "-k" or argv[i] == "--keep-msd" then
      v.keep, ok = true, true
    else
      ok, e = parse_ids(argv[i], ctx, ctx.ops.p.nodes)
      if e then return nil, e end
    end
    if not ok then
      local w, me = CLI.match(words, argv[i])
      if me then return nil, me end
      if not w then
        return err(string.format("%s: unexpected '%s', expected %s, -k or nodes", action, argv[i],
          table.concat(words, ", ")))
      end
      if argv[i + 1] == nil then return err(string.format("%s: %s needs a value", action, w)) end
      if v[w] and v[w] ~= argv[i + 1] then return err(string.format("%s: %s given twice", action, w)) end
      v[w] = argv[i + 1]
      i = i + 1
    end
    i = i + 1
  end
  for _, w in ipairs(words) do
    if not v[w] then
      return err(string.format("%s: give %s (%s)", action, w,
        action == "flash" and "flash [-k] image IMAGE dev DEV NODES" or "erase [-k] dev DEV NODES"))
    end
  end
  return v
end

-- bytes as MiB below 1 GiB, else GiB (base 1024, as the disk sizes)
local function mb_gb(b)
  if not b then return "?" end
  if b < 2 ^ 30 then return string.format("%.1f MiB", b / 2 ^ 20) end
  return string.format("%.2f GiB", b / 2 ^ 30)
end

local function rate(b)
  if not b then return "-" end
  return string.format("%.1f MiB/s", b / 2 ^ 20)
end

local function mmss(s)
  if not s then return "-" end
  if s >= 3600 then return string.format("%d:%02d:%02d", s // 3600, s % 3600 // 60, s % 60) end
  return string.format("%d:%02d", s // 60, s % 60)
end

-- flash progress on a terminal (as the other progress: stdout a tty, or
-- BMCLI_PROGRESS=1; 0 never): one line, rewritten every second, a bar of
-- the image read, the bytes written to the disk, the throughput now (the
-- last seconds) and on average, the time left; nil if not shown
local function flash_progress()
  local want = os.getenv("BMCLI_PROGRESS")
  if want == "0" or (want ~= "1" and not os.execute("test -t 1")) then return nil end
  local W = 24
  return function(p)
    local bar
    if p.percent then
      local full = math.floor(p.percent * W / 100 + 0.5)
      bar = string.format("[%s%s] %3d%%", string.rep("#", full), string.rep("-", W - full), math.floor(p.percent))
    else
      bar = string.format("[%s]  ?%%", string.rep("?", W))
    end
    local line = string.format("node%d %s %s written, %s now, %s avg, %s %s", p.node, bar,
      mb_gb(p.written or p.pos), rate(p.rate), rate(p.avg), p.done and "took" or "ETA",
      p.done and mmss(p.elapsed_ms // 1000) or mmss(p.eta_s))
    io.stdout:write("\r", line, "\27[K", p.done and "\n" or "")
    io.stdout:flush()
  end
end

-- what happened to the node around flash/erase
local function msd_note(r)
  if r.msd_stopped then return " (node off again)" end
  if r.msd_started then return " (put into msd, kept)" end
  return " (kept in msd)"
end

local function flash(argv, i, ctx)
  local v, e = disk_args(argv, i, ctx, "flash")
  if not v then return nil, e end
  if not ctx.dry then ctx.progress = flash_progress() end
  return done(ctx.actions.flash(ctx, request(ctx, { image = v.image, dev = v.dev, keep_msd = v.keep }), function(r)
    local line = string.format("node%d: %s written to %s%s%s", r.node, r.image, r.link, msd_note(r),
      r.dry and " (dry run)" or "")
    if ctx.timing then line = line .. string.format(" %dms", r.ms or 0) end
    out("%s", line)
    info(ctx, "node%d: %s (%s)", r.node, r.path, r.comp ~= "" and r.comp or "uncompressed")
    if r.warning then ctx.log:warning("node%d: %s", r.node, r.warning) end
  end))
end

local function erase(argv, i, ctx)
  local v, e = disk_args(argv, i, ctx, "erase")
  if not v then return nil, e end
  return done(ctx.actions.erase(ctx, request(ctx, { dev = v.dev, keep_msd = v.keep }), function(r)
    local np = #(r.partitions or {})
    local line = string.format("node%d: %s erased (wipefs: %s%s, %d KiB zeroed at start and end)%s%s", r.node,
      r.link, np > 0 and string.format("%d partition%s and ", np, np == 1 and "" or "s") or "", "the disk",
      r.bytes // 1024, msd_note(r), r.dry and " (dry run)" or "")
    if ctx.timing then line = line .. string.format(" %dms", r.ms or 0) end
    out("%s", line)
    if r.warning then ctx.log:warning("node%d: %s", r.node, r.warning) end
  end))
end

local usb = {
  PRIORITY = { "status" },
  ARGS = { route = { "bmc" } },
  VALUES = {},
  NODES = true,
}
usb.status = show_status
usb.DEFAULT = show_status

function usb.route(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { flags = { "bmc" }, table = usb, action = "route" })
  if not opts then return nil, e end
  return done(ctx.actions.usb_route(ctx, request(ctx, { target = opts.bmc and "bmc" or nil }), function(r)
    local what = r.hub and " (the hub: nodes 1-4)" or ""
    local line
    if not r.changed then
      line = string.format("node%d: usb to bmc%s (unchanged)", r.node, what)
    else
      line = string.format("node%d: usb to bmc%s (%s)", r.node, what, table.concat(r.actions, ", "))
    end
    out("%s%s", line, r.dry and " (dry run)" or "")
  end))
end

function usb.release(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = usb, action = "release" })
  if not opts then return nil, e end
  return done(ctx.actions.usb_release(ctx, request(ctx), function(r)
    local line
    if r.changed then
      line = string.format("node%d: usb released (%s)", r.node, table.concat(r.actions, ", "))
    elseif r.other then
      line = string.format("node%d: not routed, node%d is (unchanged)", r.node, r.other)
    else
      line = string.format("node%d: not routed (unchanged)", r.node)
    end
    out("%s%s", line, r.dry and " (dry run)" or "")
  end))
end

local inventory = {
  -- "s" is status, never show
  PRIORITY = { "status" },
  ARGS = {},
  VALUES = {},
  NODES = true,
  DEFAULT_NODES = true,
}

local function inventory_status(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  local res = ctx.actions.inventory_list(ctx, request(ctx))
  print_inventory(res.nodes, res.inventory)
  return true
end
inventory.status = inventory_status
inventory.list = inventory_status

-- the order of "inventory show", every disk on a line; the key "inventory"
-- (the time of collection) goes into the headline
local SHOW_KEYS = { "type", "chip", "model", "revision", "ram", "serial", "mac", "flash", "serial_speed", "disks" }

-- all of a node's stored inventory: "nodeN:" and the time of collection,
-- then one key per line,
-- indented; several nodes one block each, a blank line between them
function inventory.show(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  local res, ae = ctx.actions.inventory_show(ctx, request(ctx))
  if not res then return nil, ae end
  local shown = 0
  for _, n in ipairs(res.nodes) do
    local x = res.inventory[n]
    if x then
      if shown > 0 then out("") end
      shown = shown + 1
      local function row(k, v) out("    %-10s %s", k:upper(), v) end
      -- the time of collection after the node, aligned to the DATA column
      local head = string.format("node%d:", n)
      if x.inventory then head = string.format("%-15s# -- updated last: %s --", head, x.inventory) end
      out("%s", head)
      for _, k in ipairs(SHOW_KEYS) do
        if k == "disks" then
          local disks = inv_disks(x)
          if #disks == 0 then row("disk", "-") end
          -- shortest name first (same length: as stored); name (at least 8
          -- wide), size right aligned to the node's widest, kind
          for k, d in ipairs(disks) do d.k = k end
          table.sort(disks, function(a, b)
            if #a[1] ~= #b[1] then return #a[1] < #b[1] end
            return a.k < b.k
          end)
          local nw, w = 8, 0
          for _, d in ipairs(disks) do nw, w = math.max(nw, #d[1]), math.max(w, #d[3]) end
          for _, d in ipairs(disks) do row("disk", string.format("%-" .. nw .. "s %" .. w .. "s %s", d[1], d[3], d[2])) end
        elseif k == "serial_speed" then
          -- the console speed (node serial speed set), shown as BAUD
          local c = ctx.ops.p.console
          row("baud", x[k] or (c and (c.baud .. " (default)")) or "-")
        else
          row(k, fmt(x[k]))
        end
      end
    end
  end
  for _, n in ipairs(res.missing) do
    ctx.log:warning("node%d: no inventory stored ('inventory refresh %d' collects it)", n, n)
  end
  return done(res, ae)
end

-- "inventory": status; "inventory NODES": show
function inventory.DEFAULT(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  if not ctx.nodes or #ctx.nodes == 0 then return inventory_status({}, 1, ctx) end
  return inventory.show({}, 1, ctx)
end

-- "inventory refresh|up NODES": collect, node by node
function inventory.refresh(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx, { table = inventory, action = "refresh" })
  if not opts then return nil, e end
  return done(ctx.actions.inventory_refresh(ctx, request(ctx), function(item)
    local n, inv = item.node, item.inventory
    if inv then
      out("%s", inv_line(n, inv))
      if inv.model or inv.flash then info(ctx, "node%d: %s", n, inv.model or inv.flash) end
      if inv.warning then ctx.log:warning("%snode%s: %s", srv(ctx), n, inv.warning) end
      if item.flush_error then
        ctx.log:warning("%sstate not flushed: %s", srv(ctx), item.flush_error.errmsg or "?")
      end
    else
      ctx.log:err("%s%s", srv(ctx), item.error.errmsg)
      if item.forgot then
        ctx.log:warning("%snode%s: stale %s removed from the state", srv(ctx), n, item.forgot)
      end
    end
  end))
end
inventory.up = inventory.refresh

-- "node serial [speed] [NODES]": the console speed of the nodes, stored and
-- as the tty is now; "node serial speed set SPEED NODES": store and apply
local speed = {
  PRIORITY = { "status" },
  ARGS = {},
  VALUES = {},
  NODES = true,
  DEFAULT_NODES = true,
}

local function serial_show(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  local res = ctx.actions.serial_speed(ctx, request(ctx))
  out("%-5s %-10s %-7s %-7s %s", "NODE", "TTY", "BAUD", "SOURCE", "TTY NOW")
  for _, x in ipairs(res.nodes) do
    local now
    if x.missing then
      now = "missing"
    elseif x.error then
      now = "? " .. (x.error.errmsg or "")
    else
      now = string.format("%s%s", fmt(x.actual), x.raw and " raw" or " cooked")
      if x.actual ~= x.baud or not x.raw then now = now .. "  ! not as set ('board sync' sets it)" end
    end
    out("%-5s %-10s %-7s %-7s %s", "node" .. x.node, x.tty, fmt(x.baud), x.set and "set" or "default", now)
  end
  return true
end
speed.status = serial_show
speed.DEFAULT = serial_show

-- the speed: a word that is a rate of BAUD_RATES or "default" (never a
-- node id: the lowest rate is 300), anywhere after set
function speed.set(argv, i, ctx)
  local rest, value = {}, nil
  for j = i, #argv do
    local w = argv[j]
    if value == nil and (w == "default" or (tonumber(w) and tonumber(w) > ctx.ops.p.nodes)) then
      value = w
    else
      rest[#rest + 1] = w
    end
  end
  local opts, e = parse_args(rest, 1, ctx, { table = speed, action = "set" })
  if not opts then return nil, e end
  local res, ae = ctx.actions.serial_speed_set(ctx, request(ctx, { speed = value }), function(x)
    if x.error then
      ctx.log:err("%snode%d: %s", srv(ctx), x.node, x.error.errmsg or "?")
      return
    end
    local what = x.set and tostring(x.baud) or (x.baud .. " (default)")
    local did = {}
    if x.stored then did[#did + 1] = "was " .. tostring(x.previous) end
    if x.applied then did[#did + 1] = x.tty .. " set" end
    if x.missing then did[#did + 1] = "no " .. x.tty end
    out("node%d: serial speed %s%s%s", x.node, what, #did > 0 and (" (" .. table.concat(did, ", ") .. ")") or "",
      x.changed and "" or " (unchanged)")
  end)
  if res then print_saved(ctx, res.saved) end
  return done(res, ae)
end

-- speeds offered after set, until one is given
speed.COMPLETE = {
  set = function(ws, i)
    for j = i, #ws do
      if ws[j] == "default" or (tonumber(ws[j]) and tonumber(ws[j]) > 4) then return {} end
    end
    local c = { "default" }
    for _, r in ipairs(ops_mod.BAUD_RATES) do c[#c + 1] = tostring(r) end
    return c
  end,
}

local serial = {
  PRIORITY = { "status", "speed" },
  NODES = true,
  DEFAULT_NODES = true,
  speed = speed,
}
serial.status = serial_show
serial.DEFAULT = serial_show

-- "node vlan [list] [NODES]": the VLANs of the node ports; "node vlan
-- add|del|set [pvid VID|none] [VIDS] NODES": changed, applied, stored.
-- VIDS and NODES: the trailing words that are node ids are the nodes, but
-- one word stays for the VIDs when no pvid is given ("vlan add 3 2": VID 3
-- on node 2); "pvid" takes the next word (del: none)
local vlan = {
  PRIORITY = { "list", "status" },
  ARGS = { add = { "pvid" }, del = { "pvid" }, set = { "pvid" } },
  VALUES = { pvid = { "none" } },
  NODES = true,
  DEFAULT_NODES = true,
  -- other names of del: no completion, no API route
  HIDDEN = { remove = true, rm = true },
}

local function pvid_text(p) if p == nil then return "-" end return p and tostring(p) or "none" end
local function vids_text(l) return (l and #l > 0) and net.format_vids(l) or "-" end

local function vlan_show(argv, i, ctx)
  local opts, e = parse_args(argv, i, ctx)
  if not opts then return nil, e end
  local res, ae = ctx.actions.vlan_list(ctx, request(ctx))
  if not res then return nil, ae end
  out("%-5s %-5s %-16s %-7s %s", "NODE", "PVID", "TAGGED", "SOURCE", "SWITCH NOW")
  for _, x in ipairs(res.nodes) do
    local now
    if x.missing then
      now = "no port " .. x.port
    elseif x.differs then
      now = string.format("pvid %s, tagged %s%s  ! not as set ('board sync' sets it)", pvid_text(x.live.pvid),
        net.format_vids(x.live.tagged), x.live.untagged and (", untagged " .. net.format_vids(x.live.untagged)) or "")
    else
      now = "as set"
    end
    out("%-5s %-5s %-16s %-7s %s", "node" .. x.node, pvid_text(x.pvid), vids_text(x.tagged),
      x.set and "set" or "switch", now)
  end
  return true
end
vlan.list = vlan_show
vlan.status = vlan_show
vlan.DEFAULT = vlan_show

-- a node spec ("2", "1,3", "2-4", "all") without touching ctx
local function is_node_spec(tok, max)
  local ok, e = parse_ids(tok, {}, max)
  return ok and not e
end

local function vlan_change(action)
  return function(argv, i, ctx)
    local toks, pvid = {}, nil
    local j = i
    while argv[j] do
      local w = argv[j]
      if w == "pvid" then
        if action == "del" then
          pvid = true
        else
          if argv[j + 1] == nil then return err("pvid: expected a VID" .. (action == "set" and " or none" or "")) end
          pvid = argv[j + 1]
          j = j + 1
        end
      else
        toks[#toks + 1] = w
      end
      j = j + 1
    end
    local k = #toks
    local keep = pvid == nil and 1 or 0
    while k > keep and is_node_spec(toks[k], ctx.ops.p.nodes) do k = k - 1 end
    for m = k + 1, #toks do
      local ok, pe = parse_ids(toks[m], ctx, ctx.ops.p.nodes)
      if pe then return nil, pe end
      if not ok then return err("unexpected '" .. toks[m] .. "'") end
    end
    local vt = {}
    for m = 1, k do vt[#vt + 1] = toks[m] end
    local vids = #vt > 0 and table.concat(vt, ",") or nil
    local res, ae = ctx.actions.vlan_change(ctx, request(ctx, { action = action, vids = vids, pvid = pvid }),
      function(x)
        for _, w in ipairs(x.warnings or {}) do ctx.log:warning("%s%s", srv(ctx), w) end
        if x.error then
          ctx.log:err("%snode%d: %s", srv(ctx), x.node, x.error.errmsg or "?")
          return
        end
        local did = {}
        if x.changes and #x.changes > 0 then did[#did + 1] = table.concat(x.changes, ", ") end
        if x.stored and not (x.changes and #x.changes > 0) then did[#did + 1] = "stored" end
        out("node%d: vlan pvid %s, tagged %s%s%s", x.node, pvid_text(x.pvid), vids_text(x.tagged),
          #did > 0 and (" (" .. table.concat(did, "; ") .. ")") or "", x.changed and "" or " (unchanged)")
      end)
    if res then print_saved(ctx, res.saved) end
    return done(res, ae)
  end
end
vlan.add = vlan_change("add")
vlan.del = vlan_change("del")
vlan.set = vlan_change("set")
vlan.remove = vlan.del
vlan.rm = vlan.del

local node = {
  PRIORITY = { "status", "power", "msd", "inventory", "usb", "serial" },
  NODES = true,
  DEFAULT_NODES = true,
  power = power,
  msd = msd,
  boot = boot,
  flash = flash,
  erase = erase,
  inventory = inventory,
  serial = serial,
  vlan = vlan,
  -- completion: boot's DATA word sbc and its values; the image names
  -- (COMPLETE, from the files); flash/erase: image and dev, their values
  -- found by a function (VALUES)
  ARGS = { boot = BOOT_SBC, flash = DISK_WORDS.flash, erase = DISK_WORDS.erase },
  VALUES = { sbc = board_common.image_types },
  usb = usb,
}
node.status = show_status

-- "node", "node 2", "node 1-3": status; "node 2 power on" is the old form
function node.DEFAULT(argv, i, ctx)
  local j = i
  while argv[j] do
    local ok, e = parse_ids(argv[j], ctx, ctx.ops.p.nodes)
    if e then return nil, e end
    if not ok then
      local class = CLI.match(CLI.keys(node), argv[j], node.PRIORITY)
      if class and j > i then
        local rest = {}
        for k = j, #argv do rest[#rest + 1] = argv[k] end
        local ids = {}
        for k = i, j - 1 do ids[#ids + 1] = argv[k] end
        return err(string.format("the nodes go last now: '%s %s %s'",
          ctx.prog_node or "node", table.concat(rest, " "), table.concat(ids, " ")))
      end
      return err(string.format("unknown class '%s', expected status, power, msd, boot, flash, erase, inventory, usb, serial, vlan or nodes", argv[j]))
    end
    j = j + 1
  end
  print_status(ctx, ctx.actions.status(ctx, request(ctx)))
  return true
end

function node.help(_, _, ctx)
  out("%s", usage(ctx.prog_node == "node" and "bmcli" or ctx.prog_node))
  return true
end

local function bond_text(b)
  if not b then return "?" end
  if not net.hashed(b.mode) then return b.mode end
  return string.format("%s %s%s", b.mode or "?", b.hash or "?", b.mode == "802.3ad" and (" lacp " .. (b.lacp or "?")) or "")
end

-- live: the switch's bond (its active port, active-backup)
local function mode_text(mode, bond, live)
  if mode == "bond" then
    local act = live and live.active and not net.hashed(bond and bond.mode) and (", active " .. live.active) or ""
    return "bond0 " .. bond_text(bond) .. " (ge0 ge1 in bond0, bond0 in sw0" .. act .. ")"
  end
  return "bridge (ge0 ge1 in sw0)"
end

local function print_pending(pd)
  if not pd then return end
  out("pending: %s (id %s), reverted in %s s unless 'bmcli board network confirm'", pd.what or "?", pd.id,
    fmt(pd.remaining))
end

local function print_network_line(r)
  out("network: %s%s", mode_text(r.mode, r.bond, r.live_mode == "bond" and r.live_bond),
    r.live_mode ~= r.mode and string.format("  ! the switch is in %s mode ('board sync' sets it)", r.live_mode) or "")
  print_pending(r.pending)
end

local boardcmd = {}

function boardcmd.status(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local res = ctx.actions.board_status(ctx, request(ctx))
  out("board: %s (%s)", res.board, res.model)
  local b = res.boot
  out("boot: %s%s%s", b.kind == "kexec" and "kexec" or "u-boot (no kexec marker)",
    b.loaded and os.date("!, loaded %Y-%m-%dT%H:%M:%SZ", b.loaded) or "",
    b.uptime_s and string.format(", up %ds", b.uptime_s) or "")
  if res.network then print_network_line(res.network) end
  print_status(ctx, res)
  return true
end
boardcmd.DEFAULT = boardcmd.status

-- stdout a terminal: BMCLI_ISATTY=1|0 (tests), else luaposix isatty
local function stdout_tty()
  local e = os.getenv("BMCLI_ISATTY")
  if e == "1" or e == "0" then return e == "1" end
  local ok, unistd = pcall(require, "posix.unistd")
  return ok and unistd.isatty and unistd.isatty(1) == 1 or false
end

-- plain data as YAML: maps by KEY_ORDER then sorted, lists as "- ",
-- strings always double quoted (JSON escapes are YAML's too), numbers as
-- in the metrics text, an empty table []
local KEY_ORDER = { name = 1, type = 2, help = 3, labels = 4, value = 5, samples = 6 }
local function yaml(v, indent, out)
  local function scalar(x)
    if type(x) == "number" then return require("bmcli.metrics").num(x) end
    if type(x) == "boolean" then return tostring(x) end
    return require("bmcli.api").encode(tostring(x))
  end
  if type(v) ~= "table" then
    out[#out + 1] = scalar(v)
    return
  end
  local pad = string.rep("  ", indent)
  if next(v) == nil then
    out[#out] = out[#out] .. " []"
    return
  end
  if #v > 0 then
    for _, x in ipairs(v) do
      if type(x) == "table" and next(x) ~= nil then
        local sub = {}
        yaml(x, indent + 1, sub)
        sub[1] = pad .. "- " .. sub[1]:sub(#pad + 3)
        for _, l in ipairs(sub) do out[#out + 1] = l end
      else
        out[#out + 1] = pad .. "- " .. (type(x) == "table" and "[]" or scalar(x))
      end
    end
    return
  end
  local keys = {}
  for k in pairs(v) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b)
    local oa, ob = KEY_ORDER[a] or 99, KEY_ORDER[b] or 99
    if oa ~= ob then return oa < ob end
    return a < b
  end)
  for _, k in ipairs(keys) do
    local x = v[k]
    if type(x) == "table" then
      out[#out + 1] = pad .. k .. ":"
      yaml(x, indent + 1, out)
    else
      out[#out + 1] = pad .. k .. ": " .. scalar(x)
    end
  end
end

-- the labels of a sample as a map (JSON, YAML)
local function label_map(s)
  local t = {}
  for _, kv in ipairs(s.labels) do t[kv[1]] = kv[2] end
  return t
end

-- bmcli board metrics: a table on a terminal, else JSON, -y: YAML
function boardcmd.metrics(argv, i, ctx)
  -- -y also after the command: "bmcli board metrics -y"
  while argv[i] == "-y" or argv[i] == "--yaml" do ctx.yaml, i = true, i + 1 end
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local res, e = ctx.actions.board_metrics(ctx, request(ctx))
  if not res then return nil, e end
  local num = require("bmcli.metrics").num
  if ctx.yaml or not stdout_tty() then
    local fams = {}
    for _, f in ipairs(res.families) do
      local samples = {}
      for _, s in ipairs(f.samples) do
        samples[#samples + 1] = { labels = #s.labels > 0 and label_map(s) or nil, value = s.value }
      end
      fams[#fams + 1] = { name = f.name, type = f.type, help = f.help, samples = samples }
    end
    if ctx.yaml then
      local o = { "families:" }
      yaml(fams, 1, o)
      io.stdout:write(table.concat(o, "\n"), "\n")
    else
      io.stdout:write(require("bmcli.api").encode({ families = fams }), "\n")
    end
    return true
  end
  -- the table: METRIC VALUE LABELS, one line per sample
  local rows, wm, wv = {}, #"METRIC", #"VALUE"
  for _, f in ipairs(res.families) do
    for _, s in ipairs(f.samples) do
      local l = {}
      for _, kv in ipairs(s.labels) do l[#l + 1] = kv[1] .. "=" .. kv[2] end
      local r = { f.name, num(s.value), table.concat(l, " ") }
      wm, wv = math.max(wm, #r[1]), math.max(wv, #r[2])
      rows[#rows + 1] = r
    end
  end
  local fmtr = "%-" .. wm .. "s  %" .. wv .. "s  %s"
  out("%s", (string.format(fmtr, "METRIC", "VALUE", "LABELS")))
  for _, r in ipairs(rows) do out("%s", (string.format(fmtr, r[1], r[2], r[3]):gsub("%s+$", ""))) end
  return true
end

function boardcmd.save(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local res, e = ctx.actions.board_save(ctx)
  if not res then return nil, e end
  for _, s in ipairs(res.skipped) do ctx.log:warning("not saved, undefined state: %s", s) end
  if res.pending then
    ctx.log:warning("network: a try (id %s) is pending, its old config written", res.pending)
  end
  local fi = res.ifaces
  if fi and fi.error then
    ctx.log:warning("%snetwork config not written%s: %s", srv(ctx), fi.dir and (" to " .. fi.dir) or "",
      fi.error.errmsg or "?")
  end
  if e then return nil, e end
  out("saved to %s%s", res.path, res.flushed and "" or " (unchanged)")
  if fi and fi.dir then
    if #fi.written > 0 then
      out("network config written to %s: %s", fi.dir, table.concat(fi.written, " "))
    elseif not fi.error then
      out("network config in %s (unchanged)", fi.dir)
    end
  end
  return true
end

-- the cached state to the persistent file, if it differs (bmc service stop)
function boardcmd.flush(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local res, e = ctx.actions.board_flush(ctx)
  if not res then return nil, e end
  out("%s%s", res.path, res.flushed and ": flushed" or (" (" .. res.why .. ")"))
  return true
end

function boardcmd.restore(argv, i, ctx)
  local opts, e = CLI.parse_into_table({ stagger = tonumber(os.getenv("BMCLI_STAGGER_MS") or "") or 1000 }, argv, i)
  if not opts then return nil, e end
  local res, re = ctx.actions.board_restore(ctx, opts)
  if not res then return nil, re end
  if not res.source then
    out("no state file, nothing restored")
    return true
  end
  info(ctx, "restoring from %s", res.source)
  if res.warning then ctx.log:warning("%s", res.warning) end
  for _, x in ipairs(res.nodes) do print_power(ctx, x) end
  return done(res, re)
end

function boardcmd.sync(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local r, e = ctx.actions.board_sync(ctx)
  if not r then return nil, e end
  if r.warning then ctx.log:warning("%s", r.warning) end
  for _, n in ipairs(r.adopted or {}) do out("node%d: rail on by the latch, regulator enabled (adopted)", n) end
  for _, x in ipairs(r.en) do out("node%d: en=%d (driven)", x.node, x.en) end
  for _, n in ipairs(r.boot or {}) do out("node%d: boot=0 (driven, was undriven)", n) end
  out("power LED %s%s", r.power_led, r.led_changed and " (set)" or " (unchanged)")
  for _, x in ipairs(r.serial or {}) do
    if x.error then
      ctx.log:warning("node%d: serial %s: %s", x.node, x.tty, x.error.errmsg or "?")
    elseif x.applied then
      local b = x.before
      out("node%d: serial %s %d raw (set%s)", x.node, x.tty, x.baud,
        b and string.format(", was %s %s", fmt(b.speed), b.raw and "raw" or "cooked") or "")
    elseif not x.missing then
      out("node%d: serial %s %d raw (unchanged)", x.node, x.tty, x.baud)
    end
  end
  for _, x in ipairs(r.vlan or {}) do
    if x.error then
      ctx.log:warning("%svlan: %s", x.node and ("node" .. x.node .. ": ") or "", x.error.errmsg or "?")
    elseif #x.changes > 0 then
      out("node%d: vlan %s (set)", x.node, table.concat(x.changes, ", "))
    else
      out("node%d: vlan (unchanged)", x.node)
    end
  end
  if r.net then
    if r.net.pending then
      ctx.log:warning("network: a try (id %s) is pending, left to its confirm or revert", r.net.pending)
    elseif r.net.error then
      ctx.log:warning("network: %s", r.net.error.errmsg or "?")
    else
      for _, st in ipairs(r.net.steps or {}) do out("network: %s (set)", st) end
      for p, d in pairs(r.net.vlans or {}) do out("%s: vlan %s (set)", p, table.concat(d, ", ")) end
      if not r.net.changed then out("network: (unchanged)") end
    end
  end
  print_saved(ctx, r.saved)
  for _, s in ipairs(r.status.nodes) do
    if s.power ~= "on" and s.power ~= "off" then
      ctx.log:warning("node%d is %s", s.node, s.power)
    end
    if s.mismatch then
      ctx.log:warning("node%d %s", s.node, s.mismatch)
    end
  end
  return true
end

--- board network: the uplinks (net.lua) ---

local network = {
  PRIORITY = { "show", "status" },
  ARGS = { set = { "mode", "bond", "hash", "lacp", "try" } },
  VALUES = { mode = { "bridge", "bond" }, bond = net.BOND_MODES, hash = net.HASHES, lacp = net.LACP_RATES, try = true },
}

local function network_show(argv, i, ctx)
  if argv[i] then return err("unexpected '" .. argv[i] .. "'") end
  local r, e = ctx.actions.net_show(ctx, request(ctx))
  if not r then return nil, e end
  print_network_line(r)
  out("")
  out("%-5s %-5s %-16s %-7s %-10s %s", "PORT", "PVID", "TAGGED", "SOURCE", "LINK", "SWITCH NOW")
  for _, x in ipairs(r.uplinks) do
    local link = x.carrier == nil and "-" or (x.carrier and ("up" .. (x.speed and (" " .. x.speed) or "")) or "down")
    local now
    if not x.active then
      now = "not in use (" .. r.mode .. " mode)"
    elseif not x.live then
      now = "not in sw0  ! ('board sync' sets it)"
    elseif x.differs then
      now = string.format("pvid %s, tagged %s  ! not as set ('board sync' sets it)",
        x.live.pvid and tostring(x.live.pvid) or "none", net.format_vids(x.live.tagged))
    else
      now = "as set"
    end
    out("%-5s %-5s %-16s %-7s %-10s %s", x.port, x.pvid and tostring(x.pvid) or "none",
      #x.tagged > 0 and net.format_vids(x.tagged) or "-", x.set and "set" or "switch", link, now)
  end
  return true
end
network.show = network_show
network.status = network_show
network.DEFAULT = network_show

-- what a try did: the steps with -v, the confirm hint
local function print_try(ctx, r, what)
  if not r.changed then
    out("network: %s (unchanged)", what)
    return
  end
  if r.id then
    out("network: %s, applied (id %s)", what, r.id)
    out("network: confirm within %d s ('bmcli board network confirm'), else it is reverted", r.seconds)
  else
    out("network: %s, would be applied, reverted after %d s unless confirmed", what, r.seconds or 0)
  end
end

-- KEY VALUE pairs of words (CLI.match on keys and values); "try" seconds
local function kv_args(argv, i, keys, values)
  local req = {}
  while argv[i] do
    local k, me = CLI.match(keys, argv[i])
    if me then return nil, me end
    if not k then return err("unexpected '" .. argv[i] .. "', expected " .. table.concat(keys, ", ")) end
    local v = argv[i + 1]
    if v == nil then return err(k .. ": expected a value") end
    if type(values[k]) == "table" then
      local m, ve = CLI.match(values[k], v)
      if ve then return nil, ve end
      v = m or v
    end
    req[k] = v
    i = i + 2
  end
  return req
end

function network.set(argv, i, ctx)
  local values = setmetatable({ bond = net.bond_modes(ctx.ops) }, { __index = network.VALUES })
  local req, e = kv_args(argv, i, network.ARGS.set, values)
  if not req then return nil, e end
  local r, ae = ctx.actions.net_set(ctx, req)
  if not r then return nil, ae end
  print_try(ctx, r, r.what ~= "" and r.what or "set")
  return true
end

function network.confirm(argv, i, ctx)
  if argv[i + 1] then return err("unexpected '" .. argv[i + 1] .. "'") end
  local r, e = ctx.actions.net_confirm(ctx, { id = argv[i] })
  if not r then return nil, e end
  out("network: %s (id %s) confirmed, stored", r.what or "change", r.id)
  print_saved(ctx, r.saved)
  return true
end

function network.revert(argv, i, ctx)
  if argv[i + 1] then return err("unexpected '" .. argv[i + 1] .. "'") end
  -- the try's timer (net.try: BMCLI_NET_TIMER=1 in its environment): its
  -- call is tried again while the lock is busy; a person's revert, with an
  -- id or not, stops the timer and fails at once
  local timer = argv[i] ~= nil and os.getenv("BMCLI_NET_TIMER") == "1"
  local r, e = ctx.actions.net_revert(ctx, { id = argv[i], timer = timer, retry = timer })
  if not r then return nil, e end
  if r.nothing then
    out("network: nothing to revert")
    return true
  end
  out("network: %s (id %s) reverted", r.what or "change", r.id)
  return true
end

-- board network vlan add|del|set [pvid VID|none] [VIDS] PORTS [try S]
local nvlan = {
  ARGS = { add = { "pvid", "try" }, del = { "pvid", "try" }, set = { "pvid", "try" } },
  VALUES = { pvid = { "none" }, try = true },
  HIDDEN = { remove = true, rm = true },
  COMPLETE = {},
}
local function nvlan_change(action)
  return function(argv, i, ctx)
    local req = { action = action }
    local ports, vt = {}, {}
    local j = i
    while argv[j] do
      local w = argv[j]
      if w == "pvid" then
        if action == "del" then
          req.pvid = true
        else
          if argv[j + 1] == nil then return err("pvid: expected a VID" .. (action == "set" and " or none" or "")) end
          req.pvid = argv[j + 1]
          j = j + 1
        end
      elseif w == "try" then
        if argv[j + 1] == nil then return err("try: expected seconds") end
        req.try = argv[j + 1]
        j = j + 1
      elseif net.UPLINK_PORTS[1] == w or net.UPLINK_PORTS[2] == w or net.UPLINK_PORTS[3] == w then
        ports[#ports + 1] = w
      else
        vt[#vt + 1] = w
      end
      j = j + 1
    end
    req.ports = table.concat(ports, " ")
    req.vids = #vt > 0 and table.concat(vt, ",") or nil
    local r, ae = ctx.actions.net_vlan(ctx, req)
    if not r then return nil, ae end
    for _, x in ipairs(r.ports or {}) do
      for _, w in ipairs(x.warnings or {}) do ctx.log:warning("%s%s", srv(ctx), w) end
      out("%s: vlan pvid %s, tagged %s", x.port, pvid_text(x.pvid), vids_text(x.tagged))
    end
    print_try(ctx, r, r.what)
    return true
  end
end
nvlan.add = nvlan_change("add")
nvlan.del = nvlan_change("del")
nvlan.set = nvlan_change("set")
nvlan.remove = nvlan.del
nvlan.rm = nvlan.del
for _, a in ipairs({ "add", "del", "set" }) do
  nvlan.COMPLETE[a] = function() return { "ge0", "ge1", "bond0" } end
end
network.vlan = nvlan

boardcmd.ARGS = { restore = { "stagger" } }
boardcmd.VALUES = { stagger = true }
boardcmd.network = network

--- images ---

-- 1536 -> "1.5K", bytes as ls -lh shows them
local function human_size(bytes)
  if not bytes then return "?" end
  local units = { "", "K", "M", "G", "T" }
  local u, v = 1, bytes
  while v >= 1024 and u < #units do v, u = v / 1024, u + 1 end
  if u == 1 then return tostring(bytes) end
  return string.format(v < 10 and "%.1f%s" or "%.0f%s", v, units[u])
end

-- image list [sbc SBC] [kind KIND]: the values completed (see M.complete)
local image = {
  PRIORITY = { "list" },
  ARGS = { list = { "sbc", "kind" } },
  VALUES = { sbc = board_common.image_types, kind = ops_mod.IMAGE_KINDS },
}

function image.list(argv, i, ctx)
  local f = {}
  while argv[i] do
    -- -v here as well as before the object: the path too
    while argv[i] == "-v" or argv[i] == "--verbose" do ctx.verbose, i = true, i + 1 end
    if not argv[i] then break end
    local w, me = CLI.match(image.ARGS.list, argv[i])
    if me then return nil, me end
    if not w then return err("unexpected '" .. argv[i] .. "', expected sbc or kind") end
    local choices = image.VALUES[w]
    local v = argv[i + 1]
    local up = w == "sbc" and v and v:upper() or v
    local val, ve = CLI.match(choices, up or "")
    if ve then return nil, ve end
    if not val then
      return err(string.format("%s: expected %s%s", w, table.concat(choices, ", "),
        v and (", got '" .. v .. "'") or ""))
    end
    if f[w] and f[w] ~= val then return err(w .. " given twice") end
    f[w] = val
    i = i + 2
  end
  local res, le = ctx.actions.image_list(ctx, f)
  if not res then return nil, le end
  local list = res.images
  if #list == 0 then
    -- the dir to put them in, not the image's own /opt/bmcli/lib
    local d = res.dir
    out("no %simages found in %s", f.kind and (f.kind .. " ") or "", f.sbc and (d .. "/" .. f.sbc) or d)
    return true
  end
  -- the name in the SBC dir; -v: the path too
  out("%-4s %-8s %-6s %6s  %s", "SBC", "KIND", "COMP", "SIZE", ctx.verbose and "NAME  PATH" or "NAME")
  for _, x in ipairs(list) do
    out("%-4s %-8s %-6s %6s  %s%s%s", x.sbc, x.kind, x.comp ~= "" and x.comp or "-",
      human_size(x.size), x.name, x.shadowed and " (shadowed)" or "", ctx.verbose and ("  " .. x.path) or "")
  end
  return true
end
image.ls = image.list
image.ARGS.ls = image.ARGS.list
image.DEFAULT = image.list

-- what the REST API exposes, api.lua builds its routes from these: per
-- action the HTTP method, the actions.lua function (call), fixed request
-- fields (req), DATA words in seconds (seconds: <word>_ms in the request),
-- fields passed on as they are (fields). "status" also answers on the
-- table's own path (/api/v1/node/power). Not listed, CLI only: board save,
-- flush, restore, sync; inventory up (= refresh); aliases of a table
-- (M.commands.ALIASES: img); image ls (= list); image alone (= list,
-- the CLI's DEFAULT: the API has /api/v1/image/list only).
local GET_STATUS = { method = "GET", call = "status" }
node.API = { status = GET_STATUS }
power.API = {
  status = GET_STATUS,
  on = { method = "POST", call = "power", req = { action = "on" } },
  off = { method = "POST", call = "power", req = { action = "off" } },
  reset = { method = "POST", call = "power", req = { action = "reset" }, seconds = { "delay" } },
  shutdown = { method = "POST", call = "power", req = { action = "shutdown" }, seconds = { "timeout" } },
}
msd.API = {
  status = GET_STATUS,
  start = { method = "POST", call = "msd_start" },
  stop = { method = "POST", call = "msd_stop" },
}
usb.API = {
  status = GET_STATUS,
  route = { method = "POST", call = "usb_route", fields = { "target" } },
  release = { method = "POST", call = "usb_release" },
}
inventory.API = {
  status = { method = "GET", call = "inventory_list" },
  list = { method = "GET", call = "inventory_list" },
  show = { method = "GET", call = "inventory_show" },
  refresh = { method = "POST", call = "inventory_refresh" },
}
serial.API = { status = { method = "GET", call = "serial_speed" } }
speed.API = {
  status = { method = "GET", call = "serial_speed" },
  set = { method = "POST", call = "serial_speed_set", fields = { "speed" } },
}
vlan.API = {
  status = { method = "GET", call = "vlan_list" },
  list = { method = "GET", call = "vlan_list" },
  add = { method = "POST", call = "vlan_change", req = { action = "add" }, fields = { "vids", "pvid" } },
  del = { method = "POST", call = "vlan_change", req = { action = "del" }, fields = { "vids", "pvid" } },
  set = { method = "POST", call = "vlan_change", req = { action = "set" }, fields = { "vids", "pvid" } },
}
boardcmd.API = {
  status = { method = "GET", call = "board_status" },
  -- the samples of GET /metrics as JSON (the GUI's health tiles)
  metrics = { method = "GET", call = "board_metrics" },
}
network.API = {
  status = { method = "GET", call = "net_show" },
  show = { method = "GET", call = "net_show" },
  set = { method = "POST", call = "net_set", fields = { "mode", "bond", "hash", "lacp", "try" } },
  confirm = { method = "POST", call = "net_confirm", fields = { "id" } },
  revert = { method = "POST", call = "net_revert", fields = { "id" } },
}
nvlan.API = {
  add = { method = "POST", call = "net_vlan", req = { action = "add" }, fields = { "ports", "vids", "pvid", "try" } },
  del = { method = "POST", call = "net_vlan", req = { action = "del" }, fields = { "ports", "vids", "pvid", "try" } },
  set = { method = "POST", call = "net_vlan", req = { action = "set" }, fields = { "ports", "vids", "pvid", "try" } },
}
-- TODO: image add|upload (a streamed body: over the 64 KiB body limit of
-- http.lua; or scp to /mmc/<SBC>), image del|rm (a switch: the board
-- lock, never an image a node is booting from)
image.API = { list = { method = "GET", call = "image_list", fields = { "sbc", "kind" } } }

--- the API server ---

local apicmd = {
  ARGS = { start = { "listen", "log", "loglevel", "nosync" } },
  VALUES = { listen = true, log = true, loglevel = true },
}
function apicmd.DEFAULT(argv, i)
  return err(argv[i] and ("unknown api action '" .. argv[i] .. "', expected start") or "api: expected start")
end

local function words(s)
  local t = {}
  for w in (s or ""):gmatch("%S+") do t[#t + 1] = w end
  return t
end

-- the command line again, for SIGUSR1: execs itself (same pid, for the
-- service's pidfile; BMCLI_API_REEXEC=1 tells it); returns only on a failure
local function reexec()
  local unistd = require("posix.unistd")
  local interp, script = arg and arg[-1], arg and arg[0]
  if not interp or not script then return "no interpreter or script in arg" end
  require("posix.stdlib").setenv("BMCLI_API_REEXEC", "1")
  local argt = { [0] = interp, script }
  for k = 1, #arg do argt[#argt + 1] = arg[k] end
  local _, e = unistd.execp(interp, argt)
  return tostring(e)
end

-- bmcli api start [listen SPEC]... [log stderr|syslog] [loglevel LEVEL]
-- [nosync]: a board sync first (not with nosync; after SIGUSR1 too, where
-- it should change nothing: a warning if it did), then the API until
-- SIGTERM; SIGUSR1: executes itself again (new code)
function apicmd.start(argv, i, ctx)
  if ctx.dry then return err("api start: no dry run here, a request asks for one (dry=1)") end
  local o = { listen = {} }
  while argv[i] do
    local w, me = CLI.match(apicmd.ARGS.start, argv[i])
    if me then return nil, me end
    if not w then return err("unexpected '" .. argv[i] .. "', expected listen, log, loglevel or nosync") end
    if w == "nosync" then
      o.nosync = true
      i = i + 1
    else
      local v = argv[i + 1]
      if not v then return err(w .. ": expected a value") end
      if w == "listen" then o.listen[#o.listen + 1] = v else o[w] = v end
      i = i + 2
    end
  end
  local conf, run_dir = ctx.conf or {}, os.getenv("BMCLI_RUN_DIR") or "/run/bmcli"
  if #o.listen == 0 then
    o.listen = words(config.get(conf, "api_listen", "BMCLI_API_LISTEN", "unix:" .. run_dir .. "/api.sock"))
  end
  local api = require("bmcli.api")
  for _, l in ipairs(o.listen) do
    local spec, pe = api.parse_listen(l)
    if not spec then return nil, pe end
  end
  local mode = o.log or config.get(conf, "api_log", "BMCLI_API_LOG", "stderr")
  if mode ~= "stderr" and mode ~= "syslog" then return err("log: expected stderr or syslog, got '" .. mode .. "'") end
  local level, le = log.level(o.loglevel or config.get(conf, "api_log_level", "BMCLI_API_LOG_LEVEL", "notice"))
  if not level then return nil, le end

  -- the server's log; the changes (notice) also to syslog in stderr mode,
  -- as a CLI run does (syslog=, syslog_facility=)
  local slog = log.new()
  local events
  if mode == "stderr" then
    slog:add(log.stderr(level))
    local cl, cle = M.logger(conf, ctx.hal_name, "bmcli-api")
    if not cl then return nil, cle end
    events = cl:backend("syslog")
  else
    local fac, _ = syslog.parse(config.get(conf, "syslog_facility", "BMCLI_SYSLOG_FACILITY", "local0.notice"))
    if not fac then return nil, _ end
    slog:add(log.syslog(level, {
      path = config.get(conf, "syslog_socket", "BMCLI_SYSLOG_SOCKET", "/dev/log"),
      facility = fac, ident = "bmcli-api",
      on_error = function(msg) io.stderr:write("W: ", msg, "\n") end,
    }))
  end
  if events then slog:add(events) end
  -- a request's context: its own ops, the server's log backends
  local function logger()
    local l = log.new()
    for _, b in ipairs(slog.backends) do l:add(b) end
    return l
  end

  local auth = require("bmcli.auth")
  local cmd = words(config.get(conf, "api_auth_cmd", "BMCLI_API_AUTH_CMD", ""))
  -- Secure cookies: default with a tls: listener
  local has_tls = false
  for _, l in ipairs(o.listen) do if l:find("^tls:") then has_tls = true end end
  local secure = config.get(conf, "api_cookie_secure", "BMCLI_API_COOKIE_SECURE", has_tls and "yes" or "no")
  local A = auth.new({
    auth_cmd = #cmd > 0 and cmd or nil,
    tokens_file = config.get(conf, "api_tokens_file", "BMCLI_API_TOKENS", auth.DEFAULTS.tokens_file),
    sessions_dir = run_dir .. "/sessions",
    -- "no" or empty: no local token; default /var/run/bmcli (BMCLI_RUN_DIR
    -- when set, the tests)
    local_token_file = (function()
      local v = config.get(conf, "api_local_token", "BMCLI_API_LOCAL_TOKEN",
        os.getenv("BMCLI_RUN_DIR") and run_dir .. "/local-token" or auth.DEFAULTS.local_token_file)
      return v ~= "no" and v ~= "" and v or false
    end)(),
    cookie_secure = secure == "yes",
  })
  -- TCP limits: requests at once, failed logins per address and minute
  local limits = {}
  for k, env_name in pairs({ max_conn = "BMCLI_API_MAX_CONN", max_conn_host = "BMCLI_API_MAX_CONN_HOST",
    max_fail = "BMCLI_API_MAX_FAIL", max_fail_all = "BMCLI_API_MAX_FAIL_ALL" }) do
    local v = config.get(conf, "api_" .. k, env_name, "")
    if v ~= "" then
      limits[k] = tonumber(v)
      if math.type(limits[k]) ~= "integer" or limits[k] < 1 then
        return err(string.format("api_%s=%s: expected a number from 1", k, v))
      end
    end
  end
  local stat = require("posix.sys.stat")
  local tst = stat.stat(A.tokens_file)
  if tst and (tst.st_mode & tonumber("077", 8)) ~= 0 then
    slog:warning("api: %s is readable by others (chmod 600)", A.tokens_file)
  end
  for _, s in ipairs(o.listen) do
    -- a command without a path is looked up in PATH by the server, not here
    if not s:find("^unix:") and A.auth_cmd[1]:find("/") and not require("posix.unistd").access(A.auth_cmd[1], "x") then
      slog:warning("api: %s missing, logins over %s refused (503)", A.auth_cmd[1], s)
    end
  end

  local env = {
    routes = api.routes(M.commands),
    www = config.get(conf, "api_www", "BMCLI_API_WWW", api.WWW),
    auth = A,
    log = slog,
    context = function(opts)
      return M.context({ dry = opts.dry, dry_out = opts.dry_out, logger = logger }, "bmcli-api")
    end,
  }
  -- the board as the hardware has it, the state saved: the server owns it.
  -- In a child: what the HAL loads (caches) stays out of the server, its
  -- requests start fresh
  local again = os.getenv("BMCLI_API_REEXEC") == "1"
  if not o.nosync then
    local unistd, wait = require("posix.unistd"), require("posix.sys.wait")
    local pid = unistd.fork()
    if pid == 0 then
      local sctx, se = M.context({ logger = logger }, "bmcli-api")
      local r, ye
      if sctx then r, ye = actions.board_sync(sctx) else ye = se end
      if not r then
        slog:err("api: board sync failed: %s", ye and ye.errmsg or "?")
      else
        if r.warning then slog:warning("api: %s", r.warning) end
        for _, n in ipairs(r.adopted or {}) do slog:notice("api: node%d: rail on by the latch, regulator enabled", n) end
        for _, x in ipairs(r.en or {}) do slog:notice("api: node%d: en=%d (driven)", x.node, x.en) end
        for _, n in ipairs(r.boot or {}) do slog:notice("api: node%d: boot=0 (driven, was undriven)", n) end
        api.state_log(slog, r)
        slog:notice("api: board synced, power LED %s%s", tostring(r.power_led), r.led_changed and " (set)" or "")
        if again and r.changed then
          slog:warning("api: the sync after executing itself again changed the board (a logic issue?)")
        end
      end
      io.stdout:flush(); io.stderr:flush()
      unistd._exit(r and 0 or 1)
    elseif pid then
      wait.wait(pid)
    else
      slog:err("api: board sync: fork failed")
    end
  end
  require("posix.stdlib").setenv("BMCLI_API_REEXEC", nil)
  while true do
    local tls_cert = config.get(conf, "api_tls_cert", "BMCLI_API_TLS_CERT", "/etc/ssl/bmcli/bmcli.pem")
    local r, e = api.run({ listen = o.listen, log = slog, env = env, max_conn = limits.max_conn,
      max_conn_host = limits.max_conn_host, max_fail = limits.max_fail,
      max_fail_all = limits.max_fail_all, tls_cert = tls_cert,
      tls_key = config.get(conf, "api_tls_key", "BMCLI_API_TLS_KEY", tls_cert) })
    if r ~= "reexec" then return r, e end
    local why = reexec()
    slog:err("api: executing itself failed (%s), serving on", why)
  end
end

local function help(_, _, ctx)
  out("%s", usage(ctx and ctx.prog or "bmcli"))
  return true
end

M.commands = {
  PRIORITY = { "node", "board", "image" },
  node = node,
  board = boardcmd,
  image = image,
  img = image,
  api = apicmd,
  -- other names of a table: no API routes of their own
  ALIASES = { img = true },
  help = help,
  DEFAULT = function(argv, i, ctx)
    if argv[i] then return err("unknown object '" .. argv[i] .. "', try 'help'") end
    return boardcmd.status(argv, i, ctx)
  end,
}

--- completion ---

-- the HAL for completion (reads files only, never a line): BMCLI_HAL or
-- hal= of the config file, else linux; nil if it does not load
local function complete_hal()
  local conf = config.load()
  local name = config.get(conf, "hal", "BMCLI_HAL", "linux")
  if not name:match("^[%w_]+$") then return nil end
  local ok, hal = pcall(require, "bmcli.hal." .. name)
  return ok and hal or nil
end

-- board network set bond: the modes this board's switch offloads
network.VALUES.bond = function()
  local hal = complete_hal()
  return net.bond_modes(hal and { hal = hal } or nil)
end

-- boot: the image names (of the SBC given with sbc), none once one is given
node.COMPLETE = {
  boot = function(ws, i)
    local hal = complete_hal()
    if not hal then return {} end
    local sbc
    for j = i, #ws - 1 do
      if CLI.match(BOOT_SBC, ws[j]) then sbc = CLI.match(board_common.image_types, ws[j + 1]:upper()) end
    end
    local names = ops_mod.usbboot_names(hal, board_common, sbc)
    for j = i, #ws do
      local w = ws[j]:gsub("%.usbboot%.bin$", "")
      for _, nm in ipairs(names) do
        if nm == w and not (j > i and CLI.match(BOOT_SBC, ws[j - 1])) then return {} end
      end
    end
    return names
  end,
}

-- the node ids among the words from i on (nil: none given)
local function complete_nodes(ws, i)
  local ctx = {}
  for j = i, #ws do
    if not (j > i and CLI.match({ "image", "dev" }, ws[j - 1])) then parse_ids(ws[j], ctx, 4) end
  end
  return ctx.nodes
end

-- flash image: SBC/NAME of the images of kind img
node.VALUES.image = function()
  local hal = complete_hal()
  if not hal then return {} end
  local c = {}
  for _, x in ipairs(ops_mod.image_list(hal, board_common, { kind = "img" })) do c[#c + 1] = x.sbc .. "/" .. x.name end
  return c
end

-- flash/erase dev: the disks of the stored inventory (of the nodes given,
-- else of all), each once
node.VALUES.dev = function(ws, i)
  local hal = complete_hal()
  if not hal then return {} end
  local ok, t = pcall(state.load_saved, hal)
  if not ok then return {} end
  t = t or {}
  local nodes = complete_nodes(ws, i) or { 1, 2, 3, 4 }
  local seen, c = {}, {}
  for _, n in ipairs(nodes) do
    for _, d in ipairs(inv_disks({ disks = t[string.format("node%d_disks", n)] })) do
      if d[1] ~= "" and not seen[d[1]] then seen[d[1]] = true; c[#c + 1] = d[1] end
    end
  end
  table.sort(c)
  return c
end

-- node ids offered (both board profiles have 4 nodes; no hardware access here)
local COMPLETE_IDS = { "1", "2", "3", "4", "all" }

-- candidates for the word after "words" (the words typed so far, options
-- dropped), walking the command tables like CLI.action does
function M.complete(words)
  local ws = {}
  for _, w in ipairs(words) do
    if not w:find("^%-") then ws[#ws + 1] = w end
  end
  local t, i = M.commands, 1
  local action
  while ws[i] do
    local k = CLI.match(CLI.keys(t), ws[i], t.PRIORITY)
    if not k then break end
    local obj = t[k]
    i = i + 1
    if type(obj) == "table" then
      t = obj
    else
      action = k
      break
    end
  end
  if action == "help" then return {} end
  local c = {}
  if not action then
    -- at a table: its objects and actions, at "node" also node ids
    -- (node [NODES] is the status); after a node id only more ids
    local only_ids = false
    for j = i, #ws do
      if ws[j]:find("^%d[%d,%-]*$") or ws[j] == "all" then only_ids = true
      else return {} end
    end
    if not only_ids then
      for _, k in ipairs(CLI.keys(t)) do
        if not (t.HIDDEN and t.HIDDEN[k]) then c[#c + 1] = k end
      end
    elseif t.ARGS and t.ARGS.DEFAULT then
      for _, w in ipairs(t.ARGS.DEFAULT) do c[#c + 1] = w end
    end
    if t.NODES and (t.DEFAULT_NODES or only_ids) then
      for _, id in ipairs(COMPLETE_IDS) do c[#c + 1] = id end
    end
    return c
  end
  -- after an action: its DATA words not given yet, and node ids
  local args = (t.ARGS and t.ARGS[action]) or {}
  local values = t.VALUES or {}
  local last = ws[#ws]
  if #ws >= i and last then
    local w = CLI.match(args, last)
    if w and values[w] then
      -- a value follows: its choices, if the table lists them
      local c = {}
      if type(values[w]) == "table" then for _, v in ipairs(values[w]) do c[#c + 1] = v end end
      if type(values[w]) == "function" then c = values[w](ws, i) end
      return c
    end
  end
  local given = {}
  for j = i, #ws do
    local w = CLI.match(args, ws[j])
    if w then given[w] = true end
  end
  for _, w in ipairs(args) do
    if not given[w] then c[#c + 1] = w end
  end
  -- candidates the action finds itself (eg. boot: the image names)
  if t.COMPLETE and t.COMPLETE[action] then
    for _, w in ipairs(t.COMPLETE[action](ws, i)) do c[#c + 1] = w end
  end
  if t.NODES then
    for _, id in ipairs(COMPLETE_IDS) do c[#c + 1] = id end
  end
  return c
end

--- logging ---

-- the logger (bmcli.log) of a CLI run:
--  * stderr from warning on; from info on (what a long operation is doing,
--    as it goes) on a terminal, with BMCLI_PROGRESS=1 (0: as no terminal)
--    or with -v; BMCLI_LOG_LEVEL / log_level= set it instead (-v still
--    raises it to info)
--  * syslog: on by default with the linux hal (syslog=, BMCLI_SYSLOG),
--    from notice on (the changes: "power:", "usb:", "usbboot:"; warnings,
--    errors), syslog_facility=FACILITY[.LEVEL] (BMCLI_SYSLOG_FACILITY,
--    default local0.notice), syslog_socket= (BMCLI_SYSLOG_SOCKET, default
--    /dev/log); without luaposix every command is refused, no syslogd
--    listening is one warning per run
-- returns logger | nil, err
function M.logger(conf, hal_name, prog, verbose)
  local lg = log.new()
  local lvl, lsrc = config.get(conf, "log_level", "BMCLI_LOG_LEVEL", nil)
  local level
  if lvl then
    local le
    level, le = log.level(lvl)
    if not level then
      le.errmsg = le.errmsg .. " (" .. lsrc .. ")"
      return nil, le
    end
  else
    local progress = os.getenv("BMCLI_PROGRESS")
    local show = progress == "1" or (progress ~= "0" and os.execute("test -t 1"))
    level = show and log.SEVERITIES.info or log.SEVERITIES.warning
  end
  if verbose and level < log.SEVERITIES.info then level = log.SEVERITIES.info end
  local stderr = lg:add(log.stderr(level))

  local use_syslog = config.get(conf, "syslog", "BMCLI_SYSLOG", hal_name == "linux" and "yes" or "no")
  if use_syslog == "yes" then
    local fac, slevel = syslog.parse(config.get(conf, "syslog_facility", "BMCLI_SYSLOG_FACILITY", "local0.notice"))
    if not fac then return nil, slevel end
    local av, aerr = syslog.available()
    if not av then return nil, aerr end
    lg:add(log.syslog(slevel or log.SEVERITIES.notice, {
      path = config.get(conf, "syslog_socket", "BMCLI_SYSLOG_SOCKET", "/dev/log"),
      facility = fac,
      ident = prog,
      -- to stderr only, whatever its level: syslog is lost for this run
      on_error = function(msg) stderr.write(log.SEVERITIES.warning, msg) end,
    }))
  elseif use_syslog ~= "no" then
    return nil, { errmsg = string.format("syslog=%s, expected yes or no", use_syslog), exitcode = 2 }
  end
  return lg
end

--- context ---

-- fills ctx (dry, verbose, dry_out as given) for a run of actions: ctx.ops
-- (HAL and board: the environment, else the config file, else linux and
-- detected), ctx.log (ctx.logger(conf, hal_name, prog, verbose) if given,
-- else M.logger); prog: the name for syslog. Returns ctx | nil, err
function M.context(ctx, prog)
  local conf, cerr = config.load()
  if not conf then return nil, cerr end
  local hal_name, hal_src = config.get(conf, "hal", "BMCLI_HAL", "linux")
  if not hal_name:match("^[%w_]+$") or hal_name == "dryrun" then
    return nil, { errmsg = string.format("unknown hal '%s' (%s), use linux or mock", hal_name, hal_src), exitcode = 2 }
  end
  local hok, hal = pcall(require, "bmcli.hal." .. hal_name)
  if not hok then
    return nil, { errmsg = string.format("unknown hal '%s' (%s), use linux or mock", hal_name, hal_src), exitcode = 2 }
  end
  local forced, bsrc = config.get(conf, "board", "BMCLI_BOARD", nil)
  local profile, perr = board.detect(hal, forced or "", bsrc)
  if not profile then return nil, perr end
  -- dry run: the changes it would make to stdout, or to ctx.dry_out(line)
  if ctx.dry then hal = require("bmcli.hal.dryrun")(hal, ctx.dry_out) end
  ctx.ops = ops_mod.new(hal, profile)
  ctx.conf, ctx.hal_name = conf, hal_name
  ctx.actions = ctx.actions or actions
  local lg, lerr = (ctx.logger or M.logger)(conf, hal_name, prog or "bmcli", ctx.verbose)
  if not lg then return nil, lerr end
  ctx.log, ctx.ops.log = lg, lg
  -- how long a switching command waits for the board lock (actions.lua)
  local wait = os.getenv("BMCLI_LOCK_WAIT")
  if wait and wait ~= "" then
    local sec = tonumber(wait)
    if not sec or sec < 0 then
      return nil, { errmsg = string.format("BMCLI_LOCK_WAIT=%s, expected seconds", wait), exitcode = 1 }
    end
    ctx.lock_wait_ms = math.floor(sec * 1000)
  end
  return ctx
end

--- entry ---

-- through the API server, if one answers on the socket (client.lua): not
-- for "api" itself, not with -L / BMCLI_LOCAL=1, not without luaposix and
-- cjson
-- returns how it runs, for -v: "through the API unix:PATH" | "local (...)"
function M.use_api(ctx, rest)
  if ctx.local_only then return "local (-L)" end
  if os.getenv("BMCLI_LOCAL") == "1" then return "local (BMCLI_LOCAL=1)" end
  if CLI.match(CLI.keys(M.commands), rest[1] or "", M.commands.PRIORITY) == "api" then return "local" end
  if not (pcall(require, "cjson") and pcall(require, "posix.sys.socket")) then
    return "local (no lua5.4-cjson or luaposix for the API client)"
  end
  local client = require("bmcli.client")
  local path = client.socket_path()
  local how, why = client.probe(path)
  if how == "stale" then
    ctx.log:warning("%s: no API server answers, running locally (-L: always)", path)
    return "local (no API server answers on " .. path .. ")"
  elseif how == "up" then
    ctx.actions = client.new(path, M.commands, actions)
    ctx.via_api = path
    return "through the API unix:" .. path
  end
  return why and ("local (" .. path .. ": " .. why .. ")") or "local"
end

-- argv: the arguments; prog: the name bmcli was called by (multicall)
function M.main(argv, prog)
  prog = prog or "bmcli"
  local sub = M.MULTICALL[prog]
  local ctx = { prog = sub and prog or "bmcli", prog_node = sub == "node" and prog or "node" }
  local rest = {}
  for _, a in ipairs(argv) do
    if #rest == 0 and (a == "-n" or a == "--dry-run") then ctx.dry = true
    elseif #rest == 0 and (a == "-v" or a == "--verbose") then ctx.verbose = true
    elseif #rest == 0 and (a == "-t" or a == "--timing") then ctx.timing = true
    elseif #rest == 0 and (a == "-L" or a == "--local") then ctx.local_only = true
    elseif #rest == 0 and (a == "-k" or a == "--keep-msd") then ctx.keep_msd = true
    elseif #rest == 0 and (a == "-y" or a == "--yaml") then ctx.yaml = true
    elseif #rest == 0 and (a == "-h" or a == "--help" or a == "-") then rest[#rest + 1] = "help"
    elseif #rest == 0 and a:find("^%-") then return nil, { errmsg = "unknown option '" .. a .. "'", exitcode = 1 }
    else rest[#rest + 1] = a end
  end

  -- shell completion: bmcli __complete WORDS... prints the candidates for
  -- the next word, one per line; no hardware access
  if rest[1] == "__complete" then
    local words = {}
    if sub then words[1] = sub end
    for k = 2, #rest do words[#words + 1] = rest[k] end
    for _, c in ipairs(M.complete(words)) do out("%s", c) end
    return true
  end

  if rest[1] == "help" then return help(nil, nil, ctx) end
  if sub then
    table.insert(rest, 1, sub)
  elseif #rest == 0 then
    -- bmcli alone: the board status
    rest[1] = "board"
  end

  local _, cerr = M.context(ctx, prog)
  if cerr then return nil, cerr end
  local route = M.use_api(ctx, rest)
  -- -v: how this run goes
  info(ctx, "hal %s, board %s (%s), %s", ctx.hal_name, ctx.ops.p.name, ctx.ops.p.model, route)
  return CLI.action(M.commands, rest, 1, ctx)
end

return M

-- vim: ts=2 et sw=2 ft=lua
