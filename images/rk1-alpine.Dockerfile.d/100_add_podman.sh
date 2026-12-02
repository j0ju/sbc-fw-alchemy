#!/bin/sh
# (C) 2025 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

PS4='> ${0##*/}: '
#set -x

mkdir -p /target/tmp/cache/apk /target/tmp/cache/etckeeper /target/tmp/cache/vim

chroot-apk /target \
  add \
    podman \
      podman-openrc \
    podman-compose \
    podman-docker \
    podman-tui podman-bash-completion podman-compose-bash-completion \
# EO chroot-apk /target add

rm -f /target/etc/.git/HEAD.lock
