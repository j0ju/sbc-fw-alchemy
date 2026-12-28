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

# HTTPS for the API: hitch, the TLS proxy run by the bmc service (its own
# openrc service, hitch-openrc, not needed); openssl (certificate) comes
# with recipes/alpine/SBC-base
chroot-apk /target add hitch

# node flash: zstdcat for .zst images (zcat, xzcat, bzcat, lzcat are busybox;
# wipefs and blockdev of node erase come with util-linux, 110_add_packages.sh)
chroot-apk /target add zstd

# kexec hooks in /etc/conf.d/kexec-load (dtc, fdtget, fdtput, dumpimage);
# kexec-tools come with recipes/alpine/SBC+kexec
chroot-apk /target add dtc u-boot-tools

# the API's logins: PAM, through our checkpassword helper (src/), compiled
# here, its build packages removed again
BMCLI_SRC="${BMCLI_SRC:-$0.d}"
chroot-apk /target add linux-pam
chroot-apk /target add --virtual .bmcli-build gcc musl-dev linux-pam-dev
mkdir -p /target/opt/bmcli/libexec /target/tmp/bmcli-build
cp "$BMCLI_SRC/src/bmcli-checkpassword-pam.c" /target/tmp/bmcli-build/
chroot /target gcc -O2 -Wall -Wextra -Werror -o /opt/bmcli/libexec/bmcli-checkpassword-pam \
  /tmp/bmcli-build/bmcli-checkpassword-pam.c -lpam
chroot /target strip /opt/bmcli/libexec/bmcli-checkpassword-pam
rm -rf /target/tmp/bmcli-build
chroot-apk /target del .bmcli-build

# the docs below /docs/ of the API server (api_www=/opt/bmcli/www): the
# Markdown of docs/ rendered to HTML by src/render-docs.sh, lowdown removed
# again; the GUI next to it comes with 350_bmcli_add_files.sh
chroot-apk /target add --virtual .bmcli-docs lowdown
mkdir -p /target/tmp/bmcli-docs
cp "$BMCLI_SRC"/docs/*.md "$BMCLI_SRC/docs/docs.css" /target/tmp/bmcli-docs/
cp "$BMCLI_SRC/src/render-docs.sh" /target/tmp/bmcli-render-docs.sh
rm -rf /target/opt/bmcli/www/docs
chroot /target sh /tmp/bmcli-render-docs.sh /tmp/bmcli-docs /opt/bmcli/www/docs
rm -rf /target/tmp/bmcli-docs /target/tmp/bmcli-render-docs.sh
chroot-apk /target del .bmcli-docs

find /target/etc -name "*.apk-*" -delete
