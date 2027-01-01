#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does:
#  * a bootfiles.bin for rpiboot that boots a CM4 (BCM2711) or a CM5
#    (BCM2712; one file per chip) on the Turing Pi 2 into a storage gadget:
#    a small Linux initramfs that exports each block device of the module
#    (mmcblk0, nvme0n1, sda, ...) as USB storage, like
#    usbboot's mass-storage-gadget64 (and compatible to it: USB 0a5c:0104,
#    device name in the SCSI inquiry string), but slim:
#      - kernel, firmware, DTB, dwc2 overlay of mass-storage-gadget64,
#      - initramfs: static busybox (armv7, of the image this runs in, the
#        aarch64 kernel runs it: CONFIG_COMPAT), /init
#        (cm4-mass-storage-gadget64.build.sh.d),
#        only the modules not built in (USB gadget, AHCI),
#      - all in a small boot.img (FAT) of its own
#
# rpiboot -d DIR serves a requested file from DIR/<chip>/, then from
# DIR/bootfiles.bin (a tar) as <chip>/<file> (2711 or 2712, by the USB
# product id of the boot ROM), then from DIR/; it serves the bootloader
# only: the bootloader loads boot.img as a RAM disk (config.txt:
# boot_ramdisk=1), then kernel, initramfs, DTB and its config.txt,
# cmdline.txt are read from there (BCM2711: by start4.elf, BCM2712: by the
# bootloader itself, no start*.elf). So one file does:
#   DIR/bootfiles.bin = bootfiles.bin of usbboot, <chip>/ only
#                       + <chip>/config.txt (boot_ramdisk=1), <chip>/boot.img
#   rpiboot -d DIR
# Both chips run the same kernel8.img and initramfs; a file per chip (user,
# 12/2026), each carries only its chip's firmware and DTBs.
#
# usage: cm4-mass-storage-gadget64.build.sh OUT [2711|2712 [KERNEL8]]
#   2711 (default) or 2712: the chip; KERNEL8: the gadget kernel
#   (rpi-msg64-kernel.build.sh: usbboot's config + the UAS function f_tcm,
#   everything built in, no modules), else usbboot's kernel8.img and its
#   modules (f_mass_storage only, no UNMAP)
#
# Turing Pi 2 quirk, in cmdline.txt:
#  * pcie_aspm=off: node 3 has the ASM1061 SATA controller on its PCIe lane;
#    with ASPM (L0s L1) it sometimes does not answer while ahci hard resets an
#    empty port, the read gives 0xdeaddead, an SError, a kernel panic
#    (3 of 12 boots, with pcie_aspm=off 0 of 20)

# Runs in sbc:armv7-alpine-3.24 (base of turingpi2-alpine): its Alpine
# busybox-static is /target.busybox.static; binfmt (qemu-user-static) runs it
# here for a check.

#- debug
  trap 'exit $?' EXIT
  PS4='> ${0##*/}: '
  set -x

#- settings
  OUT="$1"
  # the chip (the boot ROM's USB product id), served as <chip>/<file>
  CHIP="${2:-2711}"
  KERNEL8="${3:-}"
  SRC="$(cd "${0%/*}" && pwd)"
  INIT="$SRC/${0##*/}.d/init"
  USBBOOT_REF=2a2d584a5d9c292ce9f82add97a7af4a561574d3
  USBBOOT_URL="https://raw.githubusercontent.com/raspberrypi/usbboot/$USBBOOT_REF"
  FILES="firmware/bootfiles.bin:77bb80cbd6b11909c32cf8ca7d890a02052c6681e01e3380dbc48997429c3b06
mass-storage-gadget64/boot.img:e68d4614a0cbdb8404670e350b2ab261f4233dfba5e05e6d7dd691fd33bf254f"
  # static busybox of the image (Alpine busybox-static, armv7)
  BUSYBOX="${BUSYBOX:-/target.busybox.static}"
  # applets /init needs
  APPLETS="sh insmod mount mkdir ln cat ls head tr sleep printf echo init getty reboot"
  # modules of the mass-storage-gadget64 kernel that are not built in,
  # in load order (each after its dependencies)
  MODULES="dwc2 libcomposite u_serial usb_f_acm usb_f_mass_storage libata libahci ahci"
  # our kernel (KERNEL8) has them built in
  [ -z "$KERNEL8" ] || MODULES=
  # boot files from boot.img (FAT): for both chips, then per chip;
  # CM5: the bootloader picks the DTB by the board (cm5io for CM5 and CM5
  # Lite; the cm4io ones only by device_tree=); on a BCM2712 D0 it applies
  # overlays/bcm2712d0.dtbo to it: without that file it stops silently after
  # loading boot.img (CM5 Lite, BCM2712D0, 12/2026)
  BOOT_FILES="kernel8.img overlays/dwc2.dtbo"
  BOOT_FILES_2711="start4.elf fixup4.dat bcm2711-rpi-cm4.dtb"
  BOOT_FILES_2712="bcm2712-rpi-cm5-cm5io.dtb bcm2712-rpi-cm5l-cm5io.dtb overlays/bcm2712d0.dtbo"
  # usb_storage.delay_use=0: a USB disk on the node is scanned at once, not
  # 1 s after it was found
  CMDLINE="console=serial0,115200 pcie_aspm=off usb_storage.delay_use=0"
  case "$CHIP" in
    2711 ) LABEL=CM4MSD ;;
    2712 ) LABEL=CM5MSD ;;
    * ) echo "E: chip $CHIP: 2711 or 2712" >&2; exit 1 ;;
  esac
  eval "BOOT_FILES=\"\$BOOT_FILES \$BOOT_FILES_$CHIP\""

#- work dir
  TMP="$(mktemp -d)"
  trap 'rc=$?; rm -rf "$TMP"; exit $rc' EXIT
  cd "$TMP"

#- fetch and check
  for f in $FILES; do
    mkdir -p "${f%/*}"
    wget -q -O "${f%%:*}.dl" "$USBBOOT_URL/${f%%:*}"
    echo "${f#*:}  ${f%%:*}.dl" | sha256sum -c -
    mv "${f%%:*}.dl" "${f%%:*}"
  done

#- package dir: the chip's part of usbboot's bootfiles.bin; boot dir: boot.img
  mkdir -p pkg
  tar -C pkg -xf firmware/bootfiles.bin "$CHIP"
  P=boot
  mkdir -p "$P"

#- boot files out of boot.img; the FAT is the first MBR partition
  IMG=mass-storage-gadget64/boot.img
  start="$(od -An -t u4 -j 454 -N 4 "$IMG" | tr -d ' ')"
  FAT="$IMG@@$((start * 512))"
  export MTOOLS_SKIP_CHECK=1
  for f in $BOOT_FILES rootfs.cpio.zst; do
    case "$f" in */* ) mkdir -p "$P/${f%/*}" ;; esac
    mcopy -n -i "$FAT" "::$f" "$P/$f"
  done
  mv "$P/rootfs.cpio.zst" rootfs.cpio.zst
  if [ -n "$KERNEL8" ]; then
    gzip -t "$KERNEL8"
    cp "$KERNEL8" "$P/kernel8.img"
  fi

#- modules out of the gadget's rootfs
  mkdir rootfs
  ( cd rootfs && unzstd -c ../rootfs.cpio.zst | cpio -id --quiet 'usr/lib/modules/*' )
  KDIR="$(ls -d rootfs/usr/lib/modules/*)"
  R=initramfs
  mkdir -p "$R/bin" "$R/dev" "$R/proc" "$R/sys" "$R/tmp" "$R/etc" "$R/lib/modules"
  : > "$R/lib/modules/order"
  for m in $MODULES; do
    rel="$(sed -n "s|^\(\([^:]*/\)\?$m\.ko[^:]*\):.*|\1|p" "$KDIR/modules.dep" | head -n 1)"
    [ -n "$rel" ] || { echo "E: module $m missing in $KDIR" >&2; exit 1; }
    # every dependency has to be loaded before
    for dep in $(sed -n "s|^$rel: *||p" "$KDIR/modules.dep"); do
      d="${dep##*/}"; d="${d%%.ko*}"
      grep -qx "$d" "$R/lib/modules/order" || \
        { echo "E: $m needs $d first, not in MODULES" >&2; exit 1; }
    done
    case "$rel" in
      *.xz )  xz -dc "$KDIR/$rel" ;;
      *.zst ) zstd -dc "$KDIR/$rel" ;;
      * )     cat "$KDIR/$rel" ;;
    esac > "$R/lib/modules/$m.ko"
    echo "$m" >> "$R/lib/modules/order"
  done

#- initramfs: static busybox, /init, modules
  file "$BUSYBOX" | grep -q 'ELF 32-bit.*ARM.*static'
  cp "$BUSYBOX" "$R/bin/busybox"
  for a in $APPLETS; do
    "$R/bin/busybox" --list | grep -qx "$a" || \
      { echo "E: busybox ($BUSYBOX) lacks $a" >&2; exit 1; }
  done
  install -m 0755 "$INIT" "$R/init"
  install -m 0644 "${INIT%/*}/inittab" "$R/etc/inittab"
  install -m 0644 "${INIT%/*}/profile" "$R/etc/profile"
  install -m 0755 "${INIT%/*}/autologin" "$R/bin/autologin"
  ( cd "$R" && find . | sort | cpio --quiet -H newc -o -R 0:0 ) | zstd -q -19 > "$P/initramfs.cpio.zst"

#- config.txt, cmdline.txt
  # [pi5] (BCM2712): the node UART of the Turing Pi 2 is uart0 (GPIO 14/15)
  cat > "$P/config.txt" << EOF
# CM4/CM5 storage gadget (Turing Pi 2), in boot.img
[all]
kernel=kernel8.img
initramfs initramfs.cpio.zst followkernel
enable_uart=1
uart_2ndstage=1
dtoverlay=dwc2,dr_mode=peripheral
[pi5]
dtparam=uart0_console
EOF
  echo "$CMDLINE" > "$P/cmdline.txt"

#- boot.img: a FAT of the boot dir; config.txt of the bootloader beside it
  # apparent size: on ZFS (compression, blocks of new files not yet
  # allocated) du -sk gives a few KB, too few clusters for FAT16
  kb=$(( $(du -sk --apparent-size "$P" | cut -f1) + 1024 ))
  mkfs.vfat -C -F 16 -s 1 -n "$LABEL" "pkg/$CHIP/boot.img" "$kb" > /dev/null
  mcopy -s -i "pkg/$CHIP/boot.img" "$P"/* ::/
  mdir -/ -i "pkg/$CHIP/boot.img" ::/
  cat > "pkg/$CHIP/config.txt" << EOF
# load boot.img (CM4/CM5 storage gadget) as RAM disk, the firmware boots from it
boot_ramdisk=1
uart_2ndstage=1
EOF

#- bootfiles.bin; rpiboot reads plain tar headers: ustar, short names
  tar -C pkg --format=ustar --sort=name --owner=0 --group=0 --numeric-owner \
    -cf bootfiles.bin "$CHIP"
  tar -tvf bootfiles.bin

#- output
  mkdir -p /src/"${OUT%/*}"
  : > /src/"$OUT"
  [ -z "${OWNER:-}" ] || \
    chown "$OWNER${GROUP:+:$GROUP}" /src/"$OUT"
  cat bootfiles.bin > /src/"$OUT"
