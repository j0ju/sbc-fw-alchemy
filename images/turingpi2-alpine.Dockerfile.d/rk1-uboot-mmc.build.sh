#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does:
#  * RK1/uboot.mmcblk0.img.xz (on the BMC /mmc/RK1/, in the mmc-data seed): the
#    U-Boot of an Armbian RK1 image (input/RK1-armbian-current.img, Armbian
#    "current"), as an unpartitioned image: its boot area from sector 0 up
#    to the last data before the first partition. Sectors 0..63 are zero
#    (no MBR, no GPT), the RK3588 boot ROM finds the idbloader (RKNS) at
#    sector 64, Armbian's U-Boot FIT follows (at sector 16384).
#    Written to the start of an RK1's eMMC (eg. after bmcli node msd 1:
#    xzcat /mmc/RK1/uboot.mmcblk0.img.xz | dd of=/dev/node1/mmcblk0 obs=1M),
#    the eMMC holds only U-Boot: its partition table is gone, U-Boot boots
#    from NVMe, USB, SATA or the network.
#
# Runs in img-mangler (Debian: sfdisk, python3, xz).
#
# usage: rk1-uboot-mmc.build.sh <Armbian RK1 image (.img or .img.xz)> <output file>
#   an output file named *.xz is compressed (xz, CRC32 check: busybox xzcat)

#- debug
  trap 'exit $?' EXIT
  PS4='> ${0##*/}: '
  set -x

#- settings
  IN="${1:-}"
  OUT="${2:-}"
  [ -n "$IN" ] && [ -n "$OUT" ] || { echo "E: usage: $0 <Armbian RK1 image> <output file>" >&2; exit 1; }
  [ -e "$IN" ] || { echo "E: $IN missing" >&2; exit 1; }
  # the boot area is in the first 16 MiB (first partition at 16 MiB in
  # Armbian's RK1 images); read 64 MiB of it
  HEAD_MB=64

#- work dir
  TMP="$(mktemp -d)"
  [ -n "$TMP" ] && [ -d "$TMP" ] || { echo "E: mktemp failed" >&2; exit 1; }
  trap 'rc=$?; case "$(readlink -f "$TMP")" in "" | / ) ;; * ) rm -rf "$TMP" ;; esac; exit $rc' EXIT

#- the head of the image, its first partition
  case "$IN" in
    *.xz ) xz -dc "$IN" | head -c $((HEAD_MB * 1024 * 1024)) > "$TMP/head.img" || : ;;
    * ) dd if="$IN" of="$TMP/head.img" bs=1M count=$HEAD_MB status=none ;;
  esac
  # sfdisk on the whole image (a raw one), else on its head (GPT without
  # its backup at the end: sfdisk warns, still dumps)
  PT="$IN"
  case "$IN" in *.xz ) PT="$TMP/head.img" ;; esac
  START="$(sfdisk -d "$PT" 2> /dev/null | sed -n 's/.*start= *\([0-9][0-9]*\),.*/\1/p' | sort -n | head -n 1)"
  [ -n "$START" ] && [ "$START" -gt 64 ] || { echo "E: no partition after sector 64 in $IN" >&2; exit 1; }

#- the boot area: zero 0..63, sectors 64..START-1 up to their last data
  python3 -I - "$TMP/head.img" "$START" "$TMP/uboot.img" << 'EOF'
import sys
head, start, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
d = open(head, 'rb').read(start * 512)
if len(d) < start * 512:
    sys.exit("E: image shorter than its first partition")
if d[64 * 512:64 * 512 + 4] != b'RKNS':
    sys.exit("E: no Rockchip idbloader (RKNS) at sector 64")
end = len(d.rstrip(b'\0'))
end = (end + 0xfff) & ~0xfff              # 4 KiB aligned
img = bytes(64 * 512) + d[64 * 512:end]
open(out, 'wb').write(img)
print("boot area: sectors 64..%d of %d, image %d bytes" % (end // 512 - 1, start, len(img)))
EOF
  # the U-Boot version in it, for the log
  grep -a -o 'U-Boot 20[0-9][0-9]\.[0-9][0-9][^ ]*[^"]\{0,40\}' "$TMP/uboot.img" | head -n 1 || :

#- output
  mkdir -p "${OUT%/*}"
  case "$OUT" in
    *.xz ) xz -9 --check=crc32 -T1 -c "$TMP/uboot.img" > "$OUT.tmp" ;;
    * ) cp "$TMP/uboot.img" "$OUT.tmp" ;;
  esac
  mv -f "$OUT.tmp" "$OUT"
  cat << EOF
armbian:  $(basename "$(readlink -f "$IN")")
first partition at sector $START
output:   $OUT $(stat -c %s "$OUT") bytes (image $(stat -c %s "$TMP/uboot.img") bytes)
EOF
  if [ -n "${OWNER:-}" ]; then
    chown "$OWNER:${GROUP:-$OWNER}" "$OUT"
  fi
