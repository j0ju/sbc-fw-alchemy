#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
#
# Runs ON THE TURINGPI2 BMC.
# Maskrom-boots a node with a U-Boot ums loader, waits for the exported disk,
# sets it read-only on the BMC and optionally runs read benchmarks.
#
# usage: bmc-ums-run.sh <node 1-4> <loader.bin> [bench|nobench] [restore]
#   bench    run dd read benchmarks (default: nobench)
#   restore  afterwards power off, switch USB back to device mode and boot normally
#
# Shut down the OS on the node cleanly before running this.
# Run it detached for long benchmarks, SSH sessions to the BMC may drop:
#   nohup sh bmc-ums-run.sh 1 loader.bin bench restore > run.log 2>&1 < /dev/null &
#
# see docs/TuringPi2-Alpine/RK1-Storage-Gadget-PoC.md
set -eu

NODE="${1:?node}"
LOADER="${2:?loader}"
BENCH="${3:-nobench}"
RESTORE="${4:-}"

export TPI_PORT="${TPI_PORT:-8443}"
D=/dev/sda

up() { cut -d" " -f1 /proc/uptime; }
dt() { awk "BEGIN { printf \"%.2f\", $2 - $1 }"; }

tpi power off -n "$NODE" > /dev/null
sleep 3
# a previous gadget run of this node disappears with the power off
for i in $(seq 1 25); do [ -b "$D" ] || break; sleep 0.2; done
if [ -b "$D" ]; then
  echo "E: $D still exists, detach other USB storage first" >&2
  exit 1
fi
tpi usb flash -n "$NODE" --bmc > /dev/null

t0=$(up)
tpi power on -n "$NODE" > /dev/null
for i in $(seq 1 50); do rkdeveloptool ld 2> /dev/null | grep -q Maskrom && break; sleep 0.2; done
t1=$(up)
rkdeveloptool db "$LOADER" > /dev/null 2>&1 || { echo "E: rkdeveloptool db failed" >&2; exit 1; }
t2=$(up)
for i in $(seq 1 300); do [ -b "$D" ] && break; sleep 0.2; done
t3=$(up)
[ -b "$D" ] || { echo "E: no USB disk appeared" >&2; exit 1; }

echo "power-on->maskrom: $(dt "$t0" "$t1")s  db: $(dt "$t1" "$t2")s  db->disk: $(dt "$t2" "$t3")s  total: $(dt "$t0" "$t3")s"
sleep 1
blockdev --setro "$D"
echo "disk: $D model=$(cat /sys/block/sda/device/model) size=$(( $(cat /sys/block/sda/size) / 2097152 ))GiB ro=$(cat /sys/block/sda/ro)"

if [ "$BENCH" = bench ]; then
  echo "--- read 1GiB @0, bs=1M";        dd if=$D of=/dev/null bs=1M count=1024 iflag=direct 2>&1 | tail -1
  echo "--- read 1GiB @16GiB, bs=1M";    dd if=$D of=/dev/null bs=1M count=1024 skip=16384 iflag=direct 2>&1 | tail -1
  echo "--- read 512MiB @24GiB, bs=64k"; dd if=$D of=/dev/null bs=64k count=8192 skip=393216 iflag=direct 2>&1 | tail -1
fi

if [ "$RESTORE" = restore ]; then
  tpi power off -n "$NODE" > /dev/null
  sleep 3
  tpi usb device -n "$NODE" --bmc > /dev/null
  tpi power on -n "$NODE" > /dev/null
  echo "node $NODE restored to normal boot"
fi
echo DONE
