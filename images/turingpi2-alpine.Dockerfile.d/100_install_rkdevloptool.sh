#!/bin/sh
# (C) 2025 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

#- install rkdeveloptool into /target
  tar xf /turingpi2-alpine-rkdevelop.tar.zst -C /target
  ln -s ../../../opt/rockchip/bin/rkdeveloptool /target/usr/local/bin

#- no log files: rkdeveloptool logs every run (at least "failed to stat
#  config.ini") to <dir of its binary>/log/logYYYY-MM-DD.txt, found by
#  /proc/self/exe, so into the overlay; it has no option against it. A log
#  dir that does not open as a directory turns its log off (CRKLog: empty
#  path), so: a link to /dev/null (opendir fails, its mkdir too)
  rm -rf /target/opt/rockchip/bin/log
  ln -s /dev/null /target/opt/rockchip/bin/log
