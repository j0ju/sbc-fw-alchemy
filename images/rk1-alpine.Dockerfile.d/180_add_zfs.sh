#!/bin/sh

PS4='> ${0##*/}: '
#set -x

mkdir -p /target/tmp/cache/apk /target/tmp/cache/etckeeper /target/tmp/cache/vim

chroot-apk /target \
  add \
    zfs zfs-bash-completion zfs-openrc
# EO chroot-apk /target add

rm -f /target/etc/.git/HEAD.lock
