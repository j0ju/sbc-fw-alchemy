#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does:
#  * the kernel8.img (gzip'd arm64 Image) of the CM4/CM5 storage gadget
#    (cm4-mass-storage-gadget64.build.sh, one kernel for both chips):
#      - source: raspberrypi/linux, a pinned commit of rpi-6.18.y (git
#        checks the content by the commit id),
#      - config: usbboot's (raspberrypi/buildroot, branch
#        mass-storage-gadget64: board/raspberrypi64-mass-storage-gadget/
#        bcm2711_minimal_defconfig, pinned by sha256) + kernel.config (.d):
#        the gadget functions, dwc2 and AHCI built in (the initramfs has no
#        modules), the UAS function f_tcm on the LIO target (UNMAP),
#      - patches: the storage gadgets' kernel patches
#        (rk1-mass-storage-gadget64.build.sh.d/kernel.patches, f_tcm).
#    usbboot's own kernel (mass-storage-gadget64/boot.img) has neither the
#    LIO target nor f_tcm, and no embedded config to build modules for it.
#
# Runs in img-mangler (Debian; cross compiles on other than arm64) with the
# turingpi2-buildroot volume at /workspace (sources and build cached in
# /workspace/rpi-msg64).
#
# usage: rpi-msg64-kernel.build.sh <output file>
# env:   RPI_LINUX_COMMIT, RPI_LINUX_REPO, DEFCONFIG_URL, DEFCONFIG_SHA256

#- debug
  trap 'exit $?' EXIT
  PS4='> ${0##*/}: '
  set -x

#- settings
  OUT="${1:-}"
  [ -n "$OUT" ] || { echo "E: usage: $0 <output file>" >&2; exit 1; }
  SRC="$(cd "${0%/*}" && pwd)/${0##*/}.d"
  KPATCHES="$(cd "${0%/*}" && pwd)/rk1-mass-storage-gadget64.build.sh.d/kernel.patches"
  W=/workspace/rpi-msg64

  # rpi-6.18.y, 6.18.71 (12/2026)
  RPI_LINUX_COMMIT="${RPI_LINUX_COMMIT:-664804e82bca22c2e318d8b626e5d2b235e73466}"
  RPI_LINUX_REPO="${RPI_LINUX_REPO:-https://github.com/raspberrypi/linux.git}"
  DEFCONFIG_COMMIT=37b2275c53e30531dbb1840ae498d755b010cc0c
  DEFCONFIG_URL="${DEFCONFIG_URL:-https://raw.githubusercontent.com/raspberrypi/buildroot/$DEFCONFIG_COMMIT/board/raspberrypi64-mass-storage-gadget/bcm2711_minimal_defconfig}"
  DEFCONFIG_SHA256="${DEFCONFIG_SHA256:-a69cac9d542d72be88e30e5461d1e76c7d3616d407bbb73ac80f99b2c3a00321}"

#- build dependencies, the container is volatile
  export DEBIAN_FRONTEND=noninteractive
  PKGS="bison flex bc kmod libssl-dev libelf-dev gcc libc6-dev make git wget ca-certificates gzip"
  if [ "$(uname -m)" != aarch64 ]; then
    PKGS="$PKGS gcc-aarch64-linux-gnu"
    export CROSS_COMPILE=aarch64-linux-gnu-
  fi
  apt-get -qq update
  apt-get -qq install -y --no-install-recommends $PKGS > /dev/null

#- sources: the pinned commit, reset on every build, then the patches
  KSRC="$W/linux"
  KBUILD="$W/build-linux"
  mkdir -p "$W/dl" "$KBUILD"
  if [ ! -d "$KSRC/.git" ]; then
    case "$KSRC" in "$W"/linux ) rm -rf "$KSRC" ;; * ) echo "E: odd KSRC '$KSRC'" >&2; exit 1 ;; esac
    git init -q "$KSRC"
    git -C "$KSRC" remote add origin "$RPI_LINUX_REPO"
  fi
  if ! git -C "$KSRC" cat-file -e "$RPI_LINUX_COMMIT^{commit}" 2> /dev/null; then
    git -C "$KSRC" fetch -q --depth 1 origin "$RPI_LINUX_COMMIT"
  fi
  git -C "$KSRC" -c advice.detachedHead=false checkout -q -f "$RPI_LINUX_COMMIT"
  git -C "$KSRC" clean -q -fdx
  for p in "$KPATCHES"/*.patch; do
    [ -f "$p" ] || continue
    git -C "$KSRC" apply "$p"
  done

#- config: usbboot's defconfig + the fragment
  DEFCONFIG="$W/dl/bcm2711_minimal_defconfig"
  if ! echo "$DEFCONFIG_SHA256  $DEFCONFIG" | sha256sum -c - > /dev/null 2>&1; then
    wget -q -O "$DEFCONFIG.part" "$DEFCONFIG_URL"
    mv "$DEFCONFIG.part" "$DEFCONFIG"
    echo "$DEFCONFIG_SHA256  $DEFCONFIG" | sha256sum -c -
  fi
  cat "$DEFCONFIG" "$SRC/kernel.config" > "$KBUILD/.config"
  make -s -C "$KSRC" O="$KBUILD" ARCH=arm64 olddefconfig
  # every requested option made it into .config (missing dependencies)
  grep -E '^CONFIG_[A-Z0-9_]+=' "$SRC/kernel.config" | while read -r opt; do
    grep -qxF "$opt" "$KBUILD/.config" || echo "W: '$opt' not in .config" >&2
  done

#- kernel
  make -s -C "$KSRC" O="$KBUILD" ARCH=arm64 -j"$(nproc)" Image
  KERNEL_RELEASE="$(make -s -C "$KSRC" O="$KBUILD" ARCH=arm64 kernelrelease)"

#- output
  mkdir -p "${OUT%/*}"
  gzip -9 -n -c "$KBUILD/arch/arm64/boot/Image" > "$OUT.part"
  mv "$OUT.part" "$OUT"
  cat << EOF2
kernel:   $KERNEL_RELEASE (raspberrypi/linux $RPI_LINUX_COMMIT, usbboot bcm2711_minimal_defconfig + kernel.config)
output:   $OUT $(stat -c %s "$OUT") bytes
EOF2
  if [ -n "${OWNER:-}" ]; then
    chown "$OWNER:${GROUP:-$OWNER}" "$OUT"
  fi
