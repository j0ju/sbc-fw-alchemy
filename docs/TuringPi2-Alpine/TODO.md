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
    * `msd`: `tpi advanced -n N msd` -> `bmcli node msd start N`
    * `intusb N` (`tpi usb -n N -b device`) -> `bmcli node usb route bmc N`
    * `extusb`, `intusb`, `otg` (`tpi usb -n N device|host [-b]`: node as
      USB device to the USB-A port or to the BMC, node as host): bmcli has
      no command for the USB routing alone yet: the options per revision
      and CLI proposals for `bmcli board usb` are in
      [TuringPi2-USB-Routing.md](TuringPi2-USB-Routing.md).
      v2.4: one node via the mux, its role by `nodeN-usbotg-dev`; v2.5:
      every node on the hub to the BMC or the USB-C port, only node 1 to
      its USB-A port, no role line (but node 1's)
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
* [README.md](README.md): `flash IMG NODE` is documented, the image has
  `FlashNode` (other options); `PatchNode`, `BootToRam` still "TBD"; check
  `MMC` against `OS` (both in the overlay recipe)
* (/) chrony
  * start with no ressource and add them dynamically via chronyc ?
* add basic firewall (iptables is installed, no rules: all ACCEPT)

* idea, slimmer image (12/2026): can dbus go?
  * dbus (~230 KiB, a running daemon) is only needed by avahi-daemon (mDNS,
    `<host>.local`); without mDNS both can go
  * chrony stays (decided 12/2026)

* (/) moved home dir of root to /run, for less writes on MMC/SD
  * (/) copy on boot from /root/.[!.]* to /run

* (/) initialize OTG properly

* (/) mount SD card to /mmc (service `mmc`), mount stays open; eMMC of the
  nodes via MSD: `bmcli node msd` (storage gadgets in `/mmc/CM4/`, `/mmc/RK1/`)

* (/) stack traces at boot (sunxi-ng `ccu_common.c:155`, "No max_rate,
  ignoring min_rate", kernel 6.8.12): gone, none with 6.18.63 (12/2026)

* bmcli: next steps (shorter msd waits: done; TuringPi2 v2.5: done, tested
  on v2.4 and v2.5.1 boards) and ideas (big image with the gadget blobs,
  remote API client, rescue boot) are in
  [bmcli/CLAUDE.md](bmcli/CLAUDE.md), "Next" and "Ideas, not done"
