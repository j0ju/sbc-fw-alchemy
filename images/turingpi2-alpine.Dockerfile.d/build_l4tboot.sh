#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does:
#  * build of l4tboot (l4tboot/): RCM boot of an NVIDIA Jetson (Orin NX,
#    Orin Nano) from the BMC, natively and streaming, for the images of
#    tegraflash's rcmboot (docs/TuringPi2-Alpine/Orin-Storage-Gadget-PoC.md)

#- debug
  trap 'exit $?' EXIT
  PS4='> ${0##*/}: '
  set -x

#- settings
  ROOT=/workspace/alpine.build-l4tboot
  PREFIX=/opt/l4tboot
  SRC=/src/images/turingpi2-alpine.Dockerfile.d/l4tboot

#- ensure build env
  rm -rf "$ROOT"
  mkdir -p "$ROOT"/src
  tar xf /src/input/armv7-Alpine-3.24.tgz -C "$ROOT"
  rm -f "$ROOT"/etc/resolv.conf
  cat /etc/resolv.conf > "$ROOT"/etc/resolv.conf
  cp -a /dev/* "$ROOT/dev"
  mkdir -p "$ROOT"/tmp/cache/etckeeper "$ROOT"/tmp/cache/apk

#- add packages to build env
  chroot "$ROOT" \
    apk add \
      gcc make musl-dev linux-headers

#- sources
  cp -a "$SRC" "$ROOT"/src/l4tboot

#- build & install
chroot "$ROOT" /bin/sh -eu <<EOchroot
  PS4='> ${0##*/}:build l4tboot: '
  umask 022
  set -x

  cd /src/l4tboot
  make clean
  make CFLAGS="-O2 -Werror"
  make install PREFIX="$PREFIX"
  strip -g "$PREFIX"/bin/l4tboot
EOchroot

mkdir -p  /src/"${1%/*}"
: > /src/"$1"
[ -z "$OWNER" ] || \
  chown "$OWNER${GROUP:+:$GROUP}" /src/"$1" /src/"${1%/*}"

chroot "$ROOT" tar cf - "$PREFIX" | zstd > /src/"$1"
