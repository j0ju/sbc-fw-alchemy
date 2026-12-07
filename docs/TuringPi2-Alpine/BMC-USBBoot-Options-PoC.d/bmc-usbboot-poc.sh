#!/bin/sh
# LICENSE: GPL v2, see LICENSE
# (C) 2026 Joerg Jungermann
#
# PoC: boot a node from the BMC via its USB boot mode into a boot loader in
# RAM (U-Boot with a boot menu, iPXE, GRUB) and drive it over the node's
# console: RK1 via maskrom (rkdeveloptool db
# output/turingpi2-alpine.RK1.usbboot-loader.bin), CM4 via rpiboot
# (output/turingpi2-alpine.CM4.usbboot-loader.bin, a bootfiles.bin: a tar
# with 2711/ is taken for rpiboot). Runs on the BMC (busybox sh, libgpiod v2,
# bmcli, rkdeveloptool, rpiboot).
# See ../BMC-USBBoot-Options-PoC.md.
#
#   bmc-usbboot-poc.sh run NODE LOADER ENTRY [STEP...]
#     node off, USB to the BMC, boot pin, node on, rkdeveloptool db LOADER
#     (rpiboot -d DIR with LOADER as DIR/bootfiles.bin), boot pin off;
#     when U-Boot's boot menu shows, picks ENTRY (0 bootflow scan, 1 iPXE,
#     2 GRUB, 3 U-Boot shell, - = no key: the default after its timeout),
#     then the STEPs on the console:
#       wait:REGEX[:SECONDS]   wait for REGEX (grep -E) in the console log
#       key:STRING             send STRING as it is (printf %b: \033[B, \r)
#       sleep:SECONDS
#       anything else          a command line: sent with CR, then
#                              STEP_SLEEP seconds (default 4); with
#                              CHAR_DELAY (s, eg. 0.05) one character at a
#                              time (GRUB on the CM4 loses characters)
#     at the end: node off, boot pin off. Times and the console go to
#     /tmp/usbboot-poc.nodeN.{log,console}.
#   bmc-usbboot-poc.sh load NODE LOADER
#     the same boot into the loader, but no console handling (watch and use
#     it in a terminal: minicom/picocom on /dev/ttySN), the node stays on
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

# a command line to the node's console, with CR
type_line() {
  local l="$1" i=0
  if [ -z "${CHAR_DELAY:-}" ]; then
    printf '%s\r' "$l" > $tty
    return
  fi
  while [ $i -lt ${#l} ]; do
    printf '%s' "${l:$i:1}" > $tty
    sleep "$CHAR_DELAY"
    i=$((i+1))
  done
  printf '\r' > $tty
}

usb_id() {	# LOADER: the USB id of the node's boot mode for it
  # CM4: a bootfiles.bin (tar, 2711/) for rpiboot; else RK1, rkdeveloptool
  if tar -tf "$1" 2> /dev/null | grep -q '^2711/'; then
    echo 0a5c:2711
  else
    echo 2207:350b
  fi
}

usb_boot() {	# NODE LOADER USBID: node off, USB to the BMC, boot pin, on, load
  local n=$1 loader=$2 usbid=$3 t dir
  node_power off $n
  sleep 1
  bmcli node usb route bmc $n
  gpio_set node$n-rpiboot=1
  say "power on"
  node_power on $n
  t=0
  until lsusb | grep -q " $usbid"; do
    t=$((t+1)); [ $t -le 100 ] || die "no USB boot device $usbid"
    sleep 0.1
  done
  say "USB boot device $usbid"
  if [ $usbid = 0a5c:2711 ]; then
    dir=/tmp/usbboot-poc.rpiboot
    mkdir -p $dir && ln -sf "$(readlink -f "$loader")" $dir/bootfiles.bin
    timeout 60 rpiboot -d $dir
    say "rpiboot done"
  else
    rkdeveloptool db "$loader"
    say "db done"
  fi
  gpio_set node$n-rpiboot=0
}

load() {	# NODE LOADER: boot into the loader, node stays on
  local n=$1 loader=$2
  [ -f "$loader" ] || die "no loader '$loader'"
  : > "$LOG.node$n.log"
  trap "node_power off $n; gpio_set node$n-rpiboot=0" EXIT
  usb_boot $n "$loader" "$(usb_id "$loader")"
  trap - EXIT
  say "node $n runs the loader, console /dev/ttyS$n; off: $0 off $n"
}

run() {	# NODE LOADER ENTRY STEP...
  local n=$1 loader=$2 entry=$3 tty=/dev/ttyS$1 pid s i
  shift 3
  CON=$LOG.node$n.console
  [ -f "$loader" ] || die "no loader '$loader'"
  ! fuser $tty > /dev/null 2>&1 || die "$tty is in use (picocom?)"
  : > "$LOG.node$n.log"; : > "$CON"
  stty -F $tty 115200 raw -echo
  cat $tty > "$CON" &
  pid=$!
  trap "kill $pid 2> /dev/null; node_power off $n; gpio_set node$n-rpiboot=0" EXIT
  usb_boot $n "$loader" "$(usb_id "$loader")"
  wait_for "U-Boot 20[0-9][0-9]" 20 || true
  wait_for "usbboot loader ===" 30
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
      *)      say "> $s"; type_line "$s"; sleep "$STEP_SLEEP" ;;
    esac
  done
  sleep 2
  say "done"
}

case "${1:-}" in
  run|load|off)
    case "${2:-}" in [1-4]) NODE=$2 ;; *) die "$1: NODE 1..4 expected" ;; esac
    readonly NODE ;;
esac
case "${1:-}" in
  run) shift 2; run "$NODE" "$@" ;;
  load) [ $# -eq 3 ] || die "load NODE LOADER"; load "$NODE" "$3" ;;
  off) off ;;
  *)   sed -n '/^#   /,/^#$/p' "$0"; exit 1 ;;
esac

# vim: ts=2 sw=2 et ft=sh
