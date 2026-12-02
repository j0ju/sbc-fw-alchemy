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

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]

# vim: ts=2 sw=2 et ft=sh
