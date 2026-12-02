#!/bin/sh
# (C) 2025,2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu

PS4='> ${0##*/}: '
#set -x

# re-init some directories in rootfs
( cd /target/

rm -f /target/etc/bird.conf
chmod 0750 /target/etc/bird
chmod 0640 /target/etc/bird/*
chroot /target chown -R bird: /etc/bird
)

! chroot /target which etckeeper > /dev/null 2>&1 || \
  chroot /target etckeeper commit -m "${0##*/} finish"
