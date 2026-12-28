#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# installs bmcli into /target, packages come from 150_bmcli_install_pkgs.sh
#  * code and executables go to /opt/bmcli, user callables (bmcli, Node)
#    are symlinked into /usr/local/bin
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

# code below /opt/bmcli: /opt/bmcli/bin/bmcli finds its modules in
# /opt/bmcli/bin/../lib/bmcli (through the symlinks below by readlink -f)
BMCLI_PREFIX=/opt/bmcli
install -D -m 0755 "$BMCLI_SRC/bin/bmcli" "/target$BMCLI_PREFIX/bin/bmcli"
# multicall: Node is "bmcli node"
ln -sfn bmcli "/target$BMCLI_PREFIX/bin/Node"
mkdir -p "/target$BMCLI_PREFIX/lib/bmcli/hal" "/target$BMCLI_PREFIX/lib/bmcli/board"
for f in "$BMCLI_SRC"/lib/bmcli/*.lua; do
  install -m 0644 "$f" "/target$BMCLI_PREFIX/lib/bmcli/"
done
# the board revisions (board.lua loads them)
for f in "$BMCLI_SRC"/lib/bmcli/board/*.lua; do
  install -m 0644 "$f" "/target$BMCLI_PREFIX/lib/bmcli/board/"
done
for f in "$BMCLI_SRC"/lib/bmcli/hal/linux.lua "$BMCLI_SRC"/lib/bmcli/hal/dryrun.lua; do
  install -m 0644 "$f" "/target$BMCLI_PREFIX/lib/bmcli/hal/"
done
# the web GUI, static files served by the API server below /gui/
# (api_www=, default /opt/bmcli/www); /docs/ next to it comes from 150
mkdir -p "/target$BMCLI_PREFIX/www/gui"
for f in "$BMCLI_SRC"/www/gui/*; do
  install -m 0644 "$f" "/target$BMCLI_PREFIX/www/gui/"
done
# user callables in PATH: relative symlinks in /usr/local/bin
mkdir -p /target/usr/local/bin
for f in bmcli Node; do
  ln -sfn "../../..$BMCLI_PREFIX/bin/$f" "/target/usr/local/bin/$f"
done
# the layout before /opt/bmcli (an image built over an older target)
rm -f /target/usr/bin/bmcli /target/usr/bin/Node
! [ -d /target/usr/lib/bmcli ] || rm -r /target/usr/lib/bmcli
# bash completion of both, read by bash-completion at shell start
install -D -m 0644 "$BMCLI_SRC/etc/bash_completion.d/turingpi2-bmcli.bash" \
  /target/etc/bash_completion.d/turingpi2-bmcli.bash

# service and its config
# bmc: detect and sync the board on start (BMC_MODE=sync), or restore/save
install -D -m 0755 "$BMCLI_SRC/etc/init.d/bmc" /target/etc/init.d/bmc
install -D -m 0644 "$BMCLI_SRC/etc/conf.d/bmc" /target/etc/conf.d/bmc
mkdir -p /target/var/lib/bmcli /target/etc/bmcli
# BootToRam (recipe alpine/SBC+openrc-init+overlay): bmc stopped before the
# switch to RAM, its state taken along, not started in RAM
install -D -m 0644 "$BMCLI_SRC/etc/conf.d/BootToRam" /target/etc/conf.d/BootToRam
# config: hal and board, all commented out (linux, detected)
install -m 0644 "$BMCLI_SRC/etc/bmcli/bmcli.conf" /target/etc/bmcli/bmcli.conf
# HTTPS: hitch in front of the API, run by the bmc service (BMC_TLS=yes);
# the certificate is made at the first start (no key in the image)
install -m 0644 "$BMCLI_SRC/etc/bmcli/hitch.conf" /target/etc/bmcli/hitch.conf
# the API's logins: its PAM service (the helper comes from
# 150_bmcli_install_pkgs.sh); static tokens are added by hand
install -D -m 0644 "$BMCLI_SRC/etc/pam.d/bmcli-api" /target/etc/pam.d/bmcli-api

# kexec reboot keeping the node power: the Turing Pi 2 hook for the generic
# kexec-load and kexec services of recipes/alpine/SBC+kexec (enable them
# there or in the image: kexec-load default, kexec shutdown). Platform level,
# so after SBC+kexec/230_kexec_add_files.sh, which installs the generic ones
install -D -m 0644 "$BMCLI_SRC/etc/conf.d/kexec-load" /target/etc/conf.d/kexec-load

# mdev hook: the storage of a node in msd (bmcli node msd start N) as
# /dev/nodeN/mmcblk0*; its rule goes before the $MODALIAS rule of
# /etc/mdev.conf (mdev-conf), the first match wins
install -D -m 0755 "$BMCLI_SRC/etc/mdev.d/node-storage" /target/etc/mdev.d/node-storage
MDEV_RULE='sd[a-z][0-9]*    root:disk 660 */etc/mdev.d/node-storage'
if ! grep -qF "$MDEV_RULE" /target/etc/mdev.conf; then
  if grep -q '^\$MODALIAS' /target/etc/mdev.conf; then
    awk -v r="$MDEV_RULE" '/^\$MODALIAS/ && !done { print r; done = 1 } { print }' \
      /target/etc/mdev.conf > /target/etc/mdev.conf.new
    cat /target/etc/mdev.conf.new > /target/etc/mdev.conf
    rm -f /target/etc/mdev.conf.new
  else
    echo "$MDEV_RULE" >> /target/etc/mdev.conf
  fi
fi

if [ "${BMC_ENABLE:-yes}" = yes ]; then
  chroot /target rc-update add bmc default
fi
if [ "${KEXEC_ENABLE:-yes}" = yes ] && [ -x /target/etc/init.d/kexec-load ]; then
  chroot /target rc-update add kexec-load default
fi

# init files added: their rc<service> links in /usr/local/sbin (recipe
# alpine/SBC+openrc-init+overlay, if the image uses it)
! [ -x /target/usr/local/sbin/update-rc ] || \
  chroot /target /usr/local/sbin/update-rc 1> /dev/null

! chroot /target which etckeeper 2> /dev/null 1>&2 || \
  chroot /target etckeeper commit -m "${0##*/} finish"
