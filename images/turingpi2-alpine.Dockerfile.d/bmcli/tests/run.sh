#!/bin/sh
# LICENSE: GPL v2, see LICENSE
# (C) 2026 Joerg Jungermann
#
# Runs bmcli against the simulated board (lib/bmcli/hal/mock.lua) for both
# board revisions. Pattern taken from fbcli tests/run.sh.
#
# usage: tests/run.sh   (env: LUA=lua5.4 LUAC=luac5.4 VERBOSE=1)

set -u

tests_dir="$(cd "$(dirname "$0")" && pwd)"
bmcli="$tests_dir/../bin/bmcli"
mockctl="$tests_dir/mockctl.lua"
LUA="${LUA:-lua5.4}"
LUAC="${LUAC:-luac5.4}"
VERBOSE="${VERBOSE:-}"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

export BMCLI_HAL=mock
export BMCLI_MOCK_FILE="$tmp/mock.lua"
export BMCLI_STATE="$tmp/var/lib/bmcli/state"
export BMCLI_STATE_DEFAULT="$tmp/etc/bmcli/state"
unset BMCLI_AUTOSAVE BMCLI_STAGGER_MS

passed=0
failed=0
current=

fail() {
  failed=$((failed + 1))
  echo "FAIL [$BMCLI_BOARD]: $current: $*"
  sed 's/^/  | /' "$tmp/out"
}
ok() { passed=$((passed + 1)); }

# run <expected exit code> <bmcli args...>
run() {
  expected_rc="$1"; shift
  current="bmcli $*"
  "$LUA" "$bmcli" "$@" > "$tmp/out" 2>&1
  rc=$?
  [ -n "$VERBOSE" ] && { echo "\$ $current  [exit $rc]"; cat "$tmp/out"; }
  if [ "$rc" -ne "$expected_rc" ]; then fail "exit code $rc, expected $expected_rc"; else ok; fi
}
expect()     { if grep -qF -- "$1" "$tmp/out"; then ok; else fail "output lacks '$1'"; fi; }
expect_not() { if grep -qF -- "$1" "$tmp/out"; then fail "output has '$1'"; else ok; fi; }
# expect_file <file> <fixed string>
expect_file() {
  if [ -f "$1" ] && grep -qxF -- "$2" "$1"; then ok; else fail "$1 lacks line '$2'"; fi
}
mock()       { "$LUA" "$mockctl" "$@"; }
# changes the simulated hardware saw since the last 'mock clear'
expect_changes() {
  n="$(mock log | wc -l | tr -d ' ')"
  if [ "$n" -eq "$1" ]; then ok; else
    fail "expected $1 hardware changes, got $n:"; mock log | sed 's/^/  > /'
  fi
}
fresh() { mock reset "$1"; rm -rf "${tmp:?}/var" "${tmp:?}/etc"; }

#--- static checks
for f in "$tests_dir"/../lib/bmcli/*.lua "$tests_dir"/../lib/bmcli/hal/*.lua "$bmcli" "$mockctl"; do
  current="syntax $f"
  if "$LUAC" -p "$f" > "$tmp/out" 2>&1; then ok; else fail "syntax"; fi
done
# accidental global assignments (lua 5.4: SETTABUP _ENV)
for f in "$tests_dir"/../lib/bmcli/*.lua "$tests_dir"/../lib/bmcli/hal/*.lua; do
  current="globals $f"
  "$LUAC" -l -p "$f" | grep 'SETTABUP.*_ENV' > "$tmp/out"
  if [ -s "$tmp/out" ]; then fail "assigns globals"; else ok; fi
done

for BMCLI_BOARD in v2_4 v2_5; do
  export BMCLI_BOARD
  fresh "$BMCLI_BOARD"

  #--- status
  run 0 board
  expect "board: $BMCLI_BOARD"
  expect "node1 off"
  run 0 help
  expect "Usage: bmcli"
  run 0
  expect "Usage: bmcli"

  #--- power on, idempotent
  mock clear
  run 0 node 2 power on
  expect "node2: off -> on (rail on, en=1)"
  expect_changes 3            # rail, en, power LED
  expect_file "$BMCLI_STATE" "node2_power=on"
  mock clear
  run 0 node 2 power on
  expect "node2: on (unchanged)"
  expect_changes 0
  run 0 node 2
  expect "node2 on"

  #--- power off, idempotent, abbreviations
  mock clear
  run 0 n 2 p of
  expect "node2: on -> off (rail off, en=0)"
  expect_changes 3
  mock clear
  run 0 node power off 2
  expect "node2: off (unchanged)"
  expect_changes 0
  run 1 n 2 p o
  expect "ambiguous"

  #--- selectors and the iproute2 form
  run 0 node set 1,3 power on
  expect "node1: off -> on"
  expect "node3: off -> on"
  expect_not "node2:"
  run 0 node 2-4 power off
  expect "node3: on -> off"
  expect "node2: off (unchanged)"
  run 0 node all power
  expect "node1 on"
  run 0 node st
  expect "node4 off"
  run 1 node 5 power on
  expect "invalid node '5'"
  run 1 node 0 power on
  run 1 node 1 power up
  expect "unexpected 'up'"
  run 1 node 1 power on off
  expect "both on and off"
  run 1 frobnicate
  expect "unknown object"

  #--- dry run changes nothing
  mock clear
  run 0 -n node all power off
  expect "would: gpioset -t0 node1-en=0"
  expect "node1: on -> off"
  expect_changes 0
  run 0 node 1
  expect "node1 on"

  #--- timing output
  run 0 -t node 4 power on
  expect "ms"

  #--- save
  run 0 board save
  expect "(unchanged)"
  expect_file "$BMCLI_STATE" "node4_power=on"
  expect_file "$BMCLI_STATE" "board=$BMCLI_BOARD"
  BMCLI_AUTOSAVE=0 run 0 node 4 power off
  expect_file "$BMCLI_STATE" "node4_power=on"
  run 0 board save
  expect_file "$BMCLI_STATE" "node4_power=off"

  #--- sync
  run 0 node 1 power on
  mock set /sys/class/leds/fp::power/brightness 0
  run 0 board sync
  expect "power LED 1 (set)"
  run 0 board sync
  expect "power LED 1 (unchanged)"

  #--- restore: no state file at all touches nothing
  fresh "$BMCLI_BOARD"
  mock clear
  run 0 board restore
  expect "no state file, nothing restored"
  expect_changes 0

  #--- restore: image default as fallback
  mkdir -p "$tmp/etc/bmcli"
  printf '# default\nnode4_power=on\n' > "$BMCLI_STATE_DEFAULT"
  run 0 -v board restore stagger 0
  expect "restoring from $BMCLI_STATE_DEFAULT"
  expect "node4: off -> on"
  run 0 node 4
  expect "node4 on"
  # restore does not write the state file itself
  if [ -e "$BMCLI_STATE" ]; then current="restore writes no state"; fail "state file written"; else ok; fi

  #--- restore: saved state wins over the default, idempotent
  mkdir -p "$tmp/var/lib/bmcli"
  printf 'node1_power=on\nnode4_power=off\n' > "$BMCLI_STATE"
  run 0 -v board restore
  expect "restoring from $BMCLI_STATE"
  expect "node1: off -> on"
  expect "node4: on -> off"
  expect_not "node2:"
  mock clear
  run 0 board restore
  expect "node1: on (unchanged)"
  expect_changes 0

  #--- stagger between nodes switched on
  printf 'node1_power=on\nnode2_power=on\nnode3_power=on\n' > "$BMCLI_STATE"
  run 0 -t board restore stagger 500
  expect "node2: off -> on"
  run 1 board restore stagger abc
  expect "expected a number"

  #--- malformed state
  printf 'node1_power=maybe\n' > "$BMCLI_STATE"
  run 2 board restore
  expect "expected on|off"
  printf 'this is no state\n' > "$BMCLI_STATE"
  run 2 board restore
  expect "malformed state line"
  printf 'board=v9_9\n' > "$BMCLI_STATE"
  run 0 board restore
  expect "state was saved on board v9_9"

  #--- reboot persistence (expected behaviour, see hal/mock.lua)
  fresh "$BMCLI_BOARD"
  run 0 node 1,3 power on
  mock reboot warm
  run 0 node
  if [ "$BMCLI_BOARD" = v2_5 ]; then
    expect "node1 on"           # latch holds over a warm BMC reboot
    mock clear
    run 0 board restore
    expect_changes 0
  else
    expect "node1 off"          # v2.4: SoC pins reset
    run 0 board restore
    expect "node1: off -> on"
    expect "node3: off -> on"
  fi
  mock reboot cold
  run 0 node
  expect "node1 off"
  if [ "$BMCLI_BOARD" = v2_5 ]; then
    expect "node2 off      off   1"   # en asserted after the SPL cleared the latch
    run 0 node 2 power off
    expect "node2: off -> off (en=0)"
  fi
  run 0 board restore
  expect "node1: off -> on"
  expect "node3: off -> on"

  #--- autosave merges only the touched node, the desired state of others stays
  fresh "$BMCLI_BOARD"
  run 0 node 1,3 power on
  mock reboot cold
  run 0 node 4 power on
  expect_file "$BMCLI_STATE" "node1_power=on"
  expect_file "$BMCLI_STATE" "node4_power=on"
  run 0 board restore
  expect "node1: off -> on"
  expect "node4: on (unchanged)"

  #--- en reads 1 while the rail is off (undriven line after a BMC boot):
  #    power on must still drive it, an RK1 needs it driven
  fresh "$BMCLI_BOARD"
  mock undriven node3-en 1
  run 0 node 3
  expect "node3 off      off   1*"
  run 0 node 3 power on
  expect "node3: off -> on (rail on, en=1)"
  run 0 node 3
  expect "node3 on       on    1  "
  # rail on and en reads 1, but undriven: on drives it, nothing else
  mock undriven node3-en 1
  mock clear
  run 0 node 3 power on
  expect "node3: on -> on (en=1)"
  expect_changes 1
  # off with an undriven 0 drives it
  mock set /sys/bus/platform/devices/node3-power/state disabled
  mock undriven node3-en 0
  run 0 node 3 power off
  expect "node3: off -> off (en=0)"

  #--- board sync drives en to match the rails
  fresh "$BMCLI_BOARD"
  run 0 node 2 power on
  mock undriven node1-en 1
  mock undriven node2-en 1
  mock undriven node4-en 0
  run 0 board sync
  expect "node1: en=0 (driven)"
  expect "node2: en=1 (driven)"
  expect "node4: en=0 (driven)"
  expect_not "node3: en"
  run 0 board
  expect "node1 off      off   0  "
  mock clear
  run 0 board sync
  expect_not "en="
  expect_changes 0

  #--- power shutdown (en as power button, the switch port link drops)
  fresh "$BMCLI_BOARD"
  run 0 node 1 power on
  mock set /sys/class/net/node1/carrier 1
  run 0 -t node 1 power shutdown
  expect "node1: on -> off (en pressed 1000ms, link down after 2.0s"
  expect "rail off, en=0)"
  expect_file "$BMCLI_STATE" "node1_power=off"
  run 0 node 1
  expect "node1 off      off   0  "
  # no link to watch: waits the whole timeout, then off
  run 0 node 1 power on
  run 0 node 1 power shutdown timeout 5
  expect "no link to watch, waited 5s"
  expect "rail off, en=0"
  # link stays up (module ignores the button): forced after the timeout
  run 0 node 1 power on
  mock set /sys/class/net/node1/carrier 1
  mock line node1-en 0
  mock line node1-en 1
  run 0 node 1 power shutdown timeout 2
  expect "node1: on -> off"
  expect "W: node1: did not go off in time, power cut"
  # off already: unchanged; dry run changes nothing
  mock clear
  run 0 node 1 power shutdown
  expect "node1: off (unchanged)"
  expect_changes 0
  run 0 node 1 power on
  mock set /sys/class/net/node1/carrier 1
  mock clear
  run 0 -n node 1 power shutdown
  expect "would: gpioset -t0 node1-en=0"
  expect_changes 0
  run 1 node 1 power on timeout 3
  expect "timeout only goes with shutdown"
  run 1 node 1 power shutdown timeout x
  expect "expected seconds"

  #--- partial state: rail on, node held disabled
  fresh "$BMCLI_BOARD"
  mock set /sys/bus/platform/devices/node2-power/state enabled
  run 0 node 2
  expect "node2 partial"
  run 0 board save
  expect "not saved, undefined state: node2 (partial)"
  run 0 board sync
  expect "node2 is partial"
  mock clear
  run 0 node 2 power on
  expect "node2: partial -> on (en=1)"
done

#--- bmc-kexec against a fake sysfs, fdtput/fdtget stubs log their calls
BMCLI_BOARD=kexec
kx="$tmp/kexec"
kexec_sh="$tests_dir/../bin/bmc-kexec"
mkdir -p "$kx/bin" "$kx/reg" "$kx/dev" "$kx/base/regulator-slot3" "$kx/base/regulator-atx-psu"
for t in fdtput fdtget gpioset; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$t" "$kx" > "$kx/bin/$t"
  chmod +x "$kx/bin/$t"
done
# fdtget answers the list of an earlier bmc-kexec from $kx/prev-boot-on
printf 'case "$*" in *" bmc-kexec-boot-on") cat "%s/prev-boot-on" 2> /dev/null ;; esac\n' "$kx" >> "$kx/bin/fdtget"
: > "$kx/fdt"
# mkreg <rdev> <name> <state> <dt node> [consumer link]
mkreg() {
  mkdir -p "$kx/reg/$1"
  echo "$2" > "$kx/reg/$1/name"
  echo "$3" > "$kx/reg/$1/state"
  ln -s "$kx/firmware/devicetree/base/$4" "$kx/reg/$1/of_node"
  [ -z "${5:-}" ] || ln -s /dev/null "$kx/reg/$1/$5"
}
mkreg regulator.1 atx-psu enabled regulator-atx-psu
mkreg regulator.4 slot3 enabled regulator-slot3 node3-power-vout
mkreg regulator.5 slot4 disabled regulator-slot4 node4-power-vout
ln -s /dev/null "$kx/reg/regulator.1/regulator.4-SUPPLY"
ln -s /dev/null "$kx/reg/regulator.1/regulator.5-SUPPLY"
# kx_run <expected exit code> <args...>
kx_run() {
  expected_rc="$1"; shift
  current="bmc-kexec $*"
  : > "$kx/calls"
  PATH="$kx/bin:$PATH" BMC_KEXEC_FDT="$kx/fdt" BMC_KEXEC_REGULATORS="$kx/reg" \
    BMC_KEXEC_DEVICES="$kx/dev" sh "$kexec_sh" "$@" > "$tmp/out" 2>&1
  rc=$?
  [ -n "$VERBOSE" ] && { echo "\$ $current  [exit $rc]"; cat "$tmp/out" "$kx/calls"; }
  if [ "$rc" -ne "$expected_rc" ]; then fail "exit code $rc, expected $expected_rc"; else ok; fi
}
expect_call() { if grep -qxF -- "$1" "$kx/calls"; then ok; else fail "no call '$1'"; fi; }

kx_run 0 dtb "$kx/out.dtb"
expect "keep on: /regulator-slot3 (slot3)"
expect "keep on: /regulator-atx-psu (atx-psu)"
expect_not "slot4"
expect_call "fdtput $kx/out.dtb /regulator-slot3 regulator-boot-on"
expect_call "fdtput $kx/out.dtb /regulator-atx-psu regulator-boot-on"
expect_call "fdtput -t s $kx/out.dtb /chosen bmc-kexec-boot-on /regulator-slot3 /regulator-atx-psu"
# booted from an earlier bmc-kexec DTB that kept slot3: the mark is taken back
echo "/regulator-slot3 /regulator-atx-psu" > "$kx/prev-boot-on"
echo disabled > "$kx/reg/regulator.4/state"
kx_run 0 dtb "$kx/out.dtb"
expect "nothing to keep"
expect_not "atx-psu"
expect_call "fdtput -d $kx/out.dtb /regulator-slot3 regulator-boot-on"
expect_call "fdtput -d $kx/out.dtb /regulator-atx-psu regulator-boot-on"
expect_call "fdtput -t s $kx/out.dtb /chosen bmc-kexec-boot-on "
rm "$kx/prev-boot-on"

# quiesce: unbind in the listed order, skip unbound devices
for d in ethernet-switch 4500000.ethernet; do
  mkdir -p "$kx/dev/$d" "$kx/drv-$d"
  : > "$kx/drv-$d/unbind"
  ln -s "$kx/drv-$d" "$kx/dev/$d/driver"
done
kx_run 0 quiesce
expect "unbind ethernet-switch (drv-ethernet-switch)"
expect "unbind 4500000.ethernet (drv-4500000.ethernet)"
expect "set -c gpiochip0 138=1"
expect_call "gpioset -t0 -c gpiochip0 138=1"
# the PHY reset line is released only after the EMAC is unbound
if grep -n 'unbind 4500000.ethernet' "$tmp/out" | cut -d: -f1 | {
     read u; [ "$u" -lt "$(grep -n "set -c gpiochip0" "$tmp/out" | cut -d: -f1)" ]; }; then ok; else
  current="quiesce order"; fail "PE10 set before the EMAC unbind"; fi
if [ "$(cat "$kx/drv-ethernet-switch/unbind")" = ethernet-switch ]; then ok; else
  current="quiesce writes unbind"; fail "ethernet-switch not unbound"; fi
rm "$kx/dev/ethernet-switch/driver"
kx_run 0 quiesce
expect "unbind ethernet-switch: not bound, skipped"
BMC_KEXEC_UNBIND= BMC_KEXEC_LINES= kx_run 0 quiesce
expect_not "unbind"
expect_not "gpiochip0"

#--- kexec conf.d hooks (etc/conf.d/kexec-load, kexec) with a bmc-kexec stub
conf="$tests_dir/../etc/conf.d"
for f in "$conf"/kexec-load "$conf"/kexec "$conf"/bmc \
  "$tests_dir"/../etc/init.d/bmc; do
  current="syntax $f"
  if sh -n "$f" > "$tmp/out" 2>&1; then ok; else fail "syntax"; fi
done
printf '#!/bin/sh\necho "bmc-kexec $*" >> "%s/calls"\n[ "$1" = quiesce ] || : > "$2"\n' "$kx" > "$kx/bin/bmc-kexec"
chmod +x "$kx/bin/bmc-kexec"
: > "$kx/calls"
current="conf.d/kexec-load: kexec_load_prepare"
# the real hook writes to /run, run it with its dir mapped into the test tree
sed "s|/run/kexec-load|$kx/run|" "$conf/kexec-load" > "$kx/conf-kexec-load"
PATH="$kx/bin:$PATH" sh -c '. "$1" && kexec_load_prepare && echo "$BOOTPART/$KERNEL|$INITRD|$DTB|$BMC_KEXEC_ITB"' sh "$kx/conf-kexec-load" > "$tmp/out" 2>&1
expect "$kx/run/zImage||$kx/run/dtb|/rom/mnt/boot/turing-pi2.itb"
expect_call "bmc-kexec kernel $kx/run/zImage"
expect_call "bmc-kexec dtb $kx/run/dtb"
current="conf.d/kexec: kexec_prepare"
: > "$kx/calls"
PATH="$kx/bin:$PATH" sh -c '. "$1" && kexec_prepare' sh "$conf/kexec" > "$tmp/out" 2>&1
expect_call "bmc-kexec quiesce"

#--- conf.d/bmc start_post(): node consoles set with stty (stubbed)
printf '#!/bin/sh\necho "stty $*" >> "%s/calls"\n' "$kx" > "$kx/bin/stty"
chmod +x "$kx/bin/stty"
: > "$kx/calls"
current="conf.d/bmc: start_post"
PATH="$kx/bin:$PATH" sh -c '. "$1"; BMC_NODE_TTYS="/dev/null /nonexistent"; start_post' sh "$conf/bmc" > "$tmp/out" 2>&1
expect_call "stty -F /dev/null 115200 raw -echo"
if grep -q nonexistent "$kx/calls"; then fail "stty on a missing tty"; else ok; fi

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]

# vim: ts=2 sw=2 et ft=sh
