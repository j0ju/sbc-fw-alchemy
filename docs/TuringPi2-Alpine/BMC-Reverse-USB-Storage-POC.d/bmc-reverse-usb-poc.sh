#!/bin/sh
# LICENSE: GPL v2, see LICENSE
# (C) 2026 Joerg Jungermann
#
# PoC: the Turing Pi 2 BMC (T113, USB0 musb) as USB mass storage device,
# a node as USB host (eg. RK1 U-Boot with "usb" in boot_targets).
# Runs on the BMC (busybox sh, libgpiod v2, bmcli for power/routing).
# See ../BMC-Reverse-USB-Storage-POC.md for the results: on v2.4 the node
# bus does not reach the musb, the node never sees the gadget.
#
#   bmc-reverse-usb-poc.sh status
#   bmc-reverse-usb-poc.sh probe NODE        node in maskrom (device), musb as
#                                            host, EHCI1 unbound: where does
#                                            the node enumerate? (wiring test)
#   bmc-reverse-usb-poc.sh gadget-on FILE    mass storage gadget g2 on the musb
#   bmc-reverse-usb-poc.sh gadget-off        g2 off, the ACM gadget g1 back
#   bmc-reverse-usb-poc.sh boot NODE FILE [SECONDS] [bmc|usb-a]
#                                            node as host (usbotg-dev 0), routed
#                                            to the BMC (or the USB-A port),
#                                            gadget on, node power on, its
#                                            console logged; afterwards all
#                                            restored, node off
#   bmc-reverse-usb-poc.sh uboot NODE FILE CMD...
#                                            as boot, but stops the node's
#                                            U-Boot and runs CMDs there (eg.
#                                            "usb start" "usb tree")
#   bmc-reverse-usb-poc.sh restore           EHCI1/OHCI1 bound, musb peripheral,
#                                            g1 bound, route to the BMC
#
# Power: the script switches only the node given on its command line
# (node_power refuses any other). Do not give it the node you are logged in
# on.
#
# bmcli is not changed by this PoC. Where it would go (if a board revision
# wires the musb to the node bus), see "bmcli" in the write-up:
#   board/v2_4.lua, v2_5.lua  usb.bmc_device = false (v2.4, v2.5: not wired),
#                             or { udc = "musb-hdrc.2.auto", ... }
#   hal/linux.lua             configfs gadget (mass_storage LUN), host
#                             controller bind/unbind, musb mode
#   ops.lua                   route_bmc_lines(n, role): role host = usbotg-dev 0
#   cli.lua                   "node usb route bmc-device NODES FILE"
set -eu

UDC=musb-hdrc.2.auto
MUSB=/sys/bus/platform/devices/$UDC
GADGETS=/sys/kernel/config/usb_gadget
G2=$GADGETS/g2
EHCI=4200000.usb
OHCI=4200400.usb
USB_SWITCH="-c gpiochip0 197"   # PG5: 1 = node bus to the BMC (EHCI1), 0 = USB-A port
LOG=/tmp/reverse-usb-poc
NODE=""                         # the node of this run, set once below

say() { echo "I: $*" 1>&2; }
die() { echo "E: $*" 1>&2; exit 1; }

# libgpiod v2: never gpioget without --as-is, it turns outputs into inputs
# (it did, on the routing lines PG0..PG5, in the PoC)
gpio_set() { gpioset --strict -t0 "$@"; }
gpio_get() { gpioget --as-is --numeric "$@"; }

node_power() {	# on|off NODE: only the node of this run
  [ -n "$NODE" ] && [ "$2" = "$NODE" ] || die "node_power $1 $2: not the node of this run ($NODE)"
  bmcli node power "$1" "$2"
}

hc() {	# bind|unbind the BMC's node bus host controllers (EHCI1, OHCI1)
  local d drv dev
  for d in ehci-platform:$EHCI ohci-platform:$OHCI; do
    drv=${d%%:*}; dev=${d#*:}
    case "$1" in
      bind)   [ -e /sys/bus/platform/devices/$dev/driver ] || echo $dev > /sys/bus/platform/drivers/$drv/bind ;;
      unbind) [ ! -e /sys/bus/platform/devices/$dev/driver ] || echo $dev > /sys/bus/platform/drivers/$drv/unbind ;;
    esac
  done
}

musb_mode() { echo "$1" > $MUSB/mode; sleep 1; say "musb: $(cat $MUSB/mode)"; }

status() {
  local m r
  echo "musb mode:   $(cat $MUSB/mode)"
  echo "udc state:   $(cat /sys/class/udc/$UDC/state) speed $(cat /sys/class/udc/$UDC/current_speed) function $(cat /sys/class/udc/$UDC/function 2>/dev/null)"
  grep -E "DevCtl" /sys/kernel/debug/usb/$UDC/regdump 2>/dev/null || true
  echo "ehci1:       $( [ -e /sys/bus/platform/devices/$EHCI/driver ] && echo bound || echo unbound)"
  echo "usb switch:  $(gpio_get $USB_SWITCH) (1 = BMC)"
  for m in 1 2 3 4; do echo "node$m:       usbotg-dev $(gpio_get node$m-usbotg-dev) rpiboot $(gpio_get node$m-rpiboot)"; done
  for r in /sys/class/regulator/*; do
    case "$(cat $r/name)" in usb*) echo "regulator:   $(cat $r/name) $(cat $r/state)";; esac
  done
  lsusb 2>/dev/null | grep -v " 1d6b:" || true
}

gadget_on() {
  [ -f "${1:-}" ] || [ -b "${1:-}" ] || die "gadget-on: no file or block device '${1:-}'"
  mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
  # g1 (ACM console of the "otg" service) holds the UDC: unbind it
  [ ! -e $GADGETS/g1/UDC ] || echo "" > $GADGETS/g1/UDC 2>/dev/null || true
  if ! [ -d $G2 ]; then
    mkdir -p $G2/strings/0x409 $G2/functions/mass_storage.0 $G2/configs/c.1/strings/0x409
    echo 0x1d6b > $G2/idVendor          # Linux Foundation
    echo 0x0104 > $G2/idProduct         # Multifunction Composite Gadget
    echo 0x0200 > $G2/bcdUSB
    echo "Turing Pi 2 BMC"      > $G2/strings/0x409/manufacturer
    echo "BMC reverse storage"  > $G2/strings/0x409/product
    cat /proc/sys/kernel/hostname > $G2/strings/0x409/serialnumber
    echo "mass storage"         > $G2/configs/c.1/strings/0x409/configuration
    echo 250 > $G2/configs/c.1/MaxPower
    echo 1 > $G2/functions/mass_storage.0/lun.0/removable
    ln -s $G2/functions/mass_storage.0 $G2/configs/c.1/
  fi
  echo 1    > $G2/functions/mass_storage.0/lun.0/ro
  echo "$1" > $G2/functions/mass_storage.0/lun.0/file
  musb_mode peripheral
  echo $UDC > $G2/UDC
  say "g2 bound to $UDC, LUN 0 = $1 (ro)"
}

gadget_off() {
  if [ -d $G2 ]; then
    echo "" > $G2/UDC 2>/dev/null || true
    echo "" > $G2/functions/mass_storage.0/lun.0/file 2>/dev/null || true
    rm -f $G2/configs/c.1/mass_storage.0
    rmdir $G2/configs/c.1/strings/0x409 $G2/configs/c.1 $G2/functions/mass_storage.0 $G2/strings/0x409 $G2
  fi
  [ ! -e $GADGETS/g1/UDC ] || [ -n "$(cat $GADGETS/g1/UDC)" ] || echo $UDC > $GADGETS/g1/UDC || true
  say "g2 removed, g1 on $(cat $GADGETS/g1/UDC 2>/dev/null)"
}

restore() {	# no power changes
  local m
  gadget_off
  musb_mode peripheral
  hc bind
  for m in 1 2 3 4; do gpio_set node$m-usbotg-dev=1; done
  gpio_set $USB_SWITCH=1
}

console_log() {	# NODE SECONDS: v2.4 node N console = /dev/ttySN, prints the pid
  local tty=/dev/ttyS$1
  ! fuser $tty > /dev/null 2>&1 || die "$tty is in use (picocom?), not logging"
  stty -F $tty 115200 raw -echo
  timeout "$2" cat $tty > $LOG.node$1.console &
  echo $!
}

probe() {	# wiring test: node N in maskrom = USB device, musb as host
  local n=$1
  bmcli node usb route bmc $n
  hc unbind
  musb_mode host
  gpio_set node$n-rpiboot=1
  node_power on $n
  sleep 5
  echo "--- musb as host, EHCI1 unbound, node$n in maskrom:"; status
  musb_mode peripheral
  hc bind; sleep 3
  echo "--- EHCI1 bound again:"; lsusb | grep -v " 1d6b:" || echo "(nothing)"
  gpio_set $USB_SWITCH=0
  musb_mode host; sleep 4
  echo "--- route to the USB-A port, musb as host:"; status
  musb_mode peripheral
  node_power off $n
  gpio_set node$n-rpiboot=0
  restore
}

prepare_host() {	# NODE FILE [bmc|usb-a]: node off, as USB host, gadget on
  local n=$1 f=$2 to=${3:-bmc}
  node_power off $n
  bmcli node usb route bmc $n
  hc unbind                         # no second host on the node bus
  gpio_set node$n-rpiboot=0 node$n-usbotg-dev=0  # node as USB host
  [ "$to" = bmc ] || gpio_set $USB_SWITCH=0
  gadget_on "$f"
}

boot() {	# NODE FILE [SECONDS] [bmc|usb-a]
  local n=$1 f=$2 secs=${3:-60} to=${4:-bmc} pid t st
  prepare_host $n "$f" $to
  pid=$(console_log $n $secs)
  node_power on $n
  t=0
  while [ $t -lt $secs ] && kill -0 $pid 2>/dev/null; do
    st=$(cat /sys/class/udc/$UDC/state)
    [ "$st" = "not attached" ] || say "t=${t}s udc: $st $(cat /sys/class/udc/$UDC/current_speed)"
    sleep 2; t=$((t+2))
  done
  echo "--- after ${secs}s:"; status
  node_power off $n
  restore
  echo "--- node$n console ($LOG.node$n.console):"
  tr -d '\r' < $LOG.node$n.console | cat -v | grep -a -i -E "U-Boot|usb|scanning|storage|boot|device|error|fail" | head -60
}

uboot() {	# NODE FILE CMDS...: like boot, but stops the node's U-Boot
  # autoboot and runs CMDS (one per argument) on its console
  local n=$1 f=$2 tty=/dev/ttyS$1 pid t c
  shift 2
  prepare_host $n "$f" bmc
  pid=$(console_log $n $((25 + 8 * $#)))
  node_power on $n
  t=0	# "Hit any key to stop autoboot": keep pressing a key
  until grep -a -q "=> " $LOG.node$n.console 2>/dev/null || [ $t -gt 150 ]; do
    printf ' ' > $tty; sleep 0.1; t=$((t+1))
  done
  printf '\003\r' > $tty; sleep 1
  for c in "$@"; do
    printf '%s\r' "$c" > $tty; sleep 7
    say "after '$c': udc $(cat /sys/class/udc/$UDC/state)"
  done
  wait $pid 2>/dev/null || true
  echo "--- after the commands:"; status
  node_power off $n
  restore
  echo "--- node$n console ($LOG.node$n.console):"
  tr -d '\r' < $LOG.node$n.console | sed -n '/=> /,$p' | cat -v
}

case "${1:-status}" in
  probe|boot|uboot)
    case "${2:-}" in [1-4]) NODE=$2 ;; *) die "$1: NODE 1..4 expected" ;; esac
    readonly NODE ;;
esac
case "${1:-status}" in
  status)     status ;;
  probe)      probe "$NODE" ;;
  gadget-on)  gadget_on "${2:?FILE}" ;;
  gadget-off) gadget_off ;;
  boot)       boot "$NODE" "${3:?FILE}" "${4:-60}" "${5:-bmc}" ;;
  uboot)      shift 2; uboot "$NODE" "$@" ;;
  restore)    restore ;;
  *)          sed -n '/^#   /p' "$0"; exit 1 ;;
esac

# vim: ts=2 sw=2 et ft=sh
