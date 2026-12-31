# TuringPi2 - Alpine: TODO

Image files are named relative to `images/turingpi2-alpine.Dockerfile.d/`.
(/) done, (-) dropped.

* (/) default netconfig
    * (/) split config for easier modification by tools (was: bmcd; now
      bmcli, if it ever configures the switch)
    * (/) dhcpv4
    * (/) fe80::bc
    * (/) 169.254.23.14
    * (/) dns can be set manually via openresolv/resolvconf
    * dhcpv6 ?
    * VLANs on the switch ports: `interfaces.d/ge0`, `ge1` say "adopted by
      bmcd"; bmcd is gone. Who sets them now (by hand, bmcli)? See also the
      rescue boot idea (isolated VLAN) in [bmcli/CLAUDE.md](bmcli/CLAUDE.md)
* logging
    * (/) local logging
    * if remote logging is wanted start rsyslogd with templated config
* (/) bmcd dropped (12/2026), replaced by bmcli (`bmcli`, `Node`, service
  `bmc`); `100_install_bmcd.sh.disabled`, `build_bmcd.sh` stay for reference
  * (/) otg works (service `otg`, without bmcd)
  * (-) tpi, WebIF (its authentication issue with alpine's /etc/shadow was
    never solved), building bmcd properly: not needed any more
  * helper scripts in `273_seed_config.sh.d/usr/local/bin` (tpi is gone):
    * (/) `pwr`, `on`, `off` (one multicall script): on `bmcli node power`,
      steps left to right (`pwr off 3 on 3`), modes on, off, reset,
      shutdown; tests in `bmcli/tests/run.sh`
    * (/) `msd`: `tpi advanced -n N msd` -> `bmcli node msd N` (and
      `msd stop N`, `msd`); tests in `bmcli/tests/run.sh`
    * `FlashNode`, `PatchNode`: call `msd`, then find the disk by its SCSI
      vendor `Rockchip` / `RPi-MSD-` (the old loaders only); the storage
      gadgets have the disk name there (`mmcblk0`, `nvme0n1`, `sda`) and
      several disks per node: take `/dev/nodeN/<disk>` (mdev hook), with an
      option for the target disk; their `on`/`off` calls work (`pwr`)
    * `RK1-Boot-from-eMMC`: only calls `on`, works; check that U-Boot's
      `autoboot:` prompt still reaches the console in time
    * `SN`: no change
  * bmcd leftovers to remove or reword: `Dockerfile.seed` (commented bmcd tarball), `273_seed_config.sh`
    (commented `rc-update add bmcd`), `100_install_rpiboot.sh` and
    `100_install_rkdevloptool.sh` ("install bmcd" comment), `Makefile.ext`
    (bmcd tarball target, `build_bmcd.sh`); `interfaces.d/ge0`, `ge1` see
    VLANs above
* fix `FlashNode` and `PatchNode` (in `273_seed_config.sh.d/usr/local/bin`),
  broken since bmcli's storage gadgets replaced the old msd loaders:
  * they call `msd` (now `bmcli node msd`, works), then find the disk by
    its SCSI vendor `Rockchip` / `RPi-MSD-` (`FlashNode`'s
    `find_usb_device`): the old loaders only; the storage gadgets have the
    disk name there (`mmcblk0`, `nvme0n1`, `sda`) and several disks per
    node
  * take `/dev/nodeN/<disk>` (mdev hook) instead, with an option for the
    target disk (default: the eMMC); the SBC type (RK1, CM4: boot dir
    `boot` or `boot/firmware`) from `bmcli node inventory` or the gadget
  * their `on`/`off` calls work (`pwr`)
  * or drop them where bmcli covers it: `bmcli node flash image` writes an
    image; missing there: a root filesystem tarball onto a fresh
    filesystem (`FlashNode`), patch directories (`PatchNode`)
  * tests with the mock, as for `msd` and `pwr` in `bmcli/tests/run.sh`

* (/) [README.md](README.md) (12/2026): split into usage (README) and
  design ([ReadOnly-Rootfs-Overlay.md](ReadOnly-Rootfs-Overlay.md),
  [Rootfs-Compression-Evaluation.md](Rootfs-Compression-Evaluation.md),
  [NAND.md](NAND.md), [uboot.md](uboot.md)); documents `FlashNode`,
  `PatchNode`, `OS` (`MMC` is a link to it)
* (/) chrony
  * start with no sources and add them dynamically via chronyc?
* add basic firewall (iptables is installed, no rules: all ACCEPT)

* idea, slimmer image (12/2026): can dbus go?
  * dbus (~230 KiB, a running daemon) is only needed by avahi-daemon (mDNS,
    `<host>.local`); without mDNS both can go
  * chrony stays (decided 12/2026)

* (/) moved home dir of root to /run, for less writes on MMC/SD
  * (/) copy on boot from /root/.[!.]* to /run

* (/) initialize OTG properly

* (/) mount SD card to /mmc (service `mmc`), mount stays open; eMMC of the
  nodes via MSD: `bmcli node msd` (storage gadgets in `/mmc/<type>/`)

* (/) stack traces at boot (sunxi-ng `ccu_common.c:155`, "No max_rate,
  ignoring min_rate", kernel 6.8.12): gone, none with 6.18.63 (12/2026)

* bmcli: next steps (shorter msd waits: done; TuringPi2 v2.5: done, tested
  on v2.4 and v2.5.1 boards) and ideas (big image with the gadget blobs,
  remote API client, rescue boot) are in
  [bmcli/CLAUDE.md](bmcli/CLAUDE.md), "Next" and "Ideas, not done"

* turingpi2-alpine image: the USB boot images (the msd blobs)
  * `output/turingpi2-alpine.sqfs.img` (also `.img`, `.erofs.img`) carries
    all of them in its mmc-data partition, `/mmc/<type>/`, from
    `output/turingpi2-alpine.mmc-data.seed.tar.zst`: the RK1, CM4, CM5
    storage gadgets, RK1 and CM4 netgrub, the RK1 eMMC U-Boot, the ORIN
    gadget dirs
  * updates of a running BMC: the rootfs with `OS update <sqfs>` (`MMC
    update`); the `/mmc` files are not in the sqfs, so on every sqfs update
    the mmc seed has to be updated as well: `OS seed
    turingpi2-alpine.mmc-data.seed.tar.zst` (the seed's own files only,
    the OS images in `/mmc/<type>/` stay)
  * idea: `OS update` updates the seed too (eg. `OS update SQFS [SEED]`, or
    a seed found next to the sqfs, or the seed shipped in the sqfs and
    unpacked to `/mmc` when it is newer), so rootfs and USB boot images
    never drift apart
  * (/) seed upgrade workflow using the seed's file list
    `/mmc/TP2/mmc-data.seed.files` (paths relative to `/mmc`, files only,
    itself included; in the seed since 12/2026): `OS seed [-n] [-b] SEED`
    (12/2026) 1. deletes (`-b`: moves to `TP2/seed.PREVIOUS`) the files the
    installed list names and the directories left empty, 2. `tar -xf` SEED
    `-C /mmc`, 3. writes SEED's list. Only the seed's own files go, nothing
    else under `/mmc` is touched. No installed list (older cards): nothing
    is removed. Open: part of `OS update` (the idea above)
  * running from NAND: the NAND overlay has only the RK1 and CM4 USB boot
    images (`NAND_SEED_SKIP`: CM5, ORIN, to save NAND); msd of a CM5 or a
    Jetson Orin needs the SD/MMC card with its mmc-data partition on
    `/mmc` (the NAND system does not mount it, the `mmc` service is
    disabled there): the SD/MMC system (`NAND kexec mmc`), or an idea:
    the NAND system mounts the card's mmc-data read-only for them

* Jetson Orin (`bmcli node msd`: done, driver tegrarcm,
  [Orin-Storage-Gadget-PoC.md](Orin-Storage-Gadget-PoC.md)):
  * (/) read the Orin's QSPI flash (MB1, MB2, UEFI; what it boots after a
    failed RCM load): the storage gadget exports it as `mtdblock0` (bus
    `mtd`), no change of `l4tboot` needed (NVIDIA's flashing applet path
    not needed); reads at 35 MB/s
  * write the QSPI: works in principle (mtdblock, read-write); to try with
    a backup first, whole partitions (mtdblock rewrites each erase block,
    not safe against power loss); RCM always recovers the module.
    Read-only by default (the init has only a global `ums.ro=`)?

* ideas (from the old README):
  * snapshots, backup, restore: (/) `OS snapshot` (create, rollback, dump,
    `/mmc/TP2`) and `OS dump`; to check on the Turing Pi 2 image
  * factory reset without losing the config? (eg. a fresh overlay, the
    old one kept as a snapshot)
  * gotty (or similar) as web terminal server for the node consoles
  * users node1 to node4, SSH login only to view the serial console of
    their node
