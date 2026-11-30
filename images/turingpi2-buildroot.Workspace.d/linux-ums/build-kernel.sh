#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# Build a minimal, module-less RK1 kernel from Armbian's "current" (rockchip64)
# kernel sources, for the RK1 storage gadget (USB mass storage to the BMC).
#
# Runs inside the img-mangler container with the turingpi2-buildroot volume
# mounted at /workspace and the repository mounted at /src.
#
# usage: build-kernel.sh <output directory>
#
# see docs/TuringPi2-Alpine/RK1-Storage-Gadget-PoC.md
set -eu

OUT="${1:-}"
SRC="$(cd "${0%/*}" && pwd)"

ARMBIAN=/src/input/armbian
KSRC_ARMBIAN="${KSRC_ARMBIAN:-$( ls -d $ARMBIAN/cache/sources/linux-kernel-worktree/*__rockchip64__arm64 2> /dev/null | sort -V | tail -1 )}"
KCONFIG_ARMBIAN="${KCONFIG_ARMBIAN:-$ARMBIAN/config/kernel/linux-rockchip64-current.config}"

W=/workspace/linux-ums
KSRC="$W/src"
KBUILD="$W/build"

if [ -z "$OUT" ]; then
  echo "E: usage: $0 <output directory>" >&2
  exit 1
fi
if [ ! -f "$KSRC_ARMBIAN/Makefile" ] || [ ! -f "$KCONFIG_ARMBIAN" ]; then
  echo "E: Armbian current kernel sources or config not found, build Armbian first (lib/Armbian.Makefile)" >&2
  echo "   KSRC_ARMBIAN=$KSRC_ARMBIAN KCONFIG_ARMBIAN=$KCONFIG_ARMBIAN" >&2
  exit 1
fi

PS4="> ${0##*/}: "
set -x

#- build dependencies, the container is volatile, so check every run
if ! command -v bison > /dev/null || ! command -v bc > /dev/null || \
   ! [ -f /usr/include/openssl/ssl.h ] || ! [ -f /usr/include/libelf.h ]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get -qq update
  apt-get -qq install -y --no-install-recommends \
    bison flex bc cpio kmod libssl-dev libelf-dev xz-utils zstd rsync device-tree-compiler > /dev/null
fi

#- private, clean copy of the (patched) Armbian sources, without build artifacts
#  the Armbian worktree contains an in-tree build, O= builds refuse such trees
mkdir -p "$KSRC" "$KBUILD"
rsync -a --delete \
  --exclude=/.git --exclude='*.o' --exclude='*.a' --exclude='*.cmd' --exclude='*.ko' \
  --exclude='.tmp_*' --exclude=/.config --exclude=/.config.old \
  --exclude=/vmlinux --exclude=/vmlinux.* --exclude=/System.map --exclude=/Module.symvers \
  "$KSRC_ARMBIAN/" "$KSRC/"
make -s -C "$KSRC" mrproper

#- config: Armbian current without any modules + fragment
#  with CONFIG_MODULES=n, Kconfig would promote all =m symbols to =y, so drop them first
sed -E 's/^(CONFIG_[A-Za-z0-9_]+)=m$/# \1 is not set/' "$KCONFIG_ARMBIAN" > "$KBUILD/.config"
"$KSRC/scripts/kconfig/merge_config.sh" -m -O "$KBUILD" "$KBUILD/.config" "$SRC/kernel.config" > /dev/null
make -s -C "$KSRC" O="$KBUILD" ARCH=arm64 olddefconfig

# verify every requested option made it into .config
grep -E '^(CONFIG_[A-Z0-9_]+=|# CONFIG_[A-Z0-9_]+ is not set)' "$SRC/kernel.config" | while read -r opt; do
  case "$opt" in
    "# "* ) sym="${opt#\# }"; sym="${sym%% *}"
            if grep -qE "^$sym=[ym]" "$KBUILD/.config"; then echo "W: $sym still enabled" >&2; fi ;;
    * )     if ! grep -qxF "$opt" "$KBUILD/.config"; then echo "W: '$opt' not in .config" >&2; fi ;;
  esac
done || :

make -s -C "$KSRC" O="$KBUILD" ARCH=arm64 -j"$(nproc)" Image rockchip/rk3588-turing-rk1.dtb

#- collect
rm -rf "$OUT"
mkdir -p "$OUT"
cp "$KBUILD/arch/arm64/boot/Image" "$OUT/Image"
cp "$KBUILD/arch/arm64/boot/dts/rockchip/rk3588-turing-rk1.dtb" "$OUT/rk3588-turing-rk1.dtb"
cp "$KBUILD/.config" "$OUT/kernel.config"
cat > "$OUT/VERSION" << EOF
kernel:   $(make -s -C "$KSRC" O="$KBUILD" kernelrelease)
source:   $KSRC_ARMBIAN
config:   $KCONFIG_ARMBIAN + linux-ums/kernel.config
EOF

if [ -n "${OWNER:-}" ]; then
  chown -R "$OWNER:${GROUP:-$OWNER}" "$OUT"
fi
