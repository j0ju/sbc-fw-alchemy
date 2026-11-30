#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# Build the initramfs (static busybox + /init) and the patched DTB for the
# RK1 storage gadget kernel.
#
# Runs inside the img-mangler container (arm64 Debian), output dir must
# contain the kernel build from build-kernel.sh (rk3588-turing-rk1.dtb).
#
# usage: build-initramfs.sh <output directory>
#
# see docs/TuringPi2-Alpine/RK1-Storage-Gadget-PoC.md
set -eu

OUT="${1:-}"
SRC="$(cd "${0%/*}" && pwd)"
W=/workspace/linux-ums

if [ -z "$OUT" ] || [ ! -f "$OUT/rk3588-turing-rk1.dtb" ]; then
  echo "E: usage: $0 <output directory with rk3588-turing-rk1.dtb>" >&2
  exit 1
fi

PS4="> ${0##*/}: "
set -x

if [ "$(dpkg --print-architecture)" != arm64 ]; then
  echo "E: needs an arm64 container for the static busybox" >&2
  exit 1
fi
if ! [ -x /bin/busybox ] || ! /bin/busybox --list | grep -qx cttyhack || \
   ! ldd /bin/busybox 2>&1 | grep -q "not a dynamic" || ! command -v fdtput > /dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get -qq update
  apt-get -qq install -y --no-install-recommends busybox-static device-tree-compiler cpio zstd > /dev/null
fi

#- initramfs
R="$W/initramfs"
rm -rf "$R"
mkdir -p "$R/bin" "$R/dev" "$R/proc" "$R/sys" "$R/tmp" "$R/root" "$R/etc"
cp /bin/busybox "$R/bin/busybox"
install -m 0755 "$SRC/init" "$R/init"
echo 'PS1="rk1-ums:\w# "' > "$R/etc/profile"
( cd "$R" && find . | sort | cpio --quiet -H newc -o -R 0:0 ) | zstd -q -19 > "$OUT/initramfs.cpio.zst"

#- DTB: RK1 USB0 (dwc3 @ fc000000) as USB device towards the BMC
cp "$OUT/rk3588-turing-rk1.dtb" "$OUT/rk3588-turing-rk1-ums.dtb"
fdtput -t s "$OUT/rk3588-turing-rk1-ums.dtb" /usb@fc000000 dr_mode peripheral
fdtput -d   "$OUT/rk3588-turing-rk1-ums.dtb" /usb@fc000000 usb-role-switch 2> /dev/null || :
[ "$(fdtget "$OUT/rk3588-turing-rk1-ums.dtb" /usb@fc000000 dr_mode)" = peripheral ]

ls -la "$OUT"
if [ -n "${OWNER:-}" ]; then
  chown -R "$OWNER:${GROUP:-$OWNER}" "$OUT"
fi
