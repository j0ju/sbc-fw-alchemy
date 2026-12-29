# TuringPi2 - Alpine: NAND

The Turing Pi 2 BMC has a NAND flash. There is no A/B booting: the BMC
boots from the SD/MMC card if there is one; the NAND holds a fallback
system with a minimal config and state. The tool `NAND` copies the running
SD system there and switches between the two by kexec. Usage overview:
[README.md](README.md).

## Flash to NAND

Flashing the running SD system to NAND:

```
NAND unlock                  # only needed to update U-Boot in /dev/mtd0
reboot                       # a kexec reboot: /dev/mtd0 writable for this boot only
NAND flash
NAND sync                    # optional: flash copies the config already
touch /run/nokexec; reboot   # a reset: boots from SD again, checks that this still works
NAND kexec --yes             # checks the NAND system, kexec into it
NAND kexec mmc --yes         # back: checks the SD system, kexec into it
```

Without kexec, a reset (`touch /run/nokexec; reboot`) boots from SD too.

Note: check that the system survives a reset and can boot from NAND, so
you have a fallback in NAND when you need it.

Note: `flash` removes `rootfs` and `overlay` before it writes the new
`rootfs`; if this fails, boot from SD and run it again. To boot from NAND by
hand in U-Boot see [uboot.md](uboot.md).

## Layout on the flash

The BMC has two flash devices: `/dev/mtd0` holds the bootloader (U-Boot),
`/dev/mtd1` is the NAND, managed by UBI:

| UBI volume | content |
|---|---|
| 0 `uboot-env` | U-Boot's environment (`/etc/fw_env.config`) |
| `rootfs` | the squashfs of the SD system as it is (static volume) |
| `overlay` | the config, ubifs, on the rest of the NAND |

U-Boot loads `/boot/turing-pi2.itb` from `rootfs`; its squashfs reads
gzip, lzo and zstd, not xz: so `output/turingpi2-alpine.sqfs` is zstd, see
[Rootfs-Compression-Evaluation.md](Rootfs-Compression-Evaluation.md). Until
12/2026 the NAND held an erofs around the multi rootfs layout, for a U-Boot
that read no xz squashfs.

## Commands

USAGE: `NAND <command>`; without a command it shows the help and the status.
Bash completion: `/etc/bash_completion.d/turingpi2-NAND.bash` (commands,
`flash mmc` options and `*.sqfs` images, `kexec mmc`).

| command | from | what |
|---|---|---|
| `flash` (`fl`) | SD | the running system and its config to NAND |
| `flash mmc [SQFS] [--dont-write-uboot] --yes` | NAND | the NAND system, or SQFS, to a fresh SD/MMC card |
| `sync` | SD | the config (overlay) to NAND again |
| `kexec --yes` | SD | check the NAND system, kexec into it |
| `kexec mmc --yes` | NAND, RAM | check the SD system, kexec into it |
| `unlock` (`u`), `lock` (`l`) | | `/dev/mtd0` writable for the next kexec reboot, or not |
| `status` (`stat`, `st`) | | lock state, UBI volumes |
| `attach` (`a`), `detach` (`d`) | | attach or detach the NAND UBI |
| `backup` | | the NAND overlay to `/mmc` |

An unknown command exits with code 1.

## What the commands do

 * `flash` (`fl`) - flashes the running system to NAND; NOTE: replaces the config (overlay) in NAND
   * only if booted from SD/MMC, else it aborts with exit code 2
   * the NAND `rootfs` is `/rom/mnt/CURRENT/root.sqfs` (or `root.erofs`),
     as it is; aborts if U-Boot cannot read its compression (xz, lzma, lz4)
   * removes the staging of the erofs NAND (`/overlay/nand`,
     `/overlay/nand.erofs`) if left over
   * the NAND gets the image's `boot.scr.uimg`, so the NAND system always
     boots with the bootloader locked
   * updates U-Boot in `/dev/mtd0` if it differs, but only if unlocked,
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
       not fit is skipped with a warning; not the types in `NAND_SEED_SKIP`
       (default `CM5 ORIN`: the CM5 firmware and NVIDIA's firmware stay on
       the card, `/mmc/<type>/`, to save NAND; `bmcli node msd` for those
       needs the SD/MMC system), neither from `/mmc` nor from
       `/overlay/upper/opt/bmcli/lib/<type>`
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
     `nextboot`, see [uboot.md](uboot.md)

 * `unlock` (`u`) - unlocks the bootloader in `/dev/mtd0` for the next kexec reboot only
   * creates the flag `/run/kexec-unlock`; the kexec hook then leaves out
     `read-only` on the boot partition and the EEPROM (what U-Boot's
     `#locked` configuration sets), see [BMC-KExec.md](BMC-KExec.md)
   * the flag is in `/run`, so the boot after that is locked again; a reset
     (`/run/nokexec`, power cycle) is always locked
 * `lock` (`l`) - drops that flag
 * `status` (`stat`, `st`) - lock state of the bootloader in `/dev/mtd0`
   * `NEXT BOOT` (from the flag and `/run/nokexec`) and
     `CURRENT` (an empty write to `/dev/mtd0`), if they differ a reboot is
     needed
   * lists the UBI volumes with sizes, if the NAND is attached
   * exit code 0 if `/dev/mtd0` is unlocked, 69 if locked
 * `attach` (`a`) - attaches the NAND UBI
 * `detach` (`d`) - detaches the NAND UBI

 * `sync` - copies the SD/MMC overlay to NAND again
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
 * `backup` - backs up the NAND overlay to `/mmc`
   * as `/mmc/overlay.nand.<date>` and `/mmc/overlay.nand.<date>.tar.zst`

For the workflow see [Flash to NAND](#flash-to-nand).
