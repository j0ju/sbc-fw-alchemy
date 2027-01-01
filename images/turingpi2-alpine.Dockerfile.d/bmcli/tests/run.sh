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
# removes the temp dir only if it is one: set, a directory, not /
cleanup() {
  case "$(readlink -f "${tmp:-/}" 2> /dev/null)" in
    "" | / ) echo "E: not removing temp dir '$tmp'" >&2 ;;
    * ) [ -d "$tmp" ] && rm -rf "$tmp" ;;
  esac
}
[ -n "$tmp" ] && [ -d "$tmp" ] || { echo "E: mktemp failed" >&2; exit 1; }
trap cleanup EXIT INT TERM

export BMCLI_HAL=mock
export BMCLI_MOCK_FILE="$tmp/mock.lua"
export BMCLI_STATE="$tmp/var/lib/bmcli/state"
export BMCLI_STATE_DEFAULT="$tmp/etc/bmcli/state"
export BMCLI_STATE_CACHE="$tmp/run/cache/bmcli/state"
export BMCLI_RUN_DIR="$tmp/run/bmcli"
export BMCLI_CONF="$tmp/bmcli.conf"
export BMCLI_IFACES_DIR="$tmp/etc/network/interfaces.d"
unset BMCLI_AUTOSAVE BMCLI_STAGGER_MS BMCLI_STATE_FLUSH_S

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
# run_as <name> <exit code> ARGS: bmcli called by another name (multicall)
run_as() {
  name="$1"; shift
  expected_rc="$1"; shift
  current="$name $*"
  [ -e "$tmp/$name" ] || ln -s "$bmcli" "$tmp/$name"
  "$LUA" "$tmp/$name" "$@" > "$tmp/out" 2>&1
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
# expect_power <node> <state> [<state before>|-] [<actions prefix>]: the
# block of a power command: "nodeN:", "  STATE: S[ # < BEFORE]",
# "  CHANGED: YES|NO" (YES with a state before), "  ACTIONS: ..." (-v)
expect_power() {
  if awk -v n="node$1:" -v st="$2" -v old="${3:--}" -v act="${4:-}" '
    $0 == n { inb = 1; next }
    inb && /^node[0-9]+:$/ { inb = 0 }
    inb && $0 == "  STATE: " st (old == "-" ? "" : " # < " old) { s = 1 }
    inb && $0 == "  CHANGED: " (old == "-" ? "NO" : "YES") { c = 1 }
    inb && act != "" && index($0, "  ACTIONS: " act) == 1 { a = 1 }
    END { exit !(s && c && (act == "" || a)) }' "$tmp/out"; then ok
  else fail "no block node$1: STATE $2${3:+ # < $3}${4:+, ACTIONS $4}"; fi
}
# changes the simulated hardware saw since the last 'mock clear'
expect_changes() {
  n="$(mock log | wc -l | tr -d ' ')"
  if [ "$n" -eq "$1" ]; then ok; else
    fail "expected $1 hardware changes, got $n:"; mock log | sed 's/^/  > /'
  fi
}
fresh() { mock reset "$1"; rm -rf "${tmp:?}/var" "${tmp:?}/etc" "${tmp:?}/run/cache"; }

#--- static checks
for f in "$tests_dir"/../lib/bmcli/*.lua "$tests_dir"/../lib/bmcli/hal/*.lua "$tests_dir"/../lib/bmcli/board/*.lua \
    "$bmcli" "$mockctl"; do
  current="syntax $f"
  if "$LUAC" -p "$f" > "$tmp/out" 2>&1; then ok; else fail "syntax"; fi
done
# accidental global assignments (lua 5.4: SETTABUP _ENV)
for f in "$tests_dir"/../lib/bmcli/*.lua "$tests_dir"/../lib/bmcli/hal/*.lua "$tests_dir"/../lib/bmcli/board/*.lua; do
  current="globals $f"
  "$LUAC" -l -p "$f" | grep 'SETTABUP.*_ENV' > "$tmp/out"
  if [ -s "$tmp/out" ]; then fail "assigns globals"; else ok; fi
done

for BMCLI_BOARD in v2_4 v2_5; do
  export BMCLI_BOARD
  fresh "$BMCLI_BOARD"

  #--- actions.lua: plain data results, per node callback, error kinds
  current="tests/actions.lua [$BMCLI_BOARD]"
  if "$LUA" "$tests_dir/actions.lua" > "$tmp/out" 2>&1; then ok; else fail "see above"; fi
  [ -n "$VERBOSE" ] && cat "$tmp/out"
  fresh "$BMCLI_BOARD"

  #--- net.lua: VIDs, port changes, the switch of the mock, try/confirm/revert
  current="tests/net.lua [$BMCLI_BOARD]"
  if "$LUA" "$tests_dir/net.lua" > "$tmp/out" 2>&1; then ok; else fail "see above"; fi
  [ -n "$VERBOSE" ] && cat "$tmp/out"
  fresh "$BMCLI_BOARD"

  #--- no modules from the cwd (bmcli runs as root; security audit 2026-12-06)
  mkdir -p "$tmp/cwd/posix/sys"
  for m in cjson posix/sys/socket posix/fcntl posix/unistd posix/sys/stat; do
    echo "io.stderr:write('MARKER $m.lua from the cwd\\n')" > "$tmp/cwd/$m.lua"
  done
  current="bmcli board from a dir with planted modules"
  ( cd "$tmp/cwd" && "$LUA" "$bmcli" board ) > "$tmp/out" 2>&1 && ok || fail "exit code $?"
  expect_not "MARKER"
  current="bmcli -L node power on 1 from a dir with planted modules"
  ( cd "$tmp/cwd" && "$LUA" "$bmcli" -L node power on 1 ) > "$tmp/out" 2>&1 && ok || fail "exit code $?"
  expect_not "MARKER"
  fresh "$BMCLI_BOARD"

  #--- api.lua: routes, answers, serve on a unix socket (needs cjson, luaposix)
  if "$LUA" -e 'require("cjson"); require("posix.sys.socket")' 2> /dev/null; then
    current="tests/api.lua [$BMCLI_BOARD]"
    if "$LUA" "$tests_dir/api.lua" "$tmp" > "$tmp/out" 2>&1; then ok; else fail "see above"; fi
    [ -n "$VERBOSE" ] && cat "$tmp/out"
    fresh "$BMCLI_BOARD"
    current="tests/apistart.lua [$BMCLI_BOARD]"
    if BMCLI_SYSLOG=no "$LUA" "$tests_dir/apistart.lua" "$tmp" > "$tmp/out" 2>&1; then ok; else fail "see above"; fi
    [ -n "$VERBOSE" ] && cat "$tmp/out"
    fresh "$BMCLI_BOARD"
    current="tests/auth.lua [$BMCLI_BOARD]"
    rm -rf "${tmp:?}/sessions"
    if "$LUA" "$tests_dir/auth.lua" "$tmp" > "$tmp/out" 2>&1; then ok; else fail "see above"; fi
    [ -n "$VERBOSE" ] && cat "$tmp/out"
    fresh "$BMCLI_BOARD"

    #--- client: the same commands local and through an API server on the
    # socket, the same output and exit codes
    client_cmds='node
node power 1
node power on 1,2
node power on 1
node power off 2
-n node power off 1
node power reset delay 0 1
node power on 9
node msd start 1,3
node msd 3
node msd
node msd stop 3
node usb route bmc 2
node usb
node usb release 2
node inventory
node inventory show 4
node inventory refresh 2
node inventory show 2
node serial
node serial speed set 1500000 2
node serial speed 2
node serial speed set 1234 2
node serial speed set default 2
node vlan
node vlan add 10,20-22 2
node vlan add pvid 100 2,3
node vlan rm pvid 21 99 2
node vlan set pvid 7 none 2
node vlan 2
node 2
board network
board network set mode foo
board network vlan add 30 bond0
board
board sync
image
image list
image list sbc RK1 kind img
img ls -v
image list sbc CM5 kind tar
image list sbc CM6
node power off all'
    client_run() { # <tag>: every command, output to $tmp/client.<tag>
      : > "$tmp/client.$1"
      mock file /mmc/RK1/uboot.mmcblk0.img.xz 0123456789
      mock file /mmc/RK1/storage-gadget.usbboot.bin x
      mock file /opt/bmcli/lib/RK1/storage-gadget.usbboot.bin x
      mock file /mmc/CM4/rootfs.tgz x
      printf '%s\n' "$client_cmds" | while IFS= read -r c; do
        # shellcheck disable=SC2086
        "$LUA" "$bmcli" $c > "$tmp/client.out" 2> "$tmp/client.err"
        echo "\$ bmcli $c [exit $?]"
        # the uptime of the host goes on; msd stores the inventory with
        # its time
        sed 's/, up [0-9]*s$/, up Ns/; s/[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9:]*Z/TIME/g' "$tmp/client.out"
        # what the server reported is marked "api: "
        sed 's/^\([A-Z]\): api: /\1: /; s/^/stderr: /' "$tmp/client.err"
      done >> "$tmp/client.$1"
    }
    fresh "$BMCLI_BOARD"
    # as the server does at its start (the node consoles set)
    BMCLI_LOCAL=1 "$LUA" "$bmcli" board sync > /dev/null 2>&1
    BMCLI_LOCAL=1 client_run local
    fresh "$BMCLI_BOARD"
    sock="$BMCLI_RUN_DIR/api.sock"
    mkdir -p "$BMCLI_RUN_DIR"
    BMCLI_SYSLOG=no "$LUA" "$bmcli" api start loglevel info listen "unix:$sock" 2> "$tmp/client.server" &
    server=$!
    i=0
    while [ ! -S "$sock" ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    client_run api
    current="client: same output local and through the API"
    if diff -u "$tmp/client.local" "$tmp/client.api" > "$tmp/out"; then ok; else fail "differs"; fi
    current="client: the commands went through the API"
    grep -c "unix POST /api/v1/node/power/on" "$tmp/client.server" > "$tmp/out"
    if [ "$(cat "$tmp/out")" -ge 2 ]; then ok; else cat "$tmp/client.server" >> "$tmp/out"; fail "no access lines"; fi
    current="client: image list went through the API"
    if grep -q "unix GET /api/v1/image/list?sbc=RK1&kind=img 200" "$tmp/client.server"; then ok
    else cat "$tmp/client.server" > "$tmp/out"; fail "no access line"; fi
    current="client: board sync stays local"
    if ! grep -q "board/sync" "$tmp/client.server"; then ok; else fail "board sync through the API"; fi
    current="client: the server synced the board before serving"
    if grep -v "^N: serial: " "$tmp/client.server" | head -1 | grep -q "^N: api: board synced"; then ok
    else cat "$tmp/client.server" >> "$tmp/out"; fail "no sync line first"; fi
    current="client: what the server reported is marked api:"
    "$LUA" "$bmcli" node inventory show 4 > "$tmp/out" 2>&1
    if grep -q "^E: api: inventory show:" "$tmp/out"; then ok; else fail "no mark"; fi
    current="client: -v names the route"
    "$LUA" "$bmcli" -v node power 1 > "$tmp/out" 2>&1
    if grep -q "^I: hal mock, board $BMCLI_BOARD (.*), through the API unix:$sock$" "$tmp/out"; then ok; else fail "no route line"; fi
    current="client: -v -L names the route"
    "$LUA" "$bmcli" -v -L node power 1 > "$tmp/out" 2>&1
    if grep -q "^I: hal mock, board $BMCLI_BOARD (.*), local (-L)$" "$tmp/out"; then ok; else fail "no route line"; fi
    current="client: SIGUSR1: the server executes itself again, same pid, a sync that changes nothing"
    kill -USR1 "$server"
    i=0
    while ! grep -q "executing itself again" "$tmp/client.server" && [ $i -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    i=0
    while [ "$(grep -c "api: serving" "$tmp/client.server")" -lt 2 ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    "$LUA" "$bmcli" node power 1 > "$tmp/out" 2>&1
    if kill -0 "$server" 2> /dev/null && [ "$(grep -c "api: serving" "$tmp/client.server")" -eq 2 ] \
       && [ "$(grep -c "api: board synced" "$tmp/client.server")" -eq 2 ] \
       && ! grep -q "logic issue" "$tmp/client.server" \
       && [ "$(grep -c "unix GET /api/v1/node?nodes=1 " "$tmp/client.server")" -ge 3 ]; then ok
    else cat "$tmp/client.server" >> "$tmp/out"; fail "no re-exec"; fi
    current="client: -L runs locally"
    lines=$(wc -l < "$tmp/client.server")
    "$LUA" "$bmcli" -L node power 1 > "$tmp/out" 2>&1
    if [ "$(wc -l < "$tmp/client.server")" -eq "$lines" ]; then ok; else fail "-L went through the API"; fi
    kill "$server"; wait "$server" 2> /dev/null
    # the state is the server's: a failed flush in its log and, marked, at the client
    current="client: state problems: the server logs them, the client shows them marked"
    mkdir -p "$tmp/rodir"; chmod 555 "$tmp/rodir"
    BMCLI_STATE="$tmp/rodir/sub/state" BMCLI_SYSLOG=no "$LUA" "$bmcli" api start listen "unix:$sock" \
      2> "$tmp/client.server" &
    server=$!
    i=0
    while [ ! -S "$sock" ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
    BMCLI_STATE="$tmp/rodir/sub/state" "$LUA" "$bmcli" node power off 1 > /dev/null 2>&1
    BMCLI_STATE="$tmp/rodir/sub/state" BMCLI_PROGRESS=1 "$LUA" "$bmcli" node power on 1 > "$tmp/out" 2>&1
    kill "$server"; wait "$server" 2> /dev/null
    if ! grep -q "^W: api: state not flushed to $tmp/rodir/sub/state: mkdir" "$tmp/out"; then fail "client: no marked warning"
    elif ! grep -q "W: state not flushed to $tmp/rodir/sub/state: mkdir" "$tmp/client.server"; then
      cat "$tmp/client.server" >> "$tmp/out"; fail "server log lacks the warning"
    else ok; fi
    current="client: a local run warns: not flushed"
    BMCLI_STATE="$tmp/rodir/sub/state" "$LUA" "$bmcli" node power off 1 > "$tmp/out" 2>&1
    if grep -q "^W: state not flushed to $tmp/rodir/sub/state: mkdir.*denied$" "$tmp/out"; then ok; else fail "no warning"; fi
    chmod 755 "$tmp/rodir"
    # a stale socket: bound, nobody listening -> a warning, local
    SOCK="$sock" "$LUA" -e 'local s = require("posix.sys.socket"); local fd = s.socket(s.AF_UNIX, s.SOCK_STREAM, 0)
      assert(s.bind(fd, { family = s.AF_UNIX, path = os.getenv("SOCK") }))'
    run 0 node power 1
    expect "no API server answers, running locally"
    rm -f "$sock"
    fresh "$BMCLI_BOARD"
  else
    echo "skip: api tests, no lua5.4-cjson or luaposix"
  fi

  #--- status
  run 0 board
  expect "board: $BMCLI_BOARD"
  expect "boot: u-boot (no kexec marker)"
  expect "node1 off"
  # the kexec-load hook's mark in the DT: a kexec boot
  mock reboot kexec
  run 0 board
  expect "boot: kexec, loaded 2026-12-04T"
  mock reboot warm
  run 0 board
  expect "boot: u-boot"
  # the reboots left the USB boot lines undriven, as the BMC boot does
  run 0 board sync
  # board metrics: JSON when stdout is no terminal, -y YAML, a table on a
  # terminal (BMCLI_ISATTY: the tests have none)
  run 0 board metrics
  expect '{"families":[{"help":"Version of the daemon that produced these metrics.","name":"bmcd_build_info"'
  expect '{"labels":{"node":"node1"},"value":0}'
  expect '"name":"bmcd_scrape_duration_seconds"'
  expect_not 'bmcd_node_power_state{'
  run 0 -y board metrics
  expect 'families:'
  expect '  - name: "bmcd_node_power_state"'
  expect '    type: "gauge"'
  expect '    help: "Whether a compute module is powered on."'
  expect '    samples:'
  expect '      - labels:'
  expect '          node: "node1"'
  expect '        value: 0'
  expect '      - value: 1'
  run 0 --yaml board metrics
  expect 'families:'
  export BMCLI_ISATTY=1
  run 0 board metrics
  expect 'METRIC'
  expect 'bmcd_node_power_state'
  expect '0  node=node1'
  expect 'bmcd_board_info'
  expect "1  board=$BMCLI_BOARD model="
  expect_not '{"families"'
  run 0 -y board metrics
  expect 'families:'
  run 0 board metrics -y
  expect 'families:'
  expect_not 'METRIC'
  run 0 board metrics --yaml
  expect '  - name: "bmcd_build_info"'
  unset BMCLI_ISATTY
  run 1 board metrics -y foo
  expect "unexpected 'foo'"
  run 1 board metrics foo
  expect "unexpected 'foo'"
  run 0 help
  expect "Usage: bmcli"
  # bmcli alone: the board status; help only on request
  run 0
  expect "board: $BMCLI_BOARD"
  expect "NODE  POWER"
  expect_not "Usage: bmcli"
  for h in -h --help -; do
    run 0 $h
    expect "Usage: bmcli"
  done
  # a blank line between the USB line and the node table
  run 0 node
  if sed -n 2p "$tmp/out" | grep -q . || ! sed -n 3p "$tmp/out" | grep -q "^NODE "; then
    fail "no blank line after USB: $(head -3 "$tmp/out" | tr '\n' '|')"; else ok; fi

  #--- power on, idempotent
  mock clear
  run 0 -v node power on 2
  expect_power 2 on off "rail on, en=1"
  expect_changes 3            # rail, en, power LED
  # into the cache (board sync above created the persistent file: not due)
  expect_file "$BMCLI_STATE_CACHE" "node2_power=on"
  mock clear
  run 0 node power on 2
  expect_power 2 on
  expect_changes 0
  run 0 node 2
  expect "node2 on"

  #--- power off, idempotent, abbreviations
  mock clear
  run 0 -v n p of 2
  expect_power 2 off on "rail off, en=0"
  expect_changes 3
  mock clear
  run 0 node power off 2
  expect_power 2 off
  expect_changes 0
  run 1 n p o 2
  expect "ambiguous"

  #--- selectors, several node words
  run 0 node power on 1 3
  expect_power 1 on off
  expect_power 3 on off
  expect_not "node2:"
  run 0 node power off 2-4
  expect_power 3 off on
  expect_power 2 off
  run 0 node power status all
  expect "node1 on"
  run 0 node st
  expect "node4 off"
  run 1 node power on 5
  expect "invalid node '5'"
  run 1 node power on 0
  run 1 node power up 1
  expect "unexpected 'up'"
  run 1 node power on off 1
  expect "both on and off"
  run 1 frobnicate
  expect "unknown object"

  #--- dry run changes nothing
  mock clear
  run 0 -n node power off all
  expect "would: gpioset -t0 node1-en=0"
  expect_power 1 off on
  expect_changes 0
  run 0 node 1
  expect "node1 on"

  #--- timing output
  run 0 -t node power on 4
  expect "ms"

  #--- save: the cache to the persistent file, always
  run 0 board save
  expect "saved to $BMCLI_STATE"
  expect_file "$BMCLI_STATE" "node4_power=on"
  run 0 board save
  expect "(unchanged)"
  expect_file "$BMCLI_STATE" "board=$BMCLI_BOARD"
  BMCLI_AUTOSAVE=0 run 0 node power off 4
  expect_file "$BMCLI_STATE" "node4_power=on"
  run 0 board save
  expect_file "$BMCLI_STATE" "node4_power=off"

  #--- sync
  run 0 node power on 1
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
  expect_power 4 on off
  run 0 node 4
  expect "node4 on"
  # restore does not write the state file itself
  if [ -e "$BMCLI_STATE" ]; then current="restore writes no state"; fail "state file written"; else ok; fi

  #--- restore: saved state wins over the default, idempotent
  mkdir -p "$tmp/var/lib/bmcli"
  printf 'node1_power=on\nnode4_power=off\n' > "$BMCLI_STATE"
  run 0 -v board restore
  expect "restoring from $BMCLI_STATE_DEFAULT, $BMCLI_STATE"
  expect_power 1 on off
  expect_power 4 off on
  expect_not "node2:"
  mock clear
  run 0 board restore
  expect_power 1 on
  expect_changes 0

  #--- stagger between nodes switched on
  printf 'node1_power=on\nnode2_power=on\nnode3_power=on\n' > "$BMCLI_STATE"
  run 0 -t board restore stagger 500
  expect_power 2 on off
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

  #--- state files merged: image default, persistent, cache (a later file
  # wins, "key=" removes); board sync saves it with the hardware's power
  fresh "$BMCLI_BOARD"
  mkdir -p "$tmp/etc/bmcli" "$tmp/var/lib/bmcli" "$tmp/run/cache/bmcli"
  printf 'node1_power=on\nnode3_type=CM4\nnode4_type=RK1\nnode4_ram=8GB\n' > "$BMCLI_STATE_DEFAULT"
  printf 'node2_power=on\nnode3_type=CM5\n' > "$BMCLI_STATE"
  printf 'node3_ram=8GB\nnode4_type=\nnode4_ram=\n' > "$BMCLI_STATE_CACHE"
  run 0 -v board restore stagger 0
  expect "restoring from $BMCLI_STATE_DEFAULT, $BMCLI_STATE, $BMCLI_STATE_CACHE"
  expect_power 1 on off
  expect_power 2 on off
  run 0 node inventory
  expect "node3 CM5"
  expect "node4 -      -"
  run 0 node power off 1,2
  # the files as an earlier boot left them, the nodes off on the hardware
  printf 'node1_power=on\nnode2_power=on\nnode3_ram=8GB\nnode4_type=\nnode4_ram=\n' > "$BMCLI_STATE_CACHE"
  run 0 board sync
  expect_file "$BMCLI_STATE_CACHE" "node1_power=off"
  expect_file "$BMCLI_STATE_CACHE" "node2_power=off"
  expect_file "$BMCLI_STATE_CACHE" "node3_type=CM5"
  expect_file "$BMCLI_STATE_CACHE" "node3_ram=8GB"
  expect_file "$BMCLI_STATE_CACHE" "node4_type="
  expect_file "$BMCLI_STATE_CACHE" "node4_ram="
  run 0 node inventory
  expect "node4 -      -"
  run 0 node power on 3
  run 0 board sync
  expect_file "$BMCLI_STATE_CACHE" "node3_power=on"
  # a dry run and BMCLI_AUTOSAVE=0 save nothing
  run 0 node power off 3
  printf 'node3_power=on\n' > "$BMCLI_STATE_CACHE"
  run 0 -n board sync
  expect_file "$BMCLI_STATE_CACHE" "node3_power=on"
  BMCLI_AUTOSAVE=0 run 0 board sync
  expect_file "$BMCLI_STATE_CACHE" "node3_power=on"
  fresh "$BMCLI_BOARD"

  #--- reboot persistence (expected behaviour, see hal/mock.lua)
  fresh "$BMCLI_BOARD"
  run 0 node power on 1,3
  mock reboot warm
  run 0 node
  if [ "$BMCLI_BOARD" = v2_5 ]; then
    expect "node1 on"           # latch holds over a warm BMC reboot
    mock clear
    run 0 board restore
    expect_changes 0
    # the regulators read disabled, the latch drives the rails: on*
    run 0 -v node 1
    expect "node1 on       on*   1"
    # sync adopts them (regulator enabled, no physical change), once
    mock clear
    run 0 board sync
    expect "node1: rail on by the latch, regulator enabled (adopted)"
    expect "node3: rail on by the latch, regulator enabled (adopted)"
    expect "power LED 1 (set)"
    expect "node2: boot=0 (driven, was undriven)"
    # and the node consoles, 9600 cooked after the boot
    expect "node1: serial /dev/ttyS1 115200 raw (set, was 9600 cooked)"
    expect_changes 11
    run 0 -v node 1
    expect "node1 on       on    1"
    mock clear
    run 0 board sync
    expect_not "adopted"
    expect_changes 0
    # without sync: power off adopts first (else "disabled" does nothing)
    mock reboot warm
    run 0 -v node power off 3
    expect_power 3 off on "rail adopted, rail off, en=0"
    run 0 -v node 3
    expect "node3 off      off   0"
    run 0 node power on 3
    mock reboot warm
    # partial (en held 0) with the rail inherited, link up: a running RK1,
    # shutdown releases en and presses it instead of cutting the rail
    mock line node1-en 0
    mock set /sys/class/net/node1/carrier 1
    run 0 -v node 1
    expect "node1 partial  on*   0"
    BMCLI_PROGRESS=1 run 0 -v node power shutdown 1
    expect "en released (partial, link up), en pressed 1000ms, link down after"
    expect "N: power: node1 button (en) pressed 1000ms"
    expect "I: node1: waiting for its link to drop (timeout 60s)"
    expect "I: node1: link down after "
    expect "N: power: node1 on -> off (rail adopted, rail off, en=0)"
    expect "rail adopted, rail off"
    run 0 node 1
    expect "node1 off"
    mock reboot warm
    # no link: partial is held off (eg. a CM4), plain off
    run 0 node power on 1
    mock reboot warm
    mock line node1-en 0
    run 0 -v node power shutdown 1
    expect_not "en pressed"
    expect "rail adopted, rail off"
    run 0 node power on 1,3
    mock reboot warm
  else
    expect "node1 off"          # v2.4: SoC pins reset
    run 0 board restore
    expect_power 1 on off
    expect_power 3 on off
  fi
  mock reboot cold
  run 0 -v node
  expect "node1 off"
  if [ "$BMCLI_BOARD" = v2_5 ]; then
    # the USB boot line reads asserted, undriven: released before power on
    expect "node2 off      off   1*  off   -      1"
    run 0 -v node power on 2
    expect_power 2 on off "boot=0, rail on, en=1"
    run 0 node power off 2
    mock reboot cold
    run 0 -v node
  fi
  if [ "$BMCLI_BOARD" = v2_5 ]; then
    expect "node2 off      off   1"   # en asserted after the SPL cleared the latch
    run 0 -v node power off 2
    expect_power 2 off off "en=0"
  fi
  run 0 board restore
  expect_power 1 on off
  expect_power 3 on off

  #--- state cache: changes go to the cache, copied to the persistent
  #    file when it is missing or the mtimes are BMCLI_STATE_FLUSH_S apart
  fresh "$BMCLI_BOARD"
  run 0 -v node power on 2
  expect "state flushed to $BMCLI_STATE"
  expect_file "$BMCLI_STATE_CACHE" "node2_power=on"
  expect_file "$BMCLI_STATE" "node2_power=on"
  run 0 -v node power on 3
  expect "state not flushed to $BMCLI_STATE: not due"
  expect_file "$BMCLI_STATE_CACHE" "node3_power=on"
  if grep -q node3 "$BMCLI_STATE"; then current="cache: not due"; fail "flushed too early"; else ok; fi
  # restore and status read the cache first
  run 0 board restore
  expect_power 3 on
  # the persistent file 2000 s older than the cache: flushed with the next change
  touch -d "@$(( $(stat -c %Y "$BMCLI_STATE_CACHE") - 2000 ))" "$BMCLI_STATE"
  run 0 -v node power off 2
  expect "state flushed to $BMCLI_STATE"
  expect_file "$BMCLI_STATE" "node2_power=off"
  expect_file "$BMCLI_STATE" "node3_power=on"
  # or older: the clock set late at boot
  touch -d "@$(( $(stat -c %Y "$BMCLI_STATE_CACHE") + 2000 ))" "$BMCLI_STATE"
  run 0 -v node power off 3
  expect "state flushed to $BMCLI_STATE"
  expect_file "$BMCLI_STATE" "node3_power=off"
  BMCLI_STATE_FLUSH_S=0 run 0 -v node power on 4
  expect "state flushed to $BMCLI_STATE"
  expect_file "$BMCLI_STATE" "node4_power=on"
  # board flush: always, when they differ
  run 0 node power off 4
  expect_file "$BMCLI_STATE" "node4_power=on"
  run 0 board flush
  expect "$BMCLI_STATE: flushed"
  expect_file "$BMCLI_STATE" "node4_power=off"
  run 0 board flush
  expect "(unchanged)"
  rm -rf "${tmp:?}/run/cache"
  run 0 board flush
  expect "(nothing cached)"
  # after a reboot (no cache): merged from the persistent file
  run 0 node power on 1
  expect_file "$BMCLI_STATE_CACHE" "node4_power=off"
  expect_file "$BMCLI_STATE_CACHE" "node1_power=on"
  # the cache not writable: a warning, as for the persistent file
  fresh "$BMCLI_BOARD"
  mkdir -p "$tmp/run"; : > "$tmp/run/cache"
  run 0 node power on 2
  expect "W: state not saved:"
  rm -f "$tmp/run/cache"

  #--- autosave merges only the touched node, the desired state of others stays
  fresh "$BMCLI_BOARD"
  run 0 node power on 1,3
  mock reboot cold
  rm -rf "${tmp:?}/run/cache" # tmpfs
  run 0 node power on 4
  expect_file "$BMCLI_STATE_CACHE" "node1_power=on"
  expect_file "$BMCLI_STATE_CACHE" "node4_power=on"
  run 0 board restore
  expect_power 1 on off
  expect_power 4 on

  #--- en reads 1 while the rail is off (undriven line after a BMC boot):
  #    power on must still drive it, an RK1 needs it driven
  fresh "$BMCLI_BOARD"
  mock undriven node3-en 1
  run 0 -v node 3
  expect "node3 off      off   1*"
  run 0 -v node power on 3
  expect_power 3 on off "rail on, en=1"
  run 0 -v node 3
  expect "node3 on       on    1  "
  # rail on and en reads 1, but undriven: on drives it, nothing else
  mock undriven node3-en 1
  mock clear
  run 0 -v node power on 3
  expect_power 3 on on "en=1"
  expect_changes 1
  # off with an undriven 0 drives it
  mock set /sys/bus/platform/devices/node3-power/state disabled
  mock undriven node3-en 0
  run 0 -v node power off 3
  expect_power 3 off off "en=0"

  #--- board sync drives en to match the rails
  fresh "$BMCLI_BOARD"
  run 0 node power on 2
  mock undriven node1-en 1
  mock undriven node2-en 1
  mock undriven node4-en 0
  run 0 board sync
  expect "node1: en=0 (driven)"
  expect "node2: en=1 (driven)"
  expect "node4: en=0 (driven)"
  expect_not "node3: en"
  run 0 -v board
  expect "node1 off      off   0  "
  mock clear
  run 0 board sync
  expect_not "en="
  expect_changes 0

  #--- power shutdown (en as power button, the switch port link drops)
  fresh "$BMCLI_BOARD"
  run 0 node power on 1
  mock set /sys/class/net/node1/carrier 1
  run 0 -v -t node power shutdown 1
  expect_power 1 off on "en pressed 1000ms, link down after 2.0s"
  expect "rail off, en=0)"
  expect_file "$BMCLI_STATE_CACHE" "node1_power=off"
  run 0 -v node 1
  expect "node1 off      off   0  "
  # no link to watch: waits the whole timeout, then off
  run 0 node power on 1
  run 0 -v node power shutdown timeout 5 1
  expect "no link to watch, waited 5s"
  expect "rail off, en=0"
  # link stays up (module ignores the button): forced after the timeout
  run 0 node power on 1
  mock set /sys/class/net/node1/carrier 1
  mock line node1-en 0
  mock line node1-en 1
  run 0 node power shutdown timeout 2 1
  expect_power 1 off on
  expect "W: node1: did not go off in time, power cut"
  # off already: unchanged; dry run changes nothing
  mock clear
  run 0 node power shutdown 1
  expect_power 1 off
  expect_changes 0
  run 0 node power on 1
  mock set /sys/class/net/node1/carrier 1
  mock clear
  run 0 -n node power shutdown 1
  expect "would: gpioset -t0 node1-en=0"
  expect_changes 0
  run 1 node power on timeout 3 1
  expect "timeout only goes with shutdown"
  run 1 node power shutdown timeout x 1
  expect "expected seconds"

  #--- the board lock: one switching command at a time
  if "$LUA" -e 'require("posix.fcntl")' 2> /dev/null; then
    hold() {  # hold <seconds>: the lock held by another process, until ready
      rm -f "$tmp/lock.ready"
      "$LUA" "$tests_dir/lockhold.lua" "$BMCLI_RUN_DIR/lock" "$tmp/lock.ready" "$1" "node power on 4" &
      holder=$!
      i=0; while [ ! -e "$tmp/lock.ready" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    }
    run 0 node power off 2
    hold 5
    mock clear
    run 2 node power on 2
    expect "E: busy: 'node power on 4' (pid $holder) is switching the board, try again"
    expect_changes 0
    # reads and dry runs need no lock
    run 0 node 2
    expect "node2 off"
    run 0 -n node power on 2
    expect "would: "
    # usage errors before the lock
    run 1 node power on
    expect "give the nodes"
    # waiting: in vain, then for a holder that lets go in time
    BMCLI_LOCK_WAIT=0.3 run 2 node msd stop 2
    expect "(pid $holder) is switching the board, try again (waited 0s)"
    BMCLI_LOCK_WAIT=x run 1 node power on 2
    expect "BMCLI_LOCK_WAIT=x, expected seconds"
    kill "$holder" 2> /dev/null; wait "$holder" 2> /dev/null
    # a killed holder leaves no lock
    run 0 node power on 2
    expect_power 2 on off
    hold 0.5
    BMCLI_LOCK_WAIT=5 run 0 node power off 2
    expect_power 2 off on
    wait "$holder" 2> /dev/null
  else
    echo "skip: lock tests, no luaposix"
  fi

  #--- power reset: power cycle, rail off, wait, on again
  fresh "$BMCLI_BOARD"
  run 0 node power on 1,2
  mock clear
  run 0 -v -t node power reset 1
  expect_power 1 on on "rail off, en=0, off 2.0s, rail on, en=1"
  expect_changes 4
  # the order on the hardware: off first, then on
  if mock log | tr '\n' ' ' | grep -q "node1-power/state disabled .*node1-en=0 .*node1-power/state enabled .*node1-en=1"; then ok; else
    current="power reset order"; fail "not off then on: $(mock log | tr '\n' ' ')"; fi
  # the time off: default 2 s plus settle twice, delay overrides it
  t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out")"
  if [ "${t:-0}" -ge 2200 ] && [ "$t" -lt 2300 ]; then ok; else current="power reset time"; fail "took ${t}ms"; fi
  run 0 -t -v node power reset delay 0.5 1
  expect "off 0.5s"
  t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out")"
  if [ "${t:-0}" -ge 700 ] && [ "$t" -lt 800 ]; then ok; else current="power reset delay"; fail "took ${t}ms"; fi
  run 0 -v node 1
  expect "node1 on       on    1  "
  expect_file "$BMCLI_STATE" "node1_power=on"
  # off nodes stay off, all: only the ones that are on are cycled
  mock clear
  run 0 node power reset all
  expect_power 1 on on
  expect_power 2 on on
  expect_power 3 off
  expect_power 4 off
  expect_changes 8
  run 0 -v node 3
  expect "node3 off      off   0  "
  # partial (rail on, en 0) is cycled too and comes back on
  mock set /sys/bus/platform/devices/node3-power/state enabled
  run 0 -v node power reset 3
  expect_power 3 on partial "rail off, off 2.0s, rail on, en=1"
  # dry run: prints the cycle, changes nothing
  mock clear
  run 0 -n node power reset 2
  expect "would: echo disabled > /sys/bus/platform/devices/node2-power/state"
  expect "would: sleep 2000ms"
  expect "would: echo enabled > /sys/bus/platform/devices/node2-power/state"
  expect "would: gpioset -t0 node2-en=1"
  expect_power 2 on on
  expect_changes 0
  run 1 node power on delay 3 1
  expect "delay only goes with reset"
  run 1 node power reset delay x 1
  expect "delay: expected seconds"
  run 1 node power reset timeout 3 1
  expect "timeout only goes with shutdown"

  #--- node msd: RK1 storage as a block device on the BMC
  fresh "$BMCLI_BOARD"
  if [ "$BMCLI_BOARD" = v2_4 ]; then
    run 0 node power on 1
    mock clear
    run 0 -t node msd start 1
    expect "node1: msd /dev/sda mmcblk0 29.1 GiB (rockusb)"
    # the order bmcd uses: off, route, mux, boot pin, settle, on, pin released
    if mock log | tr '\n' ' ' | grep -q "node1-power/state disabled .*gpiochip0:197=1 .*usb-port-power/state disabled .*gpiochip0:195=1 .*node1-rpiboot=1 .*node1-power/state enabled .*node1-en=1 .*node1-rpiboot=0 .*rkdeveloptool db "; then ok; else
      current="msd order"; fail "$(mock log | tr '\n' ' ')"; fi
    t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out")"
    # switched off by msd: settle 0.5 s; the boot pin is held until the USB
    # boot device is there, no fixed time
    if [ "${t:-0}" -ge 500 ] && [ "${t:-0}" -lt 1000 ]; then ok; else current="msd settle"; fail "took ${t}ms"; fi
    # usb-storage's scan delay: 0 while msd starts, then the old value again
    if mock log | tr '\n' ' ' | grep -q "delay_use 0 .*node1-power/state enabled .*delay_use 1"; then ok; else
      current="msd delay_use"; fail "$(mock log | grep delay_use)"; fi
    # the node in msd for the mdev hook
    expect_file "$BMCLI_RUN_DIR/msd" node1
    current="msd delay_use restored"
    if [ "$(mock get /sys/module/usb_storage/parameters/delay_use)" = 1 ]; then ok; else fail "$(mock get /sys/module/usb_storage/parameters/delay_use)"; fi
    run 0 -v node 1
    expect "node1 on       on    1   device 0    115200  4094 -         rockusb"
    run 0 -v board
    expect "node1 on       on    1   device 0    115200  4094 -         rockusb"
    expect_not "node2 off      off   0    msd"
    # the line the mdev hook takes the node in msd from
    run 0 node
    expect "node1: USB 2207:350b, RockChip / USB-MSC"
    if grep -c '^node[0-9]*: USB ' "$tmp/out" | grep -qx 1; then ok; else current="status: one USB line"; fail "$(cat "$tmp/out")"; fi
    # again: already in msd, nothing changes
    mock clear
    run 0 node msd start 1
    expect "node1: msd already, /dev/sda mmcblk0 29.1 GiB (rockusb)"
    expect_changes 0
    # another node while one is in msd: refused
    run 2 node msd 3
    expect "node1 is in msd; Turing Pi 2 (v2.4) routes one node at a time to the BMC (USB mux): bmcli node msd stop 1"
    run 2 node msd start 3
    expect "node1 is in msd"
    # stop: node off, boot pin released
    mock clear
    run 0 node msd stop 1
    expect "node1: msd stopped (power off)"
    expect_changes 4
    current="msd stop: run file emptied"
    if [ -f "$BMCLI_RUN_DIR/msd" ] && [ ! -s "$BMCLI_RUN_DIR/msd" ]; then ok; else fail "$(cat "$BMCLI_RUN_DIR/msd" 2>&1)"; fi
    # node1 starting msd in another shell (claimed in the run file, on, its
    # USB boot device not there yet): msd and inventory of node 3 refused
    run 0 node power on 1
    echo node1 > "$BMCLI_RUN_DIR/msd"
    mock clear
    run 2 node msd 3
    expect "node1 is in msd; Turing Pi 2 (v2.4) routes one node at a time to the BMC (USB mux): bmcli node msd stop 1"
    run 2 node inventory refresh 3
    expect "node1 is in msd"
    expect_changes 0
    # stale (node1 switched off without msd stop): ignored
    run 0 node power off 1
    run 0 -n node msd 3
    expect "node3: msd (dry run)"
    : > "$BMCLI_RUN_DIR/msd"
    run 0 -v node 1
    expect "node1 off      off   0  "
    expect_not "msd"
    mock clear
    run 0 node msd stop 1
    expect "node1: msd stopped"
    expect_not "gadget"
    # the BMC's own USB gadget is not touched
    mock clear
    run 0 node msd start 1
    expect "node1: msd /dev/sda"
    if mock log | grep -q 'usb_gadget'; then current="msd: BMC gadget untouched"; fail "$(mock log | grep usb_gadget)"; else ok; fi
    run 0 node msd stop 1
    # CM4: rpiboot with the msd firmware, the eMMC as RPi-MSD- disk
    mock clear
    run 0 node msd start 3
    expect "node3: msd /dev/sda mmcblk0 59.5 GiB (rpiboot)"
    run 0 -v node 3
    expect "node3 on       on    1   device 0    115200  4094 -         rpiboot"
    if mock log | tr '\n' ' ' | grep -q "gpiochip0:193=1 gpioset gpiochip0:194=1 gpioset gpiochip0:192=0 gpioset gpiochip0:195=0 .*node3-rpiboot=1 .*rpiboot -d /opt/rpiboot/share/rpiboot/msd"; then ok; else
      current="msd cm4"; fail "$(mock log | tr '\n' ' ')"; fi
    if mock log | grep -q rkdeveloptool; then current="msd cm4 rkdeveloptool"; fail "rkdeveloptool called"; else ok; fi
    run 0 node msd stop 3
    expect "node3: msd stopped (power off)"
    # CM4: rpiboot with usbboot mass-storage-gadget64 (0a5c:0104, the
    # disk named in the vendor field)
    mkdir -p "$tmp/mass-storage-gadget64"
    BMCLI_RPIBOOT_DIR="$tmp/mass-storage-gadget64" run 0 node msd start 3
    expect "node3: msd /dev/sda mmcblk0 59.5 GiB (rpiboot)"
    run 0 -v node 3
    expect "node3 on       on    1   device 0    115200  4094 -         rpiboot"
    run 0 node msd stop 3
    # CM4: the mass-storage-gadget64 bootfiles.bin is preferred if present,
    # linked into the run dir; BMCLI_CM4_MSG64="" uses the legacy firmware
    : > "$tmp/msg64.bin"
    mock clear
    BMCLI_PROGRESS=1 BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 -v node msd start 3
    expect "node3: msd /dev/sda mmcblk0 59.5 GiB (rpiboot)"
    expect "mass-storage-gadget64 loaded"
    expect "N: usbboot: node3 rpiboot 0a5c:2711 after "
    expect "N: usbboot: node3 kernel up, "
    if mock log | grep -q "rpiboot -d $tmp/run/rpiboot-msg64"; then ok; else current="msd msg64 dir"; fail "$(mock log | grep rpiboot)"; fi
    current="msd msg64 link"
    if [ "$(readlink "$tmp/run/rpiboot-msg64/bootfiles.bin")" = "$tmp/msg64.bin" ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-msg64")"; fi
    run 0 node msd stop 3
    # again: the link is replaced, also a dangling one
    ln -sfn "$tmp/gone.bin" "$tmp/run/rpiboot-msg64/bootfiles.bin"
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node msd start 3
    expect "node3: msd /dev/sda mmcblk0 59.5 GiB (rpiboot)"
    run 0 node msd stop 3
    mock clear
    BMCLI_CM4_MSG64="" BMCLI_RUN_DIR="$tmp/run" run 0 -v node msd start 3
    expect "node3: msd /dev/sda mmcblk0 59.5 GiB (rpiboot)"
    expect "msd firmware loaded"
    run 0 node msd stop 3
    # BMCLI_RPIBOOT_DIR wins over the gadget
    mock clear
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RPIBOOT_DIR=/opt/rpiboot/share/rpiboot/msd run 0 node msd start 3
    expect "node3: msd /dev/sda mmcblk0 59.5 GiB (rpiboot)"
    run 0 node msd stop 3
    # a node without a module that boots from USB: timeout, left on
    run 2 node msd start 2
    expect "node2: no USB boot device (RK1, CM4, CM5, ORIN) after 15s"
    expect "bmcli node msd stop 2"
    run 0 node msd stop 2
    # CM5 (BCM2712, 0a5c:2712): its own storage gadget, no legacy firmware;
    # a CM5 Lite without storage: the gadget brings no disk
    mock module 2 cm5
    mock emmc 2 0
    mock clear
    BMCLI_CM5_MSG64="$tmp/cm5-none.bin" BMCLI_RUN_DIR="$tmp/run" run 2 node msd start 2
    expect "CM5 (0a5c:2712): no legacy msd firmware, needs its storage gadget: $tmp/cm5-none.bin missing"
    if mock log | grep -q "^rpiboot"; then current="msd CM5 without gadget: no rpiboot"; fail "$(mock log | grep "^rpiboot")"; else ok; fi
    run 0 node msd stop 2
    # without its env: /mmc/<type>/storage-gadget.usbboot.bin, missing
    mock clear
    BMCLI_RUN_DIR="$tmp/run" run 2 node msd start 2
    expect "CM5 (0a5c:2712): no legacy msd firmware, needs its storage gadget: /mmc/CM5/storage-gadget.usbboot.bin missing"
    run 0 node msd stop 2
    # the old names (before 12/2026) still found, with a warning
    mock file /opt/bmcli/lib/CM5.storage-gadget.usbboot.bin cm5
    mock clear
    BMCLI_RUN_DIR="$tmp/run" run 0 node msd start 2
    expect "W: /opt/bmcli/lib/CM5.storage-gadget.usbboot.bin: old name, move it to /opt/bmcli/lib/CM5/storage-gadget.usbboot.bin"
    current="msd CM5 gadget, old name"
    if [ "$(readlink "$tmp/run/rpiboot-msg64.CM5/bootfiles.bin")" = /opt/bmcli/lib/CM5.storage-gadget.usbboot.bin ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-msg64.CM5")"; fi
    run 0 node msd stop 2
    mock file /mmc/TP2/CM5.storage-gadget.usbboot.bin cm5
    mock clear
    BMCLI_RUN_DIR="$tmp/run" run 0 node msd start 2
    expect "W: /mmc/TP2/CM5.storage-gadget.usbboot.bin: old name, move it to /mmc/CM5/storage-gadget.usbboot.bin"
    run 0 node msd stop 2
    mock file /mmc/TP2/CM5.storage-gadget.usbboot.bin ""
    # the image's copy in /opt/bmcli/lib, the one in /mmc preferred
    mock file /opt/bmcli/lib/CM5/storage-gadget.usbboot.bin cm5
    mock clear
    BMCLI_RUN_DIR="$tmp/run" run 0 node msd start 2
    expect_not "old name"
    current="msd CM5 gadget in /opt/bmcli/lib"
    if [ "$(readlink "$tmp/run/rpiboot-msg64.CM5/bootfiles.bin")" = /opt/bmcli/lib/CM5/storage-gadget.usbboot.bin ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-msg64.CM5")"; fi
    run 0 node msd stop 2
    mock file /mmc/CM5/storage-gadget.usbboot.bin cm5
    mock clear
    BMCLI_RUN_DIR="$tmp/run" run 0 node msd start 2
    current="msd CM5 gadget in /mmc"
    if [ "$(readlink "$tmp/run/rpiboot-msg64.CM5/bootfiles.bin")" = /mmc/CM5/storage-gadget.usbboot.bin ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-msg64.CM5")"; fi
    run 0 node msd stop 2
    : > "$tmp/cm5.bin"
    mock clear
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_CM5_MSG64="$tmp/cm5.bin" BMCLI_RUN_DIR="$tmp/run" run 0 -v node msd start 2
    expect "node2: msd no disk (rpiboot)"
    expect "mass-storage-gadget64 loaded"
    if mock log | grep -q "rpiboot -d $tmp/run/rpiboot-msg64.CM5"; then ok; else current="msd CM5 dir"; fail "$(mock log | grep rpiboot)"; fi
    current="msd CM5 link"
    if [ "$(readlink "$tmp/run/rpiboot-msg64.CM5/bootfiles.bin")" = "$tmp/cm5.bin" ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-msg64.CM5")"; fi
    run 0 node msd stop 2
    BMCLI_CM5_MSG64="$tmp/cm5.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node inventory refresh 2
    expect "node2: CM5 BCM2712, RAM 16GiB, serial 8d1e2f3a4b5c6d7e, MAC 2c:cf:67:fb:27:ad, disks -"
    expect_file "$BMCLI_STATE_CACHE" "node2_type=CM5"
    run 0 node inventory show 2
    expect "    TYPE       CM5"
    expect "    CHIP       BCM2712"
    expect "    RAM        16GiB"
    expect "    SERIAL     8d1e2f3a4b5c6d7e"
    expect "    MAC        2c:cf:67:fb:27:ad"
    expect "    MODEL      Raspberry Pi Compute Module 5 Lite Rev 1.0"
    expect "    DISK       -"
    mock emmc 2 1
    mock module 2 none
    # the slot empty again: its inventory removed
    run 2 node inventory refresh 2
    run 0 node msd stop 2
    if grep -q "^node2_" "$BMCLI_STATE_CACHE"; then current="inventory CM5: gone"; fail "$(grep ^node2_ "$BMCLI_STATE_CACHE")"; else ok; fi
    # Jetson Orin NX 16GB (RCM 0955:7323, NX16): l4tboot loads the ORIN
    # storage gadget of its variant (/mmc/ORIN/storage-gadget.NX16.usbboot/);
    # on a failure it is switched off (else it boots its own OS)
    mock module 2 orin
    mock clear
    run 2 node msd start 2
    expect "ORIN NX16 (0955:7323): no storage gadget, /mmc/ORIN/storage-gadget.NX16.usbboot/rcmbootcmd.txt missing"
    expect ", node switched off"
    if mock log | grep -q "^l4tboot"; then current="msd ORIN without gadget: no l4tboot"; fail "$(mock log | grep "^l4tboot")"; else ok; fi
    run 0 node 2
    expect "node2 off"
    mock file /mmc/ORIN/storage-gadget.NX16.usbboot/rcmbootcmd.txt x
    mock file /mock/l4tboot_fail "E: blob: bulk out timed out"
    mock clear
    run 2 node msd start 2
    expect "l4tboot: E: blob: bulk out timed out, node switched off"
    run 0 node 2
    expect "node2 off"
    mock file /mock/l4tboot_fail ""
    mock clear
    BMCLI_PROGRESS=1 run 0 -v node msd start 2
    expect "node2: msd /dev/sd"
    expect "nvme0n1 476.9 GiB, /dev/sd"
    expect "mtdblock0 64 MiB (tegrarcm)"
    expect "disks nvme0n1:476.9GiB:nvme,mtdblock0:64MiB:mtd"
    expect "ORIN storage gadget (NX16) loaded"
    expect "N: usbboot: node2 tegrarcm 0955:7323 after "
    expect "I: node2: waiting for its disks (timeout 30s)"
    if mock log | grep -q "^l4tboot -C /mmc/ORIN/storage-gadget.NX16.usbboot -p 2-1"; then ok; else current="msd ORIN l4tboot"; fail "$(mock log | grep l4tboot)"; fi
    expect_file "$BMCLI_STATE_CACHE" "node2_type=ORIN"
    run 0 node inventory show 2
    expect "    TYPE       ORIN"
    expect "    CHIP       TEGRA234"
    expect "    RAM        16GiB"
    expect "    SERIAL     1424123456789"
    expect "    MODEL      NVIDIA Jetson Orin NX Engineering Reference Developer Kit Super"
    expect "    DISK       mtdblock0    64MiB mtd"
    expect "    DISK       nvme0n1   476.9GiB nvme"
    # metrics: MiB/GiB in the inventory as bytes
    run 0 board metrics
    expect '{"labels":{"disk":"mtdblock0","kind":"mtd","node":"node2"},"value":67108864}'
    expect '{"labels":{"disk":"nvme0n1","kind":"nvme","node":"node2"},"value":512067475866}'
    run 0 node msd stop 2
    # BMCLI_ORIN_GADGET: that dir
    mock file /tmp/orin-test/rcmbootcmd.txt x
    mock clear
    BMCLI_ORIN_GADGET=/tmp/orin-test run 0 node msd start 2
    if mock log | grep -q "^l4tboot -C /tmp/orin-test "; then ok; else current="msd ORIN env"; fail "$(mock log | grep l4tboot)"; fi
    run 0 node msd stop 2
    # only the storage gadget
    mock clear
    run 2 node boot sbc ORIN netgrub 2
    expect "boot netgrub: no netgrub image (/mmc/ORIN/netgrub.usbboot.bin)"
    mock file /mmc/RK1/netgrub.usbboot.bin rk1
    run 2 node boot netgrub 2
    expect "ORIN: only the storage gadget, no netgrub image (tegrarcm), node switched off"
    mock file /mmc/RK1/netgrub.usbboot.bin ""
    # boot storage-gadget: found as the variant dirs, booted without msd
    run 0 node boot sbc ORIN storage-gadget 2
    expect "node2: storage-gadget booted (ORIN, tegrarcm)"
    run 0 node msd stop 2
    # older Jetsons (Xavier NX 0955:7e19): not supported, off
    mock module 2 xaviernx
    mock clear
    run 2 node msd start 2
    expect "Jetson Xavier NX (0955:7e19): not supported, only Jetson Orin NX / Orin Nano (Tegra234), node switched off"
    run 0 node 2
    expect "node2 off"
    mock file /mmc/ORIN/storage-gadget.NX16.usbboot/rcmbootcmd.txt ""
    mock file /tmp/orin-test/rcmbootcmd.txt ""
    mock module 2 none
    run 2 node inventory refresh 2
    run 0 node msd stop 2
    # boot netgrub: the image of the module's type, the node stays on
    # (v2.4: its USB released)
    mock clear
    run 2 node boot netgrub 3
    expect "boot netgrub: no netgrub image (/mmc/<type>/netgrub.usbboot.bin)"
    expect_changes 0
    mock file /mmc/RK1/netgrub.usbboot.bin rk1
    run 2 node boot netgrub 3
    expect "CM4: no netgrub image: /mmc/CM4/netgrub.usbboot.bin missing"
    run 0 node power 3
    expect_not "node3 on"
    mock file /mmc/CM4/netgrub.usbboot.bin cm4
    BMCLI_RUN_DIR="$tmp/run" run 0 -v node boot netgrub 3
    expect "node3: netgrub booted (CM4, rpiboot)"
    expect "netgrub loaded"
    current="boot netgrub CM4 link"
    if [ "$(readlink "$tmp/run/rpiboot-netgrub.CM4/bootfiles.bin")" = /mmc/CM4/netgrub.usbboot.bin ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-netgrub.CM4")"; fi
    if [ "$BMCLI_BOARD" = v2_4 ]; then
      expect "usb released"
      run 0 node power 3
      expect "node3 on"
      # one node on the mux: refused while it is in msd
      BMCLI_CM4_MSG64="$tmp/msg64.bin" run 0 node msd start 3
      run 2 node boot netgrub 1
      expect "node3 is in msd"
      run 1 node boot netgrub 1 3
      expect "give one node"
      run 0 node msd stop 3
    else
      run 0 node power 3
      expect "node3 on"
      run 0 node power off 3
    fi
    # boot [sbc SBC] IMG: any usbboot image of the type, SBC checked
    mock clear
    run 2 node boot sbc RK1 netgrub 3
    expect "node3 presents a CM4 (rpiboot), not a RK1"
    run 0 node power 3
    expect_not "node3 on"
    mock file /mmc/CM4/netgrub.usbboot.bin ""
    mock clear
    run 2 node boot sbc cm4 netgrub 3
    expect "boot netgrub: no netgrub image (/mmc/CM4/netgrub.usbboot.bin), none there"
    expect_changes 0
    run 2 node boot sbc CM4 netgrub 1
    expect "none there"
    mock file /mmc/CM4/netgrub.usbboot.bin cm4
    mock file /opt/bmcli/lib/CM4/rescue.usbboot.bin cm4
    run 1 node boot 3
    expect "boot: give the image (netgrub, rescue"
    run 1 node boot sbc RK1 3
    expect "boot: give the image (netgrub) and the nodes"
    # the storage gadget too, as any other image (no msd bookkeeping)
    mock file /mmc/CM4/storage-gadget.usbboot.bin cm4
    BMCLI_RUN_DIR="$tmp/run" run 0 node boot stor 3
    expect "node3: storage-gadget booted (CM4, rpiboot)"
    current="boot storage-gadget CM4 link"
    if [ "$(readlink "$tmp/run/rpiboot-storage-gadget.CM4/bootfiles.bin")" = /mmc/CM4/storage-gadget.usbboot.bin ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-storage-gadget.CM4")"; fi
    run 0 node power off 3
    mock file /mmc/CM4/storage-gadget.usbboot.bin ""
    run 1 node boot ../x 3
    expect "boot: invalid image name '../x'"
    run 1 node boot test/../../x 3
    expect "boot: invalid image name 'test/../../x'"
    run 1 node boot test/ 3
    expect "boot: invalid image name 'test/'"
    # an image below the SBC dir: by its name relative to it
    mock file /mmc/CM4/test/try.usbboot.bin cm4
    BMCLI_RUN_DIR="$tmp/run" run 0 node boot test/try 3
    expect "node3: test/try booted (CM4, rpiboot)"
    current="boot test/try CM4 link"
    if [ "$(readlink "$tmp/run/rpiboot-test_try.CM4/bootfiles.bin")" = /mmc/CM4/test/try.usbboot.bin ]; then ok; else fail "$(ls -l "$tmp/run")"; fi
    run 0 node power off 3
    mock file /mmc/CM4/test/try.usbboot.bin ""
    run 1 node boot netgrub rescue 3
    expect "boot: two images given, 'netgrub' and 'rescue'"
    run 1 node boot sbc CM6 netgrub 3
    expect "sbc: expected RK1, CM4, CM5, ORIN, got 'CM6'"
    run 1 node boot netgrub 3 sbc
    expect "sbc: expected RK1, CM4, CM5, ORIN"
    BMCLI_RUN_DIR="$tmp/run" run 0 node boot 3 r
    expect "node3: rescue booted (CM4, rpiboot)"
    current="boot rescue CM4 link"
    if [ "$(readlink "$tmp/run/rpiboot-rescue.CM4/bootfiles.bin")" = /opt/bmcli/lib/CM4/rescue.usbboot.bin ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-rescue.CM4")"; fi
    run 0 node power off 3
    run 0 node boot sbc CM4 3 netgrub.usbboot.bin
    expect "node3: netgrub booted (CM4, rpiboot)"
    run 0 node power off 3
    mock file /opt/bmcli/lib/CM4/rescue.usbboot.bin ""
    mock clear
    run 0 node boot netgrub 1
    expect "node1: netgrub booted (RK1, rockusb)"
    if mock log | grep -q "rkdeveloptool db /mmc/RK1/netgrub.usbboot.bin"; then ok; else
      current="boot netgrub RK1 db"; fail "$(mock log | grep rkdeveloptool)"; fi
    run 0 node power off 1
    run 0 -n node boot netgrub 1
    expect "node1: boot netgrub (dry run)"
    mock file /mmc/RK1/netgrub.usbboot.bin ""
    mock file /mmc/CM4/netgrub.usbboot.bin ""
    # boot files missing
    BMCLI_RPIBOOT_DIR=/nonexistent run 2 node msd start 3
    expect "rpiboot: /nonexistent missing"
    run 0 node msd stop 3
    # dry run: prints the sequence, changes nothing
    mock clear
    run 0 -n node msd start 1
    expect "would: gpioset -t0 -c gpiochip0 193=0 194=0 192=1 195=1"
    expect "would: gpioset -t0 node1-rpiboot=0"
    expect "node1: msd (dry run)"
    expect_changes 0
  else
    # v2.5: every node on its hub port, several in msd at once
    fresh "$BMCLI_BOARD"
    run 0 node msd
    expect "USB: hub to the USB-C port, node 1 on the hub"
    expect "node1 off      -      0    115200  4094 -         -"
    mock sata 3 1
    : > "$tmp/msg64.bin"
    : > "$tmp/RK1.mass-storage-gadget64.bin"
    export BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RK1_GADGET="$tmp/RK1.mass-storage-gadget64.bin"
    mock clear
    run 0 -v node msd 3
    expect "node3: msd /dev/sde mmcblk0 59.5 GiB, /dev/sdf sda 465.8 GiB (rpiboot)"
    expect "I: node3: usb to bmc, usb boot, power on"
    expect_not "usb mux"
    # only node 3's boot pin, rpiboot only on its hub port
    if mock log | grep -q "rpiboot -d .* -p 2-1.3"; then ok; else current="msd v2.5: rpiboot -p"; fail "$(mock log | grep rpiboot)"; fi
    if mock log | grep -q "node[124]-rpiboot\|usbotg-dev\|usb-port-power"; then current="msd v2.5: other lines"; fail "$(mock log)"; else ok; fi
    # no run file on v2.5: the mdev hook takes the node from the hub port
    if ls "$BMCLI_RUN_DIR"/msd.node* > /dev/null 2>&1 || grep -qs node3 "$BMCLI_RUN_DIR/msd"; then
      current="msd v2.5: no run file"; fail "$(ls "$BMCLI_RUN_DIR")"; else ok; fi
    # node 1 on its USB-A port: msd switches it to the hub
    mock line gpiochip0:192 1
    mock line gpiochip0:193 1
    run 0 node msd
    expect "USB: hub 2-1 to the BMC, node 1 on its USB-A port"
    mock clear
    run 0 -v node msd 1
    expect "node1: msd /dev/sda mmcblk0 29.1 GiB (rockusb)"
    expect "node1 usb to the hub"
    if mock log | grep -q "gpioset gpiochip0:192=0"; then ok; else current="msd v2.5: node 1 to the hub"; fail "$(mock log)"; fi
    # both in msd, each with its disks
    run 0 node msd
    expect "USB: hub 2-1 to the BMC, node 1 on the hub"
    expect "node1 on       -      0    115200  4094 -         rockusb 1d6b:0104, 1 disk"
    expect "node3 on       -      0    115200  4094 -         rpiboot 0a5c:0104, 2 disks"
    expect "node1 /dev/sda  mmcblk0    mmc  29.1 GiB   1d6b:0104"
    expect "node3 /dev/sdf  sda        sata 465.8 GiB  0a5c:0104"
    run 0 node msd status 3
    expect "node3 /dev/sde  mmcblk0"
    expect_not "/dev/sda "
    # inventory of a node while another is in msd: no refusal
    run 0 node inventory refresh 3
    expect "node3: CM4 BCM2711, RAM 8GiB, serial 10000000a1b2c3d4, MAC e4:5f:01:a1:b2:c3, disks mmcblk0:59.5GiB:mmc,sda:465.8GiB:sata"
    run 0 node msd 3
    expect "node3: msd already, /dev/sde mmcblk0 59.5 GiB, /dev/sdf sda 465.8 GiB (rpiboot)"
    run 0 node msd stop 1,3
    expect "node1: msd stopped (power off)"
    expect "node3: msd stopped (power off)"
    run 0 node msd
    expect "node1 off      -      0    115200  4094 -         -"
    expect_not "disk"
    # several nodes in one call, one after the other
    run 0 node msd start 1,3
    expect "node1: msd /dev/sda mmcblk0 29.1 GiB (rockusb)"
    expect "node3: msd /dev/sde mmcblk0 59.5 GiB, /dev/sdf sda 465.8 GiB (rpiboot)"
    run 0 node msd stop all
    expect "node4: msd stopped"
    # rkdeveloptool loads one Rockusb device at a time: an RK1 on the
    # usbplug loader blocks the next one, the gadget does not
    mock module 4 rk1
    BMCLI_RK1_GADGET="" run 0 node msd 1
    expect "node1: msd /dev/sda mmcblk0 29.1 GiB (rockusb)"
    run 2 node msd 4
    expect "node4: 2 Rockusb devices, rkdeveloptool loads one at a time"
    expect "bmcli node msd stop 1"
    # node 4 is left on in maskrom: inventory of node 1 (in msd, usbplug)
    # does not run rci/rfi while it is a Rockusb device too
    BMCLI_RK1_GADGET="" run 0 node inventory refresh 1
    expect "node1: RK1, disks mmcblk0:29.1GiB"
    expect "W: node1: not read, rkdeveloptool talks to one Rockusb device at a time, node4 too"
    run 0 node msd stop 4
    # the gadget leaves no Rockusb device behind: the next RK1 loads
    run 0 node msd stop 1
    run 0 node msd 4
    expect "node4: msd /dev/sdg mmcblk0 29.1 GiB (rockusb)"
    BMCLI_RK1_GADGET="" run 0 node msd 1
    expect "node1: msd /dev/sda mmcblk0 29.1 GiB (rockusb)"
    run 0 node msd
    expect "node1 on       -      0    115200  4094 -         rockusb 2207:350b, 1 disk"
    expect "node4 on       -      0    115200  4094 -         rockusb 1d6b:0104, 1 disk"
    run 0 node msd stop 1,4
    mock module 4 none
    mock sata 3 0
    unset BMCLI_CM4_MSG64 BMCLI_RK1_GADGET
    # dry run: only node 1's lines
    mock clear
    run 0 -n node msd start 1
    expect "would: gpioset -t0 -c gpiochip0 194=1"
    expect "would: gpioset -t0 -c gpiochip0 192=0 193=0"
    expect "would: gpioset -t0 node1-rpiboot=1"
    expect "node1: msd (dry run)"
    expect_changes 0
  fi
  #--- msd status: USB routing, the disks of the node in msd
  if [ "$BMCLI_BOARD" = v2_4 ]; then
    fresh "$BMCLI_BOARD"
    run 0 node msd
    expect "USB: to the USB-A port, no node selected (USB-A port power"
    expect "node1 off      host   0    115200  4094 -         -"
    expect_not "EXPORT"
    mock sata 3 1
    : > "$tmp/msg64.bin"
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node msd start 3
        run 0 node msd
    expect "USB: to the BMC, node3 selected (USB-A port power disabled)"
    expect "node3 on       device 0    115200  4094 -         rpiboot 0a5c:0104, 2 disks"
    expect "node3: USB 0a5c:0104, Raspberry Pi / CM4 storage gadget, serial 10000000a1b2c3d4, config ACM+MSD;rev=d03141"
    expect "node1 off      device 0    115200  4094 -         -"
    expect "node3 /dev/sda  mmcblk0    mmc  59.5 GiB   0a5c:0104  -                    mmcblk0"
    expect "node3 /dev/sdb  sda        sata 465.8 GiB  0a5c:0104  -                    sda"
    run 0 -v node
    expect "node3 on       on    1   device 0    115200  4094 -         rpiboot"
    run 0 node msd status 3
    expect "node3 /dev/sdb  sda"
    expect_not "node1"
    # other nodes only: no disk table
    run 0 node msd status 1,2
    expect "node1 off"
    expect_not "/dev/sdb"
    run 0 node msd stop 3
    run 0 node msd
    expect "node3 off      device 0    115200  4094 -         routed, no USB boot device"
    expect_not "/dev/sda"
    mock sata 3 0
    # RK1: one disk, its name from the driver
    run 0 node msd start 1
    run 0 node msd status 1
    expect "node1 on       device 0    115200  4094 -         rockusb 2207:350b, 1 disk"
    expect "node1: USB 2207:350b, RockChip / USB-MSC, serial rockchip"
    expect "node1 /dev/sda  mmcblk0    -    29.1 GiB   2207:350b  -                    Rockusb device"
    run 0 node msd stop 1
  fi
  #--- msd NODE: start; inventory
  if [ "$BMCLI_BOARD" = v2_4 ]; then
    fresh "$BMCLI_BOARD"
    run 0 -v node msd 1
    expect "node1: msd /dev/sda mmcblk0 29.1 GiB (rockusb)"
    # msd start stores the inventory as inventory refresh does
    expect "I: inventory node1: RK1 RK3588, disks mmcblk0:29.1GiB"
    expect_file "$BMCLI_STATE_CACHE" "node1_type=RK1"
    expect_file "$BMCLI_STATE_CACHE" 'node1_flash="eMMC SAMSUNG 29820 MiB"'
    expect_file "$BMCLI_STATE_CACHE" "node1_disks=mmcblk0:29.1GiB"
    # already in msd: no rkdeveloptool again (it unbinds the disk), chip
    # and flash kept
    mock clear
    run 0 node msd 1
    expect "node1: msd already"
    expect_changes 0
    expect_file "$BMCLI_STATE_CACHE" 'node1_flash="eMMC SAMSUNG 29820 MiB"'
    run 0 node msd stop 1
    # the CM4 with the legacy msd firmware: type only, its warning shown
    run 0 node msd 3
    expect "W: node3: legacy msd firmware: no type, RAM and serial"
    expect_file "$BMCLI_STATE_CACHE" "node3_type=CM4"
    run 0 node msd stop 3
    # inventory: refused while on, booted into msd and off again
    run 0 node power on 1
    run 2 node inventory refresh 1
    expect "node1 is on: inventory boots it into msd, switch it off first"
    run 0 node power off 1
    mock clear
    run 0 -v node inventory refresh 1
    expect "node1: RK1 RK3588, disks mmcblk0:29.1GiB"
    expect "I: node1: eMMC SAMSUNG 29820 MiB"
    if mock log | tr '\n' ' ' | grep -q "rockusb/unbind 2-1:1.0 .*rkdeveloptool rci .*rkdeveloptool rfi .*rockusb/bind 2-1:1.0"; then ok; else
      current="inventory: rkdeveloptool with the driver unbound"; fail "$(mock log | tr '\n' ' ')"; fi
    run 0 -v node 1
    expect "node1 off      off   0  "
    expect_not "msd"
    expect_file "$BMCLI_STATE_CACHE" "node1_type=RK1"
    expect_file "$BMCLI_STATE_CACHE" 'node1_flash="eMMC SAMSUNG 29820 MiB"'
    # progress: "N: ..." the changes, "I: ..." the waits, as it goes, on a
    # terminal (here forced); not when stdout is no terminal
    expect_not "I: node1: off, booting it into msd"
    BMCLI_PROGRESS=1 run 0 node inventory refresh 1
    expect "I: node1: off, booting it into msd to read the module"
    expect "N: usb: node1 to the BMC, boot pin set"
    expect "N: power: node1 off -> on (rail on, en=1)"
    expect "I: node1: waiting for its USB boot device (timeout 15s)"
    expect "N: usb: node1 boot pin released"
    expect "N: usbboot: node1 rockusb 2207:350b after "
    expect "I: node1: waiting for its disks (timeout 30s)"
    expect "N: usbboot: node1 usbplug up, "
    expect "I: node1: reading the module (rockusb)"
    expect "N: power: node1 on -> off (rail off, en=0)"
    expect "N: usb: node1 out of msd, boot pin released"
    expect_not "up to"
    expect "node1: RK1 RK3588, disks mmcblk0:29.1GiB"
    # msd start and stop: the same lines
    BMCLI_PROGRESS=1 run 0 node msd start 1
    expect "N: usb: node1 to the BMC, boot pin set"
    expect "N: power: node1 off -> on"
    expect "N: usbboot: node1 usbplug up, "
    expect "node1: msd /dev/sda"
    BMCLI_PROGRESS=1 run 0 node msd stop 1
    expect "N: power: node1 on -> off"
    expect "N: usb: node1 out of msd, boot pin released"
    # syslog: the changes only (no waits), "<local0.notice>... bmcli[pid]: ..."
    if "$LUA" -e 'require("posix.sys.socket")' 2> /dev/null; then
      rm -f "$tmp/log.sock" "$tmp/log.txt"
      "$LUA" "$tests_dir/syslogd.lua" "$tmp/log.sock" "$tmp/log.txt" 10 &
      logd=$!
      i=0; while [ ! -S "$tmp/log.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
      BMCLI_SYSLOG=yes BMCLI_SYSLOG_SOCKET="$tmp/log.sock" run 0 node inventory refresh 1
      expect_not "I: "
      kill "$logd" 2> /dev/null; wait "$logd" 2> /dev/null
      cp "$tmp/log.txt" "$tmp/out"
      expect "<133>"
      expect "bmcli["
      expect "]: usb: node1 to the BMC, boot pin set"
      expect "]: power: node1 off -> on (rail on, en=1)"
      expect "]: usbboot: node1 usbplug up, "
      expect "]: power: node1 on -> off"
      expect_not "waiting"
      expect_not "reading the module"
      # facility from the config file; a broken one refused
      printf 'syslog=yes\nsyslog_facility=local7.notice\nsyslog_socket=%s\n' "$tmp/log.sock" > "$BMCLI_CONF"
      rm -f "$tmp/log.sock" "$tmp/log.txt"
      "$LUA" "$tests_dir/syslogd.lua" "$tmp/log.sock" "$tmp/log.txt" 10 &
      logd=$!
      i=0; while [ ! -S "$tmp/log.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
      run 0 node power on 2
      kill "$logd" 2> /dev/null; wait "$logd" 2> /dev/null
      cp "$tmp/log.txt" "$tmp/out"
      expect "<189>"
      expect "]: power: node2 off -> on"
      run 0 node power off 2
      # facility.level: from info on also the waits, as info (local0 = 16)
      printf 'syslog=yes\nsyslog_facility=local0.info\nsyslog_socket=%s\n' "$tmp/log.sock" > "$BMCLI_CONF"
      rm -f "$tmp/log.sock" "$tmp/log.txt"
      "$LUA" "$tests_dir/syslogd.lua" "$tmp/log.sock" "$tmp/log.txt" 10 &
      logd=$!
      i=0; while [ ! -S "$tmp/log.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
      run 0 node inventory refresh 1
      kill "$logd" 2> /dev/null; wait "$logd" 2> /dev/null
      cp "$tmp/log.txt" "$tmp/out"
      expect "<133>"
      expect "<134>"
      expect "]: node1: waiting for its USB boot device"
      printf 'syslog=yes\nsyslog_facility=local0.loud\n' > "$BMCLI_CONF"
      run 2 node
      expect "unknown facility[.level] 'local0.loud'"
      printf 'syslog=yes\nsyslog_facility=nosuch\n' > "$BMCLI_CONF"
      run 2 node
      expect "unknown facility[.level] 'nosuch'"
      # syslog on, luaposix missing: refused before anything is done
      printf 'syslog=yes\nsyslog_socket=%s\n' "$tmp/none.sock" > "$BMCLI_CONF"
      LUA_CPATH_5_4="$tmp/nosuch/?.so" run 2 node power on 2
      expect "E: syslog is on, but luaposix is missing: install lua5.4-posix"
      expect_not "  STATE: on # < off"
      run 0 node 2
      expect "node2 off"
      # no syslogd listening: one warning, the switch works
      printf 'syslog=yes\nsyslog_socket=%s\n' "$tmp/none.sock" > "$BMCLI_CONF"
      run 0 node power on 2
      expect "W: syslog: $tmp/none.sock"
      expect_power 2 on off
      run 0 node power off 2
      rm -f "$BMCLI_CONF"
    else
      echo "skip: syslog tests, no luaposix"
    fi
    BMCLI_PROGRESS=0 run 0 node inventory refresh 1
    expect_not "I: "
    BMCLI_PROGRESS=1 run 0 node power reset 1
    expect_not "I: "
    expect_not "N: "
    # log levels: BMCLI_LOG_LEVEL instead of terminal/progress; -v raises
    # stderr to info also without a terminal
    BMCLI_PROGRESS=1 BMCLI_LOG_LEVEL=notice run 0 node inventory refresh 1
    expect "N: power: node1 off -> on"
    expect_not "I: "
    BMCLI_PROGRESS=0 run 0 -v node inventory refresh 1
    expect "I: node1: waiting for its USB boot device"
    expect "N: usb: node1 to the BMC, boot pin set"
    BMCLI_PROGRESS=1 BMCLI_LOG_LEVEL=warn run 0 node inventory refresh 1
    expect_not "N: "
    expect_not "I: "
    BMCLI_LOG_LEVEL=loud run 2 node
    expect "unknown log level 'loud'"
    expect "(env BMCLI_LOG_LEVEL)"
    # CM4 with the storage gadget: from its USB strings; one in msd stays
    mock sata 3 1
    : > "$tmp/msg64.bin"
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node msd 3
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node inventory refresh 3
    expect "node3: CM4 BCM2711, RAM 8GiB, serial 10000000a1b2c3d4, MAC e4:5f:01:a1:b2:c3, disks mmcblk0:59.5GiB:mmc,sda:465.8GiB:sata"
    run 0 -v node 3
    expect "node3 on       on    1   device 0    115200  4094 -         rpiboot"
    run 2 node inventory refresh 1
    expect "node3 is in msd; Turing Pi 2 (v2.4) routes one node at a time"
    # mem= from the gadget: digits only, bounded (security audit run-2:
    # "mem=1e30" looped forever under the board lock)
    current="ram_of_kb: bounded"
    if LIB="$tests_dir/../lib" timeout 10 "$LUA" -e 'package.path = os.getenv("LIB") .. "/?.lua;" .. package.path
      local r = require("bmcli.ops").ram_of_kb
      assert(r("7998084") == "8GiB" and r(16063212) == "16GiB" and r("512000") == "500MiB")
      for _, v in ipairs({ "1e30", "4.8e21", "1e400", "99999999999999999999999", "4.5", "-5", "0x10", "" }) do
        assert(r(v) == nil, v)
      end' > "$tmp/out" 2>&1; then ok; else fail "see above"; fi
    # a node's USB serial with newlines: one state value, no lines of its
    # own (security audit run-2: it set other nodes' power, uplink VLANs)
    mock file /sys/bus/usb/devices/2-1/serial "$(printf 'x\nnode1_power=on\nzz=y')"
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node inventory refresh 3
    expect_file "$BMCLI_STATE_CACHE" 'node3_serial="x_node1_power=on_zz=y"'
    current="state: no line from a node's string"
    if grep -q '^node1_power=on$\|^zz=' "$BMCLI_STATE_CACHE"; then fail "$(cat "$BMCLI_STATE_CACHE")"; else ok; fi
    # a node's USB serial with an ESC sequence: not on the terminal
    mock file /sys/bus/usb/devices/2-1/serial "$(printf 'x\033[2Jy')"
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node inventory refresh 3
    run 0 node 3
    expect "serial x_[2Jy"
    current="usb strings: no ESC in the output"
    if grep -q "$(printf '\033')" "$tmp/out"; then fail "ESC printed"; else ok; fi
    mock file /sys/bus/usb/devices/2-1/serial 10000000a1b2c3d4
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node inventory refresh 3
    run 0 node msd stop 3
    mock sata 3 0
    # inventory: status, the table of all nodes; -v changes nothing
    run 0 node inventory
    expect "NODE  TYPE   RAM    DISK      KIND SIZE      COLLECTED"
    expect "node1 RK1    -      mmcblk0   -    29.1GiB   20"
    expect "node3 CM4    8GiB   mmcblk0   mmc  59.5GiB   20"
    expect "node3 -      -      sda       sata 465.8GiB  -"
    expect "node2 -      -      -         -    -         -"
    expect_not "CHIP"
    expect_file "$BMCLI_STATE_CACHE" "node3_mac=e4:5f:01:a1:b2:c3"
    run 0 -v node inventory
    expect_not "CHIP"
    expect_not "I: node"
    for a in status list st l; do
      run 0 node inventory $a 3
      expect "node3 CM4    8GiB"
      expect_not "node1"
    done
    # inventory NODES: show, no refresh
    mock clear
    run 0 node inventory 3
    expect "    TYPE       CM4"
    if [ -n "$(mock log)" ]; then current="inventory NODES: no switching"; fail "$(mock log | tr '\n' ' ')"; else ok; fi
    run 1 node inventory refresh
    expect "inventory refresh: give the nodes"
    run 1 node inventory up
    expect "inventory refresh: give the nodes"
    run 1 node inventory refresh show 3
    expect "both refresh and show given"
    # show: the node as headline, then all its keys
    run 0 node inventory show 3
    expect_not "KEY"
    expect "node3:         # -- updated last: 20"
    expect "    TYPE       CM4"
    expect "    CHIP       BCM2711"
    expect "    MODEL      Raspberry Pi Compute Module 4 Rev 1.1"
    expect "    RAM        8GiB"
    expect "    SERIAL     10000000a1b2c3d4"
    expect "    MAC        e4:5f:01:a1:b2:c3"
    expect "    FLASH      -"
    expect "    DISK       mmcblk0   59.5GiB mmc"
    expect "    DISK       sda      465.8GiB sata"
    # shortest device name first
    current="inventory show: disks by name length"
    if [ "$(grep DISK "$tmp/out" | awk '{ print $2 }' | tr '\n' ' ')" = "sda mmcblk0 " ]; then ok; else fail "order"; fi
    expect_not "COLLECTED"
    expect_not "node1"
    run 0 node inventory sh 1
    expect "    FLASH      eMMC SAMSUNG 29820 MiB"
    expect "    DISK       mmcblk0  29.1GiB -"
    # several nodes: a block each; a node without one only warned
    run 0 node inventory show 1-3
    expect "node1:"
    expect "node3:"
    expect "W: node2: no inventory stored ('inventory refresh 2' collects it)"
    run 1 node inventory show 2
    expect "W: node2: no inventory stored"
    expect "nothing stored for the nodes given"
    run 1 node inventory show
    expect "inventory show: give the nodes"
    # the status shows the known inventory, only of the nodes that have one
    run 0 node
    expect "NODE  TYPE   RAM    DISK      KIND SIZE      COLLECTED"
    expect "node1 RK1    -      mmcblk0   -    29.1GiB   20"
    expect "node3 CM4    8GiB   mmcblk0   mmc  59.5GiB   20"
    expect "node3 -      -      sda       sata 465.8GiB  -"
    # CHIP, SERIAL and MAC only in inventory show
    expect_not "CHIP"
    expect_not "10000000a1b2c3d4"
    expect_not "e4:5f:01:a1:b2:c3"
    expect_not "node2 -      -       -"
    run 0 node 1
    expect "node1 RK1    -"
    expect_not "node3 CM4"
    run 0 board
    expect "node3 CM4    8GiB"
    expect "node3 -      -      sda       sata 465.8GiB  -"
    # a disk gone: the new inventory has only the ones there
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node inventory refresh 3
    expect "disks mmcblk0:59.5GiB:mmc"
    expect_not "sda"
    if grep -q "^node3_disks=.*sda" "$BMCLI_STATE_CACHE"; then current="inventory: disk gone"; fail "sda kept"; else ok; fi
    # the module gone: its stale inventory removed
    mock module 3 none
    run 2 node inventory refresh 3
    expect "node3: no module found (no USB boot device after 15s), switched off"
    expect_not "left on"
    expect "W: node3: stale inventory removed from the state"
    if grep -q "^node3_" "$BMCLI_STATE_CACHE"; then current="inventory: module gone"; fail "$(grep ^node3_ "$BMCLI_STATE_CACHE")"; else ok; fi
    expect_file "$BMCLI_STATE_CACHE" "node1_type=RK1"
    run 0 node
    expect_not "node3 CM4"
    # again: nothing left to remove, no warning
    run 2 node inventory refresh 3
    expect_not "stale"
    run 0 node msd stop 3
    mock module 3 cm4
    # a CM4 without eMMC and nothing attached: the gadget has no disk, the
    # module is known, its disks gone; no wait for a disk that never comes
    mock emmc 3 0
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 -t node msd start 3
    expect "node3: msd no disk (rpiboot)"
    t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out" | head -1)"
    if [ -n "$t" ] && [ "$t" -lt 5000 ]; then ok; else current="msd: no disk, no wait"; fail "took ${t}ms"; fi
    run 0 node msd stop 3
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node inventory up 3
    expect "node3: CM4 BCM2711, RAM 8GiB, serial 10000000a1b2c3d4, MAC e4:5f:01:a1:b2:c3, disks -"
    expect_file "$BMCLI_STATE_CACHE" "node3_type=CM4"
    if grep -q "^node3_disks" "$BMCLI_STATE_CACHE"; then current="inventory: no disk"; fail "node3_disks set"; else ok; fi
    run 0 node 3
    expect "node3 CM4    8GiB   -         -    -         20"
    mock emmc 3 1
    # the legacy msd firmware: type only
    BMCLI_CM4_MSG64="" run 0 node inventory refresh 3
    expect "node3: CM4, disks mmcblk0:59.5GiB"
    expect "W: node3: legacy msd firmware"
    expect_file "$BMCLI_STATE_CACHE" "node3_type=CM4"
    if grep -q node3_serial "$BMCLI_STATE_CACHE"; then current="inventory: old keys replaced"; fail "node3_serial kept"; else ok; fi
    # board save keeps the inventory, restore ignores it
    run 0 board save
    expect_file "$BMCLI_STATE" "node1_type=RK1"
    expect_file "$BMCLI_STATE" 'node1_flash="eMMC SAMSUNG 29820 MiB"'
    run 0 board restore
    expect_power 1 off
    # RK1 with its storage gadget: from its USB strings, as the CM4
    : > "$tmp/RK1.mass-storage-gadget64.bin"
    mock sata 1 1
    mock clear
    BMCLI_RK1_GADGET="$tmp/RK1.mass-storage-gadget64.bin" run 0 -v node inventory refresh 1
    expect "node1: RK1 RK3588, RAM 16GiB, serial 8f3c2a1b5d6e7f80, disks mmcblk0:29.1GiB:mmc,nvme0n1:1863.0GiB"
    expect "I: node1: Turing Machines RK1, RK3588"
    if mock log | grep -q "rkdeveloptool db $tmp/RK1.mass-storage-gadget64.bin"; then ok; else
      current="inventory: RK1 gadget loaded"; fail "$(mock log | grep rkdeveloptool)"; fi
    if mock log | grep -q "rkdeveloptool rci\|rockusb/unbind"; then current="inventory: RK1 gadget, no rci"; fail "rci"; else ok; fi
    expect_file "$BMCLI_STATE_CACHE" "node1_serial=8f3c2a1b5d6e7f80"
    expect_file "$BMCLI_STATE_CACHE" "node1_ram=16GiB"
    # an empty mac= (or a gadget without it): no MAC
    if grep -q node1_mac "$BMCLI_STATE_CACHE"; then current="inventory: empty mac="; fail "node1_mac set"; else ok; fi
    # removed: gone, or "node1_flash=" while the persistent file still has it
    if grep -q "node1_flash=." "$BMCLI_STATE_CACHE"; then current="inventory: RK1 old keys replaced"; fail "node1_flash kept"; else ok; fi
    run 0 -v node 1
    expect "node1 off      off   0  "
    # msd with the RK1 gadget: all disks
    mock clear
    BMCLI_RK1_GADGET="$tmp/RK1.mass-storage-gadget64.bin" run 0 -t -v node msd 1
    expect "RK1 storage gadget loaded"
    expect "node1: msd /dev/sda mmcblk0 29.1 GiB, /dev/sdb nvme0n1"
    # the node was off: no settle; both disks of its two storage interfaces
    # (the ACM one is none): no disk_settle_ms either
    t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out" | head -1)"
    if [ -n "$t" ] && [ "$t" -lt 1000 ]; then ok; else current="msd: no fixed waits"; fail "took ${t}ms: $(cat "$tmp/out")"; fi
    expect "(rockusb)"
    run 0 node msd
    expect "node1 on       device 0    115200  4094 -         rockusb 1d6b:0104, 2 disks"
    expect "node1: USB 1d6b:0104, Turing Machines / RK1 storage gadget, serial 8f3c2a1b5d6e7f80, config ACM+MSD;soc=rk3588;mem=16063212"
    expect "node1 /dev/sdb  nvme0n1"
    expect "1d6b:0104  -                    nvme0n1"
    run 0 node msd stop 1
    # the gadget with the UAS function (f_tcm): one mass storage interface,
    # both disks its LUNs, their number in the configuration string: no
    # disk_settle_ms either
    mock uas 1
    mock clear
    BMCLI_RK1_GADGET="$tmp/RK1.mass-storage-gadget64.bin" run 0 -t -v node msd 1
    expect "node1: msd /dev/sda mmcblk0 29.1 GiB, /dev/sdb nvme0n1"
    t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out" | head -1)"
    if [ -n "$t" ] && [ "$t" -lt 1000 ]; then ok; else current="msd uas: no fixed waits"; fail "took ${t}ms: $(cat "$tmp/out")"; fi
    run 0 node msd
    expect "rockusb 1d6b:0104, 2 disks"
    expect "config ACM+UAS;luns=2;soc=rk3588;mem=16063212"
    run 0 node inventory 1
    expect "DISK       nvme0n1  1863.0GiB nvme"
    run 0 node msd stop 1
    mock uas 0
    mock sata 1 0
    # BMCLI_RK1_GADGET="": the usbplug loader
    mock clear
    BMCLI_RK1_GADGET="" run 0 -v node msd 1
    expect "usbplug loaded"
    expect "(rockusb)"
    run 0 node msd stop 1
    run 1 node inventory refresh 1 foo
    expect "unexpected 'foo', expected nodes"
    run 1 -n node inventory refresh 1
    expect "inventory refresh: no dry run"
  fi
  run 1 node msd start
  expect "msd start: give the nodes"
  if [ "$BMCLI_BOARD" = v2_4 ]; then
    # v2.4: the USB mux routes one node at a time to the BMC
    mock clear
    for c in "msd start 1,2" "msd 1 3" "msd start all" "msd 2-4"; do
      run 1 node $c
      expect "msd start: Turing Pi 2 (v2.4) routes one node at a time to the BMC (USB mux), give one node"
    done
    expect_changes 0
  else
    # v2.5: several nodes (stops at the first that fails, here node 2: empty)
    run 2 node msd start 1,2
    expect "node1: msd"
    expect "node2: no USB boot device"
    run 0 node msd stop 1,2
  fi
  run 1 node msd start foo 1
  expect "unexpected 'foo', expected nodes"

  #--- node flash / erase: a disk of a node in msd, through /dev/nodeN/DEV
  fresh "$BMCLI_BOARD"
  mock mdev 1
  mock file /mmc/RK1/armbian.img.xz xxxx
  mock file /mmc/RK1/sub/raw.img yyyy
  mock file /mmc/CM4/armbian.img.xz zzzz
  run 1 node flash dev mmcblk0 1
  expect "flash: give image (flash [-k] image IMAGE dev DEV NODES)"
  run 1 node flash image RK1/armbian.img.xz 1
  expect "flash: give dev"
  run 1 node flash image RK1/armbian.img.xz dev mmcblk0
  expect "flash: give the nodes"
  run 1 node flash image RK1/armbian.img.xz dev mmcblk0 bogus 1
  expect "flash: unexpected 'bogus', expected image, dev, -k or nodes"
  run 1 node erase dev mmcblk0 image x 1
  expect "erase: unexpected 'image', expected dev, -k or nodes"
  run 1 node erase 1 dev
  expect "erase: dev needs a value"
  # an image that is not there: refused before the node is touched
  mock clear
  run 2 node flash image RK1/nosuch.img dev mmcblk0 1
  expect "flash: no image 'RK1/nosuch.img'"
  expect_changes 0
  # dry run of a node not in msd: what msd and the write would do
  run 0 -n node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect "would: gpioset"
  expect "would: xzcat < /mmc/RK1/armbian.img.xz | dd of=/dev/node1/mmcblk0"
  expect "would: gpioset -t0 node1-rpiboot=0"
  expect "(node off again) (dry run)"
  run 0 -n -k node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect "(put into msd, kept) (dry run)"
  run 0 -n node erase dev mmcblk0 1
  expect "would: wipefs -af /dev/node1/mmcblk0"
  expect_changes 0
  # not in msd: put into msd first; the disk not there then: refused, the
  # node off again; -k: it stays in msd
  run 2 node flash image RK1/armbian.img.xz dev nvme0n1 1
  expect "flash: /dev/node1/nvme0n1 does not exist, node1 in msd has: mmcblk0 (node1 off again)"
  run 0 node 1
  expect "node1 off"
  run 2 node flash -k image RK1/armbian.img.xz dev nvme0n1 1
  expect "flash: /dev/node1/nvme0n1 does not exist, node1 in msd has: mmcblk0"
  expect_not "off again"
  run 0 node
  expect "/dev/node1/mmcblk0"
  expect_file "$BMCLI_STATE_CACHE" "node1_disks=mmcblk0:29.1GiB"
  run 2 node flash image RK1/nosuch.img dev mmcblk0 1
  expect "flash: no image 'RK1/nosuch.img' (there: RK1/armbian.img.xz, RK1/sub/raw.img, CM4/armbian.img.xz)"
  run 2 node flash image CM4/armbian.img.xz dev mmcblk0 1
  expect "flash: CM4/armbian.img.xz is a CM4 image, node1 is a RK1"
  run 1 node erase dev ../x 1
  expect "erase: invalid disk name '../x'"
  # no abbreviation of the image: it overwrites a disk
  run 2 node flash image RK1/armb dev mmcblk0 1
  expect "flash: no image 'RK1/armb'"
  mock clear
  # a NAME both SBCs have: the node's type
  run 0 node flash image armbian.img.xz dev mmcblk0 1
  expect "node1: RK1/armbian.img.xz written to /dev/node1/mmcblk0"
  if mock log | grep -qxF "pipe xzcat < /mmc/RK1/armbian.img.xz | dd of=/dev/node1/mmcblk0 bs=4M iflag=fullblock oflag=direct conv=fsync"; then ok; else
    current="flash: xz into dd"; fail "$(mock log)"; fi
  if mock log | grep -qxF "pipe partx -u /dev/sda"; then ok; else
    current="flash: partitions updated"; fail "$(mock log)"; fi
  # partx -u fails: partitions removed and added again; that failing too:
  # a warning, the image is written
  mock clear
  mock file /mock/pipe_fail "partx -u"
  run 0 node flash image RK1/armbian.img.xz dev mmcblk0 1
  mock log > "$tmp/out"
  expect "pipe partx -d /dev/sda"
  expect "pipe partx -a /dev/sda"
  mock file /mock/pipe_fail "partx"
  run 0 node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect "W: node1: partx -d /dev/sda failed (exit 1): simulated failure"
  expect "node1: RK1/armbian.img.xz written to /dev/node1/mmcblk0"
  mock file /mock/pipe_fail ""
  mock clear
  run 0 node fl im RK1/sub/raw.img d mmcblk0 1
  expect "node1: RK1/sub/raw.img written to /dev/node1/mmcblk0"
  if mock log | grep -qxF "pipe dd of=/dev/node1/mmcblk0 bs=4M iflag=fullblock oflag=direct conv=fsync < /mmc/RK1/sub/raw.img"; then ok; else
    current="flash: uncompressed by dd"; fail "$(mock log)"; fi
  mock clear
  run 0 -n node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect "would: xzcat < /mmc/RK1/armbian.img.xz | dd of=/dev/node1/mmcblk0 bs=4M iflag=fullblock oflag=direct conv=fsync"
  expect "(dry run)"
  expect_changes 0
  # no terminal: no progress bar
  run 0 node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect_not "ETA"
  # progress on a terminal (BMCLI_PROGRESS=1): the image read as a bar,
  # written, throughput now and on average; the mock pipeline runs 3 s,
  # reads 100000 bytes, writes 200000
  mock file /mmc/RK1/armbian.img.xz "$(printf '%0100000d' 0)"
  mock file /mock/spawn_ms 3000
  BMCLI_PROGRESS=1 run 0 node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect "node1 [------------------------]   0% 0.0 MiB written, - now, - avg, ETA -"
  expect "node1 [########----------------]  33% 0.1 MiB written, 0.1 MiB/s now, 0.1 MiB/s avg, ETA 0:02"
  expect "node1 [########################] 100% 0.2 MiB written, 0.1 MiB/s now, 0.1 MiB/s avg, took 0:03"
  expect "node1: RK1/armbian.img.xz written to /dev/node1/mmcblk0"
  expect "N: flash: node1 /dev/node1/mmcblk0 written, 3.0 seconds, 0.2 MiB, 0.1 MiB/s"
  BMCLI_PROGRESS=0 run 0 node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect_not "ETA"
  mock file /mock/spawn_ms ""
  mock file /mmc/RK1/armbian.img.xz xxxx
  mock file /mock/pipe_fail "dd of="
  run 2 node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect "flash /dev/node1/mmcblk0 failed (exit 1): simulated failure"
  mock file /mock/pipe_fail ""
  mock file /proc/mounts "/dev/sda1 /mnt ext4 rw 0 0"
  run 2 node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect "flash: /dev/sda1 on /mnt mounted on the BMC, unmount first"
  run 2 node erase dev mmcblk0 1
  expect "erase: /dev/sda1 on /mnt mounted on the BMC, unmount first"
  mock file /proc/mounts ""
  # erase: wipefs on the partitions, the disk, zeroes at start and end
  mock file /sys/block/sda/sda1/partition 1
  mock file /sys/block/sda/sda2/partition 2
  mock clear
  run 0 node erase dev mmcblk0 1
  expect "node1: /dev/node1/mmcblk0 erased (wipefs: 2 partitions and the disk, 16 KiB zeroed at start and end)"
  mock log > "$tmp/out"
  expect "pipe wipefs -af /dev/sda1"
  expect "pipe wipefs -af /dev/sda2"
  expect "pipe wipefs -af /dev/node1/mmcblk0"
  expect "pipe dd if=/dev/zero of=/dev/node1/mmcblk0 bs=512 count=32 conv=fsync"
  expect "pipe dd if=/dev/zero of=/dev/node1/mmcblk0 bs=512 count=32 seek=61071328 conv=fsync"
  expect "pipe partx -u /dev/sda"
  current="erase: partitions first"
  if mock log | grep '^pipe' | head -1 | grep -qxF "pipe wipefs -af /dev/sda1"; then ok; else fail "$(mock log)"; fi
  mock file /sys/block/sda/sda1/partition ""
  mock file /sys/block/sda/sda2/partition ""
  run 0 node msd stop 1
  # off: put into msd, off again after; -k (before the object too,
  # --keep-msd): kept in msd
  run 0 node erase dev mmcblk0 1
  expect "node1: /dev/node1/mmcblk0 erased (wipefs: the disk, 16 KiB zeroed at start and end) (node off again)"
  run 0 node 1
  expect "node1 off"
  run 0 -k node erase dev mmcblk0 1
  expect "node1: /dev/node1/mmcblk0 erased (wipefs: the disk, 16 KiB zeroed at start and end) (put into msd, kept)"
  run 0 node msd
  expect "node1 on"
  run 0 node flash --keep-msd image RK1/armbian.img.xz dev mmcblk0 1
  expect "node1: RK1/armbian.img.xz written to /dev/node1/mmcblk0 (kept in msd)"
  # in msd before: off after as well
  run 0 node flash image RK1/armbian.img.xz dev mmcblk0 1
  expect "node1: RK1/armbian.img.xz written to /dev/node1/mmcblk0 (node off again)"
  run 0 node 1
  expect "node1 off"
  # refused before anything was switched: the node as it was
  run 0 node power on 1
  run 1 node erase dev ../x 1
  run 0 node 1
  expect "node1 on"
  run 0 node power off 1
  # an empty slot: msd fails, nothing written
  mock clear
  run 2 node erase dev mmcblk0 2
  expect "erase: node2 into msd: node2: no USB boot device"
  if mock log | grep -q "^pipe"; then current="erase: empty slot"; fail "$(mock log)"; else ok; fi
  run 0 node msd stop 2
  for f in /mmc/RK1/armbian.img.xz /mmc/RK1/sub/raw.img /mmc/CM4/armbian.img.xz; do mock file "$f" ""; done

  #--- node status: USB and msd view; -v adds rail, en (v2.5: latch)
  fresh "$BMCLI_BOARD"
  for c in "node" "node status" "node power status" "node msd status" "node msd" "board"; do
    run 0 $c
    expect "NODE  POWER    USB    BOOT BAUD    PVID VLANS     MSD"
    expect_not "RAIL"
    run 0 -v $c
    if [ "$BMCLI_BOARD" = v2_5 ]; then
      expect "NODE  POWER    RAIL  EN  LATCH USB    BOOT BAUD    PVID VLANS     MSD"
      expect "node1 off      off   0   off   -      0    115200  4094 -         -"
    else
      expect "NODE  POWER    RAIL  EN  USB    BOOT BAUD    PVID VLANS     MSD"
      expect "node1 off      off   0   host   0    115200  4094 -         -"
    fi
  done

  #--- node vlan: the VLANs of the node ports (net.lua), stored as
  # nodeN_vlan_pvid, nodeN_vlan_tagged, applied at once and by board sync
  fresh "$BMCLI_BOARD"
  run 0 node vlan
  expect "NODE  PVID  TAGGED           SOURCE  SWITCH NOW"
  expect "node1 4094  -                switch  as set"
  mock clear
  run 0 node vlan add 10,20-22 2
  expect "node2: vlan pvid 4094, tagged 10,20-22 (add 10, add 20, add 21, add 22)"
  expect_changes 4
  expect_file "$BMCLI_STATE_CACHE" "node2_vlan_pvid=4094"
  expect_file "$BMCLI_STATE_CACHE" "node2_vlan_tagged=10,20-22"
  run 0 node vlan add 22 2
  expect "node2: vlan pvid 4094, tagged 10,20-22 (unchanged)"
  # VIDS and NODES: the last node ids are the nodes, one word stays a VID
  mock clear
  run 0 node vlan add 3 1
  expect "node1: vlan pvid 4094, tagged 3 (add 3)"
  run 0 node vlan add 1-3 4
  expect "node4: vlan pvid 4094, tagged 1-3 (add 1, add 2, add 3)"
  run 0 node vlan add 30 40 1 3
  expect "node1: vlan pvid 4094, tagged 3,30,40"
  expect "node3: vlan pvid 4094, tagged 30,40"
  # add pvid: only without a PVID, checked for all nodes before a change
  mock clear
  run 2 node vlan add pvid 100 2
  expect "E: node2 has PVID 4094 already: use 'set pvid VID' or 'del pvid' first"
  run 0 node vlan del pvid 2
  expect "node2: vlan pvid none, tagged 10,20-22 (del 4094)"
  mock clear
  run 2 node vlan add pvid 100 2,3
  expect "E: node3 has PVID 4094 already"
  expect_changes 0
  run 0 node vlan add pvid 100 2
  expect "node2: vlan pvid 100, tagged 10,20-22 (add 100 pvid untagged)"
  # del, remove, rm; missing VIDs a warning
  run 0 node vlan remove 21 2
  expect "node2: vlan pvid 100, tagged 10,20,22 (del 21)"
  run 0 node vlan rm 22 99 2
  expect "node2: vlan pvid 100, tagged 10,20 (del 22)"
  expect "W: node2: VID 99 is not there"
  run 0 node vlan del 10 2
  expect "node2: vlan pvid 100, tagged 20 (del 10)"
  # set: what is not given is kept, none empties
  run 0 node vlan set none 2
  expect "node2: vlan pvid 100, tagged - (del 20)"
  run 0 node vlan set pvid none 5,6 2
  expect "node2: vlan pvid none, tagged 5,6"
  expect_file "$BMCLI_STATE_CACHE" "node2_vlan_pvid=none"
  # refused
  run 1 node vlan add 4095 1
  expect "invalid VID '4095'"
  run 1 node vlan add 5 1 2 3 4 0
  run 1 node vlan set pvid 5 5 2
  expect "VID 5 can't be the PVID and tagged at once"
  run 1 node vlan add pvid none 2
  expect "pvid: expected a VID 1..4094, got 'none'"
  run 1 node vlan add none 2
  expect "none only goes with set"
  run 1 node vlan add 10
  expect "give the nodes"
  run 1 node vlan add 2
  expect "give the nodes"
  # the status views
  run 0 node 2
  expect "node2 off      "
  expect "115200  none 5,6       -"
  run 0 node vlan 2
  expect "node2 none  5,6              set     as set"
  # the switch reset (eg. a BMC reboot): differs, board sync sets it
  mock net reset
  run 0 node vlan 2,3
  expect "node2 none  5,6              set     pvid 4094, tagged none  ! not as set ('board sync' sets it)"
  run 0 node 2
  expect "4094 -         -  ! vlan not as set ('board sync' sets it)"
  mock clear
  run 0 board sync
  expect "node2: vlan del 4094, add 5, add 6 (set)"
  expect "node3: vlan add 30, add 40 (set)"
  run 0 board sync
  expect "node2: vlan (unchanged)"
  # dry run: nothing changed, nothing stored
  mock clear
  run 0 -n node vlan add 77 4
  expect "would: bridge vlan add dev node4 vid 77"
  expect_changes 0
  if grep -q "node4_vlan_tagged=.*77" "$BMCLI_STATE_CACHE"; then fail "stored in a dry run"; else ok; fi
  # no switch to read: refused, the status views without the VLANs
  mock file /mock/net_fail show
  run 2 node vlan
  expect "network: ip/bridge (iproute2) failed"
  run 0 node 2
  expect "115200  -    -         -"
  mock file /mock/net_fail ""
  # a command failing: stored, reported
  mock file /mock/net_fail "vid 88"
  run 2 node vlan add 88 1
  expect "E: node1: bridge vlan add dev node1 vid 88: RTNETLINK answers: Operation not supported (mock)"
  expect_file "$BMCLI_STATE_CACHE" "node1_vlan_tagged=3,30,40,88"
  mock file /mock/net_fail ""

  #--- board network: the uplinks (bridge | bond), their VLANs, the try
  fresh "$BMCLI_BOARD"
  rm -f "$BMCLI_RUN_DIR/network.pending"
  pending_id() { sed -n 's/^id=//p' "$BMCLI_RUN_DIR/network.pending" 2> /dev/null; }
  run 0 board network
  expect "network: bridge (ge0 ge1 in sw0)"
  expect "ge0   4094  -                switch  up 1000    as set"
  expect "ge1   4094  -                switch  down       as set"
  expect "bond0 4094  -                switch  -          not in use (bridge mode)"
  run 0 board
  expect "network: bridge (ge0 ge1 in sw0)"
  # a try: applied, a timer, a pending file; nothing stored yet
  mock clear
  run 0 board network set mode bond
  expect "network: mode bond, applied (id "
  expect "network: confirm within 120 s ('bmcli board network confirm'), else it is reverted"
  id="$(pending_id)"
  if [ -n "$id" ]; then ok; else fail "no pending id"; fi
  if mock log | grep -q "^timer [0-9]*: 120s BMCLI_LOCK_WAIT=60 BMCLI_NET_TIMER=1 /opt/bmcli/bin/bmcli -L board network revert $id$"; then ok
  else mock log > "$tmp/out"; fail "no timer"; fi
  if mock net | grep -qx "bond0 master=sw0 kind=bond up bond=802.3ad/layer2+3/slow vlans=4094PU"; then ok
  else mock net > "$tmp/out"; fail "no bond0"; fi
  if grep -q "^net_mode=" "$BMCLI_STATE_CACHE" 2> /dev/null; then fail "stored before the confirm"; else ok; fi
  run 0 board network
  expect "network: bond0 802.3ad layer2+3 lacp slow (ge0 ge1 in bond0, bond0 in sw0)"
  expect "pending: mode bond (id $id), reverted in "
  expect "ge0   4094  -                switch  up 1000    not in use (bond mode)"
  expect "bond0 4094  -                switch  -          as set"
  run 0 board
  expect "pending: mode bond (id $id)"
  # one try at a time
  run 2 board network set hash layer2
  expect "waits for 'board network confirm' or 'revert'"
  # the timer's call with another id: nothing; with its id: reverted
  BMCLI_NET_TIMER=1 run 0 board network revert 0000
  expect "network: nothing to revert"
  mock clear
  if command -v hold > /dev/null; then
    # the timer's call while the board lock is busy (2 s, longer than its
    # wait): tried again, not lost
    hold 2
    BMCLI_NET_TIMER=1 BMCLI_LOCK_WAIT=0.3 run 0 board network revert "$id"
    expect "network: mode bond (id $id) reverted"
    wait "$holder" 2> /dev/null
  else
    BMCLI_NET_TIMER=1 run 0 board network revert "$id"
    expect "network: mode bond (id $id) reverted"
  fi
  if mock log | grep -q "kill timer"; then fail "the timer killed itself"; else ok; fi
  if mock net | grep -q "^bond0"; then fail "bond0 left"; else ok; fi
  if mock net | grep -qx "ge0 master=sw0 kind=dsa up vlans=4094PU"; then ok; else mock net > "$tmp/out"; fail "ge0 not back"; fi
  run 0 board network revert
  expect "network: nothing to revert"
  # a person's revert by id (the GUI's Revert, 'board network revert ID'):
  # the timer stopped, no retry while the lock is busy (not the timer's)
  run 0 board network set mode bond
  id="$(pending_id)"
  if command -v hold > /dev/null; then
    hold 2
    BMCLI_LOCK_WAIT=0.3 run 2 board network revert "$id"
    expect "busy"
    wait "$holder" 2> /dev/null
  fi
  mock clear
  run 0 board network revert "$id"
  expect "network: mode bond (id $id) reverted"
  if mock log | grep -q "kill timer"; then ok; else mock log > "$tmp/out"; fail "the timer not killed"; fi
  if mock net | grep -q "^bond0"; then fail "bond0 left"; else ok; fi
  # confirm: stored, the timer stopped
  run 0 board network set mode bond bond balance-xor hash layer2 try 60
  expect "network: mode bond bond balance-xor hash layer2, applied"
  expect "confirm within 60 s"
  id="$(pending_id)"
  mock clear
  run 0 board network confirm
  expect "network: mode bond bond balance-xor hash layer2 (id $id) confirmed, stored"
  if mock log | grep -q "^kill timer "; then ok; else fail "timer not killed"; fi
  expect_file "$BMCLI_STATE_CACHE" "net_mode=bond"
  expect_file "$BMCLI_STATE_CACHE" "net_bond_mode=balance-xor"
  expect_file "$BMCLI_STATE_CACHE" "net_bond_hash=layer2"
  expect_file "$BMCLI_STATE_CACHE" "uplink_bond0_vlan_pvid=4094"
  run 2 board network confirm
  expect "no network change waits for a confirm"
  run 0 board network
  expect "network: bond0 balance-xor layer2 (ge0 ge1 in bond0, bond0 in sw0)"
  expect "bond0 4094  -                set     -          as set"
  run 0 board network set mode bond
  expect "network: mode bond (unchanged)"
  # uplink VLANs: the ports of the mode, the rules of node vlan
  run 1 board network vlan add 30 ge0
  expect "ge0 is not in use in bond mode, the uplinks are bond0"
  run 2 board network vlan add pvid 5 bond0
  expect "bond0 has PVID 4094 already"
  run 1 board network vlan add 30
  expect "give the ports"
  run 0 board network vlan add 30-31 bond0 try 30
  expect "bond0: vlan pvid 4094, tagged 30,31"
  expect "network: vlan add bond0, applied"
  run 0 board network confirm
  expect_file "$BMCLI_STATE_CACHE" "uplink_bond0_vlan_tagged=30,31"
  run 0 board network vlan rm 31 99 bond0
  expect "W: bond0: VID 99 is not there"
  id="$(pending_id)"
  run 0 board network revert
  expect "network: vlan del bond0 (id $id) reverted"
  if mock net | grep -q "^bond0 .*vlans=30,31,4094PU$"; then ok; else mock net > "$tmp/out"; fail "bond0 VLANs not back"; fi
  # board sync: the stored config after the switch was reset (BMC reboot)
  mock net reset
  run 0 board network
  expect "! the switch is in bridge mode ('board sync' sets it)"
  mock clear
  run 0 board sync
  expect "network: link add bond0 type bond mode balance-xor xmit_hash_policy layer2 miimon 100 (set)"
  expect "bond0: vlan add 30, add 31, add 4094 pvid untagged (set)"
  run 0 board sync
  expect "network: (unchanged)"
  # sync leaves a pending try alone
  run 0 board network set mode bridge
  mock clear
  run 0 board sync
  expect "W: network: a try (id $(pending_id)) is pending, left to its confirm or revert"
  expect_changes 0
  run 0 board network revert
  # back to bridge, confirmed: ge0/ge1 with their stored VLANs, bond0 gone
  run 0 board network set mode bridge
  run 0 board network confirm
  if mock net | grep -q "^bond0"; then fail "bond0 left"; else ok; fi
  run 0 board network vlan set 7 ge1
  expect "ge1: vlan pvid 4094, tagged 7"
  run 0 board network confirm
  expect_file "$BMCLI_STATE_CACHE" "uplink_ge1_vlan_tagged=7"
  # refused values, dry run
  run 1 board network set mode foo
  expect "mode: expected bridge, bond, got 'foo'"
  run 1 board network set bond active-backup
  expect "bond: expected 802.3ad, balance-xor, got 'active-backup'"
  run 1 board network set hash layer3+4
  run 1 board network set mode bond try 5
  expect "try: expected seconds 10..3600, got '5'"
  run 1 board network set
  mock clear
  run 0 -n board network set mode bond
  expect "would: ip link add bond0 type bond mode balance-xor xmit_hash_policy layer2 miimon 100"
  expect "would be applied, reverted after 120 s unless confirmed"
  expect_changes 0
  if [ -e "$BMCLI_RUN_DIR/network.pending" ]; then fail "pending file in a dry run"; else ok; fi
  # a failing step: put back at once
  mock file /mock/net_fail "master bond0"
  run 2 board network set mode bond
  expect "(reverted)"
  if [ -e "$BMCLI_RUN_DIR/network.pending" ]; then fail "pending file left"; else ok; fi
  if mock net | grep -qx "ge0 master=sw0 kind=dsa up vlans=4094PU"; then ok; else mock net > "$tmp/out"; fail "ge0 not back"; fi
  # the step back fails too: the try stays pending, its timer kept
  mock file /mock/net_fail "ge0 master"
  mock clear
  run 2 board network set mode bond
  expect "(revert failed too: still pending as "
  if [ -e "$BMCLI_RUN_DIR/network.pending" ]; then ok; else fail "pending file gone"; fi
  if mock log | grep -q "kill timer"; then fail "the timer killed"; else ok; fi
  mock file /mock/net_fail ""
  id=$(pending_id)
  run 0 board network revert "$id"
  expect "network: mode bond (id $id) reverted"
  if mock net | grep -qx "ge0 master=sw0 kind=dsa up vlans=4094PU"; then ok; else mock net > "$tmp/out"; fail "ge0 not back"; fi
  rm -f "$BMCLI_RUN_DIR/network.pending"

  #--- board save: the ifupdown-ng files of the switch (ifaces.lua)
  fresh "$BMCLI_BOARD"
  rm -f "$BMCLI_RUN_DIR/network.pending"
  seed="$tests_dir/../../273_seed_config.sh.d/etc/network/interfaces.d"
  run 0 board save
  expect "network config written to $BMCLI_IFACES_DIR: node1 node2 node3 node4 ge0 ge1 bond0 sw0"
  # the image's files are what a save of the default writes
  for f in node1 node2 node3 node4 ge0 ge1 bond0 sw0; do
    current="board save: $f as the image's seed file"
    if cmp -s "$seed/$f" "$BMCLI_IFACES_DIR/$f"; then ok; else diff "$seed/$f" "$BMCLI_IFACES_DIR/$f" > "$tmp/out"; fail "differs"; fi
  done
  run 0 board save
  expect "network config in $BMCLI_IFACES_DIR (unchanged)"
  # a try pending: its old config written, not the tried one
  run 0 board network set mode bond bond balance-xor
  run 0 board save
  expect "W: network: a try (id $(pending_id)) is pending, its old config written"
  expect "network config in $BMCLI_IFACES_DIR (unchanged)"
  run 0 board network revert
  run 0 node vlan set pvid none 10,20-21 2
  run 0 board network set mode bond bond balance-xor
  run 0 board network confirm
  run 0 board network vlan add 30 bond0
  run 0 board network confirm
  run 0 board save
  expect "network config written to $BMCLI_IFACES_DIR: node2 ge0 ge1 bond0 sw0"
  expect_file "$BMCLI_IFACES_DIR/node2" "    bridge-vids 10 20 21"
  if grep -q "bridge-pvid" "$BMCLI_IFACES_DIR/node2"; then fail "node2 has a PVID"; else ok; fi
  expect_file "$BMCLI_IFACES_DIR/sw0" "    bridge-ports node1 node2 node3 node4 bond0"
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bond-members ge0 ge1"
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bond-mode balance-xor"
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bond-xmit-hash-policy layer2+3"
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bond-miimon 100"
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bridge-pvid 4094"
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bridge-vids 30"
  if grep -q "bond-lacp-rate" "$BMCLI_IFACES_DIR/bond0"; then fail "lacp rate without 802.3ad"; else ok; fi
  expect_file "$BMCLI_IFACES_DIR/ge0" "  # a member of bond0 (bond mode), its VLANs are bond0's"
  run 0 board network set bond 802.3ad lacp fast
  run 0 board network confirm
  run 0 board save
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bond-lacp-rate fast"
  # active-backup (the kernel's tp2_active_backup): no hash, no LACP
  ab=/sys/devices/platform/ethernet-switch/tp2_active_backup
  mock file "$ab" 1
  run 1 board network set bond active-backup hash layer2
  expect "network set: hash is not for bond active-backup (no hash, no LACP)"
  run 0 board network set bond active-b try 60
  expect "network: bond active-backup, applied"
  if mock net | grep -q "^bond0 master=sw0 kind=bond up bond=active-backup/"; then ok; else mock net > "$tmp/out"; fail "no active-backup bond0"; fi
  run 0 board network
  expect "pending: bond active-backup (id "
  run 0 board network confirm
  run 0 board network
  expect "network: bond0 active-backup (ge0 ge1 in bond0, bond0 in sw0, active ge0)"
  run 1 board network set lacp fast
  expect "network set: lacp is not for bond active-backup (no hash, no LACP)"
  expect_file "$BMCLI_STATE_CACHE" "net_bond_mode=active-backup"
  run 0 board save
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bond-mode active-backup"
  expect_file "$BMCLI_IFACES_DIR/bond0" "    bond-miimon 100"
  if grep -q -E "bond-xmit-hash-policy|bond-lacp-rate" "$BMCLI_IFACES_DIR/bond0"; then fail "hash or lacp with active-backup"; else ok; fi
  run 0 -v board network set bond balance-xor
  expect "net: ip link add bond0 type bond mode balance-xor xmit_hash_policy layer2+3 miimon 100"
  run 0 board network confirm
  run 1 board network set lacp fast
  expect "network set: lacp is only for bond 802.3ad, not balance-xor"
  mock file "$ab" ""
  run 1 board network set bond active-backup
  expect "bond: expected 802.3ad, balance-xor, got 'active-backup'"
  run 0 board network set bond 802.3ad
  run 0 board network confirm
  # not writable (a read-only /etc): a warning, the state saved
  rm -f "$BMCLI_IFACES_DIR/node3"
  chmod 555 "$BMCLI_IFACES_DIR"
  run 0 node vlan add 9 3
  if [ "$(id -u)" -ne 0 ]; then
    run 0 board save
    expect "W: network config not written to $BMCLI_IFACES_DIR: "
    expect "saved to "
  fi
  chmod 755 "$BMCLI_IFACES_DIR"
  run 0 board save
  expect "network config written to $BMCLI_IFACES_DIR: node3"
  mock clear
  run 0 -n board save
  expect_changes 0
  rm -f "$BMCLI_RUN_DIR/network.pending"

  #--- node serial: the console speed of the nodes (/dev/ttyS1..4), stored
  # as nodeN_serial_speed, applied by board sync and set
  fresh "$BMCLI_BOARD"
  run 0 node serial
  expect "NODE  TTY        BAUD    SOURCE  TTY NOW"
  expect "node1 /dev/ttyS1 115200  default 9600 cooked  ! not as set ('board sync' sets it)"
  mock clear
  run 0 board sync
  expect "node2: serial /dev/ttyS2 115200 raw (set, was 9600 cooked)"
  if mock log | grep -qx "stty /dev/ttyS4 115200 raw -echo"; then ok; else fail "no stty of ttyS4"; fi
  run 0 board sync
  expect "node2: serial /dev/ttyS2 115200 raw (unchanged)"
  run 0 node serial speed 2
  expect "node2 /dev/ttyS2 115200  default 115200 raw"
  expect_not "node1"
  mock clear
  run 0 node serial speed set 1500000 2
  expect "node2: serial speed 1500000 (was 115200, /dev/ttyS2 set)"
  expect_changes 1
  expect_file "$BMCLI_STATE_CACHE" "node2_serial_speed=1500000"
  run 0 node se sp set 2 1500000
  expect "node2: serial speed 1500000 (unchanged)"
  run 0 node serial speed 2
  expect "node2 /dev/ttyS2 1500000 set     1500000 raw"
  run 0 node 2
  expect "0    1500000 4094 -         -"
  expect "BOOT BAUD    PVID VLANS     MSD"
  # with the inventory (a speed alone is none: no inventory row)
  expect_not "node2 -      -"
  run 1 node inventory show 2
  printf 'node2_type=RK1\nnode3_type=CM4\n' >> "$BMCLI_STATE_CACHE"
  run 0 node inventory show 2,3
  expect "    BAUD       1500000"
  expect "    BAUD       115200 (default)"
  # a node console after a BMC reboot: tty defaults, board sync sets it
  mock reboot warm
  run 0 board sync
  expect "node2: serial /dev/ttyS2 1500000 raw (set, was 9600 cooked)"
  expect "node1: serial /dev/ttyS1 115200 raw (set, was 9600 cooked)"
  run 1 node serial speed set 1234 2
  expect "'1234' is not a supported speed, expected default or one of 300, 600,"
  run 1 node serial speed set 115200
  expect "serial speed set: give the nodes"
  run 1 node serial speed set 2
  expect "serial speed set: give the speed"
  run 0 -n node serial speed set 921600 3
  expect "would: stty -F /dev/ttyS3 921600 raw -echo"
  expect_not "node3_serial_speed" 
  if grep -q node3_serial_speed "$BMCLI_STATE_CACHE"; then fail "dry run stored it"; else ok; fi
  run 0 node serial speed set default 2
  expect "node2: serial speed 115200 (default) (was 1500000, /dev/ttyS2 set)"
  if grep -q "node2_serial_speed=." "$BMCLI_STATE_CACHE"; then fail "still stored"; else ok; fi
  # a node without its tty: shown, stored, nothing to set
  mock tty /dev/ttyS4 none
  run 0 node serial 4
  expect "node4 /dev/ttyS4 115200  default missing"
  run 0 node serial speed set 57600 4
  expect "node4: serial speed 57600 (was 115200, no /dev/ttyS4)"
  run 0 board sync
  expect_not "node4: serial"

  #--- delay and timeout limited: the board lock is held that long
  fresh "$BMCLI_BOARD"
  run 1 node power reset delay 3601 1
  expect "delay: expected 0 to 3600 seconds"
  run 1 node power shutdown timeout 1e9 1
  expect "timeout: expected 0 to 3600 seconds"
  run 0 -n node power reset delay 3600 1

  #--- state not writable (read-only overlay): the switch counts, a warning
  fresh "$BMCLI_BOARD"
  : > "$tmp/ro"
  BMCLI_STATE="$tmp/ro/state" run 0 -v node power on 1
  expect_power 1 on off "rail on, en=1"
  expect "W: state not flushed to $tmp/ro/state:"
  BMCLI_STATE="$tmp/ro/state" run 0 node power reset delay 0 1
  expect_power 1 on on
  expect "W: state not flushed to $tmp/ro/state:"
  # an explicit save still fails
  BMCLI_STATE="$tmp/ro/state" run 2 board save
  rm -f "$tmp/ro"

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
  run 0 -v node power on 2
  expect_power 2 on partial "en=1"

  #--- grammar: node CLASS ACTION [DATA|NODES]
  fresh "$BMCLI_BOARD"
  run 1 node 2 power on
  expect "the nodes go last now: 'node power on 2'"
  run 1 node 1,3 msd stop
  expect "the nodes go last now: 'node msd stop 1,3'"
  run 1 node power on
  expect "power on: give the nodes"
  run 1 node power reset delay 1
  expect "power reset: give the nodes"
  mock clear
  run 0 node power reset 2 delay 0
  expect_power 2 off
  run 0 node power status 2
  expect "node2 off"
  expect_not "node1"
  run 0 node msd status 1-2
  expect "node2 off"
  expect_not "node3"
  run 1 node frob
  expect "unknown class 'frob'"
  run 1 node msd stop 1 shutdown
  expect "unexpected 'shutdown', expected nodes"

  #--- multicall: Node is "bmcli node"
  run_as Node 0 power on 3
  expect_power 3 on off
  run_as Node 0 3
  expect "node3 on"
  expect_not "node1"
  run_as Node 0
  expect "node4 off"
  run_as Node 1 board
  expect "unknown class 'board'"
  run_as Node 1 3 power off
  expect "the nodes go last now: 'Node power off 3'"
  run_as Node 0 help
  expect "Usage: Node "
  expect "  Node power on|off NODES"
  expect_not "board save"
  mock clear
  run_as Node 0 -n p of 3
  expect_power 3 off on
  expect_changes 0
  run_as Node 0 power off 3
done

#--- image list: the images below /mmc/<SBC> (then /opt/bmcli/lib/<SBC>)
fresh v2_5
run 0 image list
expect "no images found in /mmc"
expect_not "/opt/bmcli/lib"
mock file /mmc/RK1/uboot.mmcblk0.img.xz 0123456789
mock file /mmc/RK1/storage-gadget.usbboot.bin "$(printf '%02000d' 0)"
mock file /opt/bmcli/lib/RK1/storage-gadget.usbboot.bin x
mock file /opt/bmcli/lib/CM4/netgrub.usbboot.bin x
mock file /mmc/CM4/rootfs.tgz x
mock file /mmc/CM4/alpine.tar x
mock file /mmc/CM4/notes.txt x
mock file /mmc/CM4/old.img.bak x
mock file /mmc/CM5/disk.IMG.ZST x
mock file /mmc/CM5/OLD.USBBOOT.BIN x
mock file /mmc/CM4/test/deep/try.usbboot.bin x
mock file /mmc/CM4/test/notes.txt x
run 0 image
expect "SBC  KIND     COMP     SIZE  NAME"
expect "RK1  img      xz         10  uboot.mmcblk0.img.xz"
expect "RK1  usbboot  -        2.0K  storage-gadget.usbboot.bin"
expect "RK1  usbboot  -           1  storage-gadget.usbboot.bin (shadowed)"
expect "CM4  usbboot  -           1  netgrub.usbboot.bin"
expect "CM4  tar      gzip        1  rootfs.tgz"
expect "CM4  tar      -           1  alpine.tar"
expect "CM5  img      zstd        1  disk.IMG.ZST"
# below the SBC dir too, the name relative to it
expect "CM4  usbboot  -           1  test/deep/try.usbboot.bin"
expect_not "test/notes.txt"
expect_not "/mmc/"
run 0 -v img
expect "SBC  KIND     COMP     SIZE  NAME  PATH"
expect "RK1  usbboot  -           1  storage-gadget.usbboot.bin (shadowed)  /opt/bmcli/lib/RK1/storage-gadget.usbboot.bin"
expect "CM4  tar      gzip        1  rootfs.tgz  /mmc/CM4/rootfs.tgz"
expect "CM4  usbboot  -           1  test/deep/try.usbboot.bin  /mmc/CM4/test/deep/try.usbboot.bin"
run 0 image list sbc CM4 -v
expect "CM4  tar      gzip        1  rootfs.tgz  /mmc/CM4/rootfs.tgz"
expect_not "RK1"
run 0 img -v
expect "SBC  KIND     COMP     SIZE  NAME  PATH"
run 0 image list -v kind tar -v
expect "/mmc/CM4/alpine.tar"
expect_not "notes.txt"
expect_not "old.img.bak"
expect_not "OLD.USBBOOT.BIN"
run 0 image list sbc cm4
expect "rootfs.tgz"
expect_not "RK1"
run 0 i l k u s RK1
expect "storage-gadget.usbboot.bin"
expect_not "uboot.mmcblk0"
run 0 img ls kind tar
expect "alpine.tar"
expect_not "usbboot"
run 0 image list sbc CM5 kind tar
expect "no tar images found in /mmc/CM5"
expect_not "/opt/bmcli/lib"
run 1 image list sbc CM6
expect "E: sbc: expected RK1, CM4, CM5, ORIN, got 'CM6'"
run 1 image list kind
expect "E: kind: expected img, tar, usbboot"
run 1 image list sbc RK1 sbc CM4
expect "E: sbc given twice"
run 1 image list RK1
expect "E: unexpected 'RK1', expected sbc or kind"
for f in /mmc/RK1/uboot.mmcblk0.img.xz /mmc/RK1/storage-gadget.usbboot.bin /opt/bmcli/lib/RK1/storage-gadget.usbboot.bin \
    /opt/bmcli/lib/CM4/netgrub.usbboot.bin /mmc/CM4/rootfs.tgz /mmc/CM4/alpine.tar /mmc/CM4/notes.txt \
    /mmc/CM4/old.img.bak /mmc/CM5/disk.IMG.ZST /mmc/CM5/OLD.USBBOOT.BIN /mmc/CM4/test/deep/try.usbboot.bin \
    /mmc/CM4/test/notes.txt; do
  mock file "$f" ""
done

#--- config file: hal and board, the environment wins
BMCLI_BOARD=v2_5
fresh v2_5
printf '# test\n\nhal = mock\nboard="v2_4"\n' > "$BMCLI_CONF"
unset BMCLI_HAL BMCLI_BOARD
run 0 board
expect "board: v2_4"
run 0 -v board
expect "I: board v2_4, hal mock"
export BMCLI_HAL=mock BMCLI_BOARD=v2_5
BMCLI_BOARD=v2_5 run 0 -v board
expect "I: board v2_5, hal mock"
printf 'board=v9_9\n' > "$BMCLI_CONF"
unset BMCLI_BOARD
run 2 board
expect "unknown board 'v9_9' (config), use v2_4 or v2_5"
export BMCLI_BOARD=v2_5
BMCLI_BOARD=v2_5 run 0 board
printf 'hal=nosuch\n' > "$BMCLI_CONF"
unset BMCLI_HAL
run 2 board
expect "unknown hal 'nosuch' (config), use linux or mock"
export BMCLI_HAL=mock
BMCLI_HAL=dryrun run 2 board
expect "unknown hal 'dryrun' (env BMCLI_HAL)"
printf 'this is no key value\n' > "$BMCLI_CONF"
run 2 board
expect "bmcli.conf:1: expected key=value"
rm -f "$BMCLI_CONF"
run 0 board
expect "board: v2_5"
# the shipped config: everything commented out
BMCLI_CONF="$tests_dir/../etc/bmcli/bmcli.conf" run 0 board
expect "board: v2_5"

#--- usage and completion (no board access)
run 0 help
expect "Usage: bmcli "
expect "  node power on|off NODES"
expect "  board restore [stagger MS]"
run 0 --help
expect "Usage: bmcli "
# complete <expected candidates, space separated> <prog> <words...>
complete() {
  want="$1"; prog="$2"; shift 2
  current="complete: $prog $*"
  case "$prog" in
    bmcli) got="$("$LUA" "$bmcli" __complete "$@" 2>&1 | tr '\n' ' ')" ;;
    *) got="$("$LUA" "$tmp/$prog" __complete "$@" 2>&1 | tr '\n' ' ')" ;;
  esac
  if [ "$got" = "$want" ]; then ok; else fail "got '$got', expected '$want'"; fi
}
complete "api board help image img node " bmcli
complete "start " bmcli api
complete "listen log loglevel nosync " bmcli api start
complete "" bmcli api start listen
# options before the object are left out
complete "api board help image img node " bmcli -v
complete "boot erase flash help inventory msd power serial status usb vlan 1 2 3 4 all " bmcli node
complete "boot erase flash help inventory msd power serial status usb vlan 1 2 3 4 all " bmcli -v node
# node vlan: del, not its other names; pvid offered
complete "add del list set status 1 2 3 4 all " bmcli node vlan
complete "pvid 1 2 3 4 all " bmcli node vlan add
complete "none " bmcli node vlan set pvid
# board network
complete "mode bond hash lacp try " bmcli board network set
complete "802.3ad balance-xor " bmcli board network set bond
mock file /sys/devices/platform/ethernet-switch/tp2_active_backup 1
complete "802.3ad balance-xor active-backup " bmcli board network set bond
mock file /sys/devices/platform/ethernet-switch/tp2_active_backup ""
complete "pvid try ge0 ge1 bond0 " bmcli board network vlan add
complete "off on reset shutdown status " bmcli node power
complete "off on reset shutdown status " bmcli n p
complete "delay 1 2 3 4 all " bmcli node power reset
complete "" bmcli node power reset delay
complete "1 2 3 4 all " bmcli node power reset delay 1
complete "timeout 1 2 3 4 all " bmcli node power shutdown 2
complete "1 2 3 4 all " bmcli node power on 2
complete "1 2 3 4 all " bmcli node 2
complete "1 2 3 4 all " bmcli node msd start
complete "1 2 3 4 all " bmcli node msd 3
complete "list refresh show status up 1 2 3 4 all " bmcli node inventory
complete "1 2 3 4 all " bmcli node msd stop
complete "flush metrics network restore save status sync " bmcli board
complete "speed status 1 2 3 4 all " bmcli node serial
complete "set status 1 2 3 4 all " bmcli node serial speed
complete "default 300 600 1200 2400 4800 9600 19200 38400 57600 115200 230400 460800 500000 576000 921600 1000000 1152000 1500000 2000000 2500000 3000000 1 2 3 4 all " bmcli node serial speed set
complete "1 2 3 4 all " bmcli node serial speed set 115200
complete "1 2 3 4 all " bmcli n se sp set 2 default
complete "stagger " bmcli board restore
complete "" bmcli help
complete "" bmcli frob
complete "boot erase flash help inventory msd power serial status usb vlan 1 2 3 4 all " Node
complete "off on reset shutdown status " Node power
complete "start status stop 1 2 3 4 all " Node msd
complete "sbc 1 2 3 4 all " bmcli node boot
# flash, erase: image and dev, their values from the image list and the
# stored inventory
complete "image dev 1 2 3 4 all " bmcli node flash
complete "dev 1 2 3 4 all " bmcli node erase
complete "image 1 2 3 4 all " bmcli node flash dev mmcblk0
complete "" bmcli node flash image
mock file /mmc/RK1/armbian.img.xz x
mock file /mmc/RK1/sub/raw.img x
mock file /mmc/CM4/armbian.img.xz x
mock file /mmc/CM4/netgrub.usbboot.bin x
complete "RK1/armbian.img.xz RK1/sub/raw.img CM4/armbian.img.xz " bmcli node flash image
complete "RK1/armbian.img.xz RK1/sub/raw.img CM4/armbian.img.xz " bmcli n f 1 i
for f in /mmc/RK1/armbian.img.xz /mmc/RK1/sub/raw.img /mmc/CM4/armbian.img.xz /mmc/CM4/netgrub.usbboot.bin; do
  mock file "$f" ""
done
mkdir -p "$(dirname "$BMCLI_STATE_CACHE")"
printf 'node1_disks=mmcblk0:29.1GiB:mmc,nvme0n1:931.5GiB:nvme\nnode3_disks=mmcblk0:59.5GiB:mmc,sda:465.8GiB:sata\n' \
  > "$BMCLI_STATE_CACHE"
complete "mmcblk0 nvme0n1 sda " bmcli node erase dev
complete "mmcblk0 nvme0n1 sda " bmcli node flash image RK1/x.img dev
complete "mmcblk0 sda " bmcli node erase 3 dev
complete "mmcblk0 nvme0n1 " bmcli node flash 1 image RK1/x.img dev
complete "" bmcli node erase 2 dev
# metrics: inventory sizes in bytes; base 1024 (GiB, MiB), an older state's
# GB/MB base 1000, RAM always base 1024
printf 'node1_disks=mtdblock0:64MiB:mtd\nnode1_ram=16GiB\nnode3_disks=mmcblk0:63.9GB:mmc\nnode3_ram=8GB\n' \
  > "$BMCLI_STATE_CACHE"
run 0 board metrics
expect '{"labels":{"disk":"mtdblock0","kind":"mtd","node":"node1"},"value":67108864}'
expect '{"labels":{"disk":"mmcblk0","kind":"mmc","node":"node3"},"value":63900000000}'
expect '{"labels":{"node":"node1"},"value":17179869184}'
expect '{"labels":{"node":"node3"},"value":8589934592}'
rm -f "$BMCLI_STATE_CACHE"
mock file /mmc/RK1/netgrub.usbboot.bin x
mock file /mmc/RK1/storage-gadget.usbboot.bin x
mock file /opt/bmcli/lib/CM4/rescue.usbboot.bin x
mock file /mmc/CM4/netgrub.usbboot.bin x
mock file /mmc/RK1/test/try.usbboot.bin x
complete "sbc netgrub rescue storage-gadget test/try 1 2 3 4 all " bmcli node boot
current="complete: node boot = image list kind usbboot"
want="$("$LUA" "$bmcli" image list kind usbboot | awk 'NR > 1 { n = $5; sub(/\.usbboot\.bin$/, "", n); print n }' | sort -u | tr '\n' ' ')"
got="$("$LUA" "$bmcli" __complete node boot | grep -vx 'sbc\|[1-4]\|all' | sort | tr '\n' ' ')"
if [ -n "$want" ] && [ "$got" = "$want" ]; then ok; else fail "got '$got', image list '$want'"; fi
complete "sbc 1 2 3 4 all " bmcli node boot netgrub
complete "sbc 1 2 3 4 all " bmcli n b 2 rescue.usbboot.bin
complete "RK1 CM4 CM5 ORIN " bmcli node boot sbc
complete "netgrub storage-gadget test/try 1 2 3 4 all " bmcli node boot sbc RK1
complete "netgrub rescue 1 2 3 4 all " bmcli node boot sbc cm4 2
complete "1 2 3 4 all " bmcli node boot sbc RK1 netgrub
complete "sbc netgrub rescue storage-gadget test/try 1 2 3 4 all " Node boot
for f in /mmc/RK1/netgrub.usbboot.bin /mmc/RK1/storage-gadget.usbboot.bin /opt/bmcli/lib/CM4/rescue.usbboot.bin \
    /mmc/CM4/netgrub.usbboot.bin /mmc/RK1/test/try.usbboot.bin; do
  mock file "$f" ""
done
complete "list ls " bmcli image
complete "list ls " bmcli img
complete "sbc kind " bmcli img list
complete "sbc kind " bmcli image list
complete "RK1 CM4 CM5 ORIN " bmcli image list sbc
complete "img tar usbboot " bmcli i l kind
complete "kind " bmcli image list sbc RK1
complete "sbc " bmcli image ls kind img
# the completion script itself, in bash if there is one
if command -v bash > /dev/null; then
  mkdir -p "$tmp/path"
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$LUA" "$bmcli" > "$tmp/path/bmcli"
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$LUA" "$tmp/Node" > "$tmp/path/Node"
  chmod +x "$tmp/path/bmcli" "$tmp/path/Node"
  current="bash completion"
  PATH="$tmp/path:$PATH" bash -c '
    . "$1"
    t() { COMP_WORDS=("$@"); COMP_CWORD=$((${#COMP_WORDS[@]} - 1)); COMPREPLY=(); _bmcli; echo "$*|${COMPREPLY[*]}"; }
    t bmcli n; t bmcli node power o; t Node msd st; t Node power reset ""; t bmcli --v
    complete -p bmcli Node' sh "$tests_dir/../etc/bash_completion.d/turingpi2-bmcli.bash" > "$tmp/out" 2>&1
  expect "bmcli n|node"
  expect "bmcli node power o|off on"
  expect "Node msd st|start status stop"
  expect "Node power reset |delay 1 2 3 4 all"
  expect "bmcli --v|--verbose"
  expect "complete -F _bmcli bmcli"
  expect "complete -F _bmcli Node"
fi

#--- mdev hook (etc/mdev.d/node-storage): links the storage of a node in
# msd as /dev/nodeN/mmcblk0*, matched by the USB ids of its device
md="$tmp/mdev"
mkdir -p "$md/dev" "$md/sys/block"
# disk, USB device, ids, SCSI vendor (8 bytes) and model (16 bytes)
for x in "sda 2-1 2207 350b Rockchip:Rockusb_device__" "sdb 1-1 0a5c 0001 RPi-MSD-:0001____________" \
    "sdc 3-1 2207 350a Rockchip:Rockusb_device__" "sdd 4-1 0781 5567 SanDisk_:Cruzer_Blade____" \
    "sde 5-1 0a5c 0104 mmcblk0_:________________" "sdf 5-1 0a5c 0104 nvme0n1_:________________" \
    "sdg 5-1 0a5c 0104 sda_____:________________" "sdh 5-1 0a5c 0104 mmcblk0b:oot0____________" \
    "sdi 5-1 0a5c 0104 ________:________________" "sdy 5-1 0a5c 0104 ..______:________________" \
    "sdz 5-1 0a5c 0104 .hidden_:________________"; do
  set -- $x
  u="$md/sys/devices/usb/$2"
  mkdir -p "$u/$2:1.0/host0/block/$1/device"
  echo "$3" > "$u/idVendor"; echo "$4" > "$u/idProduct"
  echo "${5%%:*}" | tr _ ' ' > "$u/$2:1.0/host0/block/$1/device/vendor"
  echo "${5#*:}" | tr _ ' ' > "$u/$2:1.0/host0/block/$1/device/model"
  ln -s "../devices/usb/$2/$2:1.0/host0/block/$1" "$md/sys/block/$1"
done
# bmcli stub: the node in msd and its disk, none with MSD_DEV empty
cat > "$md/bmcli" << EOS
#!/bin/sh
echo "USB: to the BMC, node1 selected (USB-A port power disabled)"
echo "NODE  POWER    USB    BOOT BAUD    PVID VLANS     MSD"
if [ -n "\$MSD_DEV" ]; then
  echo "node1 on       device 0    115200  rockusb 2207:350b, 1 disk"
else
  echo "node1 on       device 0    115200  routed, no USB boot device"
fi
echo "node2 off      device 0    115200  -"
[ -n "\$MSD_DEV" ] && echo "" && echo "node1: USB 2207:350b, RockChip / USB-MSC, serial rockchip" && \
  echo "node1 \$MSD_DEV  mmcblk0    29.1 GiB   2207:350b  -                    Rockusb device"
EOS
chmod +x "$md/bmcli"
hook() {
  current="mdev hook: $*"
  NODE_STORAGE_RETRY_S=0 BMCLI_RUN_DIR="${HOOK_RUN:-$md/none}" ACTION="$1" MDEV="$2" SYSFS="$md/sys" DEVDIR="$md/dev" BMCLI="$md/bmcli" MSD_DEV="${3-$md/dev/sda}" \
    sh "$tests_dir/../etc/mdev.d/node-storage" > "$tmp/out" 2>&1
  if [ $? = 0 ]; then ok; else fail "exit code"; fi
}
expect_link() {
  current="mdev hook: $1"
  if [ "$(readlink "$md/dev/$1" 2> /dev/null)" = "$2" ]; then ok; else fail "$1 -> '$(readlink "$md/dev/$1")', expected $2"; fi
}
expect_nolink() {
  current="mdev hook: no $1"
  if [ -e "$md/dev/$1" ] || [ -L "$md/dev/$1" ]; then fail "$1 exists"; else ok; fi
}
# RK1
hook add sda; hook add sda1; hook add sda2
expect_link node1/mmcblk0 ../sda
expect_link node1/mmcblk0p1 ../sda1
expect_link node1/mmcblk0p2 ../sda2
hook remove sda1; hook remove sda2; hook remove sda
expect_nolink node1
# CM4
hook add sdb sdb; hook add sdb1 sdb
expect_link node1/mmcblk0 ../sdb
expect_link node1/mmcblk0p1 ../sdb1
hook remove sdb1 sdb; hook remove sdb sdb
expect_nolink node1
# CM4 mass-storage-gadget64: several disks, named by the inquiry string,
# all of the node in msd
hook add sde; hook add sde1; hook add sdf; hook add sdf2; hook add sdg; hook add sdg1; hook add sdh
expect_link node1/mmcblk0 ../sde
expect_link node1/mmcblk0p1 ../sde1
expect_link node1/nvme0n1 ../sdf
expect_link node1/nvme0n1p2 ../sdf2
expect_link node1/sda ../sdg
expect_link node1/sda1 ../sdg1
expect_link node1/mmcblk0boot0 ../sdh
for m in sde1 sde sdf2 sdf sdg1 sdg sdh; do hook remove $m; done
expect_nolink node1
# no name in the inquiry string: not linked
hook add sdi
expect_nolink node1
# a name with a leading dot ("..": the node's choice): not linked
hook add sdy
expect_nolink node1
current="mdev hook: '..' refused"
if [ -L "$md/dev/sdy" ] || [ -L "$md/dev/.." ]; then fail "a link outside the node's dir"; else ok; fi
hook add sdz
expect_nolink node1
# other ids (another Rockchip id, a USB stick): not linked
hook add sdc sdc; hook add sdd sdd
expect_nolink node1
# no node in msd: not linked
hook add sda ""
expect_nolink node1
# the node from bmcli's run file, without asking bmcli (stub: no node)
mkdir -p "$md/run"
echo node3 > "$md/run/msd"
HOOK_RUN="$md/run"; hook add sda ""
expect_link node3/mmcblk0 ../sda
HOOK_RUN="$md/run"; hook remove sda ""
expect_nolink node3
# v2.5: the port of the node hub, no run file needed (after a BMC reboot)
for x in "1-1 05e3 0608" "1-1/1-1.3 0a5c 0104" "1-1/1-1.4 1d6b 0104" "6-1 05e3 0607" "6-1/6-1.2 0a5c 0104"; do
  set -- $x
  mkdir -p "$md/sys/devices/hub/$1"
  echo "$2" > "$md/sys/devices/hub/$1/idVendor"; echo "$3" > "$md/sys/devices/hub/$1/idProduct"
done
for x in "sdj 1-1/1-1.3 mmcblk0_" "sdk 1-1/1-1.4 nvme0n1_" "sdl 6-1/6-1.2 mmcblk0_"; do
  set -- $x
  b="$md/sys/devices/hub/$2/${2##*/}:1.0/host0/block/$1"
  mkdir -p "$b/device"
  echo "$3" | tr _ ' ' > "$b/device/vendor"; : > "$b/device/model"
  ln -s "../devices/hub/$2/${2##*/}:1.0/host0/block/$1" "$md/sys/block/$1"
done
HOOK_RUN="$md/run"; hook add sdj ""; hook add sdj1 ""; hook add sdk ""
expect_link node3/mmcblk0 ../sdj
expect_link node3/mmcblk0p1 ../sdj1
expect_link node4/nvme0n1 ../sdk
HOOK_RUN="$md/run"; hook remove sdj1 ""; hook remove sdj ""; hook remove sdk ""
expect_nolink node3
expect_nolink node4
# the hub port wins over the v2.4 run file
echo node1 > "$md/run/msd"
HOOK_RUN="$md/run"; hook add sdj ""
expect_link node3/mmcblk0 ../sdj
expect_nolink node1
HOOK_RUN="$md/run"; hook remove sdj ""
rm -f "$md/run/msd"
# another hub: not the node hub, bmcli is asked (none in msd here)
HOOK_RUN="$md/run"; hook add sdl ""
expect_nolink node2
expect_nolink node1
# empty (after msd stop) or garbage: bmcli is asked
for c in "" "nodeX"; do
  printf '%s' "$c" > "$md/run/msd"
  HOOK_RUN="$md/run"; hook add sda
  expect_link node1/mmcblk0 ../sda
  HOOK_RUN="$md/run"; hook remove sda
done
HOOK_RUN=
current="mdev hook: syntax"
if sh -n "$tests_dir/../etc/mdev.d/node-storage"; then ok; else fail "syntax"; fi

#--- kexec hook (etc/conf.d/kexec-load) against a fake sysfs and fake
# device trees, sourced like the init script does: a DT is a directory
# (node = dir, property = file with the raw bytes), the fdtget stub answers
# from it, fdtput and dumpimage log their calls
BMCLI_BOARD=kexec
kx="$tmp/kexec"
conf="$tests_dir/../etc/conf.d"
mkdir -p "$kx/bin" "$kx/reg"
for t in fdtput dumpimage; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$t" "$kx" > "$kx/bin/$t"
  chmod +x "$kx/bin/$t"
done
cat > "$kx/bin/fdtget" << 'EOS'
#!/bin/sh
t= mode=
while [ $# -gt 0 ]; do
  case "$1" in
    -t ) t="$2"; shift 2 ;;
    -l|-p ) mode="$1"; shift ;;
    * ) break ;;
  esac
done
[ -d "$1" ] || exit 1
d="$1${2%/}"
[ -d "$d" ] || exit 1
case "$mode" in
  -l ) cat "$d/.order" 2> /dev/null || find "$d" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | sort ;;
  -p ) find "$d" -mindepth 1 -maxdepth 1 -type f ! -name '.*' -exec basename {} \; | sort ;;
  * ) [ -f "$d/$3" ] || exit 1
      case "$t" in
        bx ) od -A n -t x1 "$d/$3" | tr -s ' \n' '  ' | sed 's/^ //; s/ $//' ;;
        * ) tr -d '\0' < "$d/$3"; echo ;;
      esac ;;
esac
EOS
chmod +x "$kx/bin/fdtget"
# dtc stub: prints the memreserve lines of $kx/memreserve
printf '#!/bin/sh\ncat "%s/memreserve" 2> /dev/null\n' "$kx" > "$kx/bin/dtc"
chmod +x "$kx/bin/dtc"
# running DT, with what U-Boot adds
f="$kx/fdt"
mkdir -p "$f/chosen" "$f/memory" "$f/psci" "$f/cpus/cpu@0" "$f/cpus/cpu@1" \
  "$f/soc/ethernet@4500000" "$f/soc/i2c@2502800/eeprom@50"
printf 'config-v2.4.0#locked\0' > "$f/chosen/u-boot,bootconf"
printf '2024.01\0' > "$f/chosen/u-boot,version"
printf 'loglevel=8\0' > "$f/chosen/bootargs"
printf '934\0' > "$f/serial-number"
printf 'memory\0' > "$f/memory/device_type"
printf '\100\000\000\000\010\000\000\000' > "$f/memory/reg"
printf 'smc\0' > "$f/psci/method"
printf 'psci\0' > "$f/cpus/cpu@0/enable-method"
printf '\002\000\144\043\247\101' > "$f/soc/ethernet@4500000/local-mac-address"
: > "$f/soc/i2c@2502800/eeprom@50/read-only"
printf '/memreserve/\t0x0000000047fb8000 0x0000000000003000;\n' > "$kx/memreserve"
# FIT: image order kernel6_8, fdt-v2.4.0, kernel-v25, fdt-v2.5.1
i="$kx/itb"
mkdir -p "$i/images/kernel6_8" "$i/images/fdt-v2.4.0" "$i/images/kernel-v25" "$i/images/fdt-v2.5.1" \
  "$i/configurations/config-v2.4.0" "$i/configurations/config-v2.5.1"
printf 'kernel6_8\nfdt-v2.4.0\nkernel-v25\nfdt-v2.5.1\n' > "$i/images/.order"
printf 'config-v2.4.0\0' > "$i/configurations/default"
printf 'kernel6_8\0' > "$i/configurations/config-v2.4.0/kernel"
printf 'fdt-v2.4.0\0' > "$i/configurations/config-v2.4.0/fdt"
printf 'kernel-v25\0' > "$i/configurations/config-v2.5.1/kernel"
printf 'fdt-v2.5.1\0' > "$i/configurations/config-v2.5.1/fdt"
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
# kx_run <expected exit code> <function> <args...>: source the hook, call
kx_run() {
  expected_rc="$1"; shift
  current="kexec hooks: $*"
  : > "$kx/calls"
  PATH="$kx/bin:$PATH" BMC_KEXEC_FDT="$kx/fdt" BMC_KEXEC_ITB="${KX_ITB:-$kx/itb}" \
    BMC_KEXEC_REGULATORS="$kx/reg" BMC_KEXEC_DIR="$kx/run" BMC_KEXEC_UNLOCK="$kx/unlock" \
    BMC_KEXEC_ROOT="$kx/root" sh -c '. "$1"; shift; "$@"' sh "$conf/kexec-load" "$@" > "$tmp/out" 2>&1
  rc=$?
  [ -n "$VERBOSE" ] && { echo "\$ $current  [exit $rc]"; cat "$tmp/out" "$kx/calls"; }
  if [ "$rc" -ne "$expected_rc" ]; then fail "exit code $rc, expected $expected_rc"; else ok; fi
}
expect_call() { if grep -qxF -- "$1" "$kx/calls"; then ok; else fail "no call '$1'"; fi; }
expect_no_call() { if grep -qF -- "$1" "$kx/calls"; then fail "unexpected call '$1'"; else ok; fi; }

o="$kx/out.dtb"
kx_run 0 kx_make_dtb "$o"
# the FDT of the FIT config U-Boot booted (index 1), not the booted one
expect "fdt: fdt-v2.4.0 (FIT config config-v2.4.0)"
expect_call "dumpimage -T flat_dt -p 1 -o $o $kx/itb"
# U-Boot fixups copied as bytes, booleans without a value
expect_call "fdtput -t bx $o / serial-number 39 33 34 00"
expect_call "fdtput -t bx $o /chosen u-boot,bootconf 63 6f 6e 66 69 67 2d 76 32 2e 34 2e 30 23 6c 6f 63 6b 65 64 00"
expect_call "fdtput -t bx $o /memory reg 40 00 00 00 08 00 00 00"
expect_call "fdtput -t bx $o /memory device_type 6d 65 6d 6f 72 79 00"
expect_call "fdtput -c -p $o /psci"
expect_call "fdtput -t bx $o /psci method 73 6d 63 00"
expect_call "fdtput -t bx $o /cpus/cpu@0 enable-method 70 73 63 69 00"
expect_call "fdtput -t bx $o /soc/ethernet@4500000 local-mac-address 02 00 64 23 a7 41"
expect_call "fdtput $o /soc/i2c@2502800/eeprom@50 read-only"
# absent in the running DT: not copied; bootargs comes from kexec
expect_no_call "cpu@1"
expect_no_call "partition@0"
expect_no_call "bootargs"
# memreserve as a reserved-memory node
expect "memreserve: /reserved-memory/memreserve@47fb8000 (3000 bytes)"
expect_call "fdtput -c $o /reserved-memory"
expect_call "fdtput -t u $o /reserved-memory #address-cells 1"
expect_call "fdtput $o /reserved-memory ranges"
expect_call "fdtput -t x $o /reserved-memory/memreserve@47fb8000 reg 47fb8000 3000"
# node rails
expect "keep on: /regulator-slot3 (slot3)"
expect "keep on: /regulator-atx-psu (atx-psu)"
expect_not "slot4"
expect_call "fdtput $o /regulator-slot3 regulator-boot-on"
expect_call "fdtput $o /regulator-atx-psu regulator-boot-on"
expect_no_call "bmc-kexec-boot-on"
# no rail on, no memreserve
echo disabled > "$kx/reg/regulator.4/state"
mv "$kx/memreserve" "$kx/memreserve.off"
kx_run 0 kx_make_dtb "$o"
expect "nothing to keep"
expect_no_call "regulator-boot-on"
expect_no_call "reserved-memory"
mv "$kx/memreserve.off" "$kx/memreserve"
echo enabled > "$kx/reg/regulator.4/state"
# a memreserve beyond 4 GiB does not fit one address cell
cp "$kx/memreserve" "$kx/memreserve.ok"
printf '/memreserve/\t0x0000000147fb8000 0x0000000000003000;\n' > "$kx/memreserve"
kx_run 1 kx_make_dtb "$o"
expect "does not fit #address-cells 1"
cp "$kx/memreserve.ok" "$kx/memreserve"

# after a kexec of ours: no /memreserve/ in the running DT, but our
# reserved-memory node, which is carried over
mv "$kx/memreserve" "$kx/memreserve.off"
mkdir -p "$f/reserved-memory/memreserve@47fb8000"
echo "47fb8000 3000" > "$f/reserved-memory/memreserve@47fb8000/reg"
kx_run 0 kx_make_dtb "$o"
expect "memreserve: /reserved-memory/memreserve@47fb8000 (3000 bytes)"
expect_call "fdtput -t x $o /reserved-memory/memreserve@47fb8000 reg 47fb8000 3000"
rm -r "$f/reserved-memory"
mv "$kx/memreserve.off" "$kx/memreserve"
# after a kexec of ours the kernel has no "-SUPPLY" links for rails that
# were on: the supply is found by the vin-supply phandle in the DT
rm "$kx/reg/regulator.1/regulator.4-SUPPLY" "$kx/reg/regulator.1/regulator.5-SUPPLY"
b="$kx/firmware/devicetree/base"
mkdir -p "$b/regulator-atx-psu" "$b/regulator-slot3" "$b/regulator-slot4"
printf '\000\000\000\076' > "$b/regulator-atx-psu/phandle"
printf '\000\000\000\076' > "$b/regulator-slot3/vin-supply"
printf '\000\000\000\076' > "$b/regulator-slot4/vin-supply"
printf '\000\000\000\101' > "$b/regulator-slot3/phandle"
kx_run 0 kx_make_dtb "$o"
expect "keep on: /regulator-slot3 (slot3)"
expect "keep on: /regulator-atx-psu (atx-psu)"
expect_not "slot4"
# an off supply is not kept
echo disabled > "$kx/reg/regulator.1/state"
kx_run 0 kx_make_dtb "$o"
expect_not "atx-psu"
echo enabled > "$kx/reg/regulator.1/state"
# a supply with another phandle is not followed
printf '\000\000\000\077' > "$b/regulator-slot3/vin-supply"
kx_run 0 kx_make_dtb "$o"
expect_not "atx-psu"
rm -r "$b"
ln -s /dev/null "$kx/reg/regulator.1/regulator.4-SUPPLY"
ln -s /dev/null "$kx/reg/regulator.1/regulator.5-SUPPLY"

# kernel and fdt: from the FIT config U-Boot booted, else the default config
printf 'config-v2.5.1#locked\0' > "$f/chosen/u-boot,bootconf"
kx_run 0 kx_fit_extract kernel "$kx/zImage"
expect "kernel: kernel-v25 (FIT config config-v2.5.1)"
expect_call "dumpimage -T flat_dt -p 2 -o $kx/zImage $kx/itb"
kx_run 0 kx_make_dtb "$o"
expect "fdt: fdt-v2.5.1 (FIT config config-v2.5.1)"
expect_call "dumpimage -T flat_dt -p 3 -o $o $kx/itb"
rm "$f/chosen/u-boot,bootconf"
kx_run 0 kx_fit_extract kernel "$kx/zImage"
expect "kernel: kernel6_8 (FIT config config-v2.4.0)"
expect_call "dumpimage -T flat_dt -p 0 -o $kx/zImage $kx/itb"
printf 'config-v2.4.0#locked\0' > "$f/chosen/u-boot,bootconf"
KX_ITB="$kx/missing" kx_run 1 kx_fit_extract kernel "$kx/zImage"
expect "cannot read"

# write protection (U-Boot's #locked): set on every kexec, even when the
# running system is unlocked, so an unlock holds for one kexec boot only;
# only on nodes of the running DT (no partition@0 in this one)
rm "$f/soc/i2c@2502800/eeprom@50/read-only"
kx_run 0 kx_make_dtb "$o"
expect_call "fdtput -c -p $o /soc/i2c@2502800/eeprom@50"
expect_call "fdtput $o /soc/i2c@2502800/eeprom@50 read-only"
expect_no_call "partition@0"
# the flag of NAND unlock: no read-only
: > "$kx/unlock"
kx_run 0 kx_make_dtb "$o"
expect "unlocked for this kexec boot ($kx/unlock)"
expect_call "fdtput -d $o /soc/i2c@2502800/eeprom@50 read-only"
expect_no_call "fdtput $o /soc/i2c@2502800/eeprom@50 read-only"
rm "$kx/unlock"
: > "$f/soc/i2c@2502800/eeprom@50/read-only"

#--- kexec hook as the init script calls it
for f in "$conf"/kexec-load "$conf"/bmc \
  "$tests_dir"/../etc/init.d/bmc; do
  current="syntax $f"
  if sh -n "$f" > "$tmp/out" 2>&1; then ok; else fail "syntax"; fi
done
# only kx_ helpers and the hook: the file is sourced into openrc-run
current="kexec hook: function names"
if grep -hoE '^[A-Za-z_][A-Za-z0-9_]*\(\)' "$conf/kexec-load" |
     grep -vE '^(kx_[a-z_]+|kexec_load_prepare)\(\)$' > "$tmp/out"; then
  fail "unprefixed functions: $(cat "$tmp/out")"; else ok; fi
kx_run 0 eval 'kexec_load_prepare && echo "$BOOTPART/$KERNEL|$INITRD|$DTB"'
expect "$kx/run/zImage||$kx/run/dtb"
expect_call "dumpimage -T flat_dt -p 0 -o $kx/run/zImage $kx/itb"
expect_call "dumpimage -T flat_dt -p 1 -o $kx/run/dtb $kx/itb"
# a failing hook returns 1, it does not end the init script that sourced it
KX_ITB="$kx/missing" kx_run 0 eval 'kexec_load_prepare; echo "rc=$? still here, BOOTPART=${BOOTPART:-unset}"'
expect "cannot read $kx/missing"
expect "rc=1 still here, BOOTPART=unset"
# NAND kexec: kernel and DTB from the FIT in BMC_KEXEC_ROOT, its root
# arguments replace those of the running command line
mkdir -p "$kx/root"
ln -s "$kx/itb" "$kx/root/turing-pi2.itb"
echo "ubi.mtd=ubi ubi.block=0,rootfs root=/dev/ubiblock0_1 rootfstype=squashfs" > "$kx/root/cmdline"
kx_run 0 eval 'CMDLINE="loglevel=8 init=/sbin/preinit root=PARTUUID=9522f657-01 rootwait=5 normalboot"; kexec_load_prepare && echo "cmdline=[$CMDLINE]"'
expect "cmdline=[loglevel=8 init=/sbin/preinit rootwait=5 normalboot ubi.mtd=ubi ubi.block=0,rootfs root=/dev/ubiblock0_1 rootfstype=squashfs]"
expect_call "dumpimage -T flat_dt -p 0 -o $kx/run/zImage $kx/root/turing-pi2.itb"
expect_call "dumpimage -T flat_dt -p 1 -o $kx/run/dtb $kx/root/turing-pi2.itb"
# incomplete: the hook fails, the reboot is a reset
rm "$kx/root/cmdline"
kx_run 0 eval 'CMDLINE=x; kexec_load_prepare; echo "rc=$? CMDLINE=$CMDLINE"'
expect "lacks turing-pi2.itb or cmdline"
expect "rc=1 CMDLINE=x"
rm -r "$kx/root"
# back to SD/MMC (NAND kexec mmc): the ubi arguments go as well
mkdir -p "$kx/root"
ln -s "$kx/itb" "$kx/root/turing-pi2.itb"
echo "root=PARTUUID=9522f657-01" > "$kx/root/cmdline"
kx_run 0 eval 'CMDLINE="loglevel=8 init=/sbin/preinit rootwait=5 normalboot ubi.mtd=ubi ubi.block=0,rootfs root=/dev/ubiblock0_1 rootfstype=squashfs"; kexec_load_prepare && echo "cmdline=[$CMDLINE]"'
expect "cmdline=[loglevel=8 init=/sbin/preinit rootwait=5 normalboot root=PARTUUID=9522f657-01]"
rm -r "$kx/root"

#--- conf.d/bmc: the node consoles are bmcli's (board sync), no stty there
current="conf.d/bmc: no start_post, no stty"
if grep -q 'start_post\|stty\|BMC_NODE_TTYS' "$conf/bmc"; then fail "still sets the ttys"; else ok; fi

#--- init.d/bmc stop(): flush (sync mode) or save (restore mode), stubbed
# bmc_stop <conf assignments>: prints the bmcli call and the eend status
mkdir -p "$tmp/stub"
printf '#!/bin/sh\nexit 1\n' > "$tmp/stub/rc-service"
printf '#!/bin/sh\nexit 0\n' > "$tmp/stub/rc-update"
printf '#!/bin/sh\necho "bmcli $*" >&2\n' > "$tmp/stub/bmcli"
chmod +x "$tmp/stub/rc-service" "$tmp/stub/rc-update" "$tmp/stub/bmcli"
bmc_stop() {
  current="init.d/bmc stop: $*"
  PATH="$tmp/stub:$PATH" sh -c '
    ebegin() { :; }; eend() { echo "eend $1"; }; ewarn() { :; }; eerror() { :; }
    BMCLI="$0"
    eval "$1"
    . "$2" > /dev/null
    . "$3" > /dev/null
    stop_pre; stop; stop_post' "$tmp/stub/bmcli" "$*" "$tests_dir/../etc/conf.d/bmc" \
    "$tests_dir/../etc/init.d/bmc" > "$tmp/out" 2>&1
}
# the state on a read-only /overlay: mmc rw before, ro after (the conf.d
# hooks stop_pre, stop_post); the stubs of the mmc service and /proc/mounts
# set by default (writable: no mmc call)
printf '#!/bin/sh\necho "mmc $*" >&2\n' > "$tmp/stub/mmc"
chmod +x "$tmp/stub/mmc"
printf '/dev/mmcblk0p2 /overlay ext4 rw,noatime 0 0\n' > "$tmp/stub/mounts.rw"
printf '/dev/root /rom/mnt ext4 ro,relatime 0 0\n/dev/mmcblk0p2 /overlay ext4 ro,noatime,discard 0 0\n' \
  > "$tmp/stub/mounts.ro"
_bmc_stop() { bmc_stop "BMC_MMC_INIT=$tmp/stub/mmc BMC_MOUNTS=$tmp/stub/mounts.rw $*"; }
bmc_stop ""
expect "bmcli board flush"
expect "eend 0"
_bmc_stop ""
expect_not "mmc"
_bmc_stop "BMC_MOUNTS=$tmp/stub/mounts.ro"
current="init.d/bmc stop: ro overlay: mmc rw, flush, mmc ro"
if [ "$(grep -v '^eend' "$tmp/out" | tr '\n' '|')" = "mmc rw|bmcli board flush|mmc ro|" ]; then ok
else fail "got: $(tr '\n' '|' < "$tmp/out")"; fi
_bmc_stop "BMC_MOUNTS=$tmp/stub/mounts.ro BMC_MMC_INIT=$tmp/stub/none"
expect_not "mmc"
expect "bmcli board flush"
_bmc_stop "BMC_MOUNTS=$tmp/stub/mounts.ro BMC_MODE=restore"
current="init.d/bmc stop: ro overlay, restore mode: mmc rw, save, mmc ro"
if [ "$(grep -v '^eend' "$tmp/out" | tr '\n' '|')" = "mmc rw|bmcli board save|mmc ro|" ]; then ok
else fail "got: $(tr '\n' '|' < "$tmp/out")"; fi
bmc_stop "BMC_FLUSH_ON_STOP=no"
expect_not "bmcli"
bmc_stop "BMC_MODE=restore"
expect "bmcli board save"
expect_not "board flush"
bmc_stop "BMC_MODE=restore BMC_SAVE_ON_STOP=no"
expect "bmcli board flush"
# a failed save: the cached state flushed once more, stop still succeeds
printf '#!/bin/sh\necho "bmcli $*" >&2\n[ "$2" != save ]\n' > "$tmp/stub/bmcli"
bmc_stop "BMC_MODE=restore BMC_FLUSH_ON_STOP=no"
expect "bmcli board save"
expect "eend 1"
expect "bmcli board flush"
expect "eend 0"
printf '#!/bin/sh\necho "bmcli $*" >&2\nexit 1\n' > "$tmp/stub/bmcli"
current="init.d/bmc stop: flush fails"
PATH="$tmp/stub:$PATH" sh -c '
  ebegin() { :; }; eend() { :; }; ewarn() { :; }; eerror() { :; }
  BMCLI="$0"
  . "$1" > /dev/null
  stop' "$tmp/stub/bmcli" "$tests_dir/../etc/init.d/bmc" > /dev/null 2>&1 && ok || fail "stop returned non-zero"
printf '#!/bin/sh\necho "bmcli $*" >&2\n' > "$tmp/stub/bmcli"

#--- node usb: route bmc (both revisions), release (v2.4 only)
for BMCLI_BOARD in v2_4 v2_5; do
  export BMCLI_BOARD
  fresh "$BMCLI_BOARD"
  run 0 board sync
  run 0 node power on 3
  run 1 node usb route 3
  expect "usb route: give the target: bmc"
  run 1 node usb route bmc
  expect "usb route: give the nodes"
  if [ "$BMCLI_BOARD" = v2_4 ]; then
    run 0 node usb route bmc 3
    expect "node3: usb to bmc (usb to bmc, usb mux node3"
    run 0 node 3
    expect "USB: to the BMC, node3 selected (USB-A port power disabled)"
    expect "node3 on       device 0"
    mock clear
    run 0 node usb route bmc 3
    expect "node3: usb to bmc (unchanged)"
    expect_changes 0
    run 1 node usb route bmc 1,3
    expect "routes one node at a time (USB mux), give one node"
    run 0 node usb release 1
    expect "node1: not routed, node3 is (unchanged)"
    mock clear
    run 0 node usb release 3
    expect "node3: usb released (mux off)"
    expect_changes 2
    run 0 node usb
    expect "USB: to the BMC, no node selected"
    run 0 node usb release 3
    expect "node3: not routed (unchanged)"
    # dry run: nothing switched
    mock clear
    run 0 -n node usb route bmc 2
    expect "would:"
    expect_changes 0
    # a node in msd: no other node routed, no release of it
    run 0 node msd 1
    run 2 node usb route bmc 3
    expect "node1 is in msd"
    run 0 node usb route bmc 1
    expect "node1: usb to bmc (unchanged)"
    # release of a node in msd: refused while a disk is mounted on the BMC
    mock file /proc/mounts "/dev/sda1 /mnt ext4 rw 0 0"
    run 2 node usb release 1
    expect "node1: /dev/sda1 on /mnt mounted on the BMC, unmount first"
    mock file /proc/mounts "/dev/sdb1 /mnt ext4 rw 0 0"
    mock clear
    run 0 node usb release 1
    expect "node1: usb released (mux off, msd left, node stays on)"
    expect_not "power"
    run 0 node 1
    expect "USB: to the BMC, no node selected"
    expect "node1 on       device 0    115200  4094 -         -"
    if [ -s "$BMCLI_RUN_DIR/msd" ]; then current="usb release: msd mark"; fail "$(cat "$BMCLI_RUN_DIR/msd")"; else ok; fi
    # another node may go into msd now
    run 0 node msd 3
    run 0 node msd stop 3
    run 0 node power off 1
  else
    run 0 node usb route bmc 3
    expect "node3: usb to bmc (the hub: nodes 1-4)"
    run 0 node usb route bmc 3
    expect "node3: usb to bmc (the hub: nodes 1-4) (unchanged)"
    run 0 node usb
    expect "USB: hub 2-1 to the BMC, node 1 on the hub"
    # node 1 on its USB-A port: back to the hub; several nodes at once
    mock line gpiochip0:192 1
    mock line gpiochip0:193 1
    run 0 node usb route bmc 1,3
    expect "node1: usb to bmc (the hub: nodes 1-4) (usb to bmc, node1 usb to the hub)"
    expect "node3: usb to bmc (the hub: nodes 1-4) (unchanged)"
    run 2 node usb release 3
    expect "usb release: not available on Turing Pi 2 (v2.5) yet"
    run 1 node usb route bmc 3 usb-a
    expect "unexpected 'usb-a'"
  fi
  run 0 node power off 3
done
export BMCLI_BOARD=v2_5

#--- helper scripts on, off, pwr (273_seed_config.sh.d/usr/local/bin, one
# multicall script) on top of bmcli
helpers="$tests_dir/../../273_seed_config.sh.d/usr/local/bin"
printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$LUA" "$bmcli" > "$tmp/bmcli-cmd"
chmod +x "$tmp/bmcli-cmd"
mkdir -p "$tmp/helpers"
for h in pwr on off; do ln -sf "$helpers/pwr" "$tmp/helpers/$h"; done
# helper <expected exit code> <name> ARGS
helper() {
  expected_rc="$1"; shift
  current="helper $*"
  h="$1"; shift
  BMCLI="$tmp/bmcli-cmd" sh "$tmp/helpers/$h" "$@" > "$tmp/out" 2>&1
  rc=$?
  [ -n "$VERBOSE" ] && { echo "\$ $current  [exit $rc]"; cat "$tmp/out"; }
  if [ "$rc" -ne "$expected_rc" ]; then fail "exit code $rc, expected $expected_rc"; else ok; fi
}
for BMCLI_BOARD in v2_4 v2_5; do
  export BMCLI_BOARD
  mock reboot cold
  run 0 board sync
  helper 0 on 1 3
  expect_power 1 on off
  expect_power 3 on off
  expect "node1 on"
  expect "node3 on"
  expect_not "node2"
  helper 0 on 3
  expect_power 3 on
  helper 0 pwr off 3 on 3
  expect_power 3 off on
  expect_power 3 on off
  helper 0 pwr reset 1
  expect_power 1 on on
  helper 0 off all
  expect_power 1 off on
  expect_power 2 off
  expect "node4 off"
  helper 0 pwr
  expect "node1 off"
  expect "node4 off"
  helper 2 pwr 3
  expect "E: no mode (on, off, reset, shutdown) before node '3'"
  helper 2 off foo
  expect "E: unknown 'foo'"
  helper 1 on 7
  expect "invalid node '7'"
done
ln -sf "$helpers/pwr" "$tmp/helpers/SN"
helper 1 SN
expect "E: multi-call script"
export BMCLI_BOARD=v2_5
if sh -n "$helpers/pwr"; then ok; else current="helper pwr: syntax"; fail "sh -n"; fi

#--- helper script msd on top of bmcli node msd
ln -sf "$helpers/msd" "$tmp/helpers/msd"
export BMCLI_BOARD=v2_4
fresh v2_4
helper 0 msd 1
expect "node1: msd /dev/sda mmcblk0 29.1 GiB (rockusb)"
helper 0 msd
expect "node1: USB 2207:350b"
helper 2 msd 3
expect "node1 is in msd"
helper 0 msd stop 1
expect "node1: msd stopped (power off)"
helper 1 msd --help
expect "msd stop NODE"
export BMCLI_BOARD=v2_5
if sh -n "$helpers/msd"; then ok; else current="helper msd: syntax"; fail "sh -n"; fi

echo "passed: $passed, failed: $failed"
[ "$failed" -eq 0 ]

# vim: ts=2 sw=2 et ft=sh
