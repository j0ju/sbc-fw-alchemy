#!/bin/sh -eu
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022
#set -x
PS4="> ${0##*/}: "

# packages of the MMDVM suite (master of g4klx), beyond those of recipe
# alpine/dev: MMDVMHost, DMRGateway, FMGateway and YSFClients include
# <nlohmann/json.hpp> (header only) and link libmosquitto (MQTT)
PKGS="
  nlohmann-json
  mosquitto-dev
  mosquitto-libs
"

chroot-apk /target add $PKGS
