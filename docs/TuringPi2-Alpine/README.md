# TuringPi2 - Alpine

An Alpine based BMC Linux for the Turing Machines Turing Pi 2 (v2.4, v2.5).
Built from `images/turingpi2-alpine.Dockerfile.d/`; open items in
[TODO.md](TODO.md). USB of the nodes per board revision:
[TuringPi2-USB-Routing.md](TuringPi2-USB-Routing.md).

## Features

 * It runs from the SD card (NAND: see `NAND` below).
 * Credentials are the same as for the original firmware.
 * Node control with `bmcli` (power, USB boot/storage of RK1 and CM4,
   state over BMC reboots) instead of bmcd/tpi, which are no longer in the
   image: see [bmcli/README.md](bmcli/README.md).
 * Network
   * VLANs and bonding are supported, VLANs tested
   * VLANs with proper isolation, tagged and untagged on ge0/1 and
     node1/2/3/4
   * if DHCPv4 does not work, access per default via the link local
     addresses fe80::bc and 169.254.23.14
   * the config below `/etc/network/interfaces.d` is structured so that
     external programs (like a BMC daemon) can modify it easily
 * Logging: busybox sysklogd and klogd locally; a rsyslog config for remote
   logging is prepared (this cascade gives a properly formatted syslog with
   hostname fields), see Logging below.
 * The config in `/etc` is maintained via etckeeper.

## Quickstart / Making of

 * It compiles the kernel via buildroot from official sources with a slighly different config.
 * Kernel an modules are then merged with an alpine/armv7 userland.
 * Kernel and read-only rootfs reside in partition 1 / ext4 mounted ad /rom
 * Partition 2, ext4 LABEL=mmc-data mounted as /mmc, comes with the image (`.img`, `.sqfs.img`,
   `.erofs.img`; the scripts' TARBALL), seeded from
   `output/turingpi2-alpine.mmc-data.seed.tar` (the USB boot images in `/mmc/<type>/`);
   on first boot it is grown to the end of the SD card (`/lib/preinit.d/050_grow_mmc_data.once`).
   Without it (an image made without a seed tarball) it is created on first boot (f2fs).
 * read-write root filesystem is created with overlayfs with base /rom and read-write store /mmc/overlay

 Note: The default secret is the same as from the official firmware. Change it!

### Flash to NAND

The Turing Pi2 has a NAND flash.
Instead of A/B booting, we are always booting from eMMC if available. NAND is fallback with minimal config and state.

Flashing the running SD system to NAND with the tool [`NAND`](#nand):

```
NAND unlock   # only needed to update u-boot in /dev/mtd0
reboot        # a kexec reboot: /dev/mtd0 writable for this boot only
NAND flash
NAND sync     # optional: flash copies the config already
touch /run/nokexec; reboot   # back: a reset boots from SD, so we do a reboot check, bootf it worked
NAND kexec --yes             # checks the NAND system, kexec into it
NAND kexec mmc --yes         # back: checks the SD system, kexec into it
```

Without kexec, a reset (`touch /run/nokexec; reboot`) boots from SD too.

Note: check if the system is reset safe and can boot from NAND, 
      so you have a fallback in NAND if needed.

Note: `flash` removes `rootfs` and `overlay` before it writes the new
`rootfs`; if this fails, boot from SD and run it again. To boot from NAND by
hand in u-boot see [uboot.md](uboot.md).

### Root image: squashfs, zstd, 256k blocks

`output/turingpi2-alpine.sqfs` is the root image on SD (`CURRENT/root.sqfs`)
and, as it is, on NAND (UBI volume `rootfs`); U-Boot loads
`/boot/turing-pi2.itb` from it. Set in
`images/turingpi2-alpine.Dockerfile.d/Makefile.ext` (`SQFS_COMPRESSOR`,
`SQFS_COMPRESSOR_OPTS`, `SQFS_BLOCKSIZE`); other images keep xz with 512k blocks.

 * **zstd, level 19**: U-Boot's squashfs reads gzip, lzo and zstd, not xz or
   lzma; zstd also decompresses about twice as fast on the BMC's two
   Cortex-A7 cores. Level 15 is 8% larger than 19, 22 not smaller.
 * **256k blocks** (design decision 12/2026): RAM and speed before flash
   space. Small files share fragment blocks; reading one decompresses the
   whole block, and the kernel keeps only 3 of them
   (`SQUASHFS_FRAGMENT_CACHE_SIZE=3`). Bigger blocks mean more work and more
   cache RAM per read, on a BMC with 116 MB RAM. May go back to bigger blocks
   if the flash gets tight.

Measured 12/2026 on a v2.4 BMC (tp2 image `2026-12-05-17.56-42db9b8`, same
content in every variant; sshd: after the start of `BootToRam`, the image in
RAM, so decompression only, two runs; read all: every file, cold cache):

| image | size | sshd in RAM | read all | free RAM |
|---|---|---|---|---|
| xz, 512k (before) | 37.3 MB | | 21.8 s | |
| zstd 19, 128k | 42.1 MB | 13.3 / 14.1 s | 7.5 s | 48 MB |
| **zstd 19, 256k** | 41.2 MB | 13.5 / 14.1 s | 8.1 s | 48 MB |
| zstd 19, 512k | 40.3 MB | 14.9 / 14.2 s | 10.0 s | 41 MB |
| zstd 19, 1M (max) | 39.7 MB | 15.9 / 16.3 s | 13.1-16.7 s | 37-43 MB |

Booted from SD (kexec reboot), xz against zstd at 512k: sshd at 15 s against
11 s after kernel start. The xz read-all time was taken from SD, not RAM.

## Tools

### minicom
Minicom is per defautl configured with CTRL-X as comand key. CTRL-X CTRL-X exits.

The following command Will bring up the serial console of the node 1.
```
minicom node1
minicom n1
minicom 1
```
The same would haben with node2,n3,4 for the other nodes.

Note: nothing else reads the node UARTs (no bmcd), so input and output are
not garbled; the `bmc` service only sets their line settings at boot.
Idea: The otherway around it would allow eg gotty or similar to be used as web terminal server.

### `pwr`, `on`, `off`, `msd`

Short wrappers for node operations. `pwr`, `on`, `off` call `bmcli node
power` (one multicall script); `bmcli` (or `Node`, the same as `bmcli
node`) does all of it and more, see [bmcli/README.md](bmcli/README.md).

 * `pwr` - display the current node status
 * `on NODES` - NODES 1..4, lists, ranges or all, eg. `on 1`, `on 1,3`
 * `off NODES`
 * `pwr MODE NODES [MODE NODES ...]` - MODE on, off, reset, shutdown;
   left to right, eg. `pwr off 3 on 3` power cycles node 3
 * `msd NODE` - still calls tpi (gone), use `bmcli node msd start NODE`:
   the node's storage as block devices on the BMC (`/dev/nodeN/...`)

### `flash`
`flash` flashes an image file to a node.
```
flash IMG NODE
```
IMG is an image file. It can be xz, zst or gz compressed.
In case of CM4 it can be an tar of an rootfile system (generated with this toolchain, too),
so that rootfs can be something different than ext4 (eg f2fs, btrfs, ...).

### `PatchNode`

...TBD...

### Alpine

This uses alpine openrc, with per default
 * ssh
 * bmc (`bmcli board sync` at boot, see [bmcli/README.md](bmcli/README.md))
 * avahi
enabled.

Cron is not enabled per default.
It can be enabled on bootup and started with
```
rc-update add crond default
rccrond start
```

The package manager is `apk`.

Handy tools:

 * `apk add PKG`
 * `apk del PKG`
 * `apk search REGEX`
 * `apk info`
 * `apk info -L`

 * `rc-update` - display curent services enablked on system start.
 * `rc-update add SVC default` - enables start of service SVC at boot.
 * `rc-update del SVC default` - removes SVC from boot up services.

 * `update-rc` - creates aliases for all services in /etc/init.d/SVC to rcSVC, eg. rcsshd, rcnetwork.

### `etckeeper`

If booted from MMC:

The `/etc` directory is backed up by `etckeeper` which uses `git` to version control any changes.
If you install packages or change configs with `apk` it will commit changes before and after package install.

### `NAND`

Is a tool to help flashing current booted Firmware to NAND.

The BMC has two flash devices: `/dev/mtd0` holds the bootloader (u-boot),
`/dev/mtd1` is the NAND, managed by UBI. The system on NAND is the
squashfs of the SD system as it is (UBI volume `rootfs`, static) with the
config in a ubifs overlay (UBI volume `overlay`); volume 0 is `uboot-env`.
U-Boot loads `/boot/turing-pi2.itb` from `rootfs`, its squashfs reads
gzip, lzo and zstd, not xz: so `output/turingpi2-alpine.sqfs` is zstd, see
[Root image](#root-image-squashfs-zstd-256k-blocks). Until 12/2026 the
NAND held an erofs around the multi rootfs layout, for a U-Boot that read
no xz squashfs.

USAGE: `NAND <command>`, without a command it shows the help and the status.
Bash completion: `/etc/bash_completion.d/turingpi2-NAND.bash` (commands,
`flash mmc` options and `*.sqfs` images, `kexec mmc`).

Possible commands are (short form in brackets)

 * `flash` (`fl`) - flashes current system to NAND NOTE: deletes config(overlay) in NAND
   * only if booted from SD/MMC, else it aborts with exit code 2
   * the NAND `rootfs` is `/rom/mnt/CURRENT/root.sqfs` (or `root.erofs`),
     as it is; aborts if U-Boot cannot read its compression (xz, lzma, lz4)
   * removes the staging of the erofs NAND (`/overlay/nand`,
     `/overlay/nand.erofs`) if left over
   * the NAND gets the image's `boot.scr.uimg`, so the NAND system always
     boots with the bootloader locked
   * updates u-boot in `/dev/mtd0` if it differs, but only if unlocked,
     else it prints a warning and skips it
   * attaches UBI and formats the NAND if needed (also if volume 0 is not
     `uboot-env`), rewrites `rootfs` only if it differs from the image
   * remounts `/overlay` read-write to remove that staging, if read-only
     (`RO=yes`)
   * creates the UBI volume `overlay` on the free space if missing, mounts
     it at `/mnt` and fills it (files in `upper/` replace those of the
     rootfs):
     * empties it, then a full copy of `/overlay/upper` (config, root's SSH
       key, host keys); aborts if that does not fit
     * `/etc/hostname` and `/etc/hosts` with `-NAND` appended to the hostname
     * the bmcli state, `/run/cache/bmcli/state` (else
       `/var/lib/bmcli/state`) as `/var/lib/bmcli/state`
     * the USB boot images `/mmc/<type>/*.usbboot.bin` (storage gadget,
       netgrub) as `/opt/bmcli/lib/<type>/*`, if they exist; one that does
       not fit is skipped with a warning
     * the `mmc` service disabled (whiteouts of its runlevel links, as
       `rc-update del`): the NAND system leaves the SD/MMC card alone, no
       `/mmc`; `kexec mmc` and `flash mmc` mount the card themselves

 * `flash mmc [SQFS] [--dont-write-uboot] --yes` - from the NAND system: the NAND system, or the
   root image `SQFS` (eg. a copied `output/turingpi2-alpine.sqfs`), to the
   SD/MMC card (`MMC_DEV`, default `/dev/mmcblk0`), everything on it is lost;
   without `--yes` it only asks
   * only if booted from NAND; stops the `mmc` service, unmounts `/mmc`,
     refuses if anything else of the card is mounted
   * everything of `/boot` (with `mmcblk.preinit`, version from its
     `build.meta`) and `/sbin/busybox.static` come from `SQFS`
   * `wipefs -a` (only known signatures), a dos table: partition 1 ext4
     `alpine` (`MMC_ROOT_MB`, default 383, as the `.sqfs.img`), partition 2
     ext4 `mmc-data` on the rest of the card
   * partition 1 gets the multi rootfs layout of `gen-multi-rootfs-sd-img.sh`:
     `/sbin/busybox` (`/sbin/busybox.static`), `/sbin/init`
     (`-> ../boot/mmcblk.preinit`, the init of the layout in `/boot` of the image), `/sbin/preinit -> init`,
     `ROOTFS.<build.meta>/root.sqfs` (the UBI volume `rootfs`, compared after
     copying), `ROOTFS.<build.meta>/boot` (`/rom/boot`), `CURRENT`, `/boot`
   * partition 2: the USB boot images in `<type>/`, `overlay -> overlay.1stboot`
     with a copy of the NAND overlay (hostname without `-NAND`, the images
     not twice, the `mmc` service enabled again: its whiteouts removed)
   * on the NAND system the `mmc` service enabled again (`rc-update add`,
     which `flash` disabled) and started: `/mmc` is the new card
   * U-Boot (`/boot/uboot.img` of `SQFS`) at 8K, compared after writing: a
     reset boots the card (the BROM tries it first, its U-Boot takes its
     environment from `/uboot.env` on the card); NAND then only by
     `NAND kexec --yes` or without the card
   * `--dont-write-uboot`: no U-Boot on the card, a reset boots U-Boot from
     `/dev/mtd0` and NAND; the card by `NAND kexec mmc --yes`, or once with
     `nextboot` (below)

Boot the SD/MMC card once on the next reset, from the U-Boot in `/dev/mtd0`
(a card without U-Boot, `flash mmc --dont-write-uboot`): U-Boot runs `nextboot` once, deletes it and
saves its environment (UBI volume `uboot-env`, `/etc/fw_env.config`; on the
SD/MMC system `NAND attach` first). If the card does not boot, it goes on
with NAND.

`nextboot` must be a single command: U-Boot sets it again with
`env set _nextboot ${saved_nextboot}`, which splits a value at `;` (seen:
`"_nextboot" not defined`, then NAND). So the commands go into a helper
variable `bootcmd_sd`, set once (it stays), and `nextboot` runs it:

```
printf '%s\n' \
  "bootcmd_sd setenv devtype mmc; setenv devnum 0; run bootcmd_partitions; setenv devtype ubi; setenv devnum 0" \
  "nextboot run bootcmd_sd" > /tmp/env.script
fw_setenv -s /tmp/env.script    # later: fw_setenv nextboot 'run bootcmd_sd'
touch /run/nokexec; reboot
```

A fixed boot order (SD first, NAND as fallback) works the same way in
`boot_targets_ubi_normalboot` (eg. `nextboot sd ubi_primary ubi_secondary`
with that command as `bootcmd_sd`); A/B or other boot schemes are an idea.
 * `unlock` (`u`) - unlock bootloader /dev/mtd0 for the next kexec reboot only
   * creates the flag `/run/kexec-unlock`; the kexec hook then leaves out
     `read-only` on the boot partition and the EEPROM (what U-Boot's
     `#locked` configuration sets), see [BMC-KExec.md](BMC-KExec.md)
   * the flag is in `/run`, so the boot after that is locked again; a reset
     (`/run/nokexec`, power cycle) is always locked
 * `lock` (`l`) - drops that flag
 * `status` (`stat`, `st`) - status of bootloader /dev/mtd0
   * `NEXT BOOT` (from the flag and `/run/nokexec`) and
     `CURRENT` (an empty write to `/dev/mtd0`), if they differ a reboot is
     needed
   * lists the UBI volumes with sizes, if the NAND is attached
   * exit code 0 if `/dev/mtd0` is unlocked, 69 if locked
 * `attach` (`a`) - attach NAND UBI
 * `detach` (`d`) - detach NAND UBI

 * `sync` - will sync MMC overlay to NAND
   * creates the UBI volume `overlay` on all free space, if missing
   * fills the NAND overlay as `flash` does (full copy of `/overlay/upper`,
     hostname, bmcli state, gadgets)
 * `kexec --yes` - checks the NAND system, then reboots into it with kexec
   * without `--yes` it only asks
   * only if booted from SD/MMC and with kexec (no `/run/nokexec`)
   * checks: UBI volumes `uboot-env` (id 0), `rootfs`, `overlay`; a
     warning if `rootfs` is not the running SD image; `rootfs` mounts
     (ubiblock, squashfs, or erofs of an older flash) and has
     `/sbin/preinit`, `/boot/turing-pi2.itb`; the overlay mounts
   * then `/run/kexec-root/` for the kexec hook: the FIT of the NAND
     `rootfs` and the root arguments (`ubi.mtd=ubi ubi.block=0,rootfs
     root=/dev/ubiblockN_M rootfstype=squashfs`, the type it mounted), and
     `reboot`
   * a kexec reboot of the NAND system stays on NAND; back to SD:
     `NAND kexec mmc --yes`, or a reset (`touch /run/nokexec; reboot`)
 * `kexec mmc --yes` - from the NAND system, or from RAM (`BootToRam`), back to the
   system on SD/MMC, with kexec
   * without `--yes` it only asks
   * only if booted from NAND or running from RAM, and with kexec (no
     `/run/nokexec`)
   * checks the SD/MMC partitions for a bootable system: `/sbin/preinit`,
     `/CURRENT/root.*fs`, `/CURRENT/boot/turing-pi2.itb`
   * then `/run/kexec-root/`: that FIT and `root=PARTUUID=...` of the
     partition, and `reboot`
 * `backup` - will backup overlay to `/mmc`
   * as `/mmc/overlay.nand.<date>` and `/mmc/overlay.nand.<date>.tar.zst`

An unknown command exits with code 1.

For the workflow see [Flash to NAND](#flash-to-nand).

### `BootToRam`

Boots the current running alpine image as live system from RAM.
For this it copies the current squashfs image to RAM and pivot_roots into it with the current config in /etc.

NOTE: this needs a lot of RAM, best have a small image and zram-init/zram-swap enabled.

Afterwards nothing of the boot medium is mounted: the SD/MMC card (or NAND)
can be checked, repartitioned or flashed. Settings in `/etc/conf.d/BootToRam`:

* `KEEP_NETWORK=yes` (default): the network stays configured as it is. The
  DHCP clients (udhcpc) are killed with KILL, so they neither release their
  lease nor remove the addresses, and are not restarted: in RAM a DHCP lease
  is not renewed. The networking service does nothing there (`start_pre` and
  `stop_pre` exit 0 in the RAM `/etc/conf.d/networking`). `/etc/resolv.conf`
  is taken along. `no`: the network is taken down and set up again in RAM.
* `RAM_COPY`: directories copied from `/overlay/upper` into RAM, default
  `etc home root usr/local`
* `RAM_STOP`: services stopped before that copy
* `RAM_DISABLE`: services not started in RAM, default `mmc`

The Turing Pi 2 image adds `bmc` to `RAM_STOP` and `RAM_DISABLE` and
`var/lib/bmcli` to `RAM_COPY`: `bmc stop` writes the node state to
`/var/lib/bmcli`, which bmcli in RAM then finds; the board is not synced again.

Back to the system on SD/MMC: `NAND kexec mmc --yes` (kexec, keeps the node
power). A plain `reboot` in RAM is a reset: the kexec hook finds no
`/rom/mnt/boot/turing-pi2.itb` there.

### `MMC`

Tool to update an instance running the BMC from MMC/SD card.

USAGE: `MMC <command>`

Possible commands are

 * `update <IMAGE>` - update rootfs with SQFS image (.sqfs)
 * `ro`- mount /mmc & overlay read-only ( via /etc/init.d/mmc )
 * `rw`- mount /mmc & overlay read-write ( via /etc/init.d/mmc )
 * `status`- display status

## Config

### Networking

Networking is done via ifupdown-ng see `/etc/network/interfaces.d`.

The mgmt is using the VLAN ID 4094 internally. Untagged traffic on all interfaces is normally put into this VLAN.

More VLANs are possible.

### Logging

 * syslog and kernel log goes to busybox log ringbuffer of 256k.
 * central logging can be enabled via rsyslog.

Busybox syslog is also forwarding to `[::1]:514/udp`.
See `/etc/rsyslog.conf`. There you find a place where to define the log target.
To enable rsyslog:
```
rc-update add rsyslog default
rcrsyslog start
```
Why this indirection, the busybox logformat is not wellformed, rsyslog is used to augement proper host
information from hostname and /etc/hosts.
Rsyslog in this config per default emits RSYSLOG_SyslogProtocol23Format.
https://www.rsyslog.com/doc/configuration/templates.html
This is close to RFC5424 which is understood by promtail and vector.



## Ideas

### Snapshots, backup, restore, factory-reset

If /mmc/overlay is a symbolic link to a directory, you can easyly do snapshots:
simply copy or use tar with xattr and acls to dump /mmc/overlay somewhere else.

The same way you can do backups or revert to different configs (eg environments).
simply change the target of symlink /mmc/overlay to the directory that should be used
as overlay from on next boot.

Factory-Reset: without loosing config?

### Organisation on disk `/mmc`

I prefer to put my images and content below:
 * `/mmc/RK1` - images and patches for RK1, and its USB boot images: the
   storage gadget for `bmcli node msd` (`storage-gadget.usbboot.bin`), the
   netgrub image for `bmcli node boot netgrub` (`netgrub.usbboot.bin`);
   `uboot.mmcblk0.img.xz`: Armbian's RK1 U-Boot ("current") as an unpartitioned
   image for the eMMC, eg. to boot from NVMe or the network: `bmcli node msd 1`,
   `xzcat /mmc/RK1/uboot.mmcblk0.img.xz | dd of=/dev/node1/mmcblk0 obs=1M conv=fsync`
   (this erases the eMMC's partition table; built from
   `input/RK1-armbian-current.img`, `make output/turingpi2-alpine.RK1.uboot.mmcblk0.img.xz`)
 * `/mmc/CM4`, `/mmc/CM5` - the same for CM4, CM5
   (USB boot images: `make output/turingpi2-alpine.mmc-data.seed.tar`, in
   `output/turingpi2-alpine.img` already)
 * `/mmc/TP2` - scripts and development

 * `/mmc/overlay` - a symlink to `overlay.CURRENTRUNNINGSCNAPSHOT`
 * `/mmc/overlay.YOUNAMEIT` - overlay directories or snapshots. On dump or copy, copy ACL or XATTRS.

### Future
 * Use Gotty as terminal server
 * Create users node1 to node4 with ssh loggin that are only allowed to view the serial of a node.

## Known Issues

 * The OTA update of the original firmware (bmcd web UI, tpi) is not
   available; update with `OS update` or `MMC update` (see `MMC`).
