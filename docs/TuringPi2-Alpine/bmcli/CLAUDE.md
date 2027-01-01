# bmcli: working notes for Claude

Findings from hardware sessions on a Turing Pi 2 v2.4 BMC (Linux 6.18.63,
U-Boot 2024.01) and ideas not done yet. User docs: `README.md` next to this
file, the REST API reference `API.md` (keep it in step with the `API`
marks in cli.lua and the results of actions.lua), `Hardware.md`; links to
`bmcli/docs/` (12/2026: the image renders them to `/docs/`, and the
singlestep build sees only the snippets' `.d` dirs). Code:
`images/turingpi2-alpine.Dockerfile.d/bmcli/`.

## Rules

- Run `tests/run.sh` (mock, needs `lua5.4`, `luac5.4`) after every change,
  before touching hardware. New hardware behaviour goes into `hal/mock.lua`
  first, so the tests cover it.
- Run the tests as a normal user with `lua5.4-posix` and `lua5.4-cjson`
  (else the syslog, API and lock tests are skipped); as root four client
  tests fail (root writes the files they make unwritable). No lua on the
  build host: run them in the last built image (user, 12/2026: fewer added
  packages, its own Lua and busybox), from the repo top: `bin/IRun -p
  images/turingpi2-alpine sh -c 'mkdir -p /target/tmp/r/images && cp -a
  /src/images/turingpi2-alpine.Dockerfile.d /target/tmp/r/images/ && mount
  -t proc proc /target/proc && mount --rbind /dev /target/dev && chroot
  /target sh -c "adduser -D t; su t -s /bin/sh -c \"sh
  /tmp/r/images/turingpi2-alpine.Dockerfile.d/bmcli/tests/run.sh\""'`
  (without /proc and /dev the auth tests miss `/dev/fd/3`). IRun names the
  container `turingpi2-alpine`: `docker run --network
  container:turingpi2-alpine` reaches an API server started in it (the
  GUI was checked so, with a headless Chromium, Playwright image).
- Never start, restart or re-enable bmcd: it fights bmcli over the lines.
- No lab details (addresses, host names, wiring of the test setup) in files
  of this repo.

## Board facts (v2.4)

- Node rails: `regulator-fixed` slot1..4 on PD7/PD6/PD5/PD4, supplied by
  `atx-psu` (PD3). `nodeN-power` (regulator-output, userspace consumer) on top.
  En lines `nodeN-en` on the gpio-aggregator chip "nodes", requested ASIS.
- Warm reboot loses the node power: the SoC watchdog reset resets the PIO, the
  rails go off at the latest when U-Boot starts. `halt` keeps them until then.
  U-Boot does not probe the slot regulators.
- Linux `regulator-fixed` drives its GPIO low at probe unless the node has
  `regulator-boot-on`; with it, the rail is taken over as on (use_count 1,
  propagated to the supply).
- The upstream `preserve-boot-state` patch (GPIOD_ASIS) is used by the v2.5
  DTS only. Its flaw: the core's `ena_gpio_state` starts at 0, so a rail
  inherited on reads "disabled" and writing "disabled" is a no-op.
- Node 4's board USB 3 ports: VIA VL805 on the RK1's PCIe (fe180000.pcie),
  VIA hub 2109:3431 behind it (v2.5, RK1). The RK1 gadget (12/2026) has USB
  host + PCI xHCI: +404 KiB, msd of tp25 node 4 with a USB stick and an
  AIC8800 Wi-Fi dongle 14.0 -> 16.0 s (USB disks attach 2.8-3.4 s after
  kernel start, usb-storage waits 1 s, then the 2 s settle); without USB
  devices (v2.4 node 1) unchanged, 16.0-16.6 s both. With
  usb_storage.delay_use=0 (both gadgets' command line): RK1 on v2.5 node 4
  (dongle only) 16.1 -> 14.9 s, CM4 on v2.4 node 4 (USB stick) 22.0 ->
  21.0 s. The CM4 gadget's kernel (usbboot's 6.18 -v8) has xhci-pci and
  usb-storage built in: the VL805 works there unchanged; both gadgets wait
  for USB disks still pending (usb_pending in init). The AIC8800 (a69c:5721)
  shows up as a 3.9 MB read-only "AIC flash" disk (its driver CD; Armbian's
  aic8800 driver mode-switches it) and gets exported.
- Node 3's SATA (AHCI on the node's PCIe) can sit behind a port multiplier
  (seen: JMB575 `197b:5755` on `ata2`, v2.4). The RK1 gadget kernel needs
  `CONFIG_SATA_PMP=y` (12/2026): without it libata retried that port ~60 s
  before `/init`, the gadget came after bmcli's 30 s disk timeout and
  `msd`/`inventory` of node 3 failed. With it the gadget is there ~14 s
  after `db`, inventory 28 s.
- CM5 (BCM2712D0, a CM5 Lite, 12/2026): rpiboot `0a5c:2712`; its storage
  gadget is the CM4 build script with chip `2712` (a file of its own, user
  decision). The 2712 bootloader loads `boot.img` and stops silently (no
  output on the node UART, no USB device) unless `boot.img` has
  `overlays/bcm2712d0.dtbo`; found by bisecting against usbboot's own
  boot.img (FAT format, MBR, cluster size, size alignment, start4.elf: no
  effect). A request for `pubkey.bin` after `boot.img` is normal. On the
  CM5 `serial0` is RP1's uart0 (GPIO 14/15, the node UART), the msg64
  kernel has RP1, PCIe, sdhci-brcmstb, NVMe built in. bmcli: one rpiboot
  driver, `gadgets` by boot id; TYPE `CM5` also for a CM5 Lite (user).
- Jetson Orin (12/2026, branch tpi2-orin-msd): driver `tegrarcm`, type
  ORIN, loader `l4tboot` (native tegrarcm, ours), gadget dirs per variant
  `/mmc/ORIN/storage-gadget.<NX16|NX8|NANO8|NANO4>.usbboot/` + `.common/`
  (user decisions). Its gadget reuses the RK1 init and so `1d6b:0104`:
  named ids are told apart by `soc=` (`drv.chips`). An Orin left on after
  a failed load boots its own OS from QSPI/NVMe: `off_on_fail`, every
  error switches it off. NVIDIA and CM5 files stay off NAND
  (`NAND_SEED_SKIP`, user). Details: `../Orin-Storage-Gadget-PoC.md`.
- 6.18 warns about boolean DT properties that carry a value: set
  `regulator-boot-on` with `fdtput` without a value, never `-t s ... ""`.

## HTTPS, native (12/2026, branch bmcli-tls-native)

- `tls:` listeners in the API server itself, luasec (`tls.lua`): luasec
  wraps the luaposix fd through a small luasocket like object (getfd,
  setfd); luasocket is not loaded (the package comes along). The context
  (key read as root) is made once in the server, the handshake in the
  request process. Non-blocking `receive(n)` gives `nil, "wantread",
  partial`: poll the fd only when `s:dirty()` is false.
- TLS 1.3 only (`protocol = "tlsv1_3"`), groups OpenSSL's default:
  X25519MLKEM768 first.
- The bmc service: certificate logic as on branch bmcli-tls (hitch);
  `tls::443` first in the listen options (it fails before the unix socket
  appears), the API started again plain when it does not come up.
- To compare with branch bmcli-tls (hitch + PROXY): size, complexity, free
  memory (user, 12/2026).

## Metrics plan (12/2026, bmcd families still missing)

Smallest first. Each: hardware behaviour into `hal/mock.lua` first, every
read through `hal.read`/`hal.files` (mockable), a check in `tests/api.lua`,
the table in `API.md`. Unknown values are left out, never 0 (as bmcd).

1. Small, plain reads of /proc and /sys:
   - DONE uplink ports `ge0`, `ge1` (`sw0` bridges them with node1..4):
     `bmcd_switch_port_*{port="ge0",kind="uplink"}`; `uplinks` in
     `board/common.lua`, same reads as the node ports.
   - DONE `bmcd_uptime_seconds` (`/proc/uptime`), `bmcd_load1`,
     `bmcd_load5`, `bmcd_load15` (`/proc/loadavg`).
   - DONE `bmcd_memory_total_bytes`, `bmcd_memory_free_bytes`,
     `bmcd_memory_available_bytes` (`/proc/meminfo`, kB * 1024).
   - DONE `bmcd_process_resident_bytes`, `bmcd_process_threads`
     (`/proc/self/status` VmRSS, Threads: the API server forks one
     process per connection, so these are of that one, near the server's).
   - DONE `bmcd_temperature_celsius{sensor}` (`thermal_zone*/type`, `temp`
     / 1000, 0.1 C as bmcd), `bmcd_cooling_state`,
     `bmcd_cooling_state_max{device}` (`cooling_device*/type`, `cur_state`,
     `max_state`; a pwm-fan named as bmcd). v2.4 (tipi, 12/2026): one
     zone `bmc-thermal`, the pwm-fan driver loaded without a device (no
     cooling device: both cooling families left out), only `rtc0`
     `sun6i-rtc 7090000.rtc`; the mock has these, tests/api.lua adds
     zones, a fan and a second RTC. v2.5 (tp25, v2.5.1): the same zone,
     the fan `cooling_device0` (pwm-fan, bound as `system-fan`: bmcd's
     `system fan`, 3 of 6 seen), `rtc0` = the board's `rtc-pcf8563
     0-0051`, `rtc1` = the SoC's; in the mock for v2_5.
   - DONE `bmcd_rtc_present`, `bmcd_rtc_info{device,name}` (`/sys/class/rtc`).
2. Medium, kernel interfaces:
   - DONE `bmcd_clock_synchronised` from the kernel, not the NTP client: the
     adjtimex(2) state, read by busybox `adjtimex` without options (read
     only): return value 0 "clock synchronized" (TIME_OK) and STA_UNSYNC
     (0x40) clear -> 1, TIME_ERROR (5) or STA_UNSYNC set -> 0, no answer
     -> left out. DONE: the same call gives `maxerror` and `esterror` (us):
     `bmcd_clock_{max,estimated}_error_seconds`, bmcli only (user:
     `bmcd_` as the other ones bmcd lacks; only `bmcli_build_info` is
     `bmcli_`).
     `bmcd_clock_offset_seconds` is not the kernel's `offset` (the PLL's
     pending correction, 0 with chrony) and `bmcd_clock_stratum` exists
     only in the NTP client: both from chrony (user, 12/2026), as bmcd:
     `chronyc -n tracking` (text: "System time" says slow/fast, the CSV
     form gives slow as positive), only with chronyd running (its pid
     file; the socket cannot be opened as a file), `timeout 2`. DONE
     stratum, offset.
   - NAND: DONE `bmcd_nand_eraseblocks{state}` (total, available, bad,
     reserved), `bmcd_nand_eraseblock_size_bytes`, `bmcd_nand_available_bytes` from
     `/sys/class/ubi/ubi0/` (`total_eraseblocks`, `avail_eraseblocks`,
     `bad_peb_count`, `reserved_for_bad`, `eraseblock_size`); only with the
     NAND attached.
   - firmware slots from `/rom/mnt`: DONE `bmcd_firmware_slot_info{slot,
     volume,version}` (`running` = the one booted: the loop device of
     `/rom`, its backing file; `CURRENT` is the next boot; `rollback` = the
     newest other ROOTFS kept, by name, not the next boot; `OS` has no
     rollback command: one boots it by pointing `CURRENT` at it),
     `_size_bytes` (its `root.sqfs`, by seek: no fork), DONE
     `bmcd_firmware_update_staged` (`CURRENT`, the next boot, is not the
     running one: after an update, before the reboot).
3. New state in bmcli:
   - DONE `bmcd_node_power_on_seconds{node}`: `power_set` marks a rail
     switched on (wall clock, `boot_id:uptime`, as bmcd), the next
     `ops:save` stores it as `nodeN_power_on`, `nodeN_power_on_boot`, a
     node off loses them; no write of their own (user, 12/2026: with the
     state, cache + the usual flush; extra flushes only by power changes,
     eg. a reset). The metric: the boot clock within the stamped boot, else
     the wall clock, not below 0; a node on without a stamp: left out.
   - DONE `bmcd_cooling_overridden`: read only, as bmcd: the zone bound to
     the device (its `cdevN` links, by luaposix readlink, no fork) has
     `mode` `disabled` (governor paused; set by bmcd's fan hold or by hand).
4. Not applicable: `bmcd_tls_certificate_*` (plain HTTP; only if TLS
   comes), `bmcd_firmware_promotion_total`,
   `bmcd_firmware_last_promotion_timestamp_seconds` (no boot health gate).

## In the image

- turingpi2-alpine: `RECIPE alpine/SBC+kexec` in `Dockerfile.seed`, bmcli
  itself is part of the image dir: `150_bmcli_install_pkgs.sh` (packages),
  `350_bmcli_add_files.sh` (files). The image is singlestep (no
  `meta: onestep`), which copies only snippets and their `.d` dirs, so the
  sources come as `350_bmcli_add_files.sh.d -> bmcli` (and
  `150_bmcli_install_pkgs.sh.d`). Docker COPY keeps links inside a dir as
  links and follows none out of the context: what the build needs lives
  in `bmcli/` (the docs too), links point from `docs/` into it.
- `/opt/bmcli/www`: `gui/` (350 copies `bmcli/www/gui`), `docs/` (150
  renders `bmcli/docs/*.md` with `src/render-docs.sh`, lowdown as a
  virtual package, removed again).
- Enabled: `bmc` and `kexec-load` (default), `kexec` (shutdown).

## CLI and state (12/2026)

- Grammar `bmcli node CLASS ACTION [DATA|NODES]` (`node power on 2`,
  `node msd start 3`); the old `node ID ACTION` is refused with a hint.
  Switching actions need the nodes given. PRIORITY of `power` and `msd` is
  only `status`: an ambiguous abbreviation must never pick a switch.
- Multicall: `Node` (symlink in `/opt/bmcli/bin`, both linked into `/usr/local/bin`) = `bmcli node`. Completion:
  `etc/bash_completion.d/turingpi2-bmcli.bash`, candidates from
  `bmcli __complete WORDS...` (cli.lua `M.complete`, uses the tables' `ARGS`,
  `VALUES`, `NODES`). New DATA words go into `ARGS` of their table.
- State: changes to the cache `/run/cache/bmcli/state`, flushed to
  `/var/lib/bmcli/state` when missing or the mtimes are 1800 s apart, on
  `board save|flush` and on `bmc` stop (state.lua). `hal.mtime` (stat).
- One status view (12/2026, user decision): `node [status]`, `power status`,
  `msd [status]`, `board` all use `print_status` (cli.lua, the former msd
  status); `-v` adds RAIL, EN (LATCH). The old POWER/RAIL/EN table is gone.
  The mdev hook finds the node in msd by its `nodeN: USB ...` line.
- Progress (12/2026, user): ops calls `ops:event(...)` for a change
  (prefix `power:`, `usb:`, `usbboot:`; power from `power_set` itself) and
  `ops:note(...)` for a wait or step (no prefix, "timeout Ns"). Both go to
  `ops.log`, the logger (`log.lua`, syslog severities, user 12/2026):
  events notice (info in a dry run), notes info. The cli (`M.logger`):
  stderr (`E:` `W:` `N:` `I:` `D:`) from warning on, from info on a tty
  (`test -t 1`), with `BMCLI_PROGRESS=1` or `-v`; `BMCLI_LOG_LEVEL` /
  `log_level=` instead (`-v` still raises to info). syslog (`syslog.lua`:
  luaposix datagram to `/dev/log`, ident `prog[pid]`, PRI = facility * 8 +
  the message's severity) from notice on: events, warnings, errors;
  `syslog_facility=local0.notice` (FACILITY[.LEVEL]), `syslog=`,
  `syslog_socket=` in bmcli.conf, default on with hal linux; luaposix
  missing then: every command refused at start, user decision. Errors
  returned by `cli.main` (usage) are printed by `bin/bmcli`, not logged.
  cli.lua writes no `io.stderr` itself: `ctx.log:warning(...)`, `info(ctx,
  ...)` for -v details. A new wait gets a note, a new switch an event. Tests: `tests/syslogd.lua` receiver. Tested on a v2.4
  board (dcb819b, 12/2026): power, `inventory refresh` and `msd start|stop`
  of a CM5 with NVMe (boot device 0.9 s, gadget kernel up 15.2-15.8 s,
  refresh 19.5 s in all), the events in busybox `logread` as
  `bmcli[PID]`, no "I:" without a tty (then still at `local0.info`).
- Board lock (12/2026, `lock.lua`): every switching action (actions.lua:
  power, msd start/stop, usb route/release, inventory refresh, board
  save/flush/restore/sync) holds a POSIX record lock (fcntl F_SETLK) on
  `$BMCLI_RUN_DIR/lock` (`/run/bmcli/lock`), taken after the arguments are
  checked, not in a dry run. Reads take none. A second one: kind busy,
  exit 2, "busy: 'node msd start 3' (pid N) is switching the board" (the
  holder writes "PID WHAT" into the file). `BMCLI_LOCK_WAIT=S` waits (polls
  100 ms); the bmc service waits `BMC_LOCK_WAIT` (60 s). The kernel drops
  the lock when the process ends (crash too); not inherited by fork, one
  open per process (closing any fd of the file would drop it), acquire
  reentrant. Tests: `tests/lockhold.lua` holds it. Tested on a v2.4 board
  (12/2026, files copied over the image): during `msd start 3` (CM4,
  20.5 s) `power on 1` busy at once with the holder, status and dry run
  fine, `BMCLI_LOCK_WAIT=60 power on 1` switched after 21 s; `rc-service
  bmc restart` fine.
- Overlay trap (12/2026): files in `/overlay/upper` shadow the image's, eg.
  an old `opt/bmcli/lib/bmcli/ops.lua` (hand copy) made a new image run the
  old code. After flashing, check `/overlay/upper/opt/bmcli` and
  `/overlay/upper/etc/mdev.d`. Removing needs `mount -o remount,rw /overlay`;
  remounting it ro again fails while the overlay is mounted ("busy"), the
  next boot makes it ro again (`RO=yes`).
- `msd status`: `ops:usb_routing()` (switch, mux, port power, per node
  usbotg-dev and rpiboot lines) and `ops:usbboot_disks()` (all disks of the
  node, `node_name` as the mdev hook names them). The mock has a second LUN
  for node 3 (`mockctl.lua sata 3 1`).
- `msd NODE` = start, `msd` = status; v2.4: one node at a time (user,
  12/2026: the USB mux routes one node to the BMC; v2.5 with its hub should
  do several). `usb.msd_max = 1` in the v2.4 profile: the cli refuses
  several nodes for `msd start` before switching anything; `ops:msd_other`
  (msd, inventory) refuses when `msd_status()` shows another node, or the
  run file `/run/bmcli/msd` names another node that is on (a start in
  progress, claimed before anything is switched; a stale entry of a node
  switched off is ignored). Since the board lock (below) two starts can
  no longer race. Disks: `wait_disks` (as many as the gadget's storage
  interfaces, else list stable 1.5 s). No export on the BMC gadget (removed
  12/2026, not tested on hardware; see Ideas).
- USB boot images (user decision 12/2026): `<dir>/<type>/<name>.usbboot.bin`,
  dirs `/mmc` (next to the type's OS images, `/mmc/RK1`) then
  `/opt/bmcli/lib`; names `storage-gadget` (msd, inventory) and `netgrub`.
  `ops:usbboot_image()`; the gadget's old name `/mmc/TP2/<type>.storage-
  gadget.usbboot.bin` (and in `/opt/bmcli/lib`) still found with a warning.
- `node boot [sbc SBC] IMG NODES` (user, 12/2026, was `boot netgrub`): any
  `<dir>/<SBC>/IMG.usbboot.bin`, no exemptions (user: the storage gadget
  too, knowing it is weaker than msd: no disk wait, no msd mark, v2.4
  releases the USB); `ops:boot(n,
  name, sbc)`, sbc given: image checked for it first, another type
  presented = error (`off`, node off again). IMG word: exact name of
  `ops.usbboot_names()` (= `image list kind usbboot`, one source:
  `ops.image_list()`; `.usbboot.bin` exact case) > `sbc` keyword > unique abbreviation > as given
  (name checked `^[%w][%w._+-]*$`: it goes into paths). `node boot` is a
  function now, completion via `node.COMPLETE.boot` (reads the files with
  the config's HAL, `complete_hal()`).
- `node boot netgrub NODES` (12/2026): `ops:boot(n, name)` =
  `ops:usbboot_start()` (msd's start: off, route, boot pin, on, wait for the
  boot device, pin released; msd uses it too) + `usbboot_load(..., name)`
  (rockusb: `db` the file; rpiboot: linked into
  `/run/bmcli/rpiboot-<name>.<type>/`), then `usb_release` on v2.4; the node
  stays on, U-Boot needs no USB. Refused while another node is in msd
  (`msd_other`), claims the msd run file while it switches. The type comes
  from the boot device; image missing for it: the node is switched off
  again. Mock: a load of a file with "netgrub" in its path removes the USB
  device. Tested on v2.4 (tp24, 12/2026): RK1 3.4 s, CM4 10.3 s, netgrub
  up 10-12 s later.
- `node inventory refresh|up NODES` (`ops:inventory`; `inventory NODES` is
  show, user 12/2026): CM4 and RK1 data from the
  storage gadgets' USB strings (configuration `ACM+MSD;rev=;mem=;model=`
  resp. `ACM+MSD;soc=;mem=;model=`, serial); RK1 without its gadget
  (usbplug): `rkdeveloptool rci/rfi` fail with "creating comm object
  failed" while the `rockusb` kernel driver is bound: unbind the interface
  (`/sys/bus/usb/drivers/rockusb/unbind 2-1:1.0`), query, bind (tested on
  v2.4, the disk comes back). RAM and serial are not readable over
  rockusb; ttyS1 shows nothing during the USB boot (115200 and 1500000).
- RK1 storage gadget (12/2026): `images/turingpi2-alpine.Dockerfile.d/
  rk1-mass-storage-gadget64.build.sh` and its `.d` (moved there from the
  PoC's `linux-ums/`, `uboot-ums/` of the turingpi2-buildroot workspace;
  PoC: `docs/TuringPi2-Alpine/RK1-Storage-Gadget-PoC.md`), one img-mangler
  run, cached in `/workspace/rk1-msg64` of the buildroot volume; its
  `init` derived from the CM4 gadget's init (same LUN/inquiry/ACM/strings
  interface, USB `1d6b:0104` so bmcli tells it from the CM4's `0a5c:0104`).
  Kernel source: Armbian worktree in `input/armbian` if present, else
  kernel.org 6.18.x pinned by sha256; img-mangler is amd64, so the kernel
  and U-Boot cross compile (`gcc-aarch64-linux-gnu`) and busybox-static
  comes as arm64 package via multiarch. U-Boot `CONFIG_BOOTARGS` has
  `ums.ro=0` (read-write, as the CM4 gadget; the PoC had ro=1).
  Decided (12/2026, user): keep `maxcpus=4` (A55 only), no pinning of
  PID 1/forks/IRQs to the A76 cores, no `mitigations=off`, neither on the
  gadgets nor on the BMC (A76 at 24 MHz without cpufreq; work is in-kernel
  and USB 2.0 bound; BMC A7 not affected). Reasons in the header of
  `rk1-mass-storage-gadget64.build.sh`. bmcli
  prefers `RK1/storage-gadget.usbboot.bin` in `/mmc`, else `/opt/bmcli/lib`
  (`BMCLI_RK1_GADGET`, "" = usbplug). The serial comes from U-Boot
  (`serial#` from the OTP → DT `serial-number`). Tested on a v2.4 board, node 1
  (12/2026): serial, 32 GB, eMMC, 37 MB/s read on the BMC; `db` 2.45 s, power on
  to disk 15.8 s (PCIe3 link timeout ~1 s: node 1 has no NVMe now, its
  Armbian sees none either), `msd 1` 20 s with bmcd's waits, 15–17 s since
  the shorter waits (below).

- `msd start` stores the inventory (user, 12/2026): `ops:inventory_read(n,
  m, opts)` (the reading part of `ops:inventory`) and `inventory_store`
  at the end of `ops:msd`; `inventory refresh` of a node that is off takes
  msd's result (no second read). Already in msd: `no_unbind` (no
  rkdeveloptool, chip/flash kept, `inv.kept`); a usbplug read unbinds the
  disk, so msd takes the disks again and waits for the links
  (`ops:wait_links`). `gone` errors of msd forget the stale keys.
- `node flash image IMAGE dev DEV NODES`, `node erase dev DEV NODES` (user,
  12/2026; not tested on hardware): `ops:flash`, `ops:erase`,
  `ops:node_disk` (a node not in msd is put into it by `ops:msd`, user
  12/2026: refuse only if the link is missing then; after it the node is
  off again by `ops:disk_done` (msd stop; failures too, but not errors
  marked `untouched`: refused before switching), `-k`/`--keep-msd` keeps
  it in msd (user, 12/2026); then
  `/dev/nodeN/DEV` must exist and resolve to a disk of node N in
  `msd_status`; the image is checked before msd), `ops:flash_image` (kind img, `SBC/NAME` or NAME,
  exact). Writes go through `hal.pipe` (linux: `set -o pipefail; a | b`;
  dryrun prints; mock logs `pipe ...`, `/mock/pipe_fail` makes one fail).
  Erase per the user: `wipefs -af` partitions, then the disk, then
  `ops.ERASE_BYTES` (16 KiB) zeroes at start and end. Mock: `mockctl.lua
  mdev 1` simulates the hook's links. Completion: `node.VALUES.image|dev`
  are functions (M.complete calls them). Not in the API (long running,
  synchronous). Progress (user, 12/2026): `hal.spawn` (the pipeline as a
  child of io.popen, not an `&` job, so Ctrl-C reaches it; the first command
  writes its pid, its stdin is the image) + `hal.spawn_status` (stdin
  position from `/proc/PID/fdinfo/0`, written bytes from the disk's sysfs
  stat, rc file); `ops:flash_wait` polls every second, `ctx.progress` (cli:
  only on a tty / BMCLI_PROGRESS) draws the bar. Mock: `/mock/spawn_ms`.
  dd with `bs=4M iflag=fullblock oflag=direct conv=fsync` (user, 12/2026):
  busybox 1.37 dd on a 512 byte block device (loop): images 50 MiB, +512,
  not a multiple of 512 all identical (it writes a short last block without
  O_DIRECT); without fullblock the pipe's short reads make it drop O_DIRECT
  early. Throughput on the BMC with direct I/O not measured yet.
  Open:
  `wipefs`/`partx` from util-linux (in the image via 110_add_packages).
  After the write `partx -u /dev/sdX`, failing that `partx -d` + `partx
  -a` (erase: -d only); a warning if that fails (user, 12/2026). Shell
  fragments of hal.pipe/hal.spawn: `set -exu -o pipefail` in a subshell
  (user, 12/2026; -e would end the shell before run's `@rc` / the rc
  file); not hal's internal `run` of readers (gpioget, readlink, find):
  the -x trace would mix into the output they parse.
  Decompressors: busybox `zcat`, `xzcat`, `bzcat`, `lzcat` (Alpine's
  busybox has no `xz` applet), `zstdcat` (package zstd, added in 150),
  `lz4cat` not in the image.

## Layers: hal, board, config (12/2026)

- hal = how bmcli reaches the hardware (`hal/linux.lua` local sysfs and
  GPIO, `hal/mock.lua` tests, `hal/dryrun.lua` wraps one; the API client
  plugs in at the actions level instead, see "REST API").
  actions.lua (12/2026): the commands as data, between cli and ops: a
  request (nodes, options) in, plain data out (tests/actions.lua checks:
  no functions, metatables, cycles), nothing printed; errors with `kind`
  (usage, unsupported, busy, state, notfound, failed; `actions.kind()`
  falls back to the exit code). An optional per node callback lets the
  cli print as it goes. cli.lua: argv -> request, result -> text
  (renderers), `M.context(ctx, prog)` sets up ops and the logger (also for
  the API server). board = which revision, as data:
  `board/common.lua` (shared, the `profile`/`usb` helpers), `board/v2_4.lua`,
  `board/v2_5.lua`; `board.lua` loads and detects them. Decided against a
  hal per revision (user question, 12/2026): the two are independent axes,
  a hal per revision would need linux-v2.4, linux-v2.5, remote-v2.4, ...
  ops.lua branches only on profile data (`u.mux`, `u.hub`, `p.latch`).
- Selection (`config.lua`): environment (`BMCLI_HAL`, `BMCLI_BOARD`), else
  `/etc/bmcli/bmcli.conf` (`BMCLI_CONF`; `hal=`, `board=`, shipped all
  commented out), else `linux` and the device tree model.
- Power on/off is the same on both revisions (bmcd `set_power_node`: rail
  `nodeN-power/state`, 100 ms, en line of the "nodes" aggregator); on v2.5
  both go through the gpio-latch. Our kernel has bmc-firmware's
  `patches/linux/tp2/power` (preserve-boot-state, latch shadow in SoC SRAM
  across warm resets, `gpio-latch/shadow`, `shadow_valid` in sysfs). The
  older image on the lab's v2.5.1 board (6.8.12) has neither file.

## kexec (services kexec-load and kexec, hooks in their conf.d)

- Structure: generic services in `recipes/alpine/SBC+kexec` (`kexec-load`
  loads on reboot only, `kexec` runs `kexec -e` in the shutdown runlevel),
  board code as the hook `kexec_load_prepare` in `bmcli/etc/conf.d/kexec-load`
  (`kexec_prepare` in conf.d/kexec is not needed, the recipe's empty template
  stays). Tested: plain `reboot` keeps node 3,
  `touch /run/nokexec; reboot` does a real reset. openrc-init sets
  `RC_REBOOT=YES` on reboot, the load is gated on it (poweroff must not kexec).
- The hook is sourced into openrc-run: helpers are prefixed `kx_` (openrc
  has eg. `need`), `kexec_load_prepare` runs its work in a subshell, so an
  error returns 1 instead of ending the init script (tests check both).
  By hand: `sh -c '. /etc/conf.d/kexec-load; BMC_KEXEC_DIR=/tmp/k kexec_load_prepare'`.

- Timing, no node on (v2.4, DHCP): kexec reboot `reboot` -> SSH 31-33 s
  (shutdown 6 s incl. 2 s load, new kernel +1.2 s); normal reboot 34 s
  (shutdown 4.2 s, boot ROM/SPL/U-Boot 4.9 s). kexec saves ~3.7 s of
  firmware, the load costs 2 s: net ~2 s. Most of the time is userspace.
- Works: node state kept over controlled reboots (CM4, RK1, all off), BMC back
  in ~17 s plus DHCP. Kernel needs `CONFIG_KEXEC=y`
  (`images/turingpi2-buildroot.Workspace.d/linux_defconfig`).
- Kernel from the FIT `/rom/mnt/boot/turing-pi2.itb` (the rootfs booted next),
  config from `/chosen/u-boot,bootconf`, extracted with `dumpimage -T flat_dt`.
- DTB: the one of the FIT config booted next (from `/rom/mnt/boot`, so it
  matches the kernel after an `OS update`), plus what U-Boot adds when it
  boots, copied from the running DT (`BMC_KEXEC_FIXUPS`): `/memory` (none in
  the FIT DTB), `/psci` and the CPUs' `enable-method` (2nd core),
  `local-mac-address` (else a random MAC and another DHCP address),
  `serial-number`, `/chosen` `u-boot,*`. `read-only` on EEPROM and boot
  partition (`#locked` config) is set on every kexec, not copied
  (`BMC_KEXEC_LOCK`), unless `/run/kexec-unlock` exists: `NAND unlock`
  holds for one kexec boot only (user decision, 12/2026); NAND has no
  boot.scr editing anymore (user: "kexec it is"), a reset is always locked.
  `NAND kexec --yes` (12/2026): NAND checks the flashed NAND system, then
  `/run/kexec-root/` (turing-pi2.itb of the NAND rootfs, `cmdline` with the
  root arguments) makes the hook (`kx_root`) boot it; `NAND kexec mmc --yes` the
  same back to the SD/MMC system (`root=PARTUUID=`). `/memreserve/` (PSCI code) becomes a
  `/reserved-memory/memreserve@ADDR` node, fdtput cannot write memreserve;
  on the next kexec those nodes are carried over too. Without that the
  reservation was lost after the 2nd kexec in a row, the kernel used the
  PSCI RAM, and a later kexec hung silently right after "Bye!" (seen once,
  needed a BMC reset; 3 chained kexecs fine since the fix). `bootargs` comes
  from `kexec --command-line`. Plus `regulator-boot-on` on every enabled node
  rail and its enabled supplies. The FIT DTB is clean, so marks of an earlier
  kexec never carry over. Checked with real dtc against the booted FDT of a
  v2.4 board: apart from these, identical. A new U-Boot fixup has to be added
  to `BMC_KEXEC_FIXUPS` (diff `dtc -I dtb -O dts -s` of both to find it).
- FIXED in the DTS (12/2026), network after kexec: the EMAC is clocked by
  its RMII PHY RTL8201F, whose reset PE10 (gpiochip0 line 138, active low) a
  kernel with `reset-gpios` on the PHY leaves asserted on the kexec shutdown.
  The next kernel resets the EMAC before the MDIO bus releases the PHY reset:
  `EMAC reset timeout`, no eth0, `unable to register switch`. After a SoC
  reset the pin is not driven, the PHY is out of reset.
  Fix: `images/turingpi2-buildroot.Workspace.d/patches/tp2bmc/0001-tp2bmc-dts-hold-the-RTL8201F-reset-released-with-a-gpio-hog.patch`:
  no `reset-gpios` on the PHY, a `gpio-hog` on PE10 output-high in `&pio`
  (`gpioinfo`: line 138 consumer `rtl8201f-reset`), released from the pin
  controller probe on, before the EMAC probes. Tested on v2.4 with direct
  `kexec -e` (same device shutdown, no openrc unbind): old kernel (with
  `reset-gpios`) -> old fails as above (control), old -> new, new -> old,
  new -> new and a SoC reset into new all with network. The former
  workaround (conf.d/kexec: unbind switch and EMAC, `gpioset` PE10 high) is
  removed; with the hog its `gpioset` fails (line busy).
  Testing on the BMC: `/etc` is read-only; bind mounts over conf.d files are
  gone again by the time init.d/kexec runs (after `mount-ro`).
- Supply chain of the node rails (atx-psu): after a kexec boot the kernel
  has no `regulator.N-SUPPLY` links for rails that were on (boot-on), so
  `kx_keep_list` also matches the `*-supply` phandle in the rail's `of_node`
  with the `phandle` of the other regulators.
- After a kexec the en lines come back as undriven inputs; the pull-up keeps
  a running node on, `board sync` drives them again.
- `/etc/conf.d/mmc` `RO=yes` (image default) makes the overlay read-only after
  every boot; `hw-poc.sh after` falls back to `/tmp`.

## en lines

- After a BMC boot the en lines are inputs that read 1 (pull-up). Undriven 1
  is not driven 1: an RK1 then boots, but its console does not reach the BMC.
  bmcli now only counts a driven line (`hal.gpio_driven`, `1*` in the status).
- RK1: en is the power button. A falling edge starts a clean shutdown:
  `reboot: Power down` after 2.7 s, the switch port link (`node1` carrier)
  drops after 4.2 s. Basis of `power shutdown`.
- CM4: what en does is not known (reset or enable input?). Do not use
  `power shutdown` on a CM4 before that is clear.
- Node consoles on the BMC: node 1 `/dev/ttyS1`, node 3 `/dev/ttyS3`, 115200.
  The CM4 bootloader prints timestamps in seconds since power-on, the RK1 has
  a root shell on its console: both prove whether a node was power cycled.

## Storage gadgets over UAS (01/2027, branch tpi2-gadget-uas)

Details and numbers: `docs/TuringPi2-Alpine/Storage-Gadget.md`, "UAS and
UNMAP". For work on the gadgets or `ops:msd`:

- Gadget config string `ACM+UAS;luns=N;...`: one interface, N LUNs (they
  come one after another); `ACM+MSD;...` is the `f_mass_storage` fallback
  (`ums.uas=0`). bmcli takes the disk count from `luns=` and re-counts on
  every poll of `wait_disks` (the RK1's maskrom device can linger at the
  first poll: it counted as 1 disk and msd returned after LUN0).
- No `wwn/vpd_unit_serial` on a LUN = no VPD pages = no UNMAP on the BMC
  (writesame_16). vendor_id/product_id: write with a newline.
- `f_tcm` needs our patches (UNMAP data direction; 256 KiB per command:
  CM4 `dwc2` hangs on a 512 KiB READ and the BMC takes the LUN offline).
- Safe UNMAP test: discard only sectors outside partitions (GPT gaps) and
  watch the node disk's discard counter, or a RAM disk LUN added at run time
  (`echo "0 0 N" > /sys/class/scsi_host/hostX/scan`; the uas host's
  proc_name reads "(null)").
- Mock: `mockctl uas 1` makes the gadgets UAS (RK1: LUN1 100 ms after
  LUN0).
- CM5 over UAS: not tested on hardware yet.

## Observed, not explained

- FIXED (local kernel patch): kernel BUG, switch driver vs. GPIO (6.18.63).
  `rtl8365mb_stats_poll`/`phy_state_machine` -> `realtek_smi_read`
  (bit-banged SMI under a spinlock) -> `gpiod_direction_output` ->
  `pinctrl_gpio_set_config` -> `pinctrldev_list_mutex` = `scheduling while
  atomic` when the mutex is contended, eg. by bmcli/gpioset; then the preempt
  count is broken, BUGs pile up, network and later the whole BMC degrade.
  Repro: `gpioget --as-is node1-en node2-en node3-en node4-en` in a loop,
  BUG within ~600 calls. Fix:
  `images/turingpi2-buildroot.Workspace.d/patches/linux/0001-net-dsa-realtek-smi-use-a-mutex-for-the-SMI-command-lock.patch`
  (priv->lock a mutex; all callers sleep anyway, the tp2 SMI arbiter takes a
  mutex right before). 3264 calls, no BUG. Upstream: no fix found (12/2026);
  sunxi `can_sleep` was discussed and rejected, a pinctrl core spinlock is
  open. Works for us in most cases, not more.

- Once the SD card of the BMC hung (`mmc_blk_rw_wait`, jbd2 and bmcli in D
  state) right when a node was switched on; only a reset helped. Not seen
  again in many power-ons since; kexec with no node powered is fine, so if it
  is a brown-out, it is at node power-on.

## Next (12/2026, in this order)

1. DONE (12/2026) msd: shorter waits, replaced by events where possible
   (`board.lua` usb profile, `ops:msd`): `settle_ms` 2000 → 500 and only
   if msd switched the node off (0 fails on RK1 and CM4, 250 works);
   boot pin held until the USB boot device is there (not 1 s); disks: as
   many as the gadget has mass storage interfaces (`ops:expected_disks`),
   `disk_settle_ms` only as fallback; usb-storage `delay_use` 0 during msd;
   the mdev hook takes the node from `/run/bmcli/msd` (written by msd,
   emptied by msd stop) instead of `bmcli node` (0.5 s per event, in
   parallel for disk and partitions: ~1.4 s), msd waits for the whole disk
   links (`link_timeout_ms` 3000). `msd 1` (RK1) 20.2 → 14.9–16.7 s, CM4
   19–22 s (spread on the node side), from on +0.5 s. Table in RK1-Storage-Gadget-PoC.md.
   Not changed: `power reset` off time (2 s), shutdown waits.
2. TuringPi2 v2.5: adapt bmcli. Done (12/2026), tested on a v2.5.1 board
   (our image 35db43e, the new bmcli from /tmp, the new mdev hook bound
   over the old one): power on/off/reset/shutdown and idempotence (CM4 in
   node 3, RK1 in node 4), board sync (adopts, idempotent), msd of node 3
   (CM4, eMMC + SATA, 18.9 s) and node 4 (RK1 gadget, eMMC + NVMe,
   14.3 s) at the same time, inventory of both, inventory from off. Open:
   the `bmc` service and the hook from a new firmware, a kexec reboot on
   v2.5 (the board has no reset circuit: only with a console), the
   rkdeveloptool conflict (mock only, one RK1 there). Hardware findings:
   - Rails inherited through the latch: after a BMC reset the latch keeps
     the rails (seen: debugfs `out hi` on slot3/slot4, shadow 0x1e7), the
     regulators read `disabled` (preserve-boot-state flaw, see Board facts),
     so `disabled` was a no-op. bmcli: `latch.rail_consumer`, rail from
     the shadow bit of the line the regulator holds (`hal.gpio_consumers`,
     gpioinfo; v2.5 slot1..4 = bits 4,2,3,1, v2.5.1 4,3,2,1), `on*`,
     adopted by sync and power (write `enabled`, no physical change).
     The kernel fix stays an idea (fixed.c syncing ena_gpio_state).
   - en after that reset: deasserted for all nodes; the RK1 in node 4,
     shut down before, came up again (en is its power button), the CM4 was
     held off (en). `power shutdown` of a partial node with link up now
     releases en and presses it (else it cut the rail of a running RK1).
   - USB boot lines PD12..PD15 (active low) are undriven inputs after the
     BMC boot and read asserted (physically low): power on would boot a
     CM4 from USB. sync and power on drive undriven ones to 0 (bmcd does
     `set_usb_boot(0, 0b1111)` at start).
   - RK1 clean shutdown on v2.5: link down after 16.7-18.6 s (prod OS),
     power on to SSH 105 s.
   - kexec reboot on v2.5 (12/2026): node state kept. Witnesses: the RK1
     OS uptime over SSH, the CM4 storage gadget's uptime over its ACM
     autologin shell (100 s against the BMC's 68 s after the reboot);
     shadow 0x187, regulators, en, status identical. The hub route line
     PG2 stayed at BMC (pinmux untouched by kexec, gpioinfo says input),
     the gadget stayed enumerated, but the `/dev/nodeN` links were gone,
     and the old hook in that image (no run files, old bmcli that knows no
     hub, 5 tries 1 s apart per disk event) probably caused a 57.6 s gap
     in the boot (dmesg 11 s -> 68.5 s, SSH at 82 s) with two nodes, 10
     disk events. Now the hook takes the node from the hub port first
     (sysfs only, no bmcli, no run file; tested on the board without
     /run files: both nodes linked, node 4's sdc/sdd swapped after the
     reboot handled), v2.4 keeps `/run/bmcli/msd` + the bmcli fallback;
     bmcli writes no `msd.nodeN` files any more. Second run: nodes 3 and
     4 in msd, witnesses on their UARTs (`hw-poc.sh before "3=msd
     4=msd"`, the gadgets' autologin shells): both kept running (uptime
     +111 s = the time passed). Standard witness now (12/2026):
     `hw-poc.sh before "N=uart ..."`: msd, then `node usb release` (v2.4;
     v2.5 keeps the link), uptime from the gadget's shell on the node
     UART. Both passed with firmware 8cbbb64 and kexec: v2.4 nodes 1
     (RK1) and 3 (CM4), v2.5 nodes 3 (CM4) and 4 (RK1): "kept, node kept
     running", uptime + the time passed, snapshots equal but the uptimes;
     v2.5 even the /dev/nodeN links came back (hook: hub port). v2.4
     (firmware 2026-12-04, kexec):
     node 3 in msd kept running (gadget uptime 66 -> 131 s) and, unlike
     expected, its USB route too: the mux and switch pins keep their
     levels over a kexec (pinmux untouched), the gadget's disks came back
     and the hook linked them (bmcli fallback, /run/bmcli/msd gone);
     a U-Boot reset should lose it (SoC pins reset; not tested). Open: the same
     with a U-Boot reboot (`touch /run/nokexec; reboot`): what U-Boot
     and the latch driver do to the en bits (after the earlier reset the
     en bits were deasserted). Do it with node 4 off or with the user's
     OK, a console attached (no reset circuit).
   - Boot kind: `/chosen/bmc-kexec` (from the kexec-load hook) marks a
     kexec boot, `bmcli board` prints it (`ops:boot_info`).
   - Source: bmcd 2.3.7 `hal/pin_controller.rs` (`UsbHub`), v2.5 DTS.
     `usb` profile in `board.lua` v2_5: route PG2 (`USB_SWITCH_V2_5`, 1 =
     BMC, else the USB-C "4XNODE USB_OTG" port), hub `05e3:0608` (DTS:
     ehci1 `hub@1`, `usb5e3,608`), node N on hub port N (`ops:node_port`,
     sysfs `<hub>.N`), node 1 source PG0/PG1 (0,0 = hub, 1,1 = its USB-A
     port), no mux, no `usb-port-power`, no `device_line` (only
     `node1-usbotg-dev` exists; bmcd never touches it on v2.5), `msd_max` 4.
   - Seen on the v2.5.1 board (bmcd running, read only): the hub is not on
     the BMC's bus while routed to the USB-C port (only the root hubs), so
     msd writes the hook's run file with the port again once the node's USB
     device is there. PG0..PG2 held as outputs by bmcd; debugfs
     (`/sys/kernel/debug/gpio`) showed PG2 = 0 with bmcd's config
     "alternativeport, node1" (`tpi usb status`): the hub's upstream on
     the USB-C port, so the USB-C port is the hub's other upstream (a PC
     there is the host of all four nodes), switched by PG2 against the
     BMC's host1 (ehci1/ohci1). Not known: whether the BMC's own OTG
     controller (musb, peripheral, UDC `musb-hdrc.2.auto`) reaches that
     connector, and USB-C VBUS/CC (no regulator for it in the v2.5 DTS,
     unlike v2.4's `usb-port-power`).
   - Node 1, USB-C (via the hub) and USB-A at once? Hypothesis from the
     ASCII diagram in bmcd `pin_controller.rs` (not a schematic, not
     tested): USB-A - switch A - switch B - node 1 line Y; switch A's other
     side a second node 1 line X, switch B's other side the hub. bmcd sets
     PG0/PG1 only together: 0,0 = Y on the hub, then USB-A probably on
     line X (a module with a second USB 2.0 port there, eg. RK1, would use
     both at once; a CM4 has one USB); 1,1 = Y on USB-A ("alternative
     port", X unconnected); 1,0 / 0,1 unused, unknown. Test: stick in
     USB-A at 0,0, check on node 1 (lsusb, dmesg) while a PC on the USB-C
     port sees node 1 behind the hub; then the mixed states. Also matters
     for the "USB-A port in msd" idea below. No `shadow`/
     `shadow_valid` in `gpio-latch` with its 6.8.12 kernel (LATCH column
     empty).
   - msd per node: `ops:msd_all` (each hub port), `msd_status(n)`,
     `usbboot_device(n)`, disks filtered by the port they hang off
     (`block_usb_dev`); `rpiboot -p <port>`; `rkdeveloptool` refuses with
     more than one Rockusb device ("Found too many rockusb devices"): msd
     fails naming the other nodes, inventory skips rci/rfi then
     (`ops:rockusb_others`). No run files on v2.5: the mdev hook takes
     the node from the hub port (`hub_node`, NODE_HUB_ID). cli: `msd start
     NODES` one after the other (v2.4 still one node), `msd stop NODES`.
   - Not done: parallel starts (one after the other now; two shells in
     parallel work, but `delay_use` is restored by the first to finish),
     the en/latch side is unchanged (as before, from the DTS and bmcd).
   - UARTs: the DTS aliases are the same on v2.4 and v2.5 (serial1..4 =
     uart2, uart1, uart4, uart5), so `/dev/ttyS1..4` = nodes 1..4 on both;
     bmcd's swapped list is for an older DTS where ttyS3 was uart3.
   - To test on hardware: msd/inventory per node, two at once, node 1 with
     its source switch, the hub's enumeration time after the route switch,
     the timings.

## REST API (decisions of the user 12/2026; built in steps 1-12)

- Level: CLI shaped resources, not hal calls (hal RPC would hand out root
  read/write/exec and needs hundreds of round trips for one `msd start`).
  The server runs ops; the client sends the command and renders the result
  with the same renderers as the local CLI.
- Exposed: `/api/v1/node/{status,power,usb,msd,inventory}`, `/api/v1/board/status`,
  `/api/v1/image/list` (12/2026, user: `image list` read only, `image` =
  list on the CLI only, add/upload
  and del/rm TODO), `node vlan`, `board network`, `board metrics`
  (12/2026); later `node flash`. CLI only: `board
  save|flush|restore|sync`. API only: `GET /api/v1/` (command tree and board
  limits: `msd_max`, `mux`, `hub`), `login`, `logout`, `/metrics`. The
  command tables mark what they expose (eg. `API = { "status", "on", ... }`),
  the router is generated from them, unmarked = 404. Exact names, no
  abbreviations.
- Format: JSON only (`lua5.4-cjson`). Switching actions accept only
  `Content-Type: application/json` (CSRF: the browser preflights it, the
  server never allows it).
- Errors: ops errors get a `kind`; `unsupported` -> 422 (eg. several nodes
  for `msd start` on v2.4, `msd_max = 1`, with the limit in the body),
  `busy` -> 409 (another node in msd, a start in progress, the lock taken;
  no queue, no waiting). Synchronous requests, the response carries the
  result and the collected events/notes. Live progress later (NDJSON).
- Server: own minimal HTTP/1.1 subset on luaposix (request line, headers,
  `Content-Length` body, `Connection: close`), fork per request. Known Lua
  servers checked (Alpine 3.24): lua-http only for Lua 5.1-5.3, Pegasus not
  packaged, copas/luv have no HTTP server, Turbo/OpenResty are LuaJIT,
  uhttpd-mod-lua is 5.1, lighttpd mod_magnet 5.5 and no PAM module.
- Logger (user, 12/2026): `log.lua`, one module for the CLI and the server,
  the syslog priorities emerg, alert, crit, err, warning, notice, info,
  debug (RFC 5424 0-7, the names `syslog.lua` already knows). Backends
  stderr (prefixes as today: `E:` err and worse, `W:` warning, `N:`
  notice, `I:` info, `D:` debug) and syslog (`syslog.lua`, the facility
  from `syslog_facility=`, the severity per message). Threshold
  `log_level=` / `BMCLI_LOG_LEVEL` / `api start loglevel LEVEL`, default
  notice for the server, warning for the CLI (`-v` = info). Replaces the
  hand written `io.stderr:write("W: ...")` in cli.lua and the
  `ops.on_note` output. Decided (user, 12/2026): switches (ops events)
  notice, also in syslog (today `local0.info`; only a filter on exactly
  info, eg. `local0.=info`, misses them then), waits and steps (ops notes) info, refusals (409/422)
  and failed logins warning, errors err, HTTP details debug; one access
  line per request at info (method, path, status, user, duration; never
  passwords, tokens or cookies).
- `bmcli api start [listen unix:PATH|ADDR:PORT ...] [log syslog|stderr]
  [loglevel LEVEL] [nosync]` (default log stderr); planned as
  `BMC_MODE=api`, built as `BMC_API=yes` (default since 8214fae, see the
  follow-ups below). The server never uses its own client (its contexts
  keep the local actions).
- Unix socket `/run/bmcli/api.sock`: its file mode is the auth (no
  `SO_PEERCRED` in luaposix). On start: socket answers -> refuse, else
  stale -> remove. Removed on SIGTERM/SIGINT. A local bmcli uses the API
  client when the socket exists (serialisation by the server); stale socket
  -> local with a warning; `--local` as escape hatch.
- Lock: a POSIX record lock (fcntl, see "Board lock") for switching actions (server and local CLI, closes the msd
  start race); read requests run in parallel.
- Auth over TCP (TLS later by an external proxy):
  * PAM via the checkpassword interface (fd 3: `user\0password\0time\0`,
    exit 0 ok, 1 bad, 111 temporary): `auth_cmd=`, default
    our helper (see "API auth"), `/etc/pam.d/bmcli-api` with `pam_unix`.
    Delay after a failed login.
  * Basic auth stays (curl, CLI client).
  * Sessions: `POST /api/v1/login` -> 32 random bytes hex, a file per session
    in `/run/bmcli/sessions/` (root only), cookie `HttpOnly;
    SameSite=Strict` or `Authorization: Bearer`; idle expiry by mtime
    (30 min), absolute by content (12 h); `POST /api/v1/logout`; expired files
    swept on login; `cookie_secure=no|yes` (yes behind the TLS proxy).
  * Static tokens: `/etc/bmcli/static.token.db`, 0600 root, edited by hand,
    plain tokens, lines `user:token:scopes`, `#` comments, several tokens
    per user. Scopes are prefixes of the API path: `metrics`, `node`,
    `board`, `images`, ... A user in `/etc/passwd`: its tokens (scoped) or
    PAM (full access); a user only in the db: only its tokens, scoped.
  * Local token (12/2026, after turingpi.xyz known faults "Anything on the
    board was trusted without a login", bmcd 2.48.0): a loopback peer is
    never trusted without a credential (it never was here). At every
    `api start` (SIGUSR1 re-exec included) a new 32 byte hex token goes to
    `/var/run/bmcli/local-token` (0600, temp file + rename; user decision:
    /var/run, `$BMCLI_RUN_DIR` when set, the tests), removed at stop.
    `Authorization: Bearer` with it: user `local`, full access, only from
    127.0.0.0/8, ::1, ::ffff:127.x; from elsewhere a failed login.
    `api_local_token=PATH|no`. The local CLI keeps using the unix socket.
- `/metrics` (Prometheus text, static token with scope `metrics`):
  names and labels as bmcd of the turingpi.xyz firmware (excavador-turing/
  bmcd, `bmcd/src/api/metrics.rs`, v2.52.0; user decision 12/2026), the
  ones bmcd lacks in the same `bmcd_` scheme. Power, rail, en driven, msd,
  USB config and boot pin, inventory info, RAM and disk bytes, port
  present, link, speed, rx/tx counters of `/sys/class/net/nodeN`, board
  info, scrape duration. Read only, no lock, never an inventory refresh.
  `bmcd_build_info` and `bmcli_build_info` (same version, first line of
  `/boot/build.meta`, else `unknown`): this is bmcli, the `bmcd_` names are
  compatibility glue. See "Metrics plan" above. `bmcli board metrics`
  (12/2026): `metrics.data` (the writer keeps each sample as data too),
  `A.board_metrics` (no lock, not routed: runs locally, as the endpoint
  reads only); a table (METRIC VALUE LABELS) if stdout is a terminal
  (luaposix isatty, `BMCLI_ISATTY=1|0` for the tests), else JSON
  (api.encode), `-y`/`--yaml` YAML (own emitter, strings quoted).
- Web UI: DONE (12/2026), see "Web GUI and docs" below. Node serial
  consoles in the browser later (SSH + picocom for now).
- Steps: (1) these notes; (2) DONE (12/2026, mock tests only) `log.lua`,
  cli.lua and ops output through it (changes now `N:`, `-v` also shows
  the waits); (2b) DONE (12/2026, mock tests only) actions.lua, cli.lua
  renders, error kinds in ops; (3) DONE (12/2026) board lock;
  (4) DONE (12/2026) `api.lua`, `http.lua`, see "API server" below;
  (5) DONE (12/2026) auth, see "API auth" below; (6) DONE (12/2026) `api
  start`, socket handling, `BMC_API=yes`; (7) DONE (12/2026, unix socket
  only) client, see "API client" below; (8) DONE (12/2026) `/metrics`
  (`metrics.lua`: actions.status, inventory, /sys/class/net/nodeN via
  hal.read, missing files left out; RAM binary units, disks 1e9; tested
  on tp24 through the daemon); (9) DONE (12/2026) tests on the mock
  (existing cases once more through the client, same output; 409/422,
  auth, sessions, tokens, stale socket, metrics); (10) DONE (12/2026)
  packaging: `lua5.4-cjson`, `linux-pam`, the checkpassword build, guarded
  `update-rc`; (11) DONE (12/2026) hardware v2.4 and v2.5; follow-ups
  (branch bmcli-api/10-reexec-sync, below); (12) DONE (12/2026) docs
  pass; then (user, 12/2026) a basic pentest of the core, merge to main,
  (12c, 12/2026) a security audit with the Cloudflare skill
  (`../sec-audit-pentest/`), (13) a web UI PoC, then production use on a
  third board.
- API server (step 4, 12/2026): `http.lua` (HTTP subset over a luaposix
  fd: Content-Length only, `Expect: 100-continue` answered, 16 KiB head,
  64 KiB body, 10 s), `api.lua`: `api.routes(cli.commands)` from the `API`
  marks of the command tables (method, `call` into actions.lua, `req`,
  `seconds`, `fields`; `status` also on the table's path), `api.handle(req,
  env)` (a fresh ctx per request via `env.context`, its log collected into
  the answer at info, unknown fields 400, POST only with
  `application/json` 415), `api.listen`/`api.serve` (fork per connection,
  access line at info: peer, method, target, status, user, ms; SIGTERM
  removes the unix sockets). JSON: cjson only decodes (numbers come as
  floats: `parse_nodes` takes 2.0), encoding is our own (cjson 2.1.0
  writes empty tables as {}, no array mark): empty -> [], node maps ->
  objects, keys sorted. Tested on a v2.4 board by a Lua snippet (no `api
  start` yet): GET /api/v1, node status, power on/off 3, 422 for msd 1,3.
- API auth (step 5, 12/2026): `auth.lua`, `env.auth` of `api.handle`
  (`check`, `login`, `logout`). checkpassword-pam (2003) is not in Alpine:
  own helper `src/bmcli-checkpassword-pam.c` (~90 lines, same interface,
  `SERVICE [PROG ARGS]`, pam_authenticate + pam_acct_mgmt), compiled in
  `150_bmcli_install_pkgs.sh` (gcc, musl-dev, linux-pam-dev as a virtual
  package, removed again) to `/opt/bmcli/libexec/`. Alpine's linux-pam
  has no `/etc/pam.d` (only `/usr/lib/pam.d/base-*`): 350 creates it with
  `bmcli-api`. Unix socket: no auth (user "unix"). Static token users are
  not checked against `/etc/passwd`: a token always gives its scopes, a
  PAM login always full access (so a db-only user can only use tokens).
  A token user is set before a 403, so the access log names it. Tests:
  `tests/auth.lua` with `tests/checkpassword.lua` (admin / s3cret, user
  "broken" -> 111). On tp24 (TCP, real PAM, a local user): Basic, login,
  cookie, Bearer, logout, scopes; a wrong password takes ~3 s (pam_unix
  ~2 s + fail_delay_ms 1 s).
- `api start` (step 6, 12/2026): cli.lua `apicmd.start` builds the
  server logger (stderr or syslog; in stderr mode the CLI's syslog
  backend added for the changes), per request a fresh `M.context` with a
  logger sharing those backends, auth from `api_*` config keys;
  `api.run` opens the listeners (`api.unix_free`: refuse when a server
  answers, remove a stale socket), serves, logs start/stop at notice. An
  explicit `listen` replaces `api_listen` (no implicit unix socket).
  Service: `BMC_API=yes` (orthogonal to `BMC_MODE`, not a mode `api` as
  planned: restore + API works), start-stop-daemon with pidfile,
  `--wait 1000`. Tests: `tests/apistart.lua` (process level). On tp24:
  service start/stop, stale socket after kill -9, syslog lines.
- API client (step 7, 12/2026): `client.lua`, an actions.lua look-alike
  (`client.new(path, cli.commands, actions)`: routed calls through the
  socket, the others from actions.lua via __index); cli.lua calls
  `ctx.actions.x` (M.context sets the local module, `M.use_api` in M.main
  swaps in the client; the server's per-request contexts never do). The
  route of a call: the one whose `req` fits, shortest path. JSON undone:
  integral floats -> integers, keys "1".."n" -> integer keys. The answer
  log: `dry` lines (api.lua marks them) to stdout, the rest to the local
  stderr backend only (no second syslog line); `each` per result node
  after the answer; the error answer carries `exitcode`. Probe: ECONNREFUSED
  = stale (warning, local), EACCES etc. = quietly local. Test in run.sh:
  22 commands local vs through a mock server, identical transcripts. On
  tp24: `bmcli node` == `bmcli -L node`, power on/off 3 via the daemon,
  one syslog line per change. Not done: a remote client over TCP
  (`api_url=`, token): ctx needs the board profile from `GET /api/v1` and no
  local HAL; later, with the web UI work.
- Power output (12/2026, user's format, branch bmcli-api/09-power-output):
  `print_power` prints a block per node, `nodeN:`, `  STATE: NEW # < OLD`
  (`# < OLD` only when changed), `  CHANGED: YES|NO`, `  ACTIONS:` with -v,
  `  TIME:` with -t. A change can keep the state (reset: on # < on; en
  driven again: off # < off). tests/run.sh: `expect_power N STATE [OLD]
  [ACTIONS]`, -v on the commands whose actions are checked. The bmc
  service's `log_lines` drops the blocks with `CHANGED: NO`.
- Packaging (step 10, 12/2026): image built from bmcli-api/09 (b711a27):
  /opt/bmcli/libexec/bmcli-checkpassword-pam (5.4 KB, armv7, gcc and
  linux-pam-dev removed again), /etc/pam.d/bmcli-api, libpam, pam_unix,
  lua5.4-cjson, /opt/rockchip/bin/log -> /dev/null; bmcli files equal to
  the branch; +37 KB. Helper checked in an image chroot (bin/IRun) with a
  real PAM user: ok 0, wrong password / unknown user 1, PROG run. Not
  flashed (tp24 was put on the main image 3e8a1a7 with a read-only root).
- Hardware (step 11, v2.4, 12/2026): tp24 on the image of bmcli-api/09
  (b711a27, OS update from /tmp, kexec, 29 s). Root read-only there
  (/etc/conf.d/mmc RO=yes), so no config change: `bmcli api start` by
  hand (BMCLI_API_LISTEN, BMCLI_API_TOKENS in /tmp). Passed: client ==
  `-L`, power on/again/off node 3 through the client (new output), 422
  msd 1,3, TCP 401 (wrong Basic ~3.3 s), token scopes (200, 403),
  /metrics with a metrics token (0.45 s), SIGTERM removes the socket,
  stale socket -> local with a warning. Not on hardware: a PAM login
  (no writable /etc/passwd; chroot test above), BMC_API=yes in the
  service (conf.d read-only; tested on the dev overlay in step 6).
  Seen: with RO=yes the first change warns "state not saved: cannot open
  /var/lib/bmcli/state.tmp" though the cache was saved (the flush
  failed): print_saved should say "not flushed" (fixed: 927f12f, and
  through the API the client no longer shows the server's state
  problems, the server logs them).
- Hardware (step 11, v2.5, 12/2026): tp25 on the image 927f12f (OS update
  from /tmp, kexec, 32 s), overlay rw for the test (user OK), reverted
  after. Passed with BMC_API=yes in the service: client == `-L`, power
  on/again/off node 3 (new output), msd start/stop 3 through the client
  (rpiboot, 9.7 s), TCP: Basic and session login by real PAM (cookie,
  Bearer, logout), token scopes, /metrics (0.38 s), service stop removes
  the socket, kill -9 + restart removes the stale one. `usb release` is
  not available on v2.5 (exit 2, same through the API); msd stop leaves
  the hub to the BMC (set back by hand).
- Follow-ups after step 11 (12/2026, user requests; branch
  bmcli-api/10-reexec-sync, not plan step 10): the client shows the
  server's reports marked "api: " (W:/E:, server also logs state
  problems); -v route line first ("hal X, board Y (model), through the API
  unix:PATH" | "local (...)"); `api start` syncs first (in a forked child:
  the mock HAL caches its state in memory, a sync in the server process
  made forked requests start stale), `nosync`; SIGUSR1 = re-exec (same
  pid, env BMCLI_API_REEXEC=1, synced again: user: a sync after a restart
  must change nothing, else a logic issue -> warning); init: BMC_API=yes
  is the default (user), the daemon replaces the sync step (after a
  restore), `reload` = USR1. A mode `api` was tried and dropped (user: the
  modes are where sync/restore live). Hardware: tp24 (overlay copy) and
  tp25 (image eff98ce): route line, marked error, power 3, reload (same
  pid, 2nd sync without changes), stop.
- Lab pitfall: overlay copies "same as the image" left by a test hide the
  next image's version of that file (tp25 conf.d/bmc, shadow): after a
  test, set such files back after the next update too (`cat /rom/F > /F`).
- Pentest, basic, of the core (12/2026, branch bmcli-api/12b-pentest; a
  mock server over TCP, raw socket probes: scratch script, not kept).
  Held: scopes against `..`, `%2e%2e`, `%2f`, `//`, `%00`, `;`, case,
  trailing `/` (exact route lookup after the check, both on the same
  decoded path); session token only 64 hex (no path in the cookie or
  Bearer); token compare constant time; NUL in user/password refused; POST
  only with `application/json` (text/plain, form, `jsonx` 415: no CSRF by a
  form), GET never switches, no CORS; JSON depth (cjson 1000), arrays,
  strings, unknown fields 400; nodes validated (inf, 3.5, -1, `3;id`);
  Transfer-Encoding 501, duplicate Content-Length 400, body 413, head 431,
  10 s timeout for junk and TLS hellos, pipelining ignored; the access line
  uses the raw target (no CR/LF). Fixed: (1) `delay`/`timeout` without a
  limit (1e999 = inf, 1e9 s): the board lock held for decades by a
  `node` token; now 0..3600 s in actions.power (CLI too) and finite in
  api.lua. (2) No limit on request processes (fork per connection, 3 MB
  RSS each, idle ones live 10 s: OOM on the 116 MB BMC) and brute force
  in parallel (40 guesses in 1 s, fail delay per process): TCP only,
  `api_max_conn` 16 (503 at once, no fork, half closed and closed 1 s
  later: closing with the request unread resets it), `api_max_fail` 10
  per address and minute (the request process exits 3 on wrong
  credentials, the server counts), then 429. (3) Failed logins only an
  info access line without the name: now a warning with peer and name
  (control characters replaced). (4) Content-Length took `0x10`, `1e3`;
  the 16 KiB head limit could be passed by one read. (5) user+password
  over 480 bytes went to the helper (512 byte buffer, exit 2 -> 503, no
  delay, not counted): now refused as wrong. Open: who may log in (every
  PAM user, root too: restrict in /etc/pam.d/bmcli-api, user decision);
  slowloris: 16 idle connections block TCP for 10 s at a time (unix
  socket unaffected); the lockout hits every client behind one address;
  TLS only by a proxy (then the limits see the proxy's address: needs
  X-Forwarded-For handling or limits in the proxy); static tokens in
  plain text; a long action holds the lock (by design, `busy` 409 for the
  others); internal error messages name Lua file paths (to logged in
  clients only).
- Security audit (12/2026, branch bmcli-api/12c-sec-audit-pentest):
  Cloudflare security-audit skill, quick profile, on main 10e50a0;
  results in `../sec-audit-pentest/2026-12-06-bmcli-run-1/` (REPORT.md;
  index and how to compare runs in `../sec-audit-pentest/README.md`).
  Confirmed, fixed on bmcli-api/12d-sec-fixes (with regression tests):
  Lua modules from the cwd (`bin/bmcli` kept `./?.lua`: now absolute
  paths only), quadratic header trim before auth (`http.lua` parse_head:
  now gsub + byte loop), sessions not revalidated after a password
  change or lock (`auth.lua`: the session file has a third field, an
  FNV-1a mark of the shadow password field and expiry, "-" for users not
  in shadow (not checked again), "!" if locked/expired at login; old
  two-field files are refused). Hardware (tp24, tp25, overlay copies,
  12/2026): a planted cjson.lua in /tmp not loaded; a 16 KiB
  "X: a<spaces>b" header 0.011 s CPU natively (the image's old parser
  12.4 s); the root mark reads the real /etc/shadow. Open leads: newlines in node USB strings in the
  state file, the failed-login table never shrinks. Deferred: node
  detection by USB id only. Put later runs next to it.
- Open for later: read-only vs switching scopes. (`node vlan`: done,
  see "Node VLANs and board network".)
- TODO (user, 12/2026): `image add|upload` (streamed body past http.lua's
  64 KiB limit, or scp to `/mmc/<SBC>` and only a listing; space on /mmc,
  name checks as `node boot`), `image del|rm` (a switch: board lock; never
  an image in use by a running flash or boot). Both CLI and API; scope
  `image` then covers read and write (see read-only vs switching scopes).

## Node VLANs and board network (12/2026, branch bmcli-net-gui)

- User decisions: plain VIDs are tagged, the untagged one with the
  keyword `pvid VID|none`; `add pvid` only on a port without a PVID
  (else kind state, nothing changed on any node given); `del` also
  `remove`, `rm` (CLI aliases, HIDDEN in completion, only `.../vlan/del`
  in the API); mode and uplink VLAN changes apply at once with rollback
  (try/confirm, like `netplan try`).
- `net.lua`: VIDs (parse, format, `none`), the config as state keys
  (`nodeN_vlan_pvid|tagged`, `net_mode`, `net_bond_mode|hash|lacp_rate`,
  `uplink_<ge0|ge1|bond0>_vlan_pvid|tagged`; absent = the live config
  adopted, SOURCE `switch`), `net.live` (mode from ge0's master),
  `net.change` (the rules), `port_apply` (`bridge vlan del`, then add),
  `mode_apply` (bond recreated when its mode differs; a port leaving the
  bridge loses its VLANs, they are put back), try/confirm/revert with
  `$BMCLI_RUN_DIR/network.pending` and a detached timer (`hal.spawn_detached`:
  `setsid sh -c 'sleep N; exec bmcli -L board network revert ID'`,
  `BMCLI_LOCK_WAIT=60 BMCLI_NET_TIMER=1`: only that variable marks the
  timer's call, not the id, which the GUI's Revert sends too); a revert by
  the timer never kills the timer (same process group), a manual one does (`hal.kill_timer` checks the
  cmdline first). A failed try reverts at once ("(reverted)"); if that fails too, the try stays pending for its timer (audit run-2).
- hal: `net_show` (`ip -j -d link show` + `bridge -j vlan show`, cjson),
  `net(argv)` (only `ip`, `bridge`); mock: a link table (masters, bond,
  VLANs per port), `/mock/net_fail` makes commands (or "show...") fail,
  `mockctl.lua net`. Unit tests: `tests/net.lua`.
- Bond modes: only what `rtl8365mb_lag_can_offload` takes (BMC-Firmware
  net-dsa 0014-0016): 802.3ad, balance-xor; hash layer2, layer2+3; lacp
  slow|fast; miimon 100. Details in Hardware.md.
- `board sync` applies the stored node VLANs and, with `net_`/`uplink_`
  keys stored and no try pending, the mode and uplink VLANs (no try at
  boot: it is the confirmed config). `board save` writes `ifaces.lua`'s
  ifupdown-ng files (node1..4, ge0, ge1, bond0, sw0) into
  `BMCLI_IFACES_DIR` (default `/etc/network/interfaces.d`), only the ones
  that differ; read-only: a warning. The seed files of
  `273_seed_config.sh.d` are in the same format (a first save changes
  nothing). ifupdown-ng's bond executor passes every `bond-*` option to
  `ip link add type bond`, the bridge executor reads the port stanza's
  `bridge-pvid` (as "pvid untagged"), `bridge-vids`.
- Hardware (tp25, v2.5.1, 12/2026; the v2.4 lab board had no route):
  bmcli copied to `/run/bmcli-test`, run with `-L` (the image's API
  daemon untouched), `BMCLI_IFACES_DIR` in /run. Passed: read-only views
  == `bridge vlan show`/links; node VLANs on node 2 (add, the refused
  `add pvid`, rm/remove, set) == the switch; `board save` == the repo's
  seed files; uplink VLAN try on ge0: the detached timer reverted after
  15 s (logread), busy while pending, confirm stops the timer and
  stores; mode bond (802.3ad, layer2+3) with the session on ge1: one
  missed probe while switching, then reachable through bond0 without an
  LACP partner ("No 802.3ad response", ge1 alone in aggregator 2), the
  driver offloaded it ("LAG hash map", "LAG bridge uplink fixup", "LAG
  VLAN sync: mirrored 1 VLAN(s) ... members 0x60"); the timer went back
  to bridge after 60 s with the VLANs. API server from the copy on
  127.0.0.1:8081 (static token in /run, `nosync`): `/` 302, `/gui/`,
  401 without credentials; the GUI by Playwright through a socat relay
  (`ssh tp25 nc 127.0.0.1 8081`: the BMC's sshd has
  `AllowTcpForwarding no`): every page, a VLAN change and back. Found:
  a stray "false" on Health without NAND (fixed). Afterwards the test
  keys removed from the cache, VLANs as before.
  The kernel patches 0020/0021: in the image since dec5b31, active-backup
  tried on tp25 (see the PR 270 TODO).
- TODO bonding tests on hardware (user, 12/2026; on tp25, not on tipi:
  tipi links upstream and tp25):
  - active-backup failover both ways with ge0 and ge1 cabled (pull the
    active port's cable, then put it back: the switch's gate follows,
    traffic does not go through the CPU port, the session survives).
  - 802.3ad with a real LACP partner (ask the user for the wiring),
    both hashes, lacp slow and fast.
  - balance-xor against a static LAG.
  - tagged VLANs over bond0 (uplink VLAN add) and a tagged client on a
    node behind it.
  - a try that loses mgmt (the timer brings it back), a reboot while a
    try is pending (boots the old config), `board sync` of a stored bond
    at boot.
- Status rows: PVID and VLANS columns; VLANS is 9 wide, a longer list
  pushes MSD to the right (seen: `10,20,22,23`).
- TODO (user, 12/2026): kernel patches of excavador-turing/BMC-Firmware
  PR 270 ("Add RTL8370MB-CG switch QoS and fast port counters", open,
  base `hive`, head c0a86c4; target 6.18.67, after net-dsa 0001-0019),
  for the byte counters and active-backup bonding, not to enforce QoS:
  - `net-dsa/0020-...-add-TP2-port-QoS-and-octet-sampling.patch`: header
    `rtl8370mb_tp2.h`, `tp2_setup`/`tp2_teardown` around the stats setup,
    gated on `turing,pi2` + chip 0x6368 ver 0x10. Wanted: `tp2_octets`
    (sysfs, root, read only: per port node1..4, ge0, ge1 `label ns in
    out`, raw `ifInOctets`/`ifOutOctets` of the MIB, read under
    `mib_lock`). Not wanted: `tp2_qos` (per port in/out rate registers,
    priority, ingress excess dropped instead of PAUSE, its own 120 s
    try/confirm) and the init script `S93tp2qos`. Never write `tp2_qos`
    from bmcli. DONE (user, 12/2026: the patches complete, the QoS not
    configured in userland yet): both in
    `images/turingpi2-buildroot.Workspace.d/patches/linux/` unchanged,
    without `S93tp2qos`; they apply on 6.18.71 after net-dsa 0019.
  - `net-dsa/0021-...-active-backup-offload.patch`: `.port_lag_join|
    change|leave` -> `rtl8365mb_ab_*`; a LAG with tx_type ACTIVEBACKUP
    offloaded by the MSTI 0 gate of the backup port (the active port by
    `lag_tx_enabled`), hash LAGs as before; `tp2_active_backup` sysfs
    (always 1) to detect it. Needs 0014-0016 and 0020.
  - DONE (12/2026) bmcli `active-backup`: `net.bond_modes(o)` adds it
    when `net.AB_FILE` (`/sys/devices/platform/ethernet-switch/
    tp2_active_backup`) exists (mock: `mock file` it), `net.hashed()`:
    no `xmit_hash_policy`, no `lacp_rate` (refused when given, `lacp`
    also for balance-xor), miimon 100, no `primary` (the first member
    with a link becomes active; bond0 is made again on a mode change).
    linux hal reads `active_slave`, the status says "active ge1", the
    GUI gets `bond_modes` from `GET board/network`. Hardware (tp25,
    v2.5.1, image dec5b31, bmcli from /run, 12/2026): tried, the driver
    logs "active-backup: port 5|6 under ASIC gate control", the session
    stayed up on ge1 (ge0 has no cable there: no failover test yet),
    the timer reverted to bridge with the VLANs; confirm, `board save`
    (bond0 file without hash/lacp), back to bridge. tipi (v2.4, the same
    image) shows the three sysfs files, `tp2_qos` idle; tipi is the link
    between upstream and tp25: no network tests there (user, 12/2026).
    Open: failover with both uplinks cabled (see the bonding TODO).
  - DONE (12/2026) `tp2_octets` in the metrics:
    `bmcd_switch_port_{rx,tx}_octets_total{port,kind}` (bmcli only, the
    `bmcd_` scheme), next to the netdev `..._bytes_total`; rx = ifInOctets
    = received by the switch on the port (checked on tipi node4: in ~
    netdev rx_bytes). Read at the scrape (the netdev ones are the
    driver's poll), FCS included; no file: left out. GUI Switch page:
    "switch rx / tx". tp25 (12/2026, ~17 min up, light traffic): ge1
    switch rx 2504100 / tx 49500, netdev rx 1745517 / tx 32932: the
    switch counts ~1.45x more (FCS alone is 4 bytes a frame: not all of
    it; the netdev counters may start later or leave frames out). Not
    explained yet; compare under load.
  - Untested upstream on a board (failover both ways, tagged VLANs,
    LACP, reboot); seen there: an RK1 TX watchdog timeout under a large
    rate mismatch, gone with PAUSE off on the node. Test on the lab's v2.4
    board only.

## Web GUI and docs (12/2026, branch bmcli-net-gui)

- API below `/api/v1` (user: `/v1` dropped, 404; `/metrics` stays),
  static files before the auth check (`api.static`): `/` -> 302 `/gui/`,
  `/gui/*`, `/docs/*` from `api_www=` (default `/opt/bmcli/www`), GET and
  HEAD, decoded path `[%w._/-]` only, no `.`/`..` segment, no `//`,
  regular files, no symlinks (lstat), CSP `default-src 'self'`, nosniff,
  `X-Frame-Options: DENY`, `Cache-Control: no-cache`.
- `www/gui/`: index.html, app.css, app.js (one ES module, no build, no
  CDN; CSP: no inline code or styles, CSSOM `el.style` is fine). Layout
  after the turingpi.xyz fork demo (sidebar groups, cards, tiles, confirm
  dialogs, a pending-change banner). A subsection is one `sub(section,
  id, title, render)` entry; `render(el)` builds the page once and
  returns `refresh()` (polled every 5 s while visible, never during an
  action). Sends `X-Requested-With`: the server leaves out
  `WWW-Authenticate` on its 401 then (no browser Basic dialog over the
  login form). Node maps come as an array when the keys are 1..n
  (`byNode`). `inventory/show` answers 404 when nothing is stored.
- Header (user, 12/2026): breadcrumb left; right, from the right: the
  user bubble (initial, name, "log out" below; "Logged out" on the login
  form, a 401 clears the user), the light/dark switch, the docs link. No
  Board › Session page and no Docs group in the sidebar any more. Logged
  out the sidebar is empty (no sections, last actions hidden and cleared,
  no board name; no action logged after a 401). The sidebar follows the
  theme too (light grey in light mode, user 12/2026). The brand row and
  the header share `--bar-h` (54 px, user: the smaller one), so their
  bottom lines align; `.brand` is `flex: none` (the sidebar's flex column
  shrank it). Themes `40c3` and `40c3-light` (user, 12/2026): the 40C3
  style guide (CC0; light after its "Light Interfaces" page, the "+4
  light colours" of its changelog are not in v1.4); the switch cycles
  light -> dark -> 40C3 -> 40C3 light and shows the next one. Fonts in
  `www/gui/fonts/` (WOFF2 from the design package, Hack without italics,
  licence texts next to them, `bmcli/LICENSES.external.md`): Jersey 10
  is OFL, Hack is MIT + Bitstream Vera (not OFL). The server types
  `.woff2` as `font/woff2`; 350 installs `www/gui` with subdirectories.
  Numbers and units joined by a no-break space (Hack is wide). Theme:
  colours as `light-dark()`, `color-scheme` follows the browser unless
  `data-theme` on `<html>` (localStorage `bmcli_theme`, dropped when the
  choice equals the browser's).
- `GET /api/v1/board/metrics`: `A.board_metrics` routed (scope board);
  so `bmcli board metrics` goes through the API socket too (same output).
- Checked (12/2026) on the mock: API server in the image (IRun, TCP,
  `tests/checkpassword.lua` as auth), Playwright Chromium: login (wrong
  password), every page light and dark, power on/off with the dialog,
  the PVID refusal as a toast, network try -> banner on every page ->
  confirm, logout, the docs pages and links. Not yet in a real browser on
  the BMC.
- Docs: `bmcli/docs/{index,README,API,Hardware}.md` + `docs.css`,
  rendered at build (`src/render-docs.sh`: lowdown standalone, raw HTML
  dropped, `.md` links -> `.html`, a link bar).

## Ideas, not done

- `bmcli board usb` (user idea, 12/2026): the USB routing alone (today the
  first line of every status view): v2.4 switch, mux, port power, the
  usbotg-dev lines; v2.5 hub route, node 1 source, the hub's ports. What
  each revision can connect and three CLI options (recommended: links
  declared by the board profile, `board usb link ...`):
  `docs/TuringPi2-Alpine/TuringPi2-USB-Routing.md`.
- Commands for one revision only (user idea, 12/2026), eg. v2.4: node USB
  to the USB-A port, node as USB host; v2.5: node 1 to its USB-A port, the
  hub to the USB-C port. The user wants them abstracted via the HAL later;
  suggestion: the board profile says what the board supports (as now
  `u.mux`, `u.hub`, `msd_max`), the cli offers and refuses by that, and the
  API client gets the limits from `GET /api/v1/`, so it needs no revision of
  its own.
- v2.4 USB (user question, 12/2026): point to point, one node at a time
  (mux), routed to the BMC or the USB-A port; the node's usbotg-dev line
  picks node as device (msd, flashing: BMC is host) or as host. The BMC
  as USB device to a node (its OTG port as gadget) is not tested.

- msd for a Jetson Orin (user idea, 12/2026; the lab's v2.5.1 board has
  one in node 1, not to be touched yet): if the node's boot line
  (`nodeN-rpiboot`) reaches the Jetson's FORCE_RECOVERY pin, as it reaches
  the RK1's maskrom and the CM4's nRPIBOOT (the Turing Pi docs flash
  Jetsons with "tpi usb flash", which sets that line), the Orin comes up in
  USB recovery mode (APX, `0955:7323`/`7423` Orin NX, `7523`/`7623` Orin
  Nano). NVIDIA's own "initrd flash" (`l4t_initrd_flash.sh`) then RCM
  boots a kernel + initrd that exports the eMMC/NVMe as USB mass storage,
  which is what msd needs. Open: the RCM boot tools (`tegrarcm_v2`,
  `tegraflash.py`, signing) are x86_64 binaries plus L4T blobs, no armv7
  build for the BMC (qemu-user on 116 MB RAM?, an open source RCM loader
  for T234?), the blobs' license; meanwhile a PC on the USB-C port
  (v2.5, route PG2 = 0) can do it with the boot line set by bmcli.
- Discard/TRIM of a node's disks in msd (user idea, 12/2026). Not through
  the storage gadgets: `f_mass_storage` (both gadgets, configfs
  `mass_storage.usbN`) implements no UNMAP and no WRITE SAME (checked in
  6.18.66 `drivers/usb/gadget/function/f_mass_storage.c`), and on the BMC
  usb-storage sets `skip_vpd_pages` and `no_write_same` (`scsiglue.c`), so
  sd never enables discard on `/dev/nodeN/*`. Ways around it:
  * the gadget's ACM console (ttyGS0 with a getty on the node, `ttyACMx` on
    the BMC): run `blkdiscard` (whole device or ranges, eg. before writing
    an image) on the node itself; `fstrim` needs a mount on the node, only
    while the BMC has nothing of that disk mounted. Check that the gadget's
    busybox has `blkdiscard`/`fstrim`. Could become `bmcli node msd trim
    NODES [DISK]` (find the ACM tty by the node's USB port).
  * `f_tcm` (LIO target gadget, iblock backend with `emulate_tpu`) may pass
    UNMAP, plus `provisioning_mode` set to `unmap` by hand on the BMC
    (`/sys/block/sdX/device/scsi_disk/*/provisioning_mode`); untested, more
    work, other gadget config.
- `bmcli image [list|ls] [sbc SBC] [kind KIND]` (done 12/2026, user's
  grammar): `ops:images()` over `gadget_dirs`/`<SBC>`, kind by name only
  (`ops.image_kind`: img `*.img[.COMP]`, tar `*.tar[.COMP]`/`.tgz`...,
  usbboot `*.usbboot.bin`), `hal.files()` (one `find -L ... -exec stat`).
  `actions.image_list` (sbc, kind exact), API `GET /api/v1/image/list`
  only (user: no `/api/v1/image`; `image` = list is the CLI's DEFAULT;
  `M.commands.ALIASES` keeps `img` out of the routes); completion offers the values (`VALUES` entries
  that are lists). Not done from the idea: the type by magic (compression
  `1f 8b`, `fd 37 7a 58 5a`, `28 b5 2f fd`, `BZh`, `04 22 4d 18`; tar
  `ustar` at 257, MBR `55 aa` at 510, GPT `EFI PART` at 512). Follow-up:
  write an image to a node in msd (`/dev/nodeN/mmcblk0`), eg. after a
  discard.
- Big image: a firmware variant that ships the storage gadget blobs (CM4
  and RK1, ~23 MB together) in the image, eg. `turingpi2-alpine-big`, so
  `msd`/`inventory` work right after flashing, without copying them to
  `/mmc/<type>/` by hand (`output/turingpi2-alpine.mmc-data.seed.tar.zst`; the
  flat `output/turingpi2-alpine.img` has them in its mmc-data partition). bmcli
  already looks in the image's `/opt/bmcli/lib` after `/mmc`. A smaller RK1 loader helps (drop the
  unused `FlashData`/`FlashBoot` entries of `rkboot_pack.py`, which double
  the file).
- Remote API client (over TCP, `api_url=`, token): not done, see "API
  client" under "REST API".
- USB-A port in msd/inventory (user idea, 12/2026, not to implement yet):
  after the node booted via msd, switch the USB routing from the BMC to the
  USB-A port and detect what is plugged in (eg. a USB stick on node 1: not
  seen by the RK1 gadget today, its USB0 goes to the BMC, the USB-A port
  has no power while routed to the BMC). Needs: the gadget's USB0 as host
  then (dwc3 role switch: `dr_mode` is fixed to peripheral in its DTB, the
  gadget kernel has USB host off) and a way to report back without the
  USB link to the BMC (node UART, eg. ttyS1, or switch back and export it
  as one more LUN). Check how the v2.4 mux routes the USB-A port first.
- Rescue boot: boot a node into an Alpine based rescue system from RAM,
  nothing written to the node (like the storage gadgets), with a shell,
  network and tools for the node's disks.
  * additionally in an isolated VLAN: the node's port on the board switch
    (rtl8365mb, DSA on the BMC) in a VLAN with only the BMC, so the rescue
    system is not on the user's network.
  * how to get it there, open questions:
    - over USB as the gadgets: `rkdeveloptool db` (RK1) and `rpiboot` (CM4)
      can load kernel + initramfs (that is what the gadgets do). Size
      matters: `db` of the RK1 gadget took 2.45 s for 5.7 MB including the
      DDR init; a rescue initramfs of tens of MB needs measuring.
    - netboot: the loader loaded via USB only brings up U-Boot (RK1) or the
      firmware (CM4), which then boots from the network: U-Boot PXE/TFTP
      (needs the RK1's Ethernet in U-Boot), iPXE (as an EFI binary from
      U-Boot), GRUB network boot (also via U-Boot EFI); CM4: its EEPROM
      network boot (`BOOT_ORDER`), or rpiboot serving only the
      bootloader. TFTP/HTTP server and DHCP on the BMC, in the isolated
      VLAN.

- Export the disks of a node in msd on the BMC's own USB gadget (OTG port,
  `g1` of service `otg`, `mass_storage.0` with `lun.0..7`) to a PC, as `tpi
  advanced msd` does. It was in bmcli (b629012 exported every disk by
  default; then `msd NODE export DISKS`: disks by node name, BMC device,
  `/dev/nodeN/x` or `all`, without it nothing, a node already in msd got its
  LUNs released). Removed 12/2026: never tested on hardware (no PC on the
  OTG port in the lab). Get it from git history (`ops:gadget_export`,
  `gadget_unexport`, `ops.pick_disks`, cli `msd ... export`).
  Test plan of the user: wire the BMC's OTG port to the USB-A port of node 1,
  `msd 1` with the RK1 storage gadget, export its disks: the node then sees
  every disk it shared once more as USB storage. That re-appearing disk is
  no problem, the gadget's `/init` set up the LUNs once and does not run
  again. Then md5sum check, 8 blocks of 1 MB (also the benchmark): write
  on the BMC to the gadget block device of the node (`/dev/nodeN/x`), read
  on the node from the directly attached device (eg. `mmcblk0`), compare;
  and the other way round. Needs USB host and `usb-storage` in the RK1
  gadget kernel (`rk1-mass-storage-gadget64.build.sh.d/kernel.config` has USB host off), and the USB
  routing so that node 1 is a USB device towards the BMC and its USB-A
  port is a host at the same time (check on v2.4).

- Send the realtek-smi mutex patch upstream (netdev): only after more tests
  and a better understanding of the problem (mainline `realtek-smi.c` may
  differ, the tp2 SMI arbiter patch is not upstream, why gpiolib calls
  set_config on every direction change).

- `bmc` service (default runlevel, replaces the former bmcli service): modes
  `sync` (default: detect, log, `board sync`; tested, no side effects on a
  running RK1 and CM4 over a kexec reboot) and `restore` (restore on start,
  save on stop). `BMC_API=yes` (default): the API daemon in place of the
  sync step, see "REST API".
- Node console ttys (12/2026, user): in bmcli, no longer in
  `/etc/conf.d/bmc`: `/dev/ttyS<N>` per node (profile `console`), the
  speed per node in the state (`nodeN_serial_speed`, none: 115200, the
  rates as bmcd's uart_baud), applied by `board sync` (bmc start, API
  start) only when it differs (stty -a, then stty SPEED raw -echo; not by
  the sync after each switch), `node serial speed [set SPEED|default]
  NODES`, BAUD in the status table and inventory show. Shown with the
  inventory, not one of its own (`ops:inventory_list`: only for nodes with
  an inventory; refresh and forget keep it).
- bmc stop and a read-only /overlay (user's idea, tipi conf.d 12/2026):
  `/etc/init.d/mmc rw` around the save/flush, `ro` again after, only if
  /overlay was ro: stop_pre/stop_post in conf.d/bmc (kept there, the
  user's wish, not in init.d). The API daemon's own flushes
  (every 1800 s) still fail on a ro overlay: the cache keeps it until stop.
- Generic kexec without `regulator-boot-on` edits: `preserve-boot-state` in
  the v2.4 DTS plus a `fixed.c` patch that syncs `ena_gpio_state` with the
  inherited GPIO level.
- kexec into U-Boot instead of the kernel: U-Boot would run `boot.scr` and the
  FIT again, with its own DT fixups. Open: can U-Boot proper be started by kexec at all
  (`/rom/mnt/boot/uboot.img` is the eGON image, SPL plus U-Boot; U-Boot proper
  would have to be extracted and loaded at its text base, the CPU comes from
  Linux, not from the SPL/secure monitor), and `boot.scr` would have to set
  `regulator-boot-on` on the rails that are on (`gpio input PD7..PD4`, `fdt set`).
- CM4 power button: if en reaches a CM4 pin that Linux can use as an input
  GPIO (not RUN/GLOBAL_EN, check the schematic),
  `dtoverlay=gpio-shutdown,gpio_pin=<N>,active_low=1` makes `power shutdown`
  work for CM4 nodes as well.
- `power shutdown` for all nodes in parallel (press all, wait for all links).
- Autosave on a read-only overlay: only a warning now, the state stays in
  the cache (`/run/cache/bmcli`). Open: remount rw for the flush, or the
  persistent state on `/mmc`.
- Power LED after a kexec: done, the bmc service runs `board sync` at boot.
