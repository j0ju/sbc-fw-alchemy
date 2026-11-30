#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# Assemble the Maskrom loader for the RK1 storage gadget kernel:
#   usb471.bin  DDR init (from U-Boot "Linux" variant)
#   usb472.bin  SPL + U-Boot FIT, padded to 2 MiB, + kernel FIT (compressed Image, DTB, initramfs)
# The boot ROM loads usb472 to DRAM address 0, so the kernel FIT ends up at
# 0x00200000, where U-Boot's bootcmd `bootm 0x00200000` expects it.
#
# Runs inside the img-mangler container with the turingpi2-buildroot volume.
#
# usage: build-fit.sh <kernel output dir> <u-boot Linux output dir> <output dir>
#
# KERNEL_COMP=zstd (default) | lzma | gzip  kernel compression in the FIT,
#   U-Boot (uboot-ums/build.sh Linux) has ZSTD, LZMA and GZIP enabled
#
# see docs/TuringPi2-Alpine/RK1-Storage-Gadget-PoC.md
set -eu

KDIR="${1:-}"
UDIR="${2:-}"
OUT="${3:-}"
SRC="$(cd "${0%/*}" && pwd)"
PACKER="$SRC/../uboot-ums/rkboot_pack.py"
MKIMAGE=/workspace/uboot-ums/build-Linux/tools/mkimage

KERNEL_FIT_ADDR=$((0x00200000))   # keep in sync with uboot-ums/build.sh
KERNEL_FIT_MAX=$((0x03000000 - 0x00200000))   # up to SPL_LOAD_FIT_ADDRESS
KERNEL_COMP="${KERNEL_COMP:-zstd}"
KERNEL_ZSTD_ARGS="${KERNEL_ZSTD_ARGS:--19 --zstd=wlog=17}"
KERNEL_LOAD=0x04000000
FDT_LOAD=0x12000000
RAMDISK_LOAD=0x12180000

for f in "$KDIR/Image" "$KDIR/rk3588-turing-rk1-ums.dtb" "$KDIR/initramfs.cpio.zst" \
         "$UDIR/usb471.bin" "$UDIR/usb472.bin" "$MKIMAGE"; do
  [ -f "$f" ] || { echo "E: $f missing" >&2; exit 1; }
done
[ -n "$OUT" ] || { echo "E: usage: $0 <kernel dir> <u-boot Linux dir> <output dir>" >&2; exit 1; }

PS4="> ${0##*/}: "
set -x

if ! command -v zstd > /dev/null || ! command -v xz > /dev/null || ! command -v dtc > /dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get -qq update
  apt-get -qq install -y --no-install-recommends zstd xz-utils device-tree-compiler > /dev/null
fi

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

case "$KERNEL_COMP" in
  zstd ) zstd -q $KERNEL_ZSTD_ARGS --no-check < "$KDIR/Image" > "$T/Image.comp" ;;
  lzma ) xz -9e --format=lzma < "$KDIR/Image" > "$T/Image.comp" ;;
  gzip ) gzip -9n < "$KDIR/Image" > "$T/Image.comp" ;;
  * ) echo "E: unknown KERNEL_COMP=$KERNEL_COMP" >&2; exit 1 ;;
esac
cp "$KDIR/rk3588-turing-rk1-ums.dtb" "$T/rk1.dtb"
cp "$KDIR/initramfs.cpio.zst" "$T/initramfs.cpio.zst"

cat > "$T/kernel.its" << EOF
/dts-v1/;

/ {
	description = "RK1 storage gadget kernel";
	#address-cells = <1>;

	images {
		kernel {
			description = "Linux kernel";
			data = /incbin/("Image.comp");
			type = "kernel";
			arch = "arm64";
			os = "linux";
			compression = "$KERNEL_COMP";
			load = <$KERNEL_LOAD>;
			entry = <$KERNEL_LOAD>;
			hash { algo = "sha256"; };
		};
		fdt {
			description = "RK1 DTB, USB0 peripheral";
			data = /incbin/("rk1.dtb");
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			load = <$FDT_LOAD>;
			hash { algo = "sha256"; };
		};
		ramdisk {
			description = "initramfs";
			data = /incbin/("initramfs.cpio.zst");
			type = "ramdisk";
			arch = "arm64";
			os = "linux";
			compression = "none";
			load = <$RAMDISK_LOAD>;
			hash { algo = "sha256"; };
		};
	};

	configurations {
		default = "conf";
		conf {
			description = "RK1 storage gadget";
			kernel = "kernel";
			fdt = "fdt";
			ramdisk = "ramdisk";
		};
	};
};
EOF
( cd "$T" && "$MKIMAGE" -f kernel.its kernel.itb > /dev/null )

size_472=$(stat -c %s "$UDIR/usb472.bin")
size_fit=$(stat -c %s "$T/kernel.itb")
[ "$size_472" -le "$KERNEL_FIT_ADDR" ] || { echo "E: usb472.bin larger than kernel FIT offset" >&2; exit 1; }
[ "$size_fit" -le "$KERNEL_FIT_MAX" ] || { echo "E: kernel FIT too large ($size_fit)" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT"
cp "$UDIR/usb471.bin" "$OUT/usb471.bin"
cp "$UDIR/usb472.bin" "$OUT/usb472.bin"
truncate -s "$KERNEL_FIT_ADDR" "$OUT/usb472.bin"
cat "$T/kernel.itb" >> "$OUT/usb472.bin"
cp "$T/kernel.its" "$T/kernel.itb" "$OUT/"
( cd "$OUT" && python3 -I "$PACKER" RK3588 usb471.bin usb472.bin rk3588-linux-ums-loader.bin )
cp "$SRC/../uboot-ums/bmc-ums-run.sh" "$OUT/"
{
  echo "kernel:   $(sed -n 's/^kernel: *//p' "$KDIR/VERSION")"
  echo "u-boot:   $(sed -n 's/^u-boot: *//p' "$UDIR/VERSION")"
  echo "fit:      $size_fit bytes at $(printf 0x%08x "$KERNEL_FIT_ADDR")"
  echo "bootargs: $(sed -n 's/^CONFIG_BOOTARGS=//p' "$UDIR/ums.config")"
} > "$OUT/VERSION"
( cd "$OUT" && sha256sum *.bin *.itb > SHA256SUMS )

if [ -n "${OWNER:-}" ]; then
  chown -R "$OWNER:${GROUP:-$OWNER}" "$OUT"
fi
