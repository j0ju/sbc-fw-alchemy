#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# Build a Maskrom (USB 471/472) loadable mainline U-Boot for the Turing RK1,
# that exports a block device as USB mass storage (`ums`) to the TuringPi2 BMC.
#
# Runs inside the img-mangler container with the turingpi2-buildroot volume
# mounted at /workspace and the repository mounted at /src.
#
# usage: build.sh <eMMC|NVMe|Linux> <output directory>
#
# Linux: U-Boot that `bootm`s a kernel FIT appended to its own usb472 payload,
#        see linux-ums/build-fit.sh, instead of running ums itself.
#
# see docs/TuringPi2-Alpine/RK1-Storage-Gadget-PoC.md
set -eu

VARIANT="${1:-}"
OUT="${2:-}"
SRC="$(cd "${0%/*}" && pwd)"

UBOOT_TAG="${UBOOT_TAG:-v2026.10}"
UBOOT_REPO="${UBOOT_REPO:-https://github.com/u-boot/u-boot.git}"
RKBIN_REPO="${RKBIN_REPO:-https://github.com/rockchip-linux/rkbin.git}"
RKBIN_DDR="${RKBIN_DDR:-rk3588_ddr_lp4_2112MHz_lp5_2400MHz_v1.24.bin}"
RKBIN_BL31="${RKBIN_BL31:-rk3588_bl31_v1.56.elf}"
UBOOT_DEFCONFIG=turing-rk1-rk3588_defconfig

W=/workspace/uboot-ums
UBOOT_DIR="$W/u-boot-$UBOOT_TAG"
RKBIN_DIR="$W/rkbin"
BUILD_DIR="$W/build-$VARIANT"
FRAGMENT="$W/ums-$VARIANT.config"

# Linux variant: the kernel FIT is appended to usb472 at KERNEL_FIT_ADDR (the
# boot ROM loads usb472 to DRAM address 0). SPL's own U-Boot FIT and U-Boot
# proper are moved above the kernel FIT area, so they do not overwrite it.
KERNEL_FIT_ADDR=0x00200000
EXTRA_CONFIG=
BOOTDELAY=1
case "$VARIANT" in
  eMMC ) BOOTCMD="echo === UMS eMMC ===; ums 0 mmc 0" ;;
  NVMe ) BOOTCMD="echo === UMS NVMe ===; pci enum; nvme scan; nvme info; ums 0 nvme 0" ;;
  Linux )
    BOOTCMD="echo === RK1 storage gadget kernel ===; bootm $KERNEL_FIT_ADDR"
    EXTRA_CONFIG="CONFIG_SPL_LOAD_FIT_ADDRESS=0x03000000
CONFIG_TEXT_BASE=0x03400000
CONFIG_ZSTD=y
# CONFIG_ZSTD_LIB_MINIFY is not set
# CONFIG_CMD_UNLZ4 is not set
# CONFIG_LZ4 is not set
CONFIG_USE_BOOTARGS=y
CONFIG_BOOTARGS=\"earlycon quiet maxcpus=4 ums.devices=auto ums.ro=1\""
    BOOTDELAY=0
    ;;
  * )
    echo "E: usage: $0 <eMMC|NVMe|Linux> <output directory>" >&2
    exit 1
    ;;
esac
if [ -z "$OUT" ]; then
  echo "E: no output directory given" >&2
  exit 1
fi

PS4="> ${0##*/}($VARIANT): "
set -x

#- build dependencies, the container is volatile, so check every run
if ! command -v swig > /dev/null || ! command -v bison > /dev/null || \
   ! python3 -c "import elftools, libfdt" 2> /dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get -qq update
  apt-get -qq install -y --no-install-recommends \
    bison flex swig bc python3-dev python3-pyelftools python3-libfdt \
    python3-setuptools libgnutls28-dev libssl-dev uuid-dev > /dev/null
fi

#- sources, cached in the volume
mkdir -p "$W"
if [ ! -d "$UBOOT_DIR/.git" ]; then
  rm -rf "$UBOOT_DIR"
  git -c advice.detachedHead=false clone -q --depth 1 -b "$UBOOT_TAG" "$UBOOT_REPO" "$UBOOT_DIR"
fi
#- local patches, applied once (idempotent)
for p in "$SRC"/patches/*.patch; do
  [ -f "$p" ] || continue
  if git -C "$UBOOT_DIR" apply --check --reverse "$p" 2> /dev/null; then
    : # already applied
  else
    git -C "$UBOOT_DIR" apply "$p"
  fi
done
if [ ! -d "$RKBIN_DIR/.git" ]; then
  rm -rf "$RKBIN_DIR"
  git clone -q --depth 1 --filter=blob:none --sparse "$RKBIN_REPO" "$RKBIN_DIR"
  git -C "$RKBIN_DIR" sparse-checkout set bin/rk35
fi
for f in "$RKBIN_DDR" "$RKBIN_BL31"; do
  [ -f "$RKBIN_DIR/bin/rk35/$f" ] || { echo "E: rkbin blob $f missing" >&2; exit 1; }
done

#- config fragment on top of the RK1 defconfig
cat > "$FRAGMENT" << EOF
CONFIG_ROCKCHIP_MASKROM_IMAGE=y
CONFIG_CMD_USB_MASS_STORAGE=y
CONFIG_USE_BOOTCOMMAND=y
CONFIG_BOOTCOMMAND="$BOOTCMD"
CONFIG_BOOTDELAY=$BOOTDELAY
EOF
[ -z "$EXTRA_CONFIG" ] || echo "$EXTRA_CONFIG" >> "$FRAGMENT"

rm -rf "$BUILD_DIR"
cd "$UBOOT_DIR"
make -s O="$BUILD_DIR" "$UBOOT_DEFCONFIG"
scripts/kconfig/merge_config.sh -m -O "$BUILD_DIR" "$BUILD_DIR/.config" "$FRAGMENT" > /dev/null
make -s O="$BUILD_DIR" olddefconfig
while read -r opt; do
  grep -qxF "$opt" "$BUILD_DIR/.config" || { echo "E: '$opt' not set in .config" >&2; exit 1; }
done < "$FRAGMENT"

make -s O="$BUILD_DIR" -j"$(nproc)" \
  ROCKCHIP_TPL="$RKBIN_DIR/bin/rk35/$RKBIN_DDR" \
  BL31="$RKBIN_DIR/bin/rk35/$RKBIN_BL31"

#- collect results and pack the loader for `rkdeveloptool db`
rm -rf "$OUT"
mkdir -p "$OUT"
cp "$BUILD_DIR/u-boot-rockchip-usb471.bin" "$OUT/usb471.bin"
cp "$BUILD_DIR/u-boot-rockchip-usb472.bin" "$OUT/usb472.bin"
cp "$BUILD_DIR/.config" "$OUT/u-boot.config"
cp "$FRAGMENT" "$OUT/ums.config"
cp "$SRC/bmc-ums-run.sh" "$OUT/"
( cd "$OUT" && python3 -I "$SRC/rkboot_pack.py" RK3588 usb471.bin usb472.bin "rk3588-uboot-ums-$VARIANT-loader.bin" )
cat > "$OUT/VERSION" << EOF
variant:  $VARIANT
u-boot:   $UBOOT_TAG ($(git -C "$UBOOT_DIR" rev-parse --short HEAD))
rkbin:    $(git -C "$RKBIN_DIR" rev-parse --short HEAD) $RKBIN_DDR $RKBIN_BL31
bootcmd:  $BOOTCMD
EOF
( cd "$OUT" && sha256sum *.bin > SHA256SUMS )

if [ -n "${OWNER:-}" ]; then
  chown -R "$OWNER:${GROUP:-$OWNER}" "$OUT"
fi
