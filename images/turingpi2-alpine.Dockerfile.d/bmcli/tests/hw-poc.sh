#!/bin/sh
# LICENSE: GPL v2, see LICENSE
# (C) 2026 Joerg Jungermann
#
# Hardware proof of concept, run ON THE BMC (busybox ash is enough).
# Answers: does node power state survive a BMC reboot without a daemon
# holding the lines, on v2.4 and v2.5, and how fast is bmcli?
#
#   hw-poc.sh preflight              checks, no changes
#   hw-poc.sh snapshot               prints every state source, no changes
#   hw-poc.sh timing NODE [ROUNDS]   power cycles NODE (default 3 rounds)
#   hw-poc.sh before "1=on 2=off ..."  sets nodes, saves snapshot, then: reboot
#   hw-poc.sh after                  compares against "before", no changes
#
# Nodes are really switched. Only name nodes you can power cycle.
# Optional: POC_SSH_NODE1="root@node1" ... to record node uptimes, which
# shows whether a node was power cycled during the BMC reboot even briefly.

set -u
PS4="${0##*/}: "

here="$(cd "$(dirname "$0")" && pwd)"
if [ -z "${BMCLI:-}" ]; then
  if [ -x "$here/../bin/bmcli" ]; then BMCLI="lua5.4 $here/../bin/bmcli"; else BMCLI=bmcli; fi
fi
POC_DIR="${POC_DIR:-/var/lib/bmcli/poc}"
LATCH=/sys/bus/platform/devices/gpio-latch

die()  { echo "E: $*" >&2; exit 1; }
info() { echo "I: $*"; }
ms()   { awk '{ printf "%d\n", $1 * 1000 }' /proc/uptime; }

model() { tr -d '\0' 2> /dev/null < /proc/device-tree/model; }

preflight() {
  rs=0
  info "model:   $(model)"
  info "kernel:  $(uname -r)"
  info "bmcli:   $BMCLI"
  command -v lua5.4 > /dev/null || { echo "E: lua5.4 missing (apk add lua5.4)"; rs=1; }
  if command -v gpioset > /dev/null; then
    v="$(gpioset --version 2>&1 | head -n1)"
    info "gpioset: $v"
    case "$v" in *v1.*|*" 1."*) echo "E: libgpiod v1 tools, need v2"; rs=1 ;; esac
  else
    echo "E: gpioset missing (apk add libgpiod)"; rs=1
  fi
  if pidof bmcd > /dev/null 2>&1; then
    echo "E: bmcd is running and holds the node lines: rc-service bmcd stop"
    rs=1
  fi
  if rc-update show default 2> /dev/null | grep -qw bmcd; then
    echo "W: bmcd is enabled, it would apply its own state after a reboot: rc-update del bmcd default"
  fi
  if rc-update show 2> /dev/null | grep -qw bmc && grep -qs '^ *BMC_MODE=restore' /etc/conf.d/bmc; then
    echo "W: bmc service restores the state on boot (BMC_MODE=restore); use BMC_MODE=sync to see raw persistence"
  fi
  for n in 1 2 3 4; do
    f="/sys/bus/platform/devices/node$n-power/state"
    [ -e "$f" ] || { echo "E: $f missing (regulator-output, BMC-Firmware DTS?)"; rs=1; }
    gpioinfo "node$n-en" > /dev/null 2>&1 || { echo "E: line node$n-en not found (gpio-aggregator nodes chip?)"; rs=1; }
  done
  if [ -d "$LATCH" ]; then
    info "latch:   shadow $(cat $LATCH/shadow 2>/dev/null) valid $(cat $LATCH/shadow_valid 2>/dev/null)"
  else
    case "$(model)" in *v2.4*) info "latch:   none (v2.4)" ;; *) echo "W: no $LATCH/shadow, BMC-Firmware kernel without latch shadow patches?" ;; esac
  fi
  [ $rs = 0 ] && info "preflight ok" || echo "E: preflight failed"
  return $rs
}

snapshot() {
  echo "### date $(date -Iseconds 2>/dev/null || date)  uptime $(cut -d' ' -f1 /proc/uptime)s"
  echo "### model $(model)  kernel $(uname -r)"
  echo "### bmcli -v board"
  $BMCLI -v board 2>&1
  echo "### regulators"
  for n in 1 2 3 4; do echo "node$n-power $(cat /sys/bus/platform/devices/node$n-power/state 2>&1)"; done
  echo "### lines (as-is)"
  for n in 1 2 3 4; do echo "node$n-en $(gpioget --as-is --numeric --strict node$n-en 2>&1)"; done
  echo "### gpioinfo"
  for n in 1 2 3 4; do gpioinfo "node$n-en" 2>&1; done
  if [ -d "$LATCH" ]; then
    echo "### latch"
    echo "shadow $(cat $LATCH/shadow 2>&1) valid $(cat $LATCH/shadow_valid 2>&1)"
  fi
  echo "### leds"
  for l in /sys/class/leds/fp*; do echo "${l##*/} $(cat $l/brightness 2>&1)"; done
  echo "### node uptimes"
  for n in 1 2 3 4; do
    eval "dst=\${POC_SSH_NODE$n:-}"
    [ -n "$dst" ] || continue
    up="$(ssh -o ConnectTimeout=3 -o BatchMode=yes "$dst" cut -d' ' -f1 /proc/uptime 2>/dev/null || echo unreachable)"
    echo "node$n-uptime $up"
  done
}

# timing NODE ROUNDS: off/on cycles, whole command wall time incl. lua start
timing() {
  node="${1:-}"; rounds="${2:-3}"
  case "$node" in [1-4]) ;; *) die "timing NODE [ROUNDS], NODE 1..4" ;; esac
  preflight > /dev/null || die "preflight failed, run: $0 preflight"
  echo "# node$node, $rounds rounds, times in ms (10ms resolution)"
  echo "# op          total  (bmcli internal)"
  i=0
  while [ $i -lt "$rounds" ]; do
    for op in off off on on; do
      t0=$(ms)
      line="$($BMCLI -t node "$node" power "$op" 2>&1)"
      t1=$(ms)
      printf "%-12s %5d  (%s)\n" "$op" $((t1 - t0)) "$line"
    done
    i=$((i + 1))
  done
  t0=$(ms); $BMCLI node > /dev/null; t1=$(ms)
  printf "%-12s %5d\n" "status" $((t1 - t0))
  t0=$(ms); $BMCLI board sync > /dev/null; t1=$(ms)
  printf "%-12s %5d\n" "sync" $((t1 - t0))
  echo "# repeated ops (2nd off, 2nd on) must say 'unchanged'"
}

before() {
  [ $# -gt 0 ] || die 'before "1=on 2=off ..."'
  preflight || die "fix preflight first"
  mkdir -p "$POC_DIR"
  # one quoted pattern ("1=on 2=off") or separate words
  # shellcheck disable=SC2048
  for kv in $*; do
    n="${kv%%=*}"; st="${kv#*=}"
    case "$n:$st" in [1-4]:on|[1-4]:off) ;; *) die "bad item '$kv', want N=on|off" ;; esac
    $BMCLI node "$n" power "$st" || die "switching node$n $st failed"
  done
  $BMCLI board save || die "saving the state failed, is $POC_DIR read-only? (remount rw or set POC_DIR, BMCLI_STATE)"
  echo "$*" > "$POC_DIR/pattern" || die "cannot write $POC_DIR"
  snapshot > "$POC_DIR/before.txt" || die "cannot write $POC_DIR/before.txt"
  info "snapshot saved to $POC_DIR/before.txt"
  info "now reboot the BMC: 'reboot' (warm) or ATX/power off-on (cold),"
  info "then run: $0 after"
}

after() {
  [ -f "$POC_DIR/before.txt" ] || die "no $POC_DIR/before.txt, run '$0 before ...' first"
  # the state dir may be read-only after boot (eg. overlay mounted ro)
  out="$POC_DIR/after.txt"
  if ! ( : > "$out" ) 2> /dev/null; then
    out="${TMPDIR:-/tmp}/bmcli-poc-after.txt"
    info "$POC_DIR is read-only, writing the after snapshot to $out"
  fi
  snapshot > "$out" || die "cannot write $out"
  pattern="$(cat "$POC_DIR/pattern")"
  echo "# pattern before reboot: $pattern"
  echo "# NODE   BEFORE   AFTER    VERDICT"
  for n in 1 2 3 4; do
    b="$(awk -v n="node$n" '$1 == n && NF >= 3 { print $2; exit }' "$POC_DIR/before.txt")"
    a="$(awk -v n="node$n" '$1 == n && NF >= 3 { print $2; exit }' "$out")"
    v=kept; [ "$a" = "$b" ] || v=LOST
    [ -n "$a" ] && [ -n "$b" ] || v="unknown, no state read"
    ub="$(awk -v n="node$n-uptime" '$1 == n { print $2 }' "$POC_DIR/before.txt")"
    ua="$(awk -v n="node$n-uptime" '$1 == n { print $2 }' "$out")"
    if [ -n "$ub" ] && [ -n "$ua" ] && [ "$ua" != unreachable ] && [ "$ub" != unreachable ]; then
      if awk -v a="$ua" -v b="$ub" 'BEGIN { exit !(a > b) }'; then v="$v, node kept running"; else v="$v, NODE REBOOTED"; fi
    fi
    printf "node%-4s %-8s %-8s %s\n" "$n" "$b" "$a" "$v"
  done
  echo "# full snapshots: $POC_DIR/before.txt $out"
  diff "$POC_DIR/before.txt" "$out" | grep -v '^[<>] ### date' || :
}

case "${1:-}" in
  preflight ) preflight ;;
  snapshot )  snapshot ;;
  timing )    shift; timing "$@" ;;
  before )    shift; before "$@" ;;
  after )     after ;;
  * ) sed -n '5,18p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac

# vim: ts=2 sw=2 et ft=sh
