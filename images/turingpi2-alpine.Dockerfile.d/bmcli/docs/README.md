# bmcli – board management CLI for the Turing Pi 2 BMC

`bmcli` controls the Turing Pi 2 (v2.4, v2.5) from its BMC. It is meant to
replace `bmcd`/`tpi` on the Alpine image in the long run. It is written in
Lua 5.4. A command writes sysfs and sets GPIO lines through the libgpiod v2
tools, then exits; `bmcli api start` serves the same commands as a REST API
(see REST API), and the bmc service runs it by default, so a local `bmcli`
goes through that server.

Status: in use on the lab boards (v2.4, v2.5): node power, USB routing, msd
(node storage on the BMC), inventory, board state, kexec reboot, REST API
with `/metrics`. Not yet: a remote client, a web UI.

* code: `images/turingpi2-alpine.Dockerfile.d/bmcli/`
* install: `images/turingpi2-alpine.Dockerfile.d/150_bmcli_install_pkgs.sh`
  (packages) and `350_bmcli_add_files.sh` (files, sources from
  `350_bmcli_add_files.sh.d`, a symlink to `bmcli/`), together with
  `RECIPE alpine/SBC+kexec`
* hardware findings, decisions and open ideas: `CLAUDE.md` next to this file

## Usage

Syntax: `bmcli OBJECT [CLASS] [ACTION] [DATA|NODES]`, for nodes
`bmcli node CLASS ACTION [DATA|NODES]`. NODES are `1`..`4`, `all`, lists and
ranges (`1,3`, `2-4`), several words allowed; DATA (eg. `delay 5`) and NODES
go in any order after the action. Actions that switch need the nodes given,
status shows all nodes without. Names can be abbreviated if unique
(`bmcli n p of 2`); an ambiguous one is refused, except that it picks
`status`, never a switch (`bmcli n p o 2` is an error).

```
bmcli                           # = bmcli board (help: bmcli help, -h, --help, -)
bmcli node                      # status of all nodes: power, USB, msd, the known inventory
bmcli node 1-2                  # status of nodes 1 and 2
bmcli -v node                   # with rail and enable line (v2.5: latch)
bmcli node power on 2           # idempotent: "unchanged" if already on
bmcli node power off 1,3 4
bmcli node power reset 1        # hard reset: power cycle, see below
bmcli node power reset delay 5 1
bmcli node power shutdown 1     # clean power off of an RK1, see below
bmcli node power shutdown timeout 90 1
bmcli node msd                  # = node status
bmcli node msd 1                # RK1 disks as /dev/sdX on the BMC (= msd start 1)
bmcli node msd stop 1
bmcli node flash image RK1/uboot.mmcblk0.img.xz dev mmcblk0 1  # write an image to node 1's eMMC (msd, then off)
bmcli node erase -k dev nvme0n1 1  # wipefs + zeroes at start and end of node 1's NVMe, kept in msd
bmcli node boot netgrub 2       # boot a USB boot image from RAM, here: U-Boot, DHCP, TFTP, netgrub
bmcli node boot sbc CM4 netgrub 3  # the same, the node has to be a CM4
bmcli node usb route bmc 3      # node 3's USB to the BMC (node device), power untouched
bmcli node usb release 3        # v2.4: its USB link off again (mux off)
bmcli node inventory up 1 3     # what is in the slots: boots them into msd (= refresh)
bmcli node inventory            # the stored inventory (inventory status, list)
bmcli node inventory show 3     # all of node 3's inventory, key by key (or: inventory 3)
bmcli node serial               # the node consoles: speed stored, the tty now (= serial speed)
bmcli node serial speed set 1500000 2  # node 2's console speed, stored and set, see Node consoles
bmcli node vlan                 # the VLANs of the node ports (vlan list, status)
bmcli node vlan add 10,20-23 2  # tagged VLANs on node 2's port, see Node VLANs
bmcli node vlan set pvid 100 none 3  # node 3: untagged VLAN 100 only
bmcli node vlan rm 21 2         # del, remove, rm
bmcli board network             # uplinks: bridge or bond, their VLANs, see Board network
bmcli board network set mode bond bond 802.3ad try 60  # applied, reverted unless confirmed
bmcli board network confirm     # keep it (or: revert)
bmcli board                     # board, boot (kexec or u-boot), node status
bmcli board save                # snapshot -> /var/lib/bmcli/state
bmcli board flush               # cached state -> /var/lib/bmcli/state, see State
bmcli board restore             # apply saved state, see below
bmcli board sync                # en lines and power LED from the actual state, state saved
bmcli board metrics             # what GET /metrics reports: a table on a terminal, else JSON
bmcli board metrics -y          # the same as YAML (-y, --yaml; also before "board")
bmcli image                     # the images below /mmc/<SBC>, see Images (alias: img)
bmcli image list sbc RK1 kind img
bmcli img list -v               # with the full path
bmcli -n node power off all     # dry run, prints what it would do
bmcli -t node power on 2        # with timing
bmcli -v board                  # with rail, en, latch shadow, LED, line errors
bmcli -L node power on 2        # local, never through the API server
bmcli api start                 # the REST API on /run/bmcli/api.sock, see REST API
```

The old order `node ID ACTION` is refused with the new form as a hint
(`E: the nodes go last now: 'node power on 2'`).

`Node` (a symlink to bmcli in `/opt/bmcli/bin`, both linked into `/usr/local/bin`) is `bmcli node`, only that subtree:
`Node power on 2`, `Node 1-2`, `Node msd stop 1`, `Node help`.

`power on|off|reset|shutdown` and `board restore` print a block per
node: its state (on, off, partial, unknown), after `# <` the state before
if it changed, and whether it changed; `-v` adds what was done, `-t` the
time:

```
# bmcli node power on 1,3
node1:
  STATE: on # < off
  CHANGED: YES
node3:
  STATE: on
  CHANGED: NO
# bmcli -v node power off 1
node1:
  STATE: off # < on
  CHANGED: YES
  ACTIONS: rail off, en=0
```

A changed node can keep its state: `reset` (on, on) or the enable line
driven again (`STATE: off # < off`). The bmc service logs only the blocks
that changed.

Bash completion for both: `/etc/bash_completion.d/turingpi2-bmcli.bash`. The
candidates come from bmcli itself (`bmcli __complete WORDS...`, one per
line, no hardware access), so completion follows the command tables and
understands abbreviations typed before.

On a terminal (stdout a tty) bmcli says what it is doing as it goes, on
stderr: the changes it makes (`N:`, severity notice), prefixed `power:`,
`usb:` or `usbboot:`, and the waits (`I:`, info, no prefix, with their
timeout), eg.

```
# bmcli node inventory refresh 3
I: node3: off, booting it into msd to read the module
N: usb: node3 to the BMC, boot pin set
N: power: node3 off -> on (rail on, en=1)
I: node3: waiting for its USB boot device (timeout 15s)
N: usb: node3 boot pin released
N: usbboot: node3 rpiboot 0a5c:2711 after 1.2s, loading
I: node3: waiting for its disks (timeout 30s)
N: usbboot: node3 kernel up, 18.4 seconds, 2 disks
I: node3: reading the module (rpiboot)
N: power: node3 on -> off (rail off, en=0)
N: usb: node3 out of msd, boot pin released
node3: CM4 BCM2711, RAM 8GiB, ...
```

`usbboot: ... up` is the time from power on until the disks are there:
`kernel` for a storage gadget, else the loader (`usbplug`, `msd firmware`).

Messages carry the syslog severities: `E:` err (and worse), `W:` warning,
`N:` notice, `I:` info, `D:` debug. stderr shows warning and worse, on a
terminal also notice and info; `BMCLI_PROGRESS=1` does that also into a
pipe, `BMCLI_PROGRESS=0` never; `-v` always shows info and adds details.
`BMCLI_LOG_LEVEL` or `log_level=` in `/etc/bmcli/bmcli.conf` set the level
instead (`emerg`, `alert`, `crit`, `err`, `warning`, `notice`, `info`,
`debug`; `-v` still raises it to info).

The changes, warnings and errors (notice and worse, not the waits) also go
to syslog, as `bmcli[PID]` (or `Node[PID]`), facility `local0`, over
`/dev/log`, with their severity; by default with the linux hal, also
without a terminal. In `/etc/bmcli/bmcli.conf`: `syslog=yes|no`,
`syslog_socket=/dev/log`, `syslog_facility=local0.notice` (the facility
and from which severity on: `local0.info` adds the waits; environment:
`BMCLI_SYSLOG`, `BMCLI_SYSLOG_SOCKET`, `BMCLI_SYSLOG_FACILITY`). Needs
luaposix (`lua5.4-posix`, in the image): with syslog on and luaposix
missing bmcli refuses every command (`E: syslog is on, but luaposix is
missing ...`) before it does anything. If the socket cannot be reached (no
syslogd) it warns once and goes on. Without a terminal only warnings and
errors are printed, the changes go to syslog.

One switching command at a time: power, msd, usb route/release,
flash, erase, inventory refresh and the board commands hold a lock (`/run/bmcli/lock`)
while they run. Another one is refused at once, exit code 2:
`E: busy: 'node msd start 3' (pid 1234) is switching the board, try
again`; status, inventory show and dry runs are never refused.
`BMCLI_LOCK_WAIT=SECONDS` waits for the lock instead; the bmc service
waits up to `BMC_LOCK_WAIT` (default 60 s, `/etc/conf.d/bmc`).

Exit codes: 0 ok, 1 usage error, 2 hardware or state file error. After a
node was switched, a state that cannot be saved is only a warning, the exit
code is the switch's: `W: state not saved: ...` (the cache), or `W: state
not flushed to /var/lib/bmcli/state: ...` (the cache has it, the copy to the
persistent file failed, eg. a read-only overlay); `board save` still fails.
Through the API these come from the server, marked `W: api: ...`.

## Status columns

`bmcli node [status]`, `node power status`, `node msd [status]` and `board`
show the same: the USB routing, a table of the nodes and, if the node in msd
is among them, its USB device and disks (see `msd` below). `-v` adds the
columns `RAIL`, `EN` (v2.5: `LATCH`) after `POWER`:

```
# bmcli -v node
USB: to the USB-A port, no node selected (USB-A port power disabled)
NODE  POWER    RAIL  EN  USB    BOOT MSD
node1 off      off   0   host   0    -
node2 off      off   0   host   0    -
node3 on       on    1   host   0    -
node4 off      off   0   host   0    -
```

| column | source |
|---|---|
| `POWER` | `on` = rail on and en 1, `off` = rail off, `partial` = rail on but en 0 |
| `USB`, `BOOT`, `MSD` | see `msd` below |
| `RAIL`  | regulator `/sys/bus/platform/devices/nodeN-power/state` |
| `EN`    | line `nodeN-en`, read with `gpioget --as-is` (does not change it to input); `1*`/`0*`: the line reads so, but is not driven (input) |
| `LATCH` | v2.5 only: latch shadow word `/sys/bus/platform/devices/gpio-latch/shadow`, decoded like bmcd |

A `! latch says …` note at the end of a row means the latch and the
rail/line disagree.

## Power sequencing

The order is taken from bmcd. To switch on: rail `enabled`, wait 100 ms, then
`nodeN-en=1`. To switch off: rail `disabled`, wait 100 ms, then `nodeN-en=0`. A
step is skipped when it is already in place, so repeated calls change nothing.
After a change the power LED is synced and the changed nodes are merged into
the saved state, the cache in `/run/cache/bmcli` (see State;
`BMCLI_AUTOSAVE=0` turns that off). Only the touched nodes
are merged, so a command run after a cold boot does not overwrite the desired
state of the other nodes before `board restore` ran.

### Driving en

After a BMC boot the en lines are undriven inputs. They read 1 through a
pull-up, but that is not the same as driven high: an RK1 powered on that way
boots, but its console does not reach the BMC (`/dev/ttyS1` stays silent).
So bmcli only counts a driven line:

* `power on` drives en=1 unless it is driven 1 already, also when the rail is
  on already (`on -> on (en=1)`).
* `power off` drives en=0 unless it is driven 0 already.
* `board sync` (also run after every change) drives en=0 for every node whose
  rail is off and en=1 for every node that is on with an undriven 1. A
  partial node (rail on, en 0) is left alone and reported.

A kexec reboot keeps the lines, but they come back as inputs; the pull-up
keeps a running node on, `board sync` drives them again.

### Hard reset: `power reset`

A power cycle, for a hung node: switches off like `power off` (rail off,
en=0), waits 2 s (`delay S`) so the module really loses its supply, then
switches on like `power on` (rail on, en=1). Nodes are cycled one after the
other. Only a node whose rail is on is cycled (on or partial); a node that
is off stays off (`unchanged`). Not clean: the module loses power at once,
use `power shutdown` first if it still reacts.

### How the BMC was started: kexec or U-Boot

The kexec-load hook writes `/chosen/bmc-kexec` (the epoch second it loaded
the kernel) into the DT it hands over; U-Boot's DT never has it. `bmcli
board` prints `boot: kexec, loaded ...` or `boot: u-boot (no kexec
marker)`, `hw-poc.sh snapshot` a `### boot` line and `after` both.

Checked on a v2.5.1 board with a kexec reboot (BMC back on SSH after
52 s): latch shadow, regulators, en lines and the status were the same;
the RK1 OS in node 4 and the CM4 storage gadget in node 3 kept running
(their uptimes, the gadget's read over its ACM console, went on). The
same with nodes 3 and 4 both in msd, read on their serial consoles
(`hw-poc.sh before "3=msd 4=msd"`). The gadgets even stayed enumerated;
the mdev hook links their disks again from the hub port.

### v2.5: rails inherited through the latch, USB boot lines

On v2.5 the rails and en lines go through a latch that keeps its state over
a BMC reset. The kernel then reads such a rail as `disabled` although the
node has power (`preserve-boot-state`), and writing `disabled` would do
nothing. bmcli reads the rail from the latch shadow word as well
(`/sys/bus/platform/devices/gpio-latch/shadow`, the bit of the line the
regulator `slotN` holds): `-v` shows `on*` in `RAIL`, `board sync` (run by
the `bmc` service at boot) enables the regulator ("adopted", no physical
change), `power on|off` does the same first. A node with rail on and en 0
is `partial`; `power shutdown` of a partial node whose switch port link is
up (an RK1 running after a BMC reset) releases en and presses it, instead
of cutting the rail.

The USB boot lines (`nodeN-rpiboot`) are inputs after a BMC boot and read
asserted on v2.5 (a CM4 would then boot from USB): `board sync` and
`power on` drive an undriven one to 0, as bmcd does when it starts.

### Config: HAL and board

`/etc/bmcli/bmcli.conf` (`BMCLI_CONF` for another file), `key=value`:
`hal=linux|mock` (how bmcli reaches the board), `board=v2_4|v2_5` (instead
of detecting the revision from the device tree). The environment wins
(`BMCLI_HAL`, `BMCLI_BOARD`); without either, `linux` and the detected
board. `bmcli -v board` names both.

### Node storage on the BMC: `msd`

Like `tpi advanced msd` (bmcd). `bmcli node msd 3` (= `msd start 3`) puts
node 3 into msd, `bmcli node msd` (= `msd status`) shows it. One node at a
time on v2.4: its USB mux routes one node to the BMC. So `msd` takes one
node (`msd 1 3`, `msd all` fail before anything is switched), and fails
while another node is in msd or still starting it (`/run/bmcli/msd`, written
first, names a node that is on); the same node again only adds what is
missing. `inventory` of several nodes does them one after the other.

v2.5 (tested 12/2026 on a v2.5.1 board: CM4 and RK1 in msd at once,
`msd 3` 18.9 s, `msd 4` 14.3 s): every node is a USB device on its port of
the hub (GL850G `05e3:0608`, node N on port N, eg. `2-1.3`), the hub goes to
the BMC or the USB-C port (`USB_SWITCH_V2_5`, PG2), node 1 to the hub or its
own USB-A port (PG0, PG1). Several nodes can be in msd at once:
`msd start 1,3` does them one after the other, `msd stop all` stops them.
`rpiboot -p <port>` boots only the node's CM4. `rkdeveloptool` talks to one
Rockusb device at a time: an RK1 in msd with the usbplug loader (no storage
gadget) blocks the next RK1 (`msd` fails, naming the node to stop); with the
RK1 storage gadget there is no Rockusb device left, so the next one loads.

For an RK1 or a CM4 on a v2.4 board (v2.5: no mux, no USB-A port power,
only the node's own boot pin):

1. node off, its USB routed to the BMC (USB mux, `USB_SWITCH`, USB-A port
   power off), USB device mode and the boot pin (`nodeN-rpiboot`) set,
2. 2 s off, power on, boot pin released after 1 s: the module boots from USB,
   by the vendor of its USB boot device:
   * RK1 (`2207:350b`, maskrom), preferred: if
     the storage gadget `RK1/storage-gadget.usbboot.bin` exists (`/mmc/`,
     else `/opt/bmcli/lib/`; `BMCLI_RK1_GADGET`), `rkdeveloptool db` loads the RK1 storage gadget
     (see `docs/TuringPi2-Alpine/RK1-Storage-Gadget-PoC.md`, Part 3): mainline
     U-Boot and a minimal, module-less Linux with a busybox initramfs, in
     RAM only. Its `/init` is the CM4 gadget's (`rk1-mass-storage-gadget64.build.sh.d/init`): each
     block device of the RK1 (eMMC `mmcblk0`, NVMe `nvme0n1`, SATA on node 3
     `sda`) read-write as USB storage (`1d6b:0104`, the device name in the
     SCSI inquiry string), USB serial = the RK1's serial, the configuration
     string `ACM+MSD;soc=rk3588;mem=<kB>;model=<DT model>`, a shell on an ACM
     serial port and on the RK1 console. Build it with
     `make input/turingpi2-alpine.RK1.mass-storage-gadget64.bin`
     (`rk1-mass-storage-gadget64.build.sh` in `images/turingpi2-alpine.Dockerfile.d`:
     Armbian's kernel sources if an Armbian RK1 build left them in `input/`,
     else a pinned kernel.org release, cross compiled), about 11 MB; on the
     BMC `/mmc/RK1/storage-gadget.usbboot.bin`; `db` 2.5 s, power on to disks about 14 s, `msd 1`
     about 16 s in all (v2.4, RK1 without NVMe; 37 MB/s read).
   * RK1 otherwise: `rkdeveloptool db` loads the RK3588 SPL loader
     (usbplug, the one bmcd uses, `/opt/rockchip/share/rk3588_spl_loader_v1.08.111.bin`),
     the `rockusb` kernel module makes its eMMC a block device (vendor
     `Rockchip`, `2207:350b`); `BMCLI_RK_LOADER` overrides both,
   * CM4 (`0a5c:2711`), preferred: if
     `CM4/storage-gadget.usbboot.bin` exists (`/mmc/`, else
     `/opt/bmcli/lib/`; `BMCLI_CM4_MSG64`), rpiboot boots a slim storage gadget made from
     usbboot's `mass-storage-gadget64`: its kernel and firmware, an
     initramfs of a static busybox, `/init` and the 8 modules not built in
     (USB gadget, AHCI). It exports each block device of the CM4 (eMMC/SD
     `mmcblk0`, SATA on node 3 `sda`, NVMe `nvme0n1`) read-write as USB
     storage (`0a5c:0104`, the CM4's device name in the SCSI inquiry
     string), plus a shell on an ACM serial port and on the CM4 console.
     The file is a `bootfiles.bin` for `rpiboot -d DIR` (the bootloader, and
     `boot.img` that it loads as RAM disk), bmcli links it into
     `/run/bmcli/rpiboot-msg64/`. Build it with
     `make input/turingpi2-alpine.CM4.mass-storage-gadget64.bin`
     (`cm4-mass-storage-gadget64.build.sh` and its `.d/init`: usbboot and
     busybox pinned; `pcie_aspm=off` in `cmdline.txt`: without it the
     ASM1061 SATA controller of node 3 panics the CM4 kernel in about 1 of
     4 boots). Not in the image (11.7 MB), on the BMC
     `/mmc/CM4/storage-gadget.usbboot.bin`; `msd 3` about
     20 s with eMMC and SATA (usbboot's own: 30 MB, 25 s; legacy msd: 15 s).
     `/init` takes `ums.devices=`, `ums.ro=1`, `ums.wait=`, `ums.settle=`
     on the kernel command line.
   * CM5 (`0a5c:2712`): the same gadget built for the BCM2712,
     `CM5/storage-gadget.usbboot.bin` (`/mmc/`, else `/opt/bmcli/lib/`;
     `BMCLI_CM5_MSG64`), `make input/turingpi2-alpine.CM5.mass-storage-gadget64.bin`,
     linked into `/run/bmcli/rpiboot-msg64.CM5/`. There is no legacy msd
     firmware for the BCM2712: without the file `msd` fails.
   * ORIN, Jetson Orin NX / Orin Nano in recovery mode (RCM,
     `0955:7323` NX 16GB, `7423` NX 8GB, `7523` Nano 8GB, `7623` Nano
     4GB): `l4tboot -C DIR -p PORT` (driver `tegrarcm`, a native tegrarcm)
     sends NVIDIA's signed boot chain with the gadget's kernel (the RK1
     gadget's init) from `ORIN/storage-gadget.<variant>.usbboot/`
     (`/mmc/`, else `/opt/bmcli/lib/`; variant `NX16`, `NX8`, `NANO8`,
     `NANO4` by the RCM id; `BMCLI_ORIN_GADGET`: that dir), files shared by
     the variants in `ORIN/storage-gadget.common/`. Built by
     `make input/turingpi2-alpine.ORIN.storage-gadget.tar` from NVIDIA's
     BSP (NVIDIA's firmware), part of the mmc-data seed. The gadget shows `1d6b:0104` as the RK1's, its
     `soc=tegra234` makes it ORIN. A failed load or no disk: the node is
     switched off, as an Orin left on boots its own OS from QSPI and NVMe.
     About 20 s to the NVMe. The QSPI flash (64 MiB: BCT, boot chains A
     and B, UEFI variables; a backup GPT at its end) comes as a second
     disk, `mtdblock0`, bus `mtd`, read-write (35 MB/s). Older Jetsons (Xavier NX `7e19`, Nano `7f21`,
     TX2 NX `7c18`) are refused, switched off. Not copied to NAND
     (`NAND flash`, `NAND_SEED_SKIP`), as CM5's gadget.
   * The storage gadgets all at once: `make output/turingpi2-alpine.mmc-data.seed.tar.zst`
     builds them and packs them under the names bmcli looks for
     (`<type>/storage-gadget.usbboot.bin`, the ORIN dirs), zstd
     compressed; on the BMC
     `tar -xf turingpi2-alpine.mmc-data.seed.tar.zst -C /mmc`. `output/turingpi2-alpine.img`
     has them in `/mmc/<type>/` already (its mmc-data partition).
   * CM4 otherwise: `rpiboot -d /opt/rpiboot/share/rpiboot/msd` sends the
     legacy msd firmware (`bootcode4.bin`, `start4.elf`, the ones bmcd
     embeds), the VideoCore shows the eMMC as USB storage (`0a5c:0001`).
     `BMCLI_RPIBOOT_DIR` overrides both,
3. waits for its disks: the first one, then until the list is unchanged for
   1.5 s (the gadgets bring eMMC, SATA, NVMe as separate LUNs); each is
   linked as `/dev/nodeN/<name>` (mdev hook, below),
The disks are block devices on the BMC only. Exporting them on the BMC's
own USB gadget (OTG port) to a PC, as `tpi advanced msd` does, is not in
bmcli: the code was not tested on hardware and was removed (12/2026, see
"Ideas" in `CLAUDE.md` next to this file).

```
# bmcli -t node msd 1
node1: msd /dev/sda mmcblk0 29.1 GiB (rockusb) 14920ms
# bmcli node msd stop 1
node1: msd stopped (power off)
# bmcli node msd 3
node3: msd /dev/sda mmcblk0 59.5 GiB, /dev/sdb sda 465.8 GiB (rpiboot)
```

The storage of the node in msd is also linked as the node names it itself,
by the mdev hook `/etc/mdev.d/node-storage` (rule `sd[a-z][0-9]*` in
`/etc/mdev.conf`, both from `350_bmcli_add_files.sh`), matched by the USB
ids of the device the disk hangs off (`2207:350b` RK1, `0a5c:0001` CM4,
`0a5c:0104` CM4 gadget and `1d6b:0104` RK1 gadget: named by their inquiry
string, `p` before the partition number only after a digit). The node comes
from the port of the node hub the disk hangs off (v2.5: port N is node N,
from sysfs only, so also after a BMC reboot with nodes still in msd), else
from `/run/bmcli/msd` (v2.4: `nodeN`, written by `msd start`, emptied by
`msd stop`), else from `bmcli node`; `msd` returns once the links of the
whole disks exist:

```
/dev/node1/mmcblk0   -> ../sda
/dev/node1/mmcblk0p1 -> ../sda1
/dev/node3/sda1      -> ../sdb1    (CM4 gadget, SATA disk of node 3)
```

`msd` (`msd status`, the same as `node status`) shows the USB routing, the USB device of the node in msd
with its strings (manufacturer, product, serial, configuration) and every
disk:

```
# bmcli node msd
USB: to the BMC, node3 selected (USB-A port power disabled)

NODE  POWER    USB    BOOT MSD
node1 off      device 0    -
node2 off      device 0    -
node3 on       device 0    rpiboot 0a5c:0104, 2 disks
node4 off      device 0    -

node3: USB 0a5c:0104, Raspberry Pi / CM4 storage gadget, serial 10000000…, config ACM+MSD;rev=d03141;mem=…;mac=…;model=…
NODE  DEV       NAME       BUS  SIZE       USB ID     LINK                 MODEL
node3 /dev/sda  mmcblk0    mmc  59.5 GiB   0a5c:0104  /dev/node3/mmcblk0   mmcblk0
node3 /dev/sdb  sda        sata 465.8 GiB  0a5c:0104  /dev/node3/sda       sda
```

* `BUS` the bus of the disk on the node: `mmc` (eMMC, SD card), `sata`,
  `nvme`, `usb` (a USB disk on the node); only from a storage gadget, `-`
  else.

* `USB:` the USB switch (`USB_SWITCH`: to the BMC or the USB-A port), the
  node selected in the mux (`USB_SEL`/`USB_OE` lines), the USB-A port power.
  v2.5: `USB: hub 2-1 to the BMC, node 1 on the hub` (the hub shows only
  while it is routed to the BMC; node 1 `on its USB-A port`), `USB` is `-`
  (no `usbotg-dev` lines but node 1's, left alone as bmcd does), every node
  in msd gets its own device and disk block.
* per node: `USB` the `nodeN-usbotg-dev` line (`device` = the node's USB is a
  device, `host`), `BOOT` the `nodeN-rpiboot` line (USB boot pin), `MSD` the
  USB boot device of the node in msd (driver, USB id), its disks;
  `routed, no USB boot device` after `msd stop`
  or before the module enumerated.
* disks: `NAME` is what the node calls it (the gadget's inquiry name, else
  `mmcblk0`), `LINK` the mdev link if it exists. `msd status NODES`: only
  those rows; the disks only if the
  node in msd is among them.

`msd start` reads the module and stores it as `inventory refresh` does
(see Inventory; `-v` prints it as `I: inventory nodeN: ...`); a node that
was in msd already is not asked over `rkdeveloptool` again (with the usbplug
loader that unbinds its disk), its `chip` and `flash` stay as stored. When
no module or no disk shows up, its stale keys are removed as there.

`msd stop NODES` switches the nodes off and releases the boot pin;
`power on` then boots it from its eMMC again. A
module that does not show up as a USB boot device within 15 s is left on in
USB boot mode: `msd stop`.

### USB boot images: `boot [sbc SBC] IMG`

`boot [sbc SBC] IMG NODES` boots a node into a USB boot image without
touching what is installed on it: as `msd` it boots the node from USB
(node off, USB to the BMC, boot pin, on), but loads
`SBC/IMG.usbboot.bin` (`/mmc/`, else `/opt/bmcli/lib/`; `bmcli image list
kind usbboot` shows them), then releases the node's USB (v2.4: mux off)
and returns, the node stays on. Without `sbc` the SBC is the type of the
USB boot device the node presents (RK1, CM4, CM5, ORIN; ORIN only the
storage gadget); with it the image has
to exist for that SBC before anything is switched, and a node presenting
another type is switched off again. IMG is the name in the SBC dir, an
image in a subfolder with it (`test/try`, no `..`). It may carry `.usbboot.bin` and be
abbreviated if unique (`s` is taken by `sbc`). Every `*.usbboot.bin` boots,
`storage-gadget` too: then without what `msd start` adds (waiting for the
disks, the msd mark that status, `msd stop` and the v2.4 USB checks go by),
and on v2.4 the node's USB is released after the load, so its disks go.
Completion offers the images `image list kind usbboot` shows (of the SBC,
after `sbc SBC`), read when you press tab.

#### Network boot: `boot netgrub`

The `netgrub` image is mainline U-Boot in RAM (no environment, EFI variables not stored)
whose boot command probes the disks (PCIe, NVMe, SATA, USB), does DHCP,
loads the boot file of the DHCP answer from its next-server over TFTP and
starts it as an EFI application (`bootefi`): a netgrub (`grub-mknetdir`), or
any arm64 EFI boot file. Three tries, then the U-Boot shell on the node's
console.

```
# bmcli -t node boot netgrub 2
node2: netgrub booted (RK1, rockusb) 3490ms
# bmcli -t node boot netgrub 3
node3: netgrub booted (CM4, rpiboot) 10990ms
```

Measured on v2.4 (12/2026, a dnsmasq handing ARM64 EFI clients a netgrub):
RK1 `db` 2.0 s, the netgrub menu 12 s after bmcli returned; CM4 rpiboot
9 s, the menu 11 s later. v2.4: one node at a time on the mux, refused
while another node is in msd; a node in msd is switched off first. The DHCP
server has to give the boot file to ARM64 EFI clients (client architecture
11, option 93). No CM5 image: mainline U-Boot has no driver for its
Ethernet (RP1). Build: `make input/turingpi2-alpine.RK1.netgrub.usbboot.bin
input/turingpi2-alpine.CM4.netgrub.usbboot.bin` (in the mmc-data seed);
background: `docs/TuringPi2-Alpine/BMC-USBBoot-Options-PoC.md`. `power off`
switches the node off again.

### Images: `image list`

`image|img [list|ls] [-v] [sbc SBC] [kind KIND]` lists the image files below
`/mmc/SBC/`, then the image's `/opt/bmcli/lib/SBC/`, subfolders included
(SBC: `RK1`, `CM4`, `CM5`, `ORIN`, any case; without `sbc` all of them). The kind comes from the name:

| kind | name | what |
|---|---|---|
| `img` | `NAME.img`, compressed `NAME.img.xz`, ... | a disk image |
| `tar` | `NAME.tar`, `NAME.tar.gz`, `NAME.tgz`, ... | a rootfs tarball |
| `usbboot` | `NAME.usbboot.bin` (lower case, as `msd` and `boot` look them up) | a USB boot image (`msd`, `node boot`) |

Compressors by suffix: `gz`, `xz`, `zst`/`zstd`, `bz2`, `lz4`, `lzma` (tar
also `tgz`, `txz`, `tzst`, `tbz`/`tbz2`). Other files are left out. A
`usbboot` image in `/opt/bmcli/lib` that `/mmc` has too is not used, it is
marked `(shadowed)`. NAME is the path in the SBC dir (`test/try.usbboot.bin`);
`-v` (before `image` or after `list`) adds the full path. None there:
`no images found in /mmc` (`/mmc/SBC` with `sbc`). In the REST API as
`GET /api/v1/image/list` (`API.md`; `image` alone is CLI only), where SBC and KIND are exact (`RK1`, not `rk1`).
Not there yet: adding (uploading) and removing images.

```
# bmcli image list sbc RK1
SBC  KIND     COMP     SIZE  NAME
RK1  usbboot  -        3.1M  netgrub.usbboot.bin
RK1  usbboot  -         11M  storage-gadget.usbboot.bin
RK1  img      xz       492K  uboot.mmcblk0.img.xz
# bmcli img list sbc RK1 kind img -v
SBC  KIND     COMP     SIZE  NAME  PATH
RK1  img      xz       492K  uboot.mmcblk0.img.xz  /mmc/RK1/uboot.mmcblk0.img.xz
```

### Writing a node's disk: `flash`, `erase`

Through the link of a disk of a node in msd, `/dev/nodeN/DEV` (DEV: the
name the node gives it, `mmcblk0`, `nvme0n1`, `sda`, as `msd` and
`inventory` show it). A node not in msd is put into it first, as `msd
start` does (a node that is on is switched off for that; it stores the
inventory too). After the write the node is switched off again (`msd
stop`), also after a failure once it was switched; with `-k`
(`--keep-msd`, before the object or among the words) it stays in msd:

* `flash image IMAGE dev DEV NODES` writes IMAGE, an image of kind `img`
  (`bmcli image list kind img`), as `SBC/NAME` (NAME as the list shows it,
  subfolders included) or NAME alone (the node's type first, else the only
  SBC that has it). Exact names only, no abbreviation. A compressed image is
  unpacked while it is written (`xzcat < IMG | dd of=/dev/nodeN/DEV bs=4M
  iflag=fullblock oflag=direct conv=fsync`: direct I/O, no page cache on
  the BMC; `zcat`, `bzcat`, `lzcat` of busybox, `zstdcat` of zstd;
  `.lz4` needs the lz4 package), an uncompressed one by
  `dd` alone; then `partx -u` on the disk's BMC device (`/dev/sdX`), if
  that fails `partx -d` and `partx -a`, so the kernel knows the new
  partitions and the mdev hook links them (a failure there is only a
  warning, the image is written). On a terminal (stdout a tty, or `BMCLI_PROGRESS=1`; `0`
  never) a line rewritten every second shows the progress: a bar of the
  image read (its position in the file, compressed or not), the bytes
  written to the disk (`/sys/block/sdX/stat`), the throughput of the last
  seconds and on average, the time left, at the end the time it took:
  `node1 [########----------------]  33% 1.12 GiB written, 33.5 MiB/s now,
  32.2 MiB/s avg, ETA 1:12`. Ctrl-C stops the write.
* `erase dev DEV NODES`: `wipefs -af` on each partition of the disk, then
  on the disk, then 16 KiB of zeroes at its start and its end (MBR, GPT and
  its backup, the signatures wipefs knows), `partx -u` (failing that
  `partx -d`: no table left to add). Not a
  full erase: the storage gadgets cannot discard (see the notes on TRIM).

The commands run as shell fragments with `set -exu -o pipefail`: the
first failing command stops them, its trace and error are in the message.

`image` and `dev` are mandatory, the words go in any order with the nodes
and can be abbreviated (`bmcli n f i RK1/x.img d mmcblk0 1`). Refused
before the node is touched: no such image (the error lists the ones
there). Refused before anything is written: msd fails (eg. an empty slot,
another node in msd on v2.4), `/dev/nodeN/DEV` does not exist with the
node in msd (the error lists the disks it has) or is not a disk of node N
in msd, the image is of another SBC than the node presents, an
uncompressed image is larger than the disk, the disk or one of its
partitions is mounted on the BMC. Several nodes one after the other,
stops at the first error. `-n` prints the commands (msd's too).
Completion offers `SBC/NAME` of the img images after `image` and the disks
of the stored inventory (of the nodes given, else of all) after `dev`.
Local only, not in the REST API yet.

```
# bmcli node flash image RK1/uboot.mmcblk0.img.xz dev mmcblk0 1
node1: RK1/uboot.mmcblk0.img.xz written to /dev/node1/mmcblk0 (node off again)
# bmcli node flash -k image RK1/uboot.mmcblk0.img.xz dev mmcblk0 1
node1: RK1/uboot.mmcblk0.img.xz written to /dev/node1/mmcblk0 (put into msd, kept)
# bmcli node erase -k dev mmcblk0 1
node1: /dev/node1/mmcblk0 erased (wipefs: 2 partitions and the disk, 16 KiB zeroed at start and end) (kept in msd)
```

### What is in a slot: `inventory`

`bmcli node inventory refresh 1 3` (or `inventory up 1 3`) boots each node into msd (only a node that is off;
one in msd is used as it is and stays there), reads the module and switches
it off again. The result goes into the state (cache `/run/cache/bmcli/state`,
see State) as `nodeN_<key>`. `bmcli node inventory [status] [NODES]` (or
`inventory list`) shows it as a table; `bmcli node`, `node status` and
`bmcli board` show that table too, for the nodes that have one, after the
status table. One line per disk: the first one of a node has all its
columns, the next ones `-` but the node and the disk. DISK, KIND and SIZE are
the parts of the `disks` key (KIND is the bus, `-` if not known):

```
# bmcli node inventory
NODE  TYPE   RAM    DISK      KIND SIZE      COLLECTED
node1 RK1    32GiB  mmcblk0   mmc  29.1GiB   2026-12-03T15:20:36Z
node3 CM4    8GiB   mmcblk0   mmc  59.5GiB   2026-12-03T14:33:56Z
node3 -      -      sda       sata 465.8GiB  -
```

`bmcli node inventory show NODES` (or `inventory NODES`) shows all keys of
a node, one per line below a headline with the node and the time of
collection (a block per node; a node without an inventory is a warning):

```
# bmcli node inventory show 3
node3:         # -- updated last: 2026-12-03T14:33:56Z --
    TYPE       CM4
    CHIP       BCM2711
    MODEL      Raspberry Pi Compute Module 4 Rev 1.1
    REVISION   d03141
    RAM        8GiB
    SERIAL     10000000a1b2c3d4
    MAC        e4:5f:01:a1:b2:c3
    FLASH      -
    DISK       sda      465.8GiB sata
    DISK       mmcblk0   59.5GiB mmc
```

| key | CM4 (storage gadget) | RK1 (storage gadget) | RK1 (usbplug) |
|---|---|---|---|
| `type`, `chip` | revision code from the gadget's USB configuration string | `soc=` of the configuration string (`rk3588` = RK1) | `rkdeveloptool rci` (`38 38 35 33` = RK3588 = RK1) |
| `ram` | revision code (MiB/GiB, base 1024) | `mem=` (MemTotal), rounded up to a power of two | not available over USB |
| `serial` | the gadget's USB serial (device tree `serial-number`) | same (set by U-Boot from the OTP) | not available (USB serial is `rockchip`) |
| `mac` | `mac=` of the configuration string: `local-mac-address` of the device tree's `ethernet0` (set by the firmware from the OTP) | same (set by U-Boot, locally administered); both the MAC the node's own OS uses (tested: CM4 DHCP lease, RK1 learned by the switch) | not available |
| `model`, `revision` | `/proc/cpuinfo` of the gadget | `model=` (device tree), - | - |
| `flash` | - | - | `rkdeveloptool rfi` (eg. `eMMC SAMSUNG 29820 MiB`) |
| `disks` | `<name>:<size>:<bus>` of every disk (size base 1024: GiB with one decimal, below 0.9 GiB whole MiB; an older state has GB/MB, base 1000); bus `mmc`, `sata`, `nvme`, `usb` or `mtd`, from the inquiry revision of the gadget's disk (the disk's sysfs path on the node; an older gadget has `msd` there: no bus) | same | `<name>:<size>` |
| `inventory` | UTC time of collection | same | same |

With the usbplug loader `rkdeveloptool` only works while the `rockusb`
kernel driver is unbound from the interface; inventory unbinds it, queries,
binds it again.
With the legacy CM4 msd firmware (no storage gadget file) only the type and
disks are known. `board save` keeps these keys, `board restore` ignores them.
Each inventory replaces the node's keys, so a disk that is gone is gone from
the table too. A module whose storage gadget has no disk (a CM4 without
eMMC, nothing attached: only its ACM console) is stored without disks, msd
does not wait for one (`msd no disk`). If no module shows up (no USB boot
device: the slot is empty) inventory fails, switches the node off and removes
its keys from the state; with a loader that brings no disk in time, the
`disks` key (`W: nodeN: stale ... removed from the state`).

### Clean shutdown: `power shutdown`

On an RK1 en is the power button: a falling edge starts a clean shutdown.
Measured on a v2.4 board: shutdown starts at once, `reboot: Power down` after 2.7 s,
the link of the node's switch port drops after 4.2 s. `power shutdown`:

1. presses the button: en 0 for 1 s, then 1 again,
2. waits until `/sys/class/net/nodeN/carrier` drops (`timeout S`, default 60),
3. waits 1 s more, then switches off like `power off` (rail off, en=0).

Without a link at the start there is nothing to watch: it waits the whole
timeout. If the link stays up, the power is cut after the timeout with a
warning. A node that is not on is switched off as by `power off`.

Note: only tested on an RK1. What en does on other modules is not known, on
some it may be a reset or enable input, where the pulse resets the module.

Idea, CM4: if en reaches the CM4 on a pin that Linux can use as an input
GPIO (check the Turing Pi 2 schematic, it must not be `RUN` or `GLOBAL_EN`),
the CM4 can treat it as a power button, too: `dtoverlay=gpio-shutdown,gpio_pin=<N>,active_low=1`
in `config.txt` (pull and debounce as needed). Then `power shutdown` works the
same way for CM4 nodes, the link drop is the same sign of the module being off.

## Reboot keeping the node power (kexec)

A normal reboot resets the SoC, on v2.4 that switches all nodes off. A kexec
reboot skips the reset and keeps them. Two generic services from
`recipes/alpine/SBC+kexec` (based on the Alpine wiki page "Kexec") do it,
the Turing Pi 2 specifics are a hook in the conf.d file of kexec-load:

| file | does |
|---|---|
| `/etc/init.d/kexec-load` (default runlevel) | on reboot (not poweroff): runs `kexec_load_prepare()`, then `kexec -l` |
| `/etc/conf.d/kexec-load` (from bmcli) | `kexec_load_prepare()`: kernel and device tree from the FIT booted next, the device tree with what U-Boot adds (from the running one) and `regulator-boot-on` on every node rail that is on |
| `/etc/init.d/kexec` (shutdown runlevel) | after `mount-ro`: runs `kexec_prepare()` (not used here), then `kexec -e` |

```
rc-update add kexec-load default
rc-update add kexec shutdown
reboot                          # kexec, nodes keep their power
touch /run/nokexec; reboot      # real reset, nodes go off (v2.4)
```

The code lives in these two `conf.d` files, settings (`BMC_KEXEC_*`) at
their top.

## State

A shell-sourceable `key=value` file:

```
# bmcli state
board=v2_5
node1_power=on
node2_power=off
```

It is kept in three places, merged in this order: a later file wins key by
key, an empty value (`key=`) removes the key:

| file | env | |
|---|---|---|
| `/etc/bmcli/state` | `BMCLI_STATE_DEFAULT` | read-only image default |
| `/var/lib/bmcli/state` | `BMCLI_STATE` | persistent, on the SD card |
| `/run/cache/bmcli/state` | `BMCLI_STATE_CACHE` | cache (tmpfs): every change goes here (the whole merged state), no flash wear |

A node switched on by bmcli also gets `nodeN_power_on` (the wall clock,
epoch seconds) and `nodeN_power_on_boot` (`boot_id:seconds since boot`),
removed when it is off: `/metrics` reports how long it is on from them
(`bmcd_node_power_on_seconds`). They are written with the power change,
no write of their own.

`nodeN_serial_speed`: the speed of node N's console (`node serial speed
set`), none: 115200.

A key that goes away (eg. the inventory of an emptied slot) is written as
`key=` while an earlier file still has it. `board sync` (the bmc service
on every start) saves the merged state with the node power as the hardware
has it; a node in an undefined state (partial, unknown) keeps its saved
value.

The cache is copied to the persistent file ("flushed") when the two differ and
* after a change, if the persistent file is missing or the mtimes of the
  two are `BMCLI_STATE_FLUSH_S` (default 1800) seconds or more apart, either
  way, so a clock set late at boot (NTP) does not hold flushes back; so at
  most one flash write per 30 minutes of switching;
* always on `board save`, `board flush` and when the bmc service stops (also
  on reboot or poweroff, see Service).

A change within the 30 minutes stays in the cache until then (`-v` says
`state not flushed ...: not due`). After a reboot the cache is gone, the
persistent file is read again. A key edited by hand in `/var/lib/bmcli`
is hidden by the same key in the cache (`rm /run/cache/bmcli/state`).

`board restore` reads the merged state. If none exists, it
changes nothing. Nodes missing from the file are left alone. Nodes switched on
wait `stagger` ms (default 1000) after the previous one, to spread the inrush.
Nothing is written when the content did not change, to save flash writes.

## Service

`/etc/init.d/bmc` (OpenRC, default runlevel), mode from `/etc/conf.d/bmc`:

| `BMC_MODE` | start | stop |
|---|---|---|
| `sync` (default) | detect the board, log the node state, `board sync`: en lines driven to match the rails, LEDs set; no power change | `board flush` (`BMC_FLUSH_ON_STOP=yes`) |
| `restore` | `board restore $BMC_RESTORE_OPTS`, then `board sync` | `board save` (`BMC_SAVE_ON_STOP=yes`), if that fails or else `board flush` as in `sync` |

`BMC_API=yes` (the default, both modes) starts the REST API (below) as a
daemon in place of the `board sync` step, after a restore: the daemon syncs
the board, then serves. On stop the daemon is stopped first, then the save or
flush. `rc-service bmc reload` sends it SIGUSR1: it executes itself again
(new code after an update, same pid, synced again). `BMC_API=no`: the
`board sync` step, no server.

A sync is needed after every boot: after a kexec the en lines are undriven
inputs and the power LED is off. It does nothing while bmcd is running or
enabled, both would fight over the lines. The image enables it unless
`BMC_ENABLE=no`; `rcbmc` (from `update-rc`) calls it too. Stop runs on reboot
and poweroff too (default runlevel left before `mount-ro`), so the cached state
reaches `/var/lib/bmcli`; with a read-only overlay (`/etc/conf.d/mmc`
`RO=yes`) stop makes it writable for that (`/etc/init.d/mmc rw`) and
read-only again after (`stop_pre`, `stop_post` in `/etc/conf.d/bmc`; a
writable overlay is left as it is). Stop never fails: errors are
shown, then ignored. BootToRam stops it before the switch to RAM and does not
start it there (`/etc/conf.d/BootToRam`).

The sync sets the node consoles to their speed, see Node consoles.

### Node consoles: `serial`

Node N's console is `/dev/ttyS<N>` on the BMC (v2.4 and v2.5). After a
boot the ttys are in tty defaults (9600, cooked): reading one gives nothing.
`board sync` (the bmc service on start, the API server before it serves)
sets each to its node's speed, raw, no echo (the node echoes); a tty that is
so already is left alone.

```
# bmcli node serial
NODE  TTY        BAUD    SOURCE  TTY NOW
node1 /dev/ttyS1 115200  default 115200 raw
node2 /dev/ttyS2 1500000 set     1500000 raw
```

`bmcli node serial [speed] [status] [NODES]`: the speed stored (SOURCE
`default`: none stored, 115200, what an RK1 and a CM4 use) and the tty as it
is now (`! not as set` until a sync). `bmcli node serial speed set SPEED
NODES` stores the speed as `nodeN_serial_speed` in the state, next to the
inventory (an inventory refresh keeps it), and sets the ttys at once;
`set default NODES` removes it. SPEED: the standard rates 300 .. 3000000
(as bmcd's `uart_baud`), anything else is refused. The status table (`bmcli
node`, `board`) has it as BAUD, `inventory show` as BAUD too.

Tested on v2.4 with an RK1 and a CM4 running over a kexec reboot: both ran
through (no shutdown of the RK1, whose en is its power button), all four en
lines were driven, the power LED was set again.

### Node VLANs: `vlan`

The node ports `node1`..`node4` of the board switch (bridge `sw0`, VLAN
aware, offloaded to the switch, see [Hardware.md](Hardware.md)) carry one
untagged VLAN, the PVID, and any number of tagged ones. The image starts
with PVID 4094 (the BMC's `mgmt` VLAN) on every port, nothing tagged.

```
# bmcli node vlan add 10,20-23 2
node2: vlan pvid 4094, tagged 10,20-23 (add 10, add 20, add 21, add 22, add 23)
# bmcli node vlan add pvid 100 2
E: node2 has PVID 4094 already: use 'set pvid VID' or 'del pvid' first
# bmcli node vlan set pvid 100 none 3
node3: vlan pvid 100, tagged - (del 4094, add 100 pvid untagged)
# bmcli node vlan
NODE  PVID  TAGGED           SOURCE  SWITCH NOW
node1 4094  -                switch  as set
node2 4094  10,20,22,23      set     as set
node3 100   -                set     as set
node4 4094  -                switch  as set
```

`bmcli node vlan add|del|set [pvid VID|none] [VIDS] NODES`: plain VIDs
(`10`, `20-23`, `10,20-23`) are tagged, `pvid VID` the untagged one.
`add` adds (a VID there already: no change), `add pvid VID` only on a port
without a PVID (else refused, nothing changed, on none of the nodes
given); `del` (also `remove`, `rm`) removes VIDs (one not there: a
warning) and with `pvid` the PVID; `set` replaces both (`none`: no tagged
VLANs, `pvid none`: no PVID). A VID cannot be the PVID and tagged on one
port. The last words are the nodes: `node vlan add 3 2` is VID 3 on node 2.

Changes apply at once (`bridge vlan add|del`) and go into the state
(`nodeN_vlan_pvid`, `nodeN_vlan_tagged`); SOURCE `switch`: nothing stored,
the switch's config adopted. `board sync` (boot, API start) sets the
stored VLANs again, `board save` also writes them to
`/etc/network/interfaces.d/nodeN` (when writable; read-only: a warning).
The status table (`bmcli node`, `board`) shows them as PVID and VLANS, `!`
when the switch differs from the state.

### Board network: uplinks, bridge or bond

```
# bmcli board network
network: bridge (ge0 ge1 in sw0)

PORT  PVID  TAGGED           SOURCE  LINK       SWITCH NOW
ge0   4094  -                switch  up 1000    as set
ge1   4094  -                switch  down       as set
bond0 4094  -                switch  -          not in use (bridge mode)
# bmcli board network set mode bond try 60
network: mode bond, applied (id bcb4d708)
network: confirm within 60 s ('bmcli board network confirm'), else it is reverted
# bmcli board network confirm
network: mode bond (id bcb4d708) confirmed, stored
```

- `bmcli board network [show|status]`: the mode, the bond's settings, per
  uplink port its VLANs, link and whether it is in use.
- `bmcli board network set mode bridge|bond [bond
  802.3ad|balance-xor|active-backup] [hash layer2+3|layer2] [lacp
  slow|fast] [try SECONDS]`. bridge: `ge0` and `ge1` are two ports of
  `sw0`, each with its own VLANs. bond: both in `bond0`, `bond0` in
  `sw0`; the defaults 802.3ad, layer2+3, slow. Only the bond modes and
  hashes the switch offloads (see [Hardware.md](Hardware.md)):
  active-backup only with a kernel that offloads it, without hash and
  LACP (`hash`, `lacp` are refused then), `lacp` only for 802.3ad; the
  status names the active port. miimon is 100.
- `bmcli board network vlan add|del|set [pvid VID|none] [VIDS] PORTS [try
  SECONDS]`: the VLANs of the uplinks in use (`ge0`, `ge1` in bridge
  mode, `bond0` in bond mode), the rules of `node vlan`.
- Both can cut the BMC off its network, so they are tried: applied at
  once, reverted after `try` seconds (default 120, 10..3600) unless
  `bmcli board network confirm` comes first; `revert` goes back at once.
  One try at a time (another one is refused: busy). The timer is a
  detached `bmcli board network revert ID` (with `BMCLI_NET_TIMER=1`: it
  retries while the board is busy); `revert ID` by hand or the GUI's
  Revert stops the timer and fails at once when busy; a reboot before the
  confirmation boots the stored (old) config. Confirmed changes go into
  the state (`net_mode`, `net_bond_mode`, `net_bond_hash`,
  `net_bond_lacp_rate`, `uplink_<port>_vlan_pvid|tagged`), `board sync`
  applies them, `board save` writes `ge0`, `ge1`, `bond0`, `sw0` in
  `/etc/network/interfaces.d` (ifupdown-ng: `bond-*` and `bridge-*`
  options).
- `bmcli board` shows the network line and a pending try.

## REST API

`bmcli api start [listen SPEC]... [log stderr|syslog] [loglevel LEVEL]
[nosync]` first runs a board sync (as `bmcli board sync`; not with
`nosync`), then serves the node and board commands as JSON over HTTP until
SIGTERM. SIGUSR1: it closes its listeners and executes itself again (same
pid), the sync included: that one should change nothing, a warning if it
did; if the exec fails it logs it and serves on. The service runs it with
`BMC_API=yes`, the default (`/etc/conf.d/bmc`, `BMC_API_OPTS`, default
`log syslog`); its pid in `/run/bmcli/api.pid`, early errors in
`/run/bmcli/api.err`.

The server owns the state: through the socket a client shows what the
server reported marked `api: `, eg. `W: api: state not flushed to
/var/lib/bmcli/state: ...` (the server logs it too), `E: api: ...` for an
error. `bmcli -v` names the route first: `I: hal linux, board v2_4
(Turing Pi 2 (v2.4)), through the API unix:/run/bmcli/api.sock` or
`local (-L)`, `local (no API server answers on ...)`.

- Listeners: `api_listen=` in `/etc/bmcli/bmcli.conf` (space separated),
  default `unix:/run/bmcli/api.sock` (mode 0600, root only: no login).
  TCP: `ADDR:PORT`, `[ADDR6]:PORT`, `:PORT` (all addresses), eg.
  `api_listen=unix:/run/bmcli/api.sock :80`, the image's setting in its
  `/etc/bmcli/bmcli.conf` (GUI and API on port 80, plain HTTP). HTTPS:
  `tls:` before them (`tls::443`): TLS 1.3 only, through luasec
  (`lua5.4-sec`), key exchange X25519MLKEM768 first (OpenSSL's default);
  the certificate `api_tls_cert=`, its key `api_tls_key=` (default both
  `/etc/ssl/bmcli/bmcli.pem`), read at start and reload; the handshake runs in
  the request process. Cookies are `Secure` then (`api_cookie_secure=`).
  Too many requests at once on a TLS listener: closed without an answer
  (no 503: that needs a handshake).
- HTTPS (the image, `BMC_TLS=yes` in `/etc/conf.d/bmc`, default): the
  `bmc` service checks the certificate `BMC_TLS_PEM`
  (`/etc/ssl/bmcli/bmcli.pem`) and makes a self-signed one (EC P-256, 10
  years, SAN: the hostname, `HOSTNAME.local`, the global addresses up
  then; `/overlay` made writable for it) when it is missing, expired or
  made for another hostname (the marker `bmcli.pem.self-signed` holds it).
  A certificate of your own (key and chain in one PEM, mode 0600, no
  marker) is only checked: key and certificate must belong together;
  `rc-service bmc reload` reads it (the API executes itself again). The API then serves `tls::443` and its
  unix sockets only: no plain HTTP. When anything fails (no luasec, a bad
  certificate, port 443 taken) a warning and `api_listen` as it is (plain
  HTTP on port 80), so the GUI stays reachable.
- A socket left by a killed server is removed at start (a warning); one a
  server still answers on is refused. SIGTERM removes the socket.
- Log: `log stderr` (default) or `syslog` (ident `bmcli-api`), `loglevel`
  default notice: start, stop and the changes (`power: ...`); `info` adds
  a line per request (peer, method, path, status, user, ms; never
  passwords or tokens). In stderr mode the changes also go to syslog, as
  with the CLI.
- Login over TCP (the unix socket needs none). Every request but
  `/api/v1/login` needs one of:
  - Basic auth (`curl -u user`): user and password checked by PAM
    (service `bmcli-api`, `/etc/pam.d/bmcli-api`, `pam_unix`) through
    `/opt/bmcli/libexec/bmcli-checkpassword-pam`; full access. A wrong
    password costs ~3 s.
  - A session: `POST /api/v1/login` with `{"user":..,"password":..}` (PAM as
    above) answers a token and sets the cookie `bmcli_session` (HttpOnly,
    SameSite=Strict, Secure with `api_cookie_secure=yes`); send the cookie
    or `Authorization: Bearer TOKEN`. Expires after 30 min idle, 12 h at
    most; `POST /api/v1/logout` ends it. A session also ends as soon as the
    user's `/etc/shadow` entry changes: a new password, `passwd -l`,
    `userdel`, or its expiry date passing (the session file keeps a hash
    of the password field and the expiry date, checked on every use).
    Once a minute at most, a session's user goes through the account
    phase of PAM again (`bmcli-checkpassword-pam -a bmcli-api`, no
    password): refused there (a group rule, password aging, another
    backend), the session ends at its next use. Sessions live in
    `/run/bmcli/sessions` (gone at reboot); `rm /run/bmcli/sessions/*`
    ends all of them.
  - A static token (`Authorization: Bearer TOKEN`) from
    `/etc/bmcli/static.token.db` (0600 root, edited by hand, lines
    `user:token:scopes`, `#` comments; scopes comma separated): only the
    paths below its scopes (`node` = `/api/v1/node` and below, `board`,
    `image`, `metrics` = `/metrics`, `*` all; `/api/v1`, the route list, always), 403
    for the others.
- Limits over TCP (the unix socket has none): at most `api_max_conn=`
  (16) requests at once, and `api_max_conn_host=` (4) of them from one
  address (IPv6: one /64), more get 503 at once (TLS: closed); an address
  (IPv6: one /64) with `api_max_fail=` (10) failed logins within 60 s gets
  429 for the rest of that minute (`W: api: ADDR: 10 failed logins within
  60s, refused for now`); past `api_max_fail_all=` (60) failed logins of
  all addresses within 60 s, every address with a failed login of its own
  gets 429 too (a guesser spread over many addresses: one try per address
  and minute; clients without a failed login are not affected). Every failed login is a warning (`W: api: failed login from
  ADDR:PORT as user NAME` or `as a token`). `delay` and `timeout` take 0 to
  3600 s (the board lock is held that long).
- Who may log in: every local user PAM accepts (`pam_unix`), root too.
  Before a TCP listener leaves the lab, restrict that in
  `/etc/pam.d/bmcli-api` (eg. `auth required pam_succeed_if.so user ingroup
  GROUP` first) and give root no well known password.

```
# curl -s --unix-socket /run/bmcli/api.sock http://bmc/api/v1/node/power?nodes=3
# curl -s --unix-socket /run/bmcli/api.sock -H Content-Type:application/json \
    -d '{"nodes":[3]}' http://bmc/api/v1/node/power/on
# curl -s -k -u admin https://bmc/api/v1/board
```

A local `bmcli` goes through the server when one answers on
`$BMCLI_RUN_DIR/api.sock` (default `/run/bmcli/api.sock`): the node
commands and the board status, same output, same exit codes; the server
runs one switch at a time and logs the changes to syslog (as `bmcli-api`).
`board save|flush|restore|sync` stay local (the board lock keeps them
apart). `-L`/`--local` or `BMCLI_LOCAL=1`: always local. A socket nobody
answers on (a killed server): a warning, then local. Without the rights to
open it (not root): local, quietly. `BMCLI_LOCK_WAIT` applies to local
runs only: through the API a busy board answers at once.

`GET /metrics`: the board in the Prometheus text format, names and
labels as bmcd of the turingpi.xyz firmware (`bmcd_*`, `node="node1"`):
power (and since when), rail, en, USB mode, boot pin and config, msd, the
stored inventory with RAM and disk bytes, the switch ports (present,
link, speed, rx/tx counters), the BMC (uptime, load, memory, process,
temperature, fan, RTC, clock from the kernel and chrony, NAND, the systems
on the card), scrape duration; the full list in `API.md`. Read only, no
lock. The same on the command line: `bmcli board metrics` (a table on a
terminal, else JSON, `-y` YAML: `{"families": [{"name", "type", "help",
"samples": [{"labels", "value"}]}]}`). Over TCP with a static token of scope
`metrics` (eg. `prometheus:TOKEN:metrics` in `/etc/bmcli/static.token.db`,
`authorization: { credentials: TOKEN }` in the scrape config).

Routes: `GET /api/v1` lists them. Answers: `{"ok", "result", "log", "error":
{"kind", "message"}}`; error kinds as HTTP status: usage 400, unauthorized
401, forbidden 403, notfound 404, busy/state 409, unsupported 422 (eg. msd
of two nodes on v2.4), failed 500. `dry=1` (query or body) is a dry run.

The routes, their fields and answers in detail: `API.md`.

## Web GUI and docs

The API server also serves static files from `api_www=` (default
`/opt/bmcli/www`), without a login:

- `/gui/`: the web GUI (`/` leads there). It logs in with the API's login
  (a PAM user, `POST /api/v1/login`, session cookie) and uses the same
  routes; sections Dash(board), Nodes (power, USB and msd, inventory,
  consoles, VLANs), Network (mode, uplinks with the try banner, switch
  ports, VLAN map), Images, Board (status, health, session) and Docs.
  Plain JavaScript, no build step, nothing loaded from elsewhere.
- `/docs/`: this documentation as HTML, rendered when the image is built
  (`README.md`, `API.md`, `Hardware.md`, `index.md`).

## Tests

```
images/turingpi2-alpine.Dockerfile.d/bmcli/tests/run.sh
```

These run every command against a simulated board (`BMCLI_HAL=mock`) for v2.4
and v2.5, including warm and cold reboots. They need `lua5.4` and `luac5.4`.
The simulated reboot behaviour is what we **expect**; the hardware PoC below
checks it.

## Hardware proof of concept: does the state survive a reboot?

Run it on each board revision.

1. Copy the bmcli directory to the BMC, eg.
   `scp -r images/turingpi2-alpine.Dockerfile.d/bmcli root@<bmc>:/root/`.
2. On the BMC, install the tools: `apk add lua5.4 libgpiod`.
3. Stop bmcd, which holds the lines and applies its own state:
   `rc-service bmcd stop; rc-update del bmcd default`.
4. Run `cd /root/bmcli; tests/hw-poc.sh preflight`.
5. Measure the timing on a node you may power cycle:
   `tests/hw-poc.sh timing 4 3`.
6. Test persistence: `tests/hw-poc.sh before "1=on 2=off 3=on 4=off"`,
   then `reboot`, then `tests/hw-poc.sh after`.
   * Keep the bmc service in `BMC_MODE=sync` for this test, so you see what the
     hardware keeps by itself.
   * Witnesses: `after` also shows whether a node was power cycled during
     the reboot, even briefly, from the node's uptime. `N=msd` (instead of
     `on`) puts node N in msd; its storage gadget has a shell on the node's
     serial console (`/dev/ttySN`), the uptime is read there. `N=uart`
     does the same and then releases the node's USB link (v2.4, `bmcli
     node usb release`: the node runs on without USB, the state it has
     after any reboot; v2.5 keeps the link); `before "1=uart 3=uart"`
     works on v2.4 too, one node after the other. After the
     reboot the node is just on (msd is not kept, on v2.4 neither the USB
     route), only the console tells whether the gadget still runs. Or set
     `POC_UART_NODES="3 4"` (a shell on the console) or
     `POC_SSH_NODE<n>=root@<node>` for both runs.
7. Repeat step 6 with a cold boot (ATX off/on).
8. Repeat step 6 with `BMC_MODE=restore` in `/etc/conf.d/bmc`
   and compare.

Expected results, to be confirmed by the PoC:

| | v2.4 | v2.5 |
|---|---|---|
| warm BMC reboot | lost: the SoC pins reset, so the nodes are switched off; the service restores them | kept by the latch |
| cold boot | off; restored by the service | off: the SPL clears the latch; restored by the service |
