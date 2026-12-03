#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# packages for bmcli and bmc-kexec, the files follow in 350_bmcli_add_files.sh
set -eu
umask 022
PS4='> ${0##*/}: '
#set -x

mkdir -p /target/tmp/cache/apk /target/tmp/cache/etckeeper

# lua and libgpiod v2 tools (gpioset/gpioget --as-is)
chroot-apk /target add lua5.4 libgpiod
chroot /target sh -c 'command -v gpioset > /dev/null' || \
  chroot-apk /target add libgpiod-tools

# bmc-kexec: reboot without SoC reset, keeps the node power state
chroot-apk /target add kexec-tools dtc u-boot-tools

find /target/etc -name "*.apk-*" -delete
