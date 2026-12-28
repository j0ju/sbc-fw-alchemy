#!/bin/sh -eu
# (C) 2025 Joerg Jungermann, GPLv2 see LICENSE

# * svxlink >= 26.05 supports libgpiod v2, so Alpine's libgpiod-dev does
#   (was a static libgpiod 1.6.3 build for 25.05)
# * FindGPIOD.cmake takes GPIOD_VERSION_MAJOR from pkg-config, without it
#   the v1/v2 switch in PttGpiod.cpp and SquelchGpiod.cpp breaks

PKGS="
  libgpiod-dev
  pkgconf
"
chroot-apk /target add $PKGS
