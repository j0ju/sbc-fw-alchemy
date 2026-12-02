#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# installs bmcli into /target
#  * code is taken from BMCLI_SRC, default: $SRC/bmcli, which in "meta: onestep"
#    images is images/<image>.Dockerfile.d/bmcli/ (copied with the seed dir)
#  * the service is installed, but only enabled with BMCLI_ENABLE=yes, as long
#    as bmcd is part of the image they must not run both
set -eu
umask 022
PS4='> ${0##*/}: '
#set -x

BMCLI_SRC="${BMCLI_SRC:-${SRC:-/nonexistent}/bmcli}"
if [ ! -f "$BMCLI_SRC/bin/bmcli" ]; then
  echo "E: ${0##*/}: no bmcli sources in '$BMCLI_SRC' (set BMCLI_SRC, image needs 'meta: onestep')" >&2
  exit 1
fi

mkdir -p /target/tmp/cache/apk /target/tmp/cache/etckeeper

# lua and libgpiod v2 tools (gpioset/gpioget --as-is)
chroot /target apk add lua5.4 libgpiod
chroot /target sh -c 'command -v gpioset > /dev/null' || \
  chroot /target apk add libgpiod-tools

# bmc-kexec: reboot without SoC reset, keeps the node power state
chroot /target apk add kexec-tools dtc u-boot-tools

# code: /usr/bin/bmcli finds its modules in /usr/bin/../lib/bmcli
install -D -m 0755 "$BMCLI_SRC/bin/bmcli" /target/usr/bin/bmcli
install -D -m 0755 "$BMCLI_SRC/bin/bmc-kexec" /target/usr/bin/bmc-kexec
mkdir -p /target/usr/lib/bmcli/hal
for f in "$BMCLI_SRC"/lib/bmcli/*.lua; do
  install -m 0644 "$f" /target/usr/lib/bmcli/
done
for f in "$BMCLI_SRC"/lib/bmcli/hal/linux.lua "$BMCLI_SRC"/lib/bmcli/hal/dryrun.lua; do
  install -m 0644 "$f" /target/usr/lib/bmcli/hal/
done

# service and its config
install -D -m 0755 "$BMCLI_SRC/etc/init.d/bmcli" /target/etc/init.d/bmcli
install -D -m 0644 "$BMCLI_SRC/etc/conf.d/bmcli" /target/etc/conf.d/bmcli
mkdir -p /target/var/lib/bmcli /target/etc/bmcli

if [ "${BMCLI_ENABLE:-no}" = yes ]; then
  chroot /target rc-update add bmcli boot
fi

! chroot /target which etckeeper 2> /dev/null 1>&2 || \
  chroot /target etckeeper commit -m "${0##*/} finish"
