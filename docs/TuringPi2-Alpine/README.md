# TuringPi2 - Alpine

An Alpine based BMC Linux for the Turing Machines Turing Pi 2 (v2.4, v2.5).
Built from `images/turingpi2-alpine.Dockerfile.d/`.

## Features

 * It runs from the SD card (NAND as a fallback: see [NAND.md](NAND.md)).
 * Credentials are the same as for the original firmware.
 * Node control with `bmcli` (power, USB boot/storage of RK1 and CM4,
   state over BMC reboots) instead of bmcd/tpi, which are no longer in the
   image: see [bmcli/README.md](bmcli/README.md).
 * A BMC reboot (kexec) keeps the nodes running: see [BMC-KExec.md](BMC-KExec.md).
 * Read-only root image with the config in an overlay; updates side by side,
   the old version stays until pruned (`OS update`, below).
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

## Quickstart

Build the SD card image (see the top level README of this repository for
the build environment):

```
make output/turingpi2-alpine.sqfs.img
```

Write it to an SD card (`/dev/sdX`: the card, everything on it is lost) and
boot the BMC from it:

```
dd if=output/turingpi2-alpine.sqfs.img of=/dev/sdX bs=1M conv=fsync
```

On first boot the data partition (`/mmc`) grows to the end of the card.
Log in as `root`, password `turing` (as the original firmware), by SSH to
the DHCP address, `tpi2bmc.local` (mDNS), `fe80::bc%<interface>` or
169.254.23.14, or on the serial console.

Then set it up:

 1. Change the password: `passwd`. The default is the same as the
    official firmware's. Change it!
 2. Hostname: `/etc/hostname`, the `tpi2bmc` entries in `/etc/hosts`, then
    `hostname <name>`.
 3. SSH keys: `/root/.ssh/authorized_keys`. Root's home is `/run` (fewer
    writes to the card), `/root/.ssh` is copied there at boot; for the
    running system copy it to `/run/.ssh` as well.
 4. Check the key login, then drop the password login:
    `rm /etc/ssh/sshd_config.d/initial-setup.conf; sshd -t; rcsshd reload`.
 5. Optional, the overlay read-only (fewer writes): `RO=yes` in
    `/etc/conf.d/mmc`, `rcmmc restart`. Changes then need `MMC rw` first,
    `MMC ro` after.

Changes to the system (packages, `/etc`) go to the overlay on `/mmc` and
survive updates of the root image.

### Update

The original firmware's OTA update (bmcd web UI, tpi) is not available.
Build the root image and install it with `OS update` (`MMC update` is the
same tool):

```
make output/turingpi2-alpine.sqfs
scp output/turingpi2-alpine.sqfs root@<bmc>:/mmc/   # not /tmp: that is RAM
```

On the BMC:

```
MMC rw                                  # if RO=yes
OS update /mmc/turingpi2-alpine.sqfs    # next boot: the new version
rm /mmc/turingpi2-alpine.sqfs
MMC ro                                  # if RO=yes
reboot                                  # kexec, the nodes keep running
cat /rom/boot/build.meta                # the running version
OS status
```

The new version is added next to the running one (`/rom/mnt/ROOTFS.<version>`)
and becomes the next boot; the old ones stay as a way back. When the root
partition gets full: `OS prune` shows what would go, `OS prune -f` deletes
every version but the running one and the next boot.

For further details see [Documents](#documents).

## Tools

### `OS`, `MMC`

`MMC` is the same tool as `OS`. It only works when booted from SD/MMC.

 * `update IMAGE` (`up`) - install the root image IMAGE (`.sqfs`) as the
   next boot: copies it with its `/boot` to `/rom/mnt/ROOTFS.<version>`
   and points `CURRENT` there; aborts if it does not fit
 * `prune [-f]` (`cleanup`) - without `-f` it shows which old
   `ROOTFS.*` it would delete; with `-f` it deletes them (all but the
   running one and the next boot)
 * `seed [-n] [-b] SEED` - replace the installed mmc-data seed (the USB
   boot images in `/mmc/<type>/`) by SEED
   (`turingpi2-alpine.mmc-data.seed.tar.zst`, also `.tar`, `.gz`, `.xz`,
   `.bz2`): removes the files `/mmc/TP2/mmc-data.seed.files` names
   (`-b`: moves them to `/mmc/TP2/seed.PREVIOUS`, overwritten each time)
   and the directories left empty, extracts SEED to `/mmc`, writes its file
   list. Files a newer seed drops or renames go; nothing else under `/mmc`
   is touched (OS images, user files). Without an installed list (older
   cards) nothing is removed, SEED overwrites its own files. Refuses
   seeds with other than files and directories, absolute or `..` paths,
   paths in the overlay or the snapshots; switches `/mmc` read-write for it
   and back. `-n`: show only
 * `status` (`stat`, `st`) - the `mmc` service, the root images with size,
   `CURRENT` and `NEXT BOOT`, the free space
 * `rw`, `ro` - `/mmc` and the overlay read-write or read-only (the
   `mmc` service); `RW` and `RO` are short for it
 * `snapshot` (`snap`, `s`) - snapshots of the overlay in `/mmc/TP2`:
   * `snapshot list` (`ls`) - the snapshots with size
   * `snapshot create NAME` (`cr`) - copy of the overlay to
     `/mmc/TP2/SNAP.NAME`; NAME `-d`: the date (`YYYY-MM-DD-hhmm`)
   * `snapshot rm NAME`
   * `snapshot rollback NAME` (`rb`) - on the next boot the overlay is a
     copy of the snapshot (`/mmc/TP2/overlay.CURRENT`, `/mmc/overlay` points
     there); the overlay running now is kept as `SNAP.PREVIOUS`
     (overwritten each time)
   * `snapshot dump NAME TAR` - the snapshot as a tarball
 * `dump TAR` - the overlay running now as a tarball; `.zst`, `.gz`,
   `.xz`, `.bz2` compress

How the root images and the overlay are laid out:
[ReadOnly-Rootfs-Overlay.md](ReadOnly-Rootfs-Overlay.md).

`Ovl` shows what the overlay changes against the root image
(`/overlay/upper` against `/rom`): new, modified, obsolete or deleted files,
see `Ovl --help`.

### `bmcli`, `Node`, `pwr`, `on`, `off`, `msd`

`bmcli` (or `Node`, the same as `bmcli node`) controls the nodes, see
[bmcli/README.md](bmcli/README.md). Short wrappers: `pwr`, `on`, `off`
call `bmcli node power` (one multicall script).

 * `pwr` - display the current node status
 * `on NODES` - NODES 1..4, lists, ranges or all, eg. `on 1`, `on 1,3`
 * `off NODES`
 * `pwr MODE NODES [MODE NODES ...]` - MODE on, off, reset, shutdown;
   left to right, eg. `pwr off 3 on 3` power cycles node 3
 * `msd NODE` - `bmcli node msd NODE`: the node's disks as block devices
   on the BMC (`/dev/nodeN/...`), see [Storage-Gadget.md](Storage-Gadget.md);
   `msd stop NODE` ends it (node off), `msd` shows the status

### Node consoles: `minicom`, `SN`

Minicom is configured with CTRL-X as command key; CTRL-X CTRL-X exits.
The serial console of node 1:

```
minicom node1
minicom n1
minicom 1
```

The same with node2, n3, 4 for the other nodes. `SN NODE` opens it with
picocom instead (exit: CTRL-Y CTRL-Q).

Nothing else reads the node UARTs (no bmcd), so input and output are not
garbled; the `bmc` service only sets their line settings at boot
(`bmcli node serial`).

### Write a node's disk: `bmcli node flash`, `FlashNode`, `PatchNode`

`bmcli node flash image IMG dev DISK NODE` writes an image (`.xz` and
others) to a disk of the node, by its storage gadget (msd), see
[bmcli/README.md](bmcli/README.md).

`FlashNode [OPTIONS] IMG NODE` and `PatchNode [OPTIONS] [PATCH_DIRs] NODE`
are older: `FlashNode` writes an image (xz, zst or gz compressed), for a
CM4 also a tarball of a root filesystem (made with this toolchain), so the
root filesystem can be something else than ext4 (eg. f2fs, btrfs);
`PatchNode` copies patch directories onto the node's disk. Both still look
for the disk of the old msd loaders, not for the storage gadgets of
`bmcli node msd`: they do not work at the moment, see [TODO.md](TODO.md).
Their options: `FlashNode --help`, `PatchNode --help`.

`RK1-Boot-from-eMMC NODE` switches an RK1 on and tells its U-Boot on the
serial console to boot from eMMC.

### `NAND`

Copies the running SD system to the NAND, as a fallback, and switches
between the two by kexec:

```
NAND                  # help and status
NAND flash            # the SD system to NAND (from SD only)
NAND kexec --yes      # into the NAND system
NAND kexec mmc --yes  # back to SD (from NAND or RAM)
```

The workflow and all commands: [NAND.md](NAND.md).

### `BootToRam`

Boots the running image as a live system from RAM: copies the root image
to RAM and pivot_roots into it, with the current config in `/etc`.
Afterwards nothing of the boot medium is mounted: the SD/MMC card (or NAND)
can be checked, repartitioned or flashed.

NOTE: this needs a lot of RAM, best have a small image and
zram-init/zram-swap enabled.

Settings in `/etc/conf.d/BootToRam`:

 * `KEEP_NETWORK=yes` (default): the network stays as it is, the DHCP
   lease is not renewed in RAM; `no`: the network is taken down and set up
   again in RAM
 * `RAM_COPY`: directories copied from `/overlay/upper` into RAM, default
   `etc home root usr/local`; the Turing Pi 2 image adds `var/lib/bmcli`
 * `RAM_STOP`: services stopped before that copy; the image adds `bmc`
 * `RAM_DISABLE`: services not started in RAM, default `mmc`; the image
   adds `bmc`

Back to the system on SD/MMC: `NAND kexec mmc --yes` (kexec, keeps the node
power). A plain `reboot` in RAM is a reset. How it works:
[ReadOnly-Rootfs-Overlay.md](ReadOnly-Rootfs-Overlay.md#boottoram).

### Alpine

Alpine with OpenRC, with these services enabled by default:

 * sshd
 * bmc (`bmcli board sync` at boot, see [bmcli/README.md](bmcli/README.md))
 * avahi

Cron is not enabled by default. Enable it at boot and start it with:

```
rc-update add crond default
rccrond start
```

The package manager is `apk`:

 * `apk add PKG`
 * `apk del PKG`
 * `apk search REGEX`
 * `apk info`
 * `apk info -L PKG`

Services:

 * `rc-update` - the services enabled at boot
 * `rc-update add SVC default` - start the service SVC at boot
 * `rc-update del SVC default` - not at boot any more
 * `update-rc` - links `rcSVC` to each `/etc/init.d/SVC`, eg. `rcsshd`,
   `rcnetworking`

## Config

### Networking

Networking is done by ifupdown-ng, see `/etc/network/interfaces.d`.

The management network uses VLAN ID 4094 internally. Untagged traffic on
all interfaces normally goes into this VLAN. More VLANs are possible; the
node ports: `bmcli node vlan`, the uplinks: `bmcli board network`, see
[bmcli/README.md](bmcli/README.md).

### Logging

 * syslog and the kernel log go to the busybox log ring buffer (256k),
   read it with `logread`
 * central logging can be enabled with rsyslog

Busybox syslog also forwards to `[::1]:514/udp`, where rsyslog listens
when enabled. Set the log target in `/etc/rsyslog.conf`, then:

```
rc-update add rsyslog default
rcrsyslog start
```

Why this indirection: the busybox log format is not well formed; rsyslog
adds proper host information from the hostname and `/etc/hosts`, and emits
`RSYSLOG_SyslogProtocol23Format`
(https://www.rsyslog.com/doc/configuration/templates.html) by default. This
is close to RFC 5424, which promtail and vector understand.

### Data on `/mmc`

A layout that works well:

 * `/mmc/RK1` - images and patches for RK1, and its USB boot images: the
   storage gadget for `bmcli node msd` (`storage-gadget.usbboot.bin`), the
   netgrub image for `bmcli node boot netgrub` (`netgrub.usbboot.bin`);
   `uboot.mmcblk0.img.xz`: Armbian's RK1 U-Boot ("current") as an unpartitioned
   image for the eMMC, eg. to boot from NVMe or the network: `bmcli node msd 1`,
   `xzcat /mmc/RK1/uboot.mmcblk0.img.xz | dd of=/dev/node1/mmcblk0 obs=1M conv=fsync`
   (this erases the eMMC's partition table; built from
   `input/RK1-armbian-current.img`, `make input/turingpi2-alpine.RK1.uboot.mmcblk0.img.xz`)
 * `/mmc/CM4`, `/mmc/CM5` - the same for CM4, CM5
   (USB boot images: `make output/turingpi2-alpine.mmc-data.seed.tar.zst`, in
   `output/turingpi2-alpine.sqfs.img` already)
 * `/mmc/TP2` - scripts and development, the snapshots of `OS snapshot`
   (`TP2/mmc-data.seed.files`: the files of the mmc-data seed, to delete
   before unpacking a newer one)
 * `/mmc/overlay` - a symlink to the overlay in use (`overlay.1stboot` on
   a fresh card, `TP2/overlay.CURRENT` after `OS snapshot rollback`)

When copying or dumping an overlay by hand, keep ACLs and xattrs
(`tar --xattrs`).

## Documents

| document | what |
|---|---|
| this file | usage: install, update, tools, config |
| [bmcli/README.md](bmcli/README.md) | `bmcli`: node power, USB boot/storage, inventory, REST API |
| [NAND.md](NAND.md) | the NAND fallback system and the tool `NAND` |
| [Storage-Gadget.md](Storage-Gadget.md) | the node disks on the BMC (`bmcli node msd`) |
| [BMC-KExec.md](BMC-KExec.md) | the kexec reboot: nodes keep running |
| [Etckeeper.md](Etckeeper.md) | `/etc` in git, an option, not in the standard image |
| [ReadOnly-Rootfs-Overlay.md](ReadOnly-Rootfs-Overlay.md) | design: read-only root image, overlay, SD layout, `OS update`, `BootToRam` |
| [Rootfs-Compression-Evaluation.md](Rootfs-Compression-Evaluation.md) | design: why squashfs, zstd 19, 256k blocks (measurements) |
| [TuringPi2-USB-Routing.md](TuringPi2-USB-Routing.md) | USB of the nodes per board revision |
| [uboot.md](uboot.md) | U-Boot by hand: boot NAND, `nextboot` |
| [BUILDROOT.md](BUILDROOT.md) | changing the kernel config |
| [TODO.md](TODO.md) | open items and ideas |

## Known Issues

 * No OTA update as in the original firmware (bmcd web UI, tpi): update
   with `OS update`, see [Update](#update).
 * `FlashNode`, `PatchNode` still expect the old msd loaders, see
   [TODO.md](TODO.md).
 * USB routing without msd: only `bmcli node usb route bmc N` and
   `bmcli node usb release N`; no USB-A or USB-C routing yet, see
   [TuringPi2-USB-Routing.md](TuringPi2-USB-Routing.md).
