# BMC reboot by kexec: keep the nodes running

A reboot of the Turing Pi 2 BMC should not touch the nodes. On a v2.4 board
a plain `reboot` switches every node off; with kexec it does not. The same
kexec reboot works on v2.5 boards as well. Done on branch `bmcli` (12/2026).

Short version: `reboot` on the BMC loads the next kernel with `kexec -l` and
starts it with `kexec -e`, without a SoC reset and without U-Boot. Its device
tree is the one U-Boot would hand over, plus `regulator-boot-on` on every
node power rail that is on, so the new kernel takes the rails over instead of
switching them off.

```
reboot                          # kexec reboot, nodes keep running
touch /run/nokexec; reboot      # real reset through boot ROM, SPL, U-Boot
poweroff                        # never kexecs
bmcli board                     # shows the boot kind: kexec or u-boot
```

## How it works on Alpine (OpenRC)

kexec is done in two steps, by two init scripts of the generic recipe
`recipes/alpine/SBC+kexec` (based on the Alpine wiki's kexec page), each
with a hook in its conf.d file:

| init script | runlevel | when it acts | does | hook in conf.d |
|---|---|---|---|---|
| `/etc/init.d/kexec-load` | `default` | on stop, i.e. when `default` is left on the way down | `kexec -l KERNEL --command-line=CMDLINE [--initrd=INITRD] [--dtb=DTB]` | `kexec_load_prepare()` in `/etc/conf.d/kexec-load` |
| `/etc/init.d/kexec` | `shutdown` | on start, after `killprocs`, `savecache`, `mount-ro` | `kexec -e`, if `/sys/kernel/kexec_loaded` is 1 | `kexec_prepare()` in `/etc/conf.d/kexec` |

The order on `reboot`:

1. openrc-init sets `RC_REBOOT=YES` and leaves the `default` runlevel.
   `kexec-load` stops: only on a reboot (not on `poweroff`) and only if
   `/run/nokexec` does not exist it loads the next kernel. Filesystems are
   still writable, so the kernel and DTB can be built in `/run`.
   - defaults: `BOOTPART=/boot`, `KERNEL=vmlinuz-<flavor>`,
     `INITRD=initramfs-<flavor>`, `CMDLINE=$(cat /proc/cmdline)`, `DTB=`
     (fits a stock Alpine install),
   - before `kexec -l` it calls `kexec_load_prepare()` if the conf.d file
     defines one; it may change those variables. If the hook or the load
     fails, it only logs: the reboot goes on as a real reset.
2. The `shutdown` runlevel runs the other services down, kills the
   processes, remounts read-only. Then `kexec` starts: if a kernel is
   loaded it runs `kexec_prepare()` (hardware handover, the filesystems are
   read-only already) and `kexec -e`. Nothing loaded: it returns, the
   reboot continues as a normal reset.

Both conf.d files are empty templates in the recipe. The recipe enables
`kexec` in `shutdown`; the image enables `kexec-load` in `default`
(`350_bmcli_add_files.sh`, unless `KEXEC_ENABLE=no`).

### The Turing Pi 2 part: `/etc/conf.d/kexec-load`

The board specific file comes from bmcli
(`images/turingpi2-alpine.Dockerfile.d/bmcli/etc/conf.d/kexec-load`,
installed by `350_bmcli_add_files.sh` over the recipe's template; platform
level, so it runs after the recipe's snippet). The BMC has no
`/boot/vmlinuz-*`: U-Boot boots a FIT image. Its `kexec_load_prepare()`:

1. checks the tools (`fdtget`, `fdtput`, `dtc`, `dumpimage`),
2. takes the FIT configuration U-Boot booted (`/chosen/u-boot,bootconf` of
   the running DT, else the FIT's default) and extracts its kernel from
   `/rom/mnt/boot/turing-pi2.itb` to `/run/kexec-load/zImage`,
3. extracts that configuration's DTB and edits it (`kx_make_dtb`): copies
   U-Boot's fixups from `/sys/firmware/fdt` (`BMC_KEXEC_FIXUPS`), turns
   `/memreserve/` into `/reserved-memory` nodes, sets `/chosen/bmc-kexec`,
   and sets `regulator-boot-on` on every node rail that is on and its
   enabled supplies (`kx_keep_list`, from `/sys/class/regulator`),
4. sets `BOOTPART=/run/kexec-load`, `KERNEL=zImage`, `INITRD=` (none),
   `DTB=/run/kexec-load/dtb`; `CMDLINE` stays the running one.

It is sourced into openrc-run, so its helpers carry a `kx_` prefix (openrc
has functions like `need`), and the work runs in a subshell: an error
returns 1, the init script falls back to a normal reboot. Paths can be
overridden by `BMC_KEXEC_ITB`, `BMC_KEXEC_FDT`, `BMC_KEXEC_REGULATORS`,
`BMC_KEXEC_DIR`. `/etc/conf.d/kexec` (`kexec_prepare`) is not needed on the
Turing Pi 2: the earlier network workaround there was replaced by the DTS fix
below.

## Why a plain reboot loses the nodes on v2.4

The node power rails are `regulator-fixed` slot1..4 on PD7/PD6/PD5/PD4
(supplied by `atx-psu`, PD3), driven straight from the T113's PIO. Two things
switch them off on a reboot:

1. **The SoC reset.** `reboot` ends in a watchdog reset of the T113, which
   resets the PIO: the pins become inputs, the rails go off at the latest
   when U-Boot starts. U-Boot does not probe the slot regulators, so nothing
   puts them back. (`halt` keeps them until the next reset.)
2. **The next kernel.** Even without a reset, Linux' `regulator-fixed`
   drives its enable GPIO low when it probes, unless the regulator node has
   `regulator-boot-on`. With it, the rail is taken over as on (use_count 1,
   also propagated to its supply).

v2.4 has no external latch that would hold the levels, so the only way is to
avoid the reset (kexec) and to tell the next kernel which rails are on
(`regulator-boot-on`). The en lines (`nodeN-en`) come back as undriven inputs
after the kexec; their pull-up keeps a running node on and the `bmc` service
(`board sync`) drives them again at boot.

## Why it works on v2.5 as well

On v2.5 the rails and en lines go through a `gpio-latch`: external latches
that hold their outputs while the SoC is reset. Our kernel has
bmc-firmware's `patches/linux/tp2/power` (the v2.5 DTS uses
`preserve-boot-state`, the GPIO is requested ASIS, and a latch shadow in SoC
SRAM survives a warm reset). So on v2.5 the rails survive even a real reset;
the kexec does not make that worse:

- kexec does not touch the latch, nor the pinmux: rails, en and the USB
  route (hub route PG2) keep their levels.
- `regulator-boot-on` on the rails is harmless there: the rails are on
  already, the regulator takes them over as on.
- A real reset on v2.5 did deassert the en bits once (an RK1 shut down before
  came up again, en is its power button; a CM4 was held off). With kexec, en
  stays as it was. So kexec is the better reboot on v2.5 too.

Tested on a v2.5.1 board (12/2026): CM4 in node 3 and RK1 in node 4 kept
running over the kexec reboot (witnesses: RK1 OS uptime over SSH, the CM4
storage gadget's uptime on its ACM shell), latch shadow, regulators, en and
status identical before and after; even two nodes in msd kept running and
their `/dev/nodeN` links came back.

## What is needed

### Kernel

- `CONFIG_KEXEC=y` (`images/turingpi2-buildroot.Workspace.d/linux_defconfig`).
- The network has to survive a kexec: the EMAC is clocked by its RMII PHY
  (RTL8201F), whose reset PE10 a kernel with `reset-gpios` on the PHY leaves
  asserted on the kexec shutdown; the next kernel then fails with
  `EMAC reset timeout`, no eth0, no switch. Fixed in the DTS:
  `images/turingpi2-buildroot.Workspace.d/patches/tp2bmc/0001-tp2bmc-dts-hold-the-RTL8201F-reset-released-with-a-gpio-hog.patch`
  (no `reset-gpios` on the PHY, a `gpio-hog` on PE10 output-high instead).
- Not kexec specific, but found while testing it: the realtek-smi mutex patch
  (`patches/linux/0001-net-dsa-realtek-smi-use-a-mutex-for-the-SMI-command-lock.patch`),
  else GPIO traffic of bmcli can crash the switch driver.

### Device tree (built at reboot time)

The kernel and the DTB are taken from the FIT the rootfs boots next
(`/rom/mnt/boot/turing-pi2.itb`, so they match after an `OS update`), from
the FIT configuration U-Boot picked (`/chosen/u-boot,bootconf`, eg.
`config-v2.4.0#locked`), extracted with `dumpimage -T flat_dt`. That DTB is
clean (no marks of an earlier kexec carry over); added to it:

| what | why |
|---|---|
| `regulator-boot-on` on every enabled node rail (`nodeN-power` consumer) and its enabled supplies (`atx-psu`) | the next kernel takes the rails over instead of switching them off; boolean, no value (6.18 warns otherwise) |
| U-Boot's fixups, copied from the running DT (`BMC_KEXEC_FIXUPS`): `/memory`, `/psci`, the CPUs' `enable-method`, `local-mac-address`, `serial-number`, `/chosen u-boot,*` | U-Boot is skipped, so its additions must be carried over: no RAM node, no 2nd core, a random MAC (other DHCP address) otherwise |
| another system instead, if `/run/kexec-root/` exists (`NAND kexec --yes` for the NAND system, `NAND kexec mmc --yes` back to SD/MMC): kernel and DTB from its `turing-pi2.itb`, its `cmdline` replaces `root=`, `rootfstype=`, `ubi.*` of the running command line | switch between SD/MMC and NAND without U-Boot; `NAND` checks the target system before |
| `read-only` on the boot partition and the EEPROM (`BMC_KEXEC_LOCK`, what U-Boot's `#locked` configuration sets), on every kexec, not copied; left out if `/run/kexec-unlock` exists (`NAND unlock`) | write protection; an unlock holds for one kexec boot only, the one after is locked again |
| `/memreserve/` (PSCI code) as `/reserved-memory/memreserve@ADDR` | `fdtput` cannot write memreserve; without it the reservation was lost after the 2nd kexec in a row and a later kexec hung after "Bye!" |
| `/chosen/bmc-kexec` (timestamp) | marks a kexec boot, `bmcli board` shows it |
| `bootargs` | from `kexec --command-line` (the running `/proc/cmdline`) |

The supply chain is followed through `*-supply` phandles too: after a kexec
boot the kernel has no `regulator.N-SUPPLY` links for rails that were
boot-on. A new U-Boot fixup has to be added to `BMC_KEXEC_FIXUPS` (find it by
diffing `dtc -I dtb -O dts -s` of the FIT DTB and `/sys/firmware/fdt`).

### Userland

- Packages: `kexec-tools` (recipe `alpine/SBC+kexec`), `dtc` (`dtc`,
  `fdtget`, `fdtput`) and `u-boot-tools` (`dumpimage`), the latter two in
  `images/turingpi2-alpine.Dockerfile.d/150_bmcli_install_pkgs.sh`.
- The init scripts `kexec-load` (default) and `kexec` (shutdown) with the
  Turing Pi 2 `/etc/conf.d/kexec-load`, see "How it works on Alpine".
  By hand: `sh -c '. /etc/conf.d/kexec-load; BMC_KEXEC_DIR=/tmp/k kexec_load_prepare'`.
- The `bmc` service (bmcli, `sync` mode) at boot: drives the en lines and the
  power LED from the actual state.

## Timing

v2.4, no node on, DHCP: kexec `reboot` to SSH 31-33 s (shutdown 6 s incl.
2 s for the load), normal reboot 34 s (boot ROM, SPL, U-Boot 4.9 s). kexec
saves ~2 s net; the point is the nodes, not the speed.

## Limits, open

- Only controlled reboots: a watchdog reset, a crash or the reset button
  still reset the SoC (v2.4: nodes off).
- `preserve-boot-state` plus a `fixed.c` fix (sync `ena_gpio_state` with the
  inherited level) in the v2.4 DTS would make the `regulator-boot-on` edits
  unnecessary; not done.

Details and hardware findings: `docs/TuringPi2-Alpine/bmcli/CLAUDE.md`.
