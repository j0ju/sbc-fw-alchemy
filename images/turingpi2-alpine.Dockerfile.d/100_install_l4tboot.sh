#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

#- install l4tboot into /target
  tar xf /turingpi2-alpine-l4tboot.tar.zst -C /target
  ln -s ../../../opt/l4tboot/bin/l4tboot /target/usr/local/bin
