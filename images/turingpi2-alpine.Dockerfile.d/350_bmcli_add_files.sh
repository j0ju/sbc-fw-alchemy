#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# installs bmcli into /target, packages come from 150_bmcli_install_pkgs.sh
#  * code is taken from BMCLI_SRC, default: this snippet's .d dir, a symlink
#    to bmcli/ next to it (singlestep mode copies only snippets and their .d)
#  * the bmc service (default runlevel) is enabled unless BMC_ENABLE=no; it
#    does nothing while bmcd is running or enabled, both must not run
#  * kexec-load (default runlevel, from recipes/alpine/SBC+kexec) is enabled
#    unless KEXEC_ENABLE=no: reboots keep the node power
set -eu
umask 022
PS4='> ${0##*/}: '
#set -x

BMCLI_SRC="${BMCLI_SRC:-$0.d}"
if [ ! -f "$BMCLI_SRC/bin/bmcli" ]; then
  echo "E: ${0##*/}: no bmcli sources in '$BMCLI_SRC' (set BMCLI_SRC or provide ${0##*/}.d in the image)" >&2
  exit 1
fi

# code: /usr/bin/bmcli finds its modules in /usr/bin/../lib/bmcli
install -D -m 0755 "$BMCLI_SRC/bin/bmcli" /target/usr/bin/bmcli
mkdir -p /target/usr/lib/bmcli/hal
for f in "$BMCLI_SRC"/lib/bmcli/*.lua; do
  install -m 0644 "$f" /target/usr/lib/bmcli/
done
for f in "$BMCLI_SRC"/lib/bmcli/hal/linux.lua "$BMCLI_SRC"/lib/bmcli/hal/dryrun.lua; do
  install -m 0644 "$f" /target/usr/lib/bmcli/hal/
done

# service and its config
# bmc: detect and sync the board on start (BMC_MODE=sync), or restore/save
install -D -m 0755 "$BMCLI_SRC/etc/init.d/bmc" /target/etc/init.d/bmc
install -D -m 0644 "$BMCLI_SRC/etc/conf.d/bmc" /target/etc/conf.d/bmc
mkdir -p /target/var/lib/bmcli /target/etc/bmcli

# kexec reboot keeping the node power: the Turing Pi 2 hooks for the generic
# kexec-load and kexec services of recipes/alpine/SBC+kexec (enable them
# there or in the image: kexec-load default, kexec shutdown). Platform level,
# so after SBC+kexec/230_kexec_add_files.sh, which installs the generic ones
install -D -m 0644 "$BMCLI_SRC/etc/conf.d/kexec-load" /target/etc/conf.d/kexec-load
install -D -m 0644 "$BMCLI_SRC/etc/conf.d/kexec" /target/etc/conf.d/kexec

if [ "${BMC_ENABLE:-yes}" = yes ]; then
  chroot /target rc-update add bmc default
fi
if [ "${KEXEC_ENABLE:-yes}" = yes ] && [ -x /target/etc/init.d/kexec-load ]; then
  chroot /target rc-update add kexec-load default
fi

! chroot /target which etckeeper 2> /dev/null 1>&2 || \
  chroot /target etckeeper commit -m "${0##*/} finish"
