#!/bin/sh
# (C) 2025,2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does:
#  * build of rkdevelop

#- debug
  trap 'exit $?' EXIT
  PS4='> ${0##*/}: '
  set -x

#- settings
  # RK3588 SPL loader (usbplug) for "rkdeveloptool db", puts an RK1 in
  # maskrom into Rockusb mode; the one bmcd embeds (tpi advanced msd)
  LOADER_URL=https://raw.githubusercontent.com/turing-machines/bmcd/master/bmcd/src/usb_boot/rk3588_spl_loader_v1.08.111.bin
  LOADER_SHA256=a4765bccd2496796e61f643f3e957f9dc59353f39c3faa7595e4379ac08480de

  GIT_URL=https://github.com/rockchip-linux/rkdeveloptool.git
  GIT_REF=HEAD # latest is greatest
  #GIT_REF=304f073 # known good

  ROOT=/workspace/alpine.build-rkdev
  PREFIX=/opt/rockchip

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
      bash gcc automake autoconf libusb-dev make gawk zlib zlib-dev musl-dev g++

#- fetch sources
  git clone "$GIT_URL"  "$ROOT"/src/rkdevelop
  mkdir -p "$ROOT$PREFIX"/share
  wget -q -O "$ROOT$PREFIX/share/${LOADER_URL##*/}" "$LOADER_URL"
  echo "$LOADER_SHA256  $ROOT$PREFIX/share/${LOADER_URL##*/}" | sha256sum -c -

#- build rkdevelop
chroot "$ROOT" /bin/sh -eu <<EOchroot
  PS4='> ${0##*/}:build rkdevelop: '
  umask 022
  set -x

  cd /src/rkdevelop
  ./autogen.sh
  ./configure --prefix="$PREFIX"
  make
  make install
  strip -g "$PREFIX/bin/rkdeveloptool"
EOchroot

mkdir -p  /src/"${1%/*}"
: > /src/"$1"
[ -z "$OWNER" ] || \
  chown "$OWNER${GROUP:+:$GROUP}" /src/"$1" /src/"${1%/*}"

chroot "$ROOT" tar cf - "$PREFIX" | zstd > /src/"$1"
