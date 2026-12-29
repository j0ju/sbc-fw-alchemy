# TuringPi2 - Alpine: read-only rootfs and overlay

How the system is laid out on SD/MMC and how it boots, updates and runs
from RAM. Usage: [README.md](README.md). The NAND system:
[NAND.md](NAND.md). Why the root image is squashfs, zstd, 256k blocks:
[Rootfs-Compression-Evaluation.md](Rootfs-Compression-Evaluation.md).

## Making of

 * The kernel is compiled by buildroot from official sources, with a
   slightly different config ([BUILDROOT.md](BUILDROOT.md)).
 * Kernel and modules are then merged with an Alpine armv7 userland.
 * The result is packed as a read-only root image,
   `output/turingpi2-alpine.sqfs`; the SD card image
   `output/turingpi2-alpine.sqfs.img` is made around it
   (`recipes/alpine/SBC+openrc-init+overlay/gen-multi-rootfs-sd-img.sh`).

## SD/MMC card layout

 * U-Boot at 8K (`/boot/uboot.img` of the image).
 * Partition 1, ext4 `LABEL=alpine`, mounted at `/rom/mnt`: the multi rootfs
   layout, one directory per version of the root image:
   * `/sbin/busybox` (busybox static), `/sbin/init -> ../boot/mmcblk.preinit`
     (the init of the layout, in `/boot` of the image), `/sbin/preinit -> init`
   * `/ROOTFS.<version>/root.sqfs` and `/ROOTFS.<version>/boot` (`/boot` of
     that image); `<version>` is the last part of its `/boot/build.meta`
   * `/CURRENT -> ROOTFS.<version>`: the next boot; `/boot -> CURRENT/boot`
 * Partition 2, ext4 `LABEL=mmc-data`, mounted at `/mmc`: comes with the
   image (`.img`, `.sqfs.img`, `.erofs.img`; the scripts' TARBALL), seeded
   from `output/turingpi2-alpine.mmc-data.seed.tar.zst` (the USB boot images in
   `/mmc/<type>/`); on first boot it is grown to the end of the SD card
   (`/lib/preinit.d/050_grow_mmc_data.once`). Without it (an image made
   without a seed tarball) it is created on first boot (f2fs).

The running root image is mounted at `/rom`, its partition at `/rom/mnt`
(read-only, `OS update` remounts it read-write while it copies).

## Overlay

The root filesystem is an overlayfs: the read-only root image `/rom` as the
base, the read-write store in `/overlay` (`/overlay/upper`). `/overlay` is a
bind mount of the directory `/mmc/overlay` points to (`sbin/mount_overlay`);
on a fresh card it creates `overlay.1stboot` and the link. Switching the
link switches the whole config on the next boot: `OS snapshot rollback`
does that with `/mmc/TP2/overlay.CURRENT`.

With `RO=yes` in `/etc/conf.d/mmc` the `mmc` service mounts `/mmc` and the
overlay read-only: fewer writes to the card, and the config cannot be
changed by accident; `MMC rw` / `MMC ro` switch at run time.

Root's home is `/run` (RAM): `/root/.[!.]*` is copied there at boot, so
shell history and the like do not write to the card.

## `OS update`

`OS update IMAGE` (`MMC update` is the same) installs a root image next to
the running one:

 * mounts IMAGE, reads its version from `/boot/build.meta`, checks the free
   space of `/rom/mnt` (image, `/boot`, 5 MB reserve)
 * copies `/boot` and the image to `/rom/mnt/ROOTFS.<version>/`
 * points `/rom/mnt/CURRENT` at it: the next boot, by U-Boot or by the
   kexec reboot
 * adapts `boot.cmd` (PARTUUID) or `armbianEnv.txt` (UUID) of that version
   if it has one (other boards)

The overlay stays: changes in `/etc` and installed packages survive an
update, files in the overlay hide newer ones of the image (`Ovl --obsolete`
finds those that equal the image). The old `ROOTFS.*` stay as a way back
(point `CURRENT` at one) until `OS prune -f`.

## `BootToRam`

Copies the root image to RAM and pivot_roots into it, with `RAM_COPY`
from `/overlay/upper` as the config. Afterwards nothing of the boot medium
is mounted.

 * `KEEP_NETWORK=yes` (default): the DHCP clients (udhcpc) are killed with
   KILL, so they neither release their lease nor remove the addresses, and
   are not restarted: in RAM a DHCP lease is not renewed. The networking
   service does nothing there (`start_pre` and `stop_pre` exit 0 in the RAM
   `/etc/conf.d/networking`). `/etc/resolv.conf` is taken along.
 * The Turing Pi 2 image adds `bmc` to `RAM_STOP` and `RAM_DISABLE` and
   `var/lib/bmcli` to `RAM_COPY`: `bmc stop` writes the node state to
   `/var/lib/bmcli`, which bmcli in RAM then finds; the board is not synced
   again.
 * A plain `reboot` in RAM is a reset: the kexec hook finds no
   `/rom/mnt/boot/turing-pi2.itb` there. `NAND kexec mmc --yes` goes back
   to the SD/MMC system by kexec, see [NAND.md](NAND.md).
