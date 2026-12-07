#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does (PoC, docs/TuringPi2-Alpine/BMC-USBBoot-Options-PoC.md):
#  * a loader for "rkdeveloptool db" that boots a Turing RK1 (RK3588) in
#    maskrom on the Turing Pi 2 into a boot loader, in RAM only, that finds
#    the node's disks (eMMC, NVMe, SATA via the PCIe AHCI controller, USB)
#    and its network (GMAC + RTL8211F):
#      - U-Boot (mainline, turing-rk1 defconfig + rk1-usbboot-loader.build.sh.d/
#        u-boot.config): bootstd, EFI, PXE, wget; EFI variables are not
#        stored (nothing is written to the node), the environment is nowhere
#      - a boot menu (U-Boot bootmenu, default LOADER_DEFAULT after
#        LOADER_DELAY seconds):
#          0  U-Boot: bootflow scan, disks and network (bootstd)
#          1  iPXE  (arm64 EFI snp.efi, embedded script .d/ipxe.embed)
#          2  GRUB  (arm64 EFI standalone, embedded .d/grub.cfg)
#          3  U-Boot shell
#        iPXE and GRUB are appended to the usb472 payload and started from
#        RAM with bootefi (on U-Boot's EFI: block I/O and SNP network)
#      - rkboot_pack.py (of the storage gadget): usb471 + usb472 into an
#        RKBOOT loader
#  * LOADER=netgrub: the netgrub image instead (RK1/netgrub.usbboot.bin
#    on the BMC, bmcli node boot netgrub): the same U-Boot without menu,
#    iPXE and GRUB, its boot command (.d/netgrub.bootcmd) does DHCP, loads
#    the DHCP answer's boot file over TFTP (a netgrub) and starts it with
#    bootefi; the U-Boot shell if that fails
#
# Memory layout: the boot ROM loads usb472 to DRAM 0; usb472 is SPL + U-Boot
# FIT, padded to IPXE_ADDR, then iPXE, padded to the next 64 KiB (GRUB_ADDR),
# then GRUB: packed, the boot ROM's transfer of usb472 scales with its size. SPL
# moves only its own U-Boot FIT to SPL_LOAD_FIT_ADDRESS (as the gadget).
#
# Runs in img-mangler (Debian; amd64 cross compiles, the GRUB modules via
# multiarch) with the turingpi2-buildroot volume at /workspace; U-Boot and
# rkbin is shared with the storage gadget (/workspace/rk1-msg64), U-Boot
# (own tree, the gadget's patches; own ones would go to .d/u-boot.patches/)
# and the rest are cached in /workspace/rk1-loader.
#
# usage: rk1-usbboot-loader.build.sh <output file>
# env:   LOADER=menu|netgrub (default menu),
#        LOADER_DEFAULT=0..3, LOADER_DELAY (s), UBOOT_TAG, UBOOT_REPO,
#        RKBIN_REPO, RKBIN_DDR, RKBIN_BL31, IPXE_REPO, IPXE_REF,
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
  GADGET_SRC="$HERE/rk1-mass-storage-gadget64.build.sh.d"
  W=/workspace/rk1-loader
  WS=/workspace/rk1-msg64       # shared with the storage gadget

  LOADER="${LOADER:-menu}"
  case "$LOADER" in menu | netgrub ) ;; * ) echo "E: LOADER=$LOADER: menu or netgrub" >&2; exit 1 ;; esac
  LOADER_DEFAULT="${LOADER_DEFAULT:-0}"
  LOADER_DELAY="${LOADER_DELAY:-5}"
  UBOOT_TAG="${UBOOT_TAG:-v2026.10}"
  UBOOT_REPO="${UBOOT_REPO:-https://github.com/u-boot/u-boot.git}"
  UBOOT_DEFCONFIG=turing-rk1-rk3588_defconfig
  RKBIN_REPO="${RKBIN_REPO:-https://github.com/rockchip-linux/rkbin.git}"
  RKBIN_DDR="${RKBIN_DDR:-rk3588_ddr_lp4_2112MHz_lp5_2400MHz_v1.24.bin}"
  RKBIN_BL31="${RKBIN_BL31:-rk3588_bl31_v1.56.elf}"
  IPXE_REPO="${IPXE_REPO:-https://github.com/ipxe/ipxe.git}"
  IPXE_REF="${IPXE_REF:-master}"
  IPXE_DEBUG="${IPXE_DEBUG:-}"

  # DRAM layout, see above
  IPXE_ADDR=0x00200000
  # GRUB_ADDR: after iPXE, see below
  SPL_LOAD_FIT_ADDRESS=0x03000000
  UBOOT_TEXT_BASE=0x03400000

  GRUB_MODULES="part_gpt part_msdos fat exfat ntfs ext2 xfs btrfs iso9660 normal configfile search search_fs_file
    search_fs_uuid search_label ls cat echo test true halt reboot help linux fdt gzio xzio zstd lsefi
    efinet net tftp http regexp sleep minicmd chain"

#- build dependencies, the container is volatile
  export DEBIAN_FRONTEND=noninteractive
  PKGS="bison flex bc rsync device-tree-compiler swig python3-dev python3-pyelftools python3-libfdt
    python3-setuptools libgnutls28-dev uuid-dev libssl-dev gcc libc6-dev make git wget
    ca-certificates file grub-common xorriso mtools liblzma-dev"
  if [ "$(uname -m)" != aarch64 ]; then
    PKGS="$PKGS gcc-aarch64-linux-gnu libc6-dev-arm64-cross"
    export CROSS_COMPILE=aarch64-linux-gnu-
    dpkg --print-foreign-architectures | grep -qx arm64 || dpkg --add-architecture arm64
  fi
  apt-get -qq update
  apt-get -qq install -y --no-install-recommends $PKGS > /dev/null

#- work dir
  mkdir -p "$W" "$WS"
  TMP="$(mktemp -d)"
  [ -n "$TMP" ] && [ -d "$TMP" ] || { echo "E: mktemp failed" >&2; exit 1; }
  chmod 0755 "$TMP"   # apt downloads as _apt
  trap 'rc=$?; case "$(readlink -f "$TMP")" in "" | / ) ;; * ) rm -rf "$TMP" ;; esac; exit $rc' EXIT

#- iPXE: arm64 EFI, SNP only (the network driver is U-Boot's), embedded script
  IPXE_DIR="$W/ipxe"
  if [ "$LOADER" = menu ]; then
  if [ ! -d "$IPXE_DIR/.git" ]; then
    rm -rf "$IPXE_DIR"
    git clone -q --depth 1 -b "$IPXE_REF" "$IPXE_REPO" "$IPXE_DIR"
  fi
  install -m 0644 "$SRC/ipxe.general.h" "$IPXE_DIR/src/config/local/general.h"
  install -m 0644 "$SRC/ipxe.nap.h" "$IPXE_DIR/src/config/local/nap.h"   # no WFI, see there
  make -s -C "$IPXE_DIR/src" -j"$(nproc)" ${CROSS_COMPILE:+CROSS="$CROSS_COMPILE"} \
    ${IPXE_DEBUG:+DEBUG="$IPXE_DEBUG"} EMBED="$SRC/ipxe.embed" bin-arm64-efi/snp.efi
  cp "$IPXE_DIR/src/bin-arm64-efi/snp.efi" "$TMP/ipxe.efi"
  fi

#- GRUB: arm64 EFI standalone, the modules of Debian's grub-efi-arm64-bin
  if [ "$LOADER" = menu ]; then
  ( cd "$TMP" && apt-get -qq download grub-efi-arm64-bin:arm64 && dpkg-deb -x grub-efi-arm64-bin_*_arm64.deb grubpkg )
  GRUB_LIB="$TMP/grubpkg/usr/lib/grub/arm64-efi"
  [ -f "$GRUB_LIB/kernel.img" ] || { echo "E: no arm64-efi GRUB modules" >&2; exit 1; }
  grub-mkstandalone -O arm64-efi -d "$GRUB_LIB" -o "$TMP/grub.efi" \
    --modules="$GRUB_MODULES" --install-modules="$GRUB_MODULES" \
    --locales= --fonts= --themes= \
    "boot/grub/grub.cfg=$SRC/grub.cfg"
  fi

#- U-Boot (own tree: patched) and rkbin (shared with the storage gadget)
  UBOOT_DIR="$W/u-boot-$UBOOT_TAG"
  RKBIN_DIR="$WS/rkbin"
  UBUILD="$W/build-u-boot"
  [ "$LOADER" = menu ] || UBUILD="$W/build-u-boot-$LOADER"
  if [ ! -d "$UBOOT_DIR/.git" ]; then
    rm -rf "$UBOOT_DIR"
    git -c advice.detachedHead=false clone -q --depth 1 -b "$UBOOT_TAG" "$UBOOT_REPO" "$UBOOT_DIR"
  fi
  for p in "$GADGET_SRC"/u-boot.patches/*.patch "$SRC"/u-boot.patches/*.patch; do
    [ -f "$p" ] || continue
    git -C "$UBOOT_DIR" apply --check --reverse "$p" 2> /dev/null || git -C "$UBOOT_DIR" apply "$p"
  done
  if [ ! -d "$RKBIN_DIR/.git" ]; then
    rm -rf "$RKBIN_DIR"
    git clone -q --depth 1 --filter=blob:none --sparse "$RKBIN_REPO" "$RKBIN_DIR"
    git -C "$RKBIN_DIR" sparse-checkout set bin/rk35
  fi
  for f in "$RKBIN_DDR" "$RKBIN_BL31"; do
    [ -f "$RKBIN_DIR/bin/rk35/$f" ] || { echo "E: rkbin blob $f missing" >&2; exit 1; }
  done

#- U-Boot: maskrom images, the boot menu; "bootefi ADDR:SIZE" starts an EFI
#  image already in RAM (a bare ADDR: "No UEFI binary known", only images
#  loaded by a load command)
  #  EFI applications see only the block devices U-Boot has probed before
  #  bootefi (without scan_disks GRUB saw the eMMC only, not the NVMe)
  hex() { printf '0x%x' "$1"; }
  BOOTMENU="setenv scan_disks 'pci enum; nvme scan; scsi scan; usb start';"
  if [ "$LOADER" = netgrub ]; then
    BOOTMENU="$BOOTMENU $(awk 'NF && !/^#/ { printf "%s%s", sep, $0; sep = "; " }' "$SRC/netgrub.bootcmd")"
    case "$BOOTMENU" in *'"'* ) echo "E: netgrub.bootcmd has a double quote" >&2; exit 1 ;; esac
  else
  size_ipxe=$(stat -c %s "$TMP/ipxe.efi")
  size_grub=$(stat -c %s "$TMP/grub.efi")
  GRUB_ADDR=$(printf '0x%08x' $(( (IPXE_ADDR + size_ipxe + 0xffff) & ~0xffff )))
  [ "$size_grub" -le $((SPL_LOAD_FIT_ADDRESS - GRUB_ADDR)) ] || { echo "E: GRUB too large ($size_grub)" >&2; exit 1; }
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
CONFIG_ROCKCHIP_MASKROM_IMAGE=y
CONFIG_USE_BOOTCOMMAND=y
CONFIG_BOOTCOMMAND="echo === RK1 usbboot $LOADER ===; $BOOTMENU"
CONFIG_SPL_LOAD_FIT_ADDRESS=$SPL_LOAD_FIT_ADDRESS
CONFIG_TEXT_BASE=$UBOOT_TEXT_BASE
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
  make -s -C "$UBOOT_DIR" O="$UBUILD" -j"$(nproc)" \
    ROCKCHIP_TPL="$RKBIN_DIR/bin/rk35/$RKBIN_DDR" \
    BL31="$RKBIN_DIR/bin/rk35/$RKBIN_BL31"

#- usb472 = SPL + U-Boot FIT, padded, iPXE, padded, GRUB (netgrub: SPL +
#  U-Boot FIT only); packed with usb471
  size_472=$(stat -c %s "$UBUILD/u-boot-rockchip-usb472.bin")
  [ "$size_472" -le $((IPXE_ADDR)) ] || { echo "E: usb472 larger than the iPXE offset" >&2; exit 1; }
  cp "$UBUILD/u-boot-rockchip-usb471.bin" "$TMP/usb471.bin"
  cp "$UBUILD/u-boot-rockchip-usb472.bin" "$TMP/usb472.bin"
  if [ "$LOADER" = menu ]; then
    truncate -s $((IPXE_ADDR)) "$TMP/usb472.bin"
    cat "$TMP/ipxe.efi" >> "$TMP/usb472.bin"
    truncate -s $((GRUB_ADDR)) "$TMP/usb472.bin"
    cat "$TMP/grub.efi" >> "$TMP/usb472.bin"
  fi
  ( cd "$TMP" && python3 -I "$GADGET_SRC/rkboot_pack.py" RK3588 usb471.bin usb472.bin loader.bin )

#- output
  mkdir -p "${OUT%/*}"
  cp "$TMP/loader.bin" "$OUT"
  cat << EOF
u-boot:   $UBOOT_TAG ($(git -C "$UBOOT_DIR" rev-parse --short HEAD))
rkbin:    $(git -C "$RKBIN_DIR" rev-parse --short HEAD) $RKBIN_DDR $RKBIN_BL31
loader:   $LOADER, $OUT $(stat -c %s "$OUT") bytes
EOF
  [ "$LOADER" = netgrub ] || cat << EOF
ipxe:     $(git -C "$IPXE_DIR" rev-parse --short HEAD) snp.efi $size_ipxe bytes at $IPXE_ADDR
grub:     $(ls "$TMP"/grub-efi-arm64-bin_*_arm64.deb | sed 's|.*/||') $size_grub bytes at $GRUB_ADDR
menu:     default $LOADER_DEFAULT after $LOADER_DELAY s
EOF
  if [ -n "${OWNER:-}" ]; then
    chown "$OWNER:${GROUP:-$OWNER}" "$OUT"
  fi
