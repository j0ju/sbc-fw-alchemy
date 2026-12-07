#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does (PoC, docs/TuringPi2-Alpine/BMC-USBBoot-Options-PoC.md, CM4):
#  * a bootfiles.bin for "rpiboot -d DIR" that boots a CM4 (BCM2711) on the
#    Turing Pi 2 into a boot loader, in RAM only, that finds the module's
#    disks (eMMC/SD, NVMe, SATA via PCIe AHCI, USB) and its network (GENET):
#      - U-Boot (mainline, rpi_arm64_defconfig + .d/u-boot.config): bootstd,
#        EFI, lwIP network; no environment on the node's FAT, EFI variables
#        not stored
#      - the boot menu of the RK1 loader (default LOADER_DEFAULT after
#        LOADER_DELAY s): 0 bootflow scan, 1 iPXE, 2 GRUB, 3 U-Boot shell;
#        iPXE (snp.efi) and GRUB (standalone) built as for the RK1 loader,
#        from its .d (ipxe.*, grub.cfg)
#      - the delivery of the CM4 storage gadget: rpiboot serves the
#        bootloader files of usbboot's bootfiles.bin (2711/) and a
#        2711/config.txt with boot_ramdisk=1; the bootloader loads
#        2711/boot.img (FAT) as RAM disk, start4.elf boots from it:
#          config.txt   kernel=u-boot.bin, arm_64bit=1, UART,
#                       initramfs efi-apps.bin EFI_APPS_ADDR
#          u-boot.bin, efi-apps.bin (iPXE, padded to 64 KiB, GRUB),
#          start4.elf, fixup4.dat, bcm2711-rpi-cm4.dtb (usbboot's
#          mass-storage-gadget64 boot.img, the gadget's pinned hashes)
#    U-Boot cannot read the firmware's RAM disk: iPXE and GRUB come in as the
#    "initramfs" at a fixed address, U-Boot starts them with
#    bootefi ADDR:SIZE (as on the RK1). U-Boot runs from the firmware's DT.
#  * LOADER=netgrub: the netgrub image instead (CM4/netgrub.usbboot.bin
#    on the BMC, bmcli node boot netgrub): the same U-Boot without menu,
#    iPXE and GRUB (no efi-apps.bin), the RK1 netgrub image's boot command
#    (rk1-usbboot-loader.build.sh.d/netgrub.bootcmd): DHCP, the boot file
#    over TFTP (a netgrub), bootefi; the U-Boot shell if that fails
#
# Runs in img-mangler (Debian; amd64 cross compiles, the GRUB modules via
# multiarch) with the turingpi2-buildroot volume at /workspace: iPXE's
# sources are shared with the RK1 loader (/workspace/rk1-loader/ipxe),
# U-Boot is cached in /workspace/cm4-loader.
#
# usage: cm4-usbboot-loader.build.sh <output file>
# env:   LOADER=menu|netgrub (default menu),
#        LOADER_DEFAULT=0..3, LOADER_DELAY (s), UBOOT_TAG, UBOOT_REPO,
#        IPXE_REPO, IPXE_REF,
#        IPXE_DEBUG (iPXE's DEBUG=, eg. efi_snp,efi_image: debug output on
#        the console)

#- debug
  trap 'exit $?' EXIT
  PS4='> ${0##*/}: '
  set -x

#- settings
  OUT="${1:-}"
  [ -n "$OUT" ] || { echo "E: usage: $0 <output file>" >&2; exit 1; }
  HERE="$(cd "${0%/*}" && pwd)"
  SRC="$HERE/${0##*/}.d"
  EFI_SRC="$HERE/rk1-usbboot-loader.build.sh.d"   # iPXE and GRUB config, shared
  W=/workspace/cm4-loader
  WR=/workspace/rk1-loader      # iPXE sources, shared with the RK1 loader
  CHIP=2711

  LOADER="${LOADER:-menu}"
  case "$LOADER" in menu | netgrub ) ;; * ) echo "E: LOADER=$LOADER: menu or netgrub" >&2; exit 1 ;; esac
  LOADER_DEFAULT="${LOADER_DEFAULT:-0}"
  LOADER_DELAY="${LOADER_DELAY:-5}"
  UBOOT_TAG="${UBOOT_TAG:-v2026.10}"
  UBOOT_REPO="${UBOOT_REPO:-https://github.com/u-boot/u-boot.git}"
  UBOOT_DEFCONFIG=rpi_arm64_defconfig
  IPXE_REPO="${IPXE_REPO:-https://github.com/ipxe/ipxe.git}"
  IPXE_REF="${IPXE_REF:-master}"
  IPXE_DEBUG="${IPXE_DEBUG:-}"
  # firmware: usbboot, as cm4-mass-storage-gadget64.build.sh (same pins)
  USBBOOT_REF=2a2d584a5d9c292ce9f82add97a7af4a561574d3
  USBBOOT_URL="https://raw.githubusercontent.com/raspberrypi/usbboot/$USBBOOT_REF"
  FILES="firmware/bootfiles.bin:77bb80cbd6b11909c32cf8ca7d890a02052c6681e01e3380dbc48997429c3b06
mass-storage-gadget64/boot.img:e68d4614a0cbdb8404670e350b2ab261f4233dfba5e05e6d7dd691fd33bf254f"
  BOOT_FILES="start4.elf fixup4.dat bcm2711-rpi-cm4.dtb"

  # DRAM: start4.elf loads u-boot.bin to 0x80000 (kernel_addr_r), the
  # efi-apps.bin to EFI_APPS_ADDR, clear of U-Boot's own addresses (rpi.env:
  # fdt_addr_r 0x05600000, ramdisk_addr_r 0x05700000) and below 1 GiB
  EFI_APPS_ADDR=0x10000000

  GRUB_MODULES="part_gpt part_msdos fat exfat ntfs ext2 xfs btrfs iso9660 normal configfile search search_fs_file
    search_fs_uuid search_label ls cat echo test true halt reboot help linux fdt gzio xzio zstd lsefi
    efinet net tftp http regexp sleep minicmd chain"

#- build dependencies, the container is volatile
  export DEBIAN_FRONTEND=noninteractive
  PKGS="bison flex bc device-tree-compiler swig python3-dev python3-pyelftools python3-libfdt
    python3-setuptools libgnutls28-dev uuid-dev libssl-dev gcc libc6-dev make git wget
    ca-certificates file grub-common xorriso mtools dosfstools liblzma-dev"
  if [ "$(uname -m)" != aarch64 ]; then
    PKGS="$PKGS gcc-aarch64-linux-gnu libc6-dev-arm64-cross"
    export CROSS_COMPILE=aarch64-linux-gnu-
    dpkg --print-foreign-architectures | grep -qx arm64 || dpkg --add-architecture arm64
  fi
  apt-get -qq update
  apt-get -qq install -y --no-install-recommends $PKGS > /dev/null

#- work dir
  mkdir -p "$W" "$WR"
  TMP="$(mktemp -d)"
  [ -n "$TMP" ] && [ -d "$TMP" ] || { echo "E: mktemp failed" >&2; exit 1; }
  chmod 0755 "$TMP"   # apt downloads as _apt
  trap 'rc=$?; case "$(readlink -f "$TMP")" in "" | / ) ;; * ) rm -rf "$TMP" ;; esac; exit $rc' EXIT

#- iPXE: arm64 EFI, SNP only, as the RK1 loader (its .d)
  IPXE_DIR="$WR/ipxe"
  if [ "$LOADER" = menu ]; then   # iPXE, GRUB, efi-apps.bin: menu only
  if [ ! -d "$IPXE_DIR/.git" ]; then
    rm -rf "$IPXE_DIR"
    git clone -q --depth 1 -b "$IPXE_REF" "$IPXE_REPO" "$IPXE_DIR"
  fi
  install -m 0644 "$EFI_SRC/ipxe.general.h" "$IPXE_DIR/src/config/local/general.h"
  install -m 0644 "$EFI_SRC/ipxe.nap.h" "$IPXE_DIR/src/config/local/nap.h"   # no WFI, see there
  make -s -C "$IPXE_DIR/src" -j"$(nproc)" ${CROSS_COMPILE:+CROSS="$CROSS_COMPILE"} \
    ${IPXE_DEBUG:+DEBUG="$IPXE_DEBUG"} EMBED="$EFI_SRC/ipxe.embed" bin-arm64-efi/snp.efi
  cp "$IPXE_DIR/src/bin-arm64-efi/snp.efi" "$TMP/ipxe.efi"

#- GRUB: arm64 EFI standalone, as the RK1 loader (its .d)
  ( cd "$TMP" && apt-get -qq download grub-efi-arm64-bin:arm64 && dpkg-deb -x grub-efi-arm64-bin_*_arm64.deb grubpkg )
  GRUB_LIB="$TMP/grubpkg/usr/lib/grub/arm64-efi"
  [ -f "$GRUB_LIB/kernel.img" ] || { echo "E: no arm64-efi GRUB modules" >&2; exit 1; }
  grub-mkstandalone -O arm64-efi -d "$GRUB_LIB" -o "$TMP/grub.efi" \
    --modules="$GRUB_MODULES" --install-modules="$GRUB_MODULES" \
    --locales= --fonts= --themes= \
    "boot/grub/grub.cfg=$EFI_SRC/grub.cfg"

#- efi-apps.bin: iPXE, padded to 64 KiB, GRUB
  size_ipxe=$(stat -c %s "$TMP/ipxe.efi")
  size_grub=$(stat -c %s "$TMP/grub.efi")
  GRUB_OFF=$(( (size_ipxe + 0xffff) & ~0xffff ))
  hex() { printf '0x%x' "$1"; }
  IPXE_ADDR=$(hex $((EFI_APPS_ADDR)))
  GRUB_ADDR=$(hex $((EFI_APPS_ADDR + GRUB_OFF)))
  cp "$TMP/ipxe.efi" "$TMP/efi-apps.bin"
  truncate -s "$GRUB_OFF" "$TMP/efi-apps.bin"
  cat "$TMP/grub.efi" >> "$TMP/efi-apps.bin"
  fi

#- U-Boot: rpi_arm64 + fragment, the boot menu
  #  EFI applications see only the block devices U-Boot has probed before
  #  bootefi (RK1: GRUB saw the eMMC only, not the NVMe)
  UBOOT_DIR="$W/u-boot-$UBOOT_TAG"
  UBUILD="$W/build-u-boot"
  [ "$LOADER" = menu ] || UBUILD="$W/build-u-boot-$LOADER"
  if [ ! -d "$UBOOT_DIR/.git" ]; then
    rm -rf "$UBOOT_DIR"
    git -c advice.detachedHead=false clone -q --depth 1 -b "$UBOOT_TAG" "$UBOOT_REPO" "$UBOOT_DIR"
  fi
  BOOTMENU="setenv scan_disks 'pci enum; nvme scan; scsi scan; usb start';"
  if [ "$LOADER" = netgrub ]; then
    BOOTMENU="$BOOTMENU $(awk 'NF && !/^#/ { printf "%s%s", sep, $0; sep = "; " }' "$EFI_SRC/netgrub.bootcmd")"
    case "$BOOTMENU" in *'"'* ) echo "E: netgrub.bootcmd has a double quote" >&2; exit 1 ;; esac
  else
  BOOTMENU="$BOOTMENU setenv bootmenu_0 'U-Boot: disks and network (bootflow scan)=bootflow scan -lb';"
  BOOTMENU="$BOOTMENU setenv bootmenu_1 'iPXE=run scan_disks; bootefi $IPXE_ADDR:$(hex "$size_ipxe")';"
  BOOTMENU="$BOOTMENU setenv bootmenu_2 'GRUB=run scan_disks; bootefi $GRUB_ADDR:$(hex "$size_grub")';"
  BOOTMENU="$BOOTMENU setenv bootmenu_3 'U-Boot shell=echo';"
  BOOTMENU="$BOOTMENU setenv bootmenu_default $LOADER_DEFAULT; bootmenu $LOADER_DELAY"
  fi
  FRAGMENT="$TMP/u-boot.config"
  {
    cat "$SRC/u-boot.config"
    cat << EOF
CONFIG_USE_BOOTCOMMAND=y
CONFIG_BOOTCOMMAND="echo === CM4 usbboot $LOADER ===; $BOOTMENU"
EOF
    # netgrub: U-Boot's legacy network stack, as on the RK1; lwIP's DHCP
    # sends no client architecture (option 93), so a DHCP server that picks
    # the boot file by it (ARM64 EFI: 11) gives none (seen on tp24)
    [ "$LOADER" = menu ] || cat << EOF
# CONFIG_NET_LWIP is not set
CONFIG_NET_LEGACY=y
EOF
  } > "$FRAGMENT"
  case "$UBUILD" in "$W"/build-* ) rm -rf "$UBUILD" ;; esac
  ( cd "$UBOOT_DIR"
    make -s O="$UBUILD" "$UBOOT_DEFCONFIG"
    scripts/kconfig/merge_config.sh -m -O "$UBUILD" "$UBUILD/.config" "$FRAGMENT" > /dev/null
    make -s O="$UBUILD" olddefconfig
  )
  grep -E '^(CONFIG_[A-Z0-9_]+=|# CONFIG_[A-Z0-9_]+ is not set)' "$FRAGMENT" | while read -r opt; do
    grep -qxF "$opt" "$UBUILD/.config" || { echo "E: '$opt' not in U-Boot .config" >&2; exit 1; }
  done
  make -s -C "$UBOOT_DIR" O="$UBUILD" -j"$(nproc)"

#- firmware: usbboot's bootfiles.bin (2711/), start4.elf etc. of its boot.img
  cd "$TMP"
  for f in $FILES; do
    mkdir -p "${f%/*}"
    wget -q -O "${f%%:*}.dl" "$USBBOOT_URL/${f%%:*}"
    echo "${f#*:}  ${f%%:*}.dl" | sha256sum -c -
    mv "${f%%:*}.dl" "${f%%:*}"
  done
  mkdir -p pkg boot
  tar -C pkg -xf firmware/bootfiles.bin "$CHIP"
  IMG=mass-storage-gadget64/boot.img
  start="$(od -An -t u4 -j 454 -N 4 "$IMG" | tr -d ' ')"
  export MTOOLS_SKIP_CHECK=1
  for f in $BOOT_FILES; do
    mcopy -n -i "$IMG@@$((start * 512))" "::$f" "boot/$f"
  done

#- boot dir: config.txt, U-Boot, the EFI applications
  cp "$UBUILD/u-boot.bin" boot/u-boot.bin
  [ "$LOADER" = netgrub ] || cp efi-apps.bin boot/efi-apps.bin
  {
    echo "# CM4 usbboot $LOADER (Turing Pi 2), in boot.img: U-Boot in RAM"
    echo "[all]"
    echo "arm_64bit=1"
    echo "kernel=u-boot.bin"
    [ "$LOADER" = netgrub ] || echo "initramfs efi-apps.bin $EFI_APPS_ADDR"
    echo "enable_uart=1"
    echo "uart_2ndstage=1"
  } > boot/config.txt

#- boot.img (FAT) and the bootloader's config.txt, bootfiles.bin (ustar)
  kb=$(( $(du -sk --apparent-size boot | cut -f1) + 1024 ))
  mkfs.vfat -C -F 16 -s 1 -n CM4LOADER "pkg/$CHIP/boot.img" "$kb" > /dev/null
  mcopy -s -i "pkg/$CHIP/boot.img" boot/* ::/
  mdir -/ -i "pkg/$CHIP/boot.img" ::/
  cat > "pkg/$CHIP/config.txt" << EOF
# load boot.img (CM4 usbboot $LOADER) as RAM disk, the firmware boots from it
boot_ramdisk=1
uart_2ndstage=1
EOF
  tar -C pkg --format=ustar --sort=name --owner=0 --group=0 --numeric-owner \
    -cf bootfiles.bin "$CHIP"
  tar -tvf bootfiles.bin

#- output
  mkdir -p "${OUT%/*}"
  cp bootfiles.bin "$OUT"
  cat << EOF
u-boot:   $UBOOT_TAG ($(git -C "$UBOOT_DIR" rev-parse --short HEAD)) $UBOOT_DEFCONFIG
loader:   $LOADER, $OUT $(stat -c %s "$OUT") bytes (bootfiles.bin for rpiboot -d DIR)
EOF
  [ "$LOADER" = netgrub ] || cat << EOF
ipxe:     $(git -C "$IPXE_DIR" rev-parse --short HEAD) snp.efi $size_ipxe bytes at $IPXE_ADDR
grub:     $(ls "$TMP"/grub-efi-arm64-bin_*_arm64.deb | sed 's|.*/||') $size_grub bytes at $GRUB_ADDR
menu:     default $LOADER_DEFAULT after $LOADER_DELAY s
EOF
  if [ -n "${OWNER:-}" ]; then
    chown "$OWNER:${GROUP:-$OWNER}" "$OUT"
  fi
