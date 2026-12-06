#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# packages for bmcli and the kexec hooks, the files follow in 350_bmcli_add_files.sh
set -eu
umask 022
PS4='> ${0##*/}: '
#set -x

mkdir -p /target/tmp/cache/apk /target/tmp/cache/etckeeper

# lua and libgpiod v2 tools (gpioset/gpioget --as-is); lua5.4-posix: syslog
# over /dev/log, the board lock, the API server's sockets; lua5.4-cjson: the
# API's JSON
chroot-apk /target add lua5.4 lua5.4-posix lua5.4-cjson libgpiod
chroot /target sh -c 'command -v gpioset > /dev/null' || \
  chroot-apk /target add libgpiod-tools

# kexec hooks in /etc/conf.d/kexec-load (dtc, fdtget, fdtput, dumpimage);
# kexec-tools come with recipes/alpine/SBC+kexec
chroot-apk /target add dtc u-boot-tools

find /target/etc -name "*.apk-*" -delete
