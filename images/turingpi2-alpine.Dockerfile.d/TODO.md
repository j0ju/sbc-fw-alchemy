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
      rescue boot idea (isolated VLAN) in `docs/TuringPi2-Alpine/bmcli/CLAUDE.md`
* logging
    * (/) local logging
    * if remote logging is wanted start rsyslogd with templated config
* (/) bmcd dropped (12/2026), replaced by bmcli (`bmcli`, `Node`, service
  `bmc`); `100_install_bmcd.sh.disabled`, `build_bmcd.sh` stay for reference
  * (/) otg works (service `otg`, without bmcd)
  * (-) tpi, WebIF (its authentication issue with alpine's /etc/shadow was
    never solved), building bmcd properly: not needed any more
  * helper scripts in `273_seed_config.sh.d/usr/local/bin` still call `tpi`
    and fail without bmcd: `on`, `off`, `pwr`, `msd`, `extusb`, `intusb`,
    `otg`. Port them to bmcli (`Node power on|off`, `Node msd`, ...) or
    remove them; check `FlashNode`, `PatchNode`, `RK1-Boot-from-eMMC` too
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

* bmcli: next steps (shorter msd waits: done; TuringPi2 v2.5: in code and
  mock, hardware test open) and ideas (big image with the gadget blobs,
  remote API client, rescue boot) are in
  `docs/TuringPi2-Alpine/bmcli/CLAUDE.md`, "Next" and "Ideas, not done"
