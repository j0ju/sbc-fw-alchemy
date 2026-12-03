# bmcli – board management CLI for the Turing Pi 2 BMC

`bmcli` controls the Turing Pi 2 (v2.4, v2.5) from its BMC. It is meant to
replace `bmcd`/`tpi` on the Alpine image in the long run. It is written in
Lua 5.4 and is **not a daemon**: it writes sysfs and sets GPIO lines through
the libgpiod v2 tools, then exits.

Status: proof of concept, node power and board state only.

* code: `images/turingpi2-alpine.Dockerfile.d/bmcli/`
* install: `images/turingpi2-alpine.Dockerfile.d/150_bmcli_install_pkgs.sh`
  (packages) and `350_bmcli_add_files.sh` (files, sources from
  `350_bmcli_add_files.sh.d`, a symlink to `bmcli/`), together with
  `RECIPE alpine/SBC+kexec`
* plan and hardware findings: Claude project "bmcli", `claude/bmcli-plan.md`

## Usage

Syntax follows `ip` from iproute2: `bmcli OBJECT [ID] [VERB] [ARGS]`.
Names can be abbreviated if unique (`bmcli n 2 p of`). IDs are `1`..`4`,
`all`, lists and ranges (`1,3`, `2-4`). Without an ID a command applies to all nodes.

```
bmcli node                      # status of all nodes
bmcli node 2 power on           # idempotent: "unchanged" if already on
bmcli node set 1,3 power off    # iproute2 style, same thing
bmcli node power off 4
bmcli node 1 power reset        # hard reset: power cycle, see below
bmcli node 1 power reset delay 5
bmcli node 1 power shutdown     # clean power off of an RK1, see below
bmcli node 1 msd                # RK1 eMMC as /dev/sdX on the BMC, see below
bmcli node 1 msd stop
bmcli node 1 power shutdown timeout 90
bmcli board                     # board and node status
bmcli board save                # snapshot -> /var/lib/bmcli/state
bmcli board restore             # apply saved state, see below
bmcli board sync                # front panel power LED from actual state
bmcli -n node all power off     # dry run, prints what it would do
bmcli -t node 2 power on        # with timing
bmcli -v board                  # with latch shadow, LED and line errors
```

Exit codes: 0 ok, 1 usage error, 2 hardware or state file error. After a
node was switched, a state that cannot be saved (eg. read-only overlay) is
only a warning (`W: state not saved: ...`), the exit code is the switch's;
`board save` still fails.

## Status columns

| column | source |
|---|---|
| `RAIL`  | regulator `/sys/bus/platform/devices/nodeN-power/state` |
| `EN`    | line `nodeN-en`, read with `gpioget --as-is` (does not change it to input); `1*`/`0*`: the line reads so, but is not driven (input) |
| `LATCH` | v2.5 only: latch shadow word `/sys/bus/platform/devices/gpio-latch/shadow`, decoded like bmcd |
| `POWER` | `on` = rail on and en 1, `off` = rail off, `partial` = rail on but en 0 |

A `! latch says …` note means the latch and the rail/line disagree.

## Power sequencing

The order is taken from bmcd. To switch on: rail `enabled`, wait 100 ms, then
`nodeN-en=1`. To switch off: rail `disabled`, wait 100 ms, then `nodeN-en=0`. A
step is skipped when it is already in place, so repeated calls change nothing.
After a change the power LED is synced and the changed nodes are merged into
the saved state (`BMCLI_AUTOSAVE=0` turns that off). Only the touched nodes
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

### Node storage on the BMC: `msd`

Like `tpi advanced msd` (bmcd). For an RK1 or a CM4 on a v2.4 board:

1. node off, its USB routed to the BMC (USB mux, `USB_SWITCH`, USB-A port
   power off), USB device mode and the boot pin (`nodeN-rpiboot`) set,
2. 2 s off, power on, boot pin released after 1 s: the module boots from USB,
   by the vendor of its USB boot device:
   * RK1 (`2207`, maskrom): `rkdeveloptool db` loads the RK3588 SPL loader
     (usbplug, the one bmcd uses, `/opt/rockchip/share/rk3588_spl_loader_v1.08.111.bin`),
     the `rockusb` kernel module makes its eMMC a block device (vendor `Rockchip`),
   * CM4 (`0a5c:2711`), preferred: if
     `/mmc/CM4/turingpi2-alpine.CM4.mass-storage-gadget64.bin` exists
     (`BMCLI_CM4_MSG64`), rpiboot boots a slim storage gadget made from
     usbboot's `mass-storage-gadget64`: its kernel and firmware, an
     initramfs of a static busybox, `/init` and the 8 modules not built in
     (USB gadget, AHCI). It exports each block device of the CM4 (eMMC/SD
     `mmcblk0`, SATA on node 3 `sda`, NVMe `nvme0n1`) read-write as USB
     storage (`0a5c:0104`, the CM4's device name in the SCSI inquiry
     string), plus a shell on an ACM serial port and on the CM4 console.
     The file is a `bootfiles.bin` for `rpiboot -d DIR` (the bootloader, and
     `boot.img` that it loads as RAM disk), bmcli links it into
     `/run/bmcli/rpiboot-msg64/`. Build it with
     `make output/turingpi2-alpine.CM4.mass-storage-gadget64.bin`
     (`cm4-mass-storage-gadget64.build.sh` and its `.d/init`: usbboot and
     busybox pinned; `pcie_aspm=off` in `cmdline.txt`: without it the
     ASM1061 SATA controller of node 3 panics the CM4 kernel in about 1 of
     4 boots). Not in the image (11.7 MB), copy it to `/mmc/CM4/`; power on
     to disks about 22 s (usbboot's own: 30 MB, 25 s; legacy msd: 15 s).
     `/init` takes `ums.devices=`, `ums.ro=1`, `ums.wait=`, `ums.settle=`
     on the kernel command line.
   * CM4 otherwise: `rpiboot -d /opt/rpiboot/share/rpiboot/msd` sends the
     legacy msd firmware (`bootcode4.bin`, `start4.elf`, the ones bmcd
     embeds), the VideoCore shows the eMMC as USB storage (`0a5c:0001`).
     `BMCLI_RPIBOOT_DIR` overrides both,
3. waits for that block device,
4. that block device becomes LUN 0 of the BMC gadget (`mass_storage.0` in
   `/sys/kernel/config/usb_gadget/g1`, service `otg`): a host on the BMC USB
   OTG port sees the eMMC. `noexport` skips this.

```
# bmcli -t node 1 msd
node1: msd /dev/sda (31.3 GB, Rockusb device), exported on musb-hdrc.2.auto 6580ms
# bmcli node 1 msd stop
node1: msd stopped (gadget lun released, power off)
```

The storage of the node in msd is also linked as the node names it itself,
by the mdev hook `/etc/mdev.d/node-storage` (rule `sd[a-z][0-9]*` in
`/etc/mdev.conf`, both from `350_bmcli_add_files.sh`), matched by the USB
ids of the device the disk hangs off (`2207:350b` RK1, `0a5c:0001` CM4,
`0a5c:0104` CM4 gadget: named by its inquiry string, `p` before the
partition number only after a digit):

```
/dev/node1/mmcblk0   -> ../sda
/dev/node1/mmcblk0p1 -> ../sda1
/dev/node3/sda1      -> ../sdb1    (CM4 gadget, SATA disk of node 3)
```

`msd stop` releases the LUN, switches the node off and releases the boot pin;
`power on` then boots it from its eMMC again. Not yet: v2.5 (USB hub, other
lines); with several disks (CM4 gadget) only the first one is reported and
exported by bmcli, all of them are linked. A
module that does not show up as a USB boot device within 15 s is left on in
USB boot mode: `msd stop`.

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

`/var/lib/bmcli/state`, a shell-sourceable `key=value` file:

```
# bmcli state
board=v2_5
node1_power=on
node2_power=off
```

`board restore` reads `/var/lib/bmcli/state`. If that file does not exist it
reads the image default `/etc/bmcli/state`. If neither exists, it changes
nothing. Nodes missing from the file are left alone. Nodes switched on wait
`stagger` ms (default 1000) after the previous one, to spread the inrush.
`board save` writes nothing when the content did not change, to save flash writes.

## Service

`/etc/init.d/bmc` (OpenRC, default runlevel), mode from `/etc/conf.d/bmc`:

| `BMC_MODE` | start | stop |
|---|---|---|
| `sync` (default) | detect the board, log the node state, `board sync`: en lines driven to match the rails, LEDs set; no power change | - |
| `restore` | `board restore $BMC_RESTORE_OPTS`, then `board sync` | `board save` (`BMC_SAVE_ON_STOP=yes`) |

A sync is needed after every boot: after a kexec the en lines are undriven
inputs and the power LED is off. It does nothing while bmcd is running or
enabled, both would fight over the lines. The image enables it unless
`BMC_ENABLE=no`. Other modes (eg. an API daemon) may follow.

For now `/etc/conf.d/bmc` also sets the node consoles (`BMC_NODE_TTYS`,
`/dev/ttyS1..4`) to `115200 raw -echo` in `start_post()`: in tty defaults a
node console gives nothing when read.

Tested on v2.4 with an RK1 and a CM4 running over a kexec reboot: both ran
through (no shutdown of the RK1, whose en is its power button), all four en
lines were driven, the power LED was set again.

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
   * Set `POC_SSH_NODE<n>=root@<node>` for both runs. Then `after` also shows
     whether a node was power cycled during the reboot, even briefly.
7. Repeat step 6 with a cold boot (ATX off/on).
8. Repeat step 6 with `BMC_MODE=restore` in `/etc/conf.d/bmc`
   and compare.

Expected results, to be confirmed by the PoC:

| | v2.4 | v2.5 |
|---|---|---|
| warm BMC reboot | lost: the SoC pins reset, so the nodes are switched off; the service restores them | kept by the latch |
| cold boot | off; restored by the service | off: the SPL clears the latch; restored by the service |
