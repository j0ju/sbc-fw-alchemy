# bmcli: working notes for Claude

Findings from hardware sessions on a Turing Pi 2 v2.4 BMC (Linux 6.18.63,
U-Boot 2024.01) and ideas not done yet. User docs: `README.md` next to this
file. Code: `images/turingpi2-alpine.Dockerfile.d/bmcli/`.

## Rules

- Run `tests/run.sh` (mock, needs `lua5.4`, `luac5.4`) after every change,
  before touching hardware. New hardware behaviour goes into `hal/mock.lua`
  first, so the tests cover it.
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
- 6.18 warns about boolean DT properties that carry a value: set
  `regulator-boot-on` with `fdtput` without a value, never `-t s ... ""`.

## In the image

- turingpi2-alpine: `RECIPE alpine/SBC+kexec` in `Dockerfile.seed`, bmcli
  itself is part of the image dir: `150_bmcli_install_pkgs.sh` (packages),
  `350_bmcli_add_files.sh` (files). The image is singlestep (no
  `meta: onestep`), which copies only snippets and their `.d` dirs, so the
  sources come as `350_bmcli_add_files.sh.d -> bmcli`.
- Enabled: `bmc` and `kexec-load` (default), `kexec` (shutdown).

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
  `serial-number`, `/chosen` `u-boot,*`, `read-only` on EEPROM and boot
  partition (`#locked` config). `/memreserve/` (PSCI code) becomes a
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

## Ideas, not done

- Send the realtek-smi mutex patch upstream (netdev): only after more tests
  and a better understanding of the problem (mainline `realtek-smi.c` may
  differ, the tp2 SMI arbiter patch is not upstream, why gpiolib calls
  set_config on every direction change).

- `bmc` service (default runlevel, replaces the former bmcli service): modes
  `sync` (default: detect, log, `board sync`; tested, no side effects on a
  running RK1 and CM4 over a kexec reboot) and `restore` (restore on start,
  save on stop). Idea: `BMC_MODE=api`, a daemon serving the bmcli operations.
- Node console ttys: `/etc/conf.d/bmc` sets `/dev/ttyS1..4` to
  `115200 raw -echo` in `start_post()` (tty defaults give nothing when read).
  Move into the script or bmcli once the UART per node is known for v2.5.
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
- Autosave on a read-only overlay: power switches exit 2 when the state file
  cannot be written. Undecided: remount rw, state on `/mmc`, or warn only.
- Power LED after a kexec: done, the bmc service runs `board sync` at boot.
