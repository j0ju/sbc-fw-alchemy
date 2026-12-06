#!/bin/sh
# LICENSE: GPL v2, see LICENSE
# (C) 2026 Joerg Jungermann
#
# PoC: boot an RK1 node from the BMC via maskrom (rkdeveloptool db) into a
# boot loader in RAM (output/turingpi2-alpine.RK1.usbboot-loader.bin:
# U-Boot with a boot menu, iPXE, GRUB) and drive it over the node's
# console. Runs on the BMC (busybox sh, libgpiod v2, bmcli, rkdeveloptool).
# See ../BMC-USBBoot-Options-PoC.md.
#
#   bmc-usbboot-poc.sh run NODE LOADER ENTRY [STEP...]
#     node off, USB to the BMC, boot pin, node on, rkdeveloptool db LOADER,
#     boot pin off; when U-Boot's boot menu shows, picks ENTRY (0 bootflow
#     scan, 1 iPXE, 2 GRUB, 3 U-Boot shell, - = no key: the default after
#     its timeout), then the STEPs on the console:
#       wait:REGEX[:SECONDS]   wait for REGEX (grep -E) in the console log
#       key:STRING             send STRING as it is (printf %b: \033[B, \r)
#       sleep:SECONDS
#       anything else          a command line: sent with CR, then
#                              STEP_SLEEP seconds (default 4)
#     at the end: node off, boot pin off. Times and the console go to
#     /tmp/usbboot-poc.nodeN.{log,console}.
#   bmc-usbboot-poc.sh off NODE    node off, boot pin off
#
# Power: only the node given on the command line (node_power refuses any
# other). Do not give it the node you are logged in on.
#
# bmcli is not changed by this PoC. Where it would go, see "bmcli" in the
# write-up (node boot loader NODE [uboot|ipxe|grub], BMCLI_RK1_LOADER).
set -eu

LOG=/tmp/usbboot-poc
STEP_SLEEP="${STEP_SLEEP:-4}"
NODE=""

say() { echo "I: $(cut -d' ' -f1 /proc/uptime) $*" | tee -a "$LOG.node$NODE.log" 1>&2; }
die() { echo "E: $*" 1>&2; exit 1; }
gpio_set() { gpioset --strict -t0 "$@"; }

node_power() {	# on|off NODE: only the node of this run
  [ -n "$NODE" ] && [ "$2" = "$NODE" ] || die "node_power $1 $2: not the node of this run ($NODE)"
  bmcli node power "$1" "$2"
}

wait_for() {	# REGEX SECONDS: in the console log
  local re=$1 t=0 max=$(( $2 * 10 ))
  until tr -d '\r' < "$CON" | grep -a -q -E "$re"; do
    t=$((t+1)); [ $t -le $max ] || { say "timeout waiting for '$re'"; return 1; }
    sleep 0.1
  done
  say "seen '$re'"
}

off() {
  node_power off "$NODE"
  gpio_set "node$NODE-rpiboot=0"
}

run() {	# NODE LOADER ENTRY STEP...
  local n=$1 loader=$2 entry=$3 tty=/dev/ttyS$1 pid t s i
  shift 3
  CON=$LOG.node$n.console
  [ -f "$loader" ] || die "no loader '$loader'"
  ! fuser $tty > /dev/null 2>&1 || die "$tty is in use (picocom?)"
  : > "$LOG.node$n.log"; : > "$CON"
  node_power off $n
  sleep 1
  bmcli node usb route bmc $n
  gpio_set node$n-rpiboot=1
  stty -F $tty 115200 raw -echo
  cat $tty > "$CON" &
  pid=$!
  trap "kill $pid 2> /dev/null; node_power off $n; gpio_set node$n-rpiboot=0" EXIT
  say "power on"
  node_power on $n
  t=0
  until lsusb | grep -q " 2207:350b"; do
    t=$((t+1)); [ $t -le 100 ] || die "no maskrom device"
    sleep 0.1
  done
  say "maskrom device"
  rkdeveloptool db "$loader"
  say "db done"
  gpio_set node$n-rpiboot=0
  wait_for "U-Boot 20[0-9][0-9]" 20 || true
  wait_for "RK1 usbboot loader" 30
  if [ "$entry" != - ]; then
    wait_for "U-Boot Boot Menu" 15
    sleep 0.5
    i=0; while [ $i -lt "$entry" ]; do printf '\033[B' > $tty; sleep 0.2; i=$((i+1)); done
    printf '\r' > $tty
    say "menu entry $entry"
  fi
  for s in "$@"; do
    case "$s" in
      wait:*) s=${s#wait:}
              case "$s" in *:[0-9]*) wait_for "${s%:*}" "${s##*:}" || true ;; *) wait_for "$s" 30 || true ;; esac ;;
      key:*)  printf '%b' "${s#key:}" > $tty ;;
      sleep:*) sleep "${s#sleep:}" ;;
      *)      say "> $s"; printf '%s\r' "$s" > $tty; sleep "$STEP_SLEEP" ;;
    esac
  done
  sleep 2
  say "done"
}

case "${1:-}" in
  run|off)
    case "${2:-}" in [1-4]) NODE=$2 ;; *) die "$1: NODE 1..4 expected" ;; esac
    readonly NODE ;;
esac
case "${1:-}" in
  run) shift 2; run "$NODE" "$@" ;;
  off) off ;;
  *)   sed -n '/^#   /,/^#$/p' "$0"; exit 1 ;;
esac

# vim: ts=2 sw=2 et ft=sh
