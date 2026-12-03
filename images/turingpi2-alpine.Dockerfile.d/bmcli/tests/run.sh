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

  #--- power reset: power cycle, rail off, wait, on again
  fresh "$BMCLI_BOARD"
  run 0 node 1,2 power on
  mock clear
  run 0 -t node 1 power reset
  expect "node1: on -> on (rail off, en=0, off 2.0s, rail on, en=1)"
  expect_changes 4
  # the order on the hardware: off first, then on
  if mock log | tr '\n' ' ' | grep -q "node1-power/state disabled .*node1-en=0 .*node1-power/state enabled .*node1-en=1"; then ok; else
    current="power reset order"; fail "not off then on: $(mock log | tr '\n' ' ')"; fi
  # the time off: default 2 s plus settle twice, delay overrides it
  t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out")"
  if [ "${t:-0}" -ge 2200 ] && [ "$t" -lt 2300 ]; then ok; else current="power reset time"; fail "took ${t}ms"; fi
  run 0 -t node 1 power reset delay 0.5
  expect "off 0.5s"
  t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out")"
  if [ "${t:-0}" -ge 700 ] && [ "$t" -lt 800 ]; then ok; else current="power reset delay"; fail "took ${t}ms"; fi
  run 0 node 1
  expect "node1 on       on    1  "
  expect_file "$BMCLI_STATE" "node1_power=on"
  # off nodes stay off, all: only the ones that are on are cycled
  mock clear
  run 0 node power reset
  expect "node1: on -> on"
  expect "node2: on -> on"
  expect "node3: off (unchanged)"
  expect "node4: off (unchanged)"
  expect_changes 8
  run 0 node 3
  expect "node3 off      off   0  "
  # partial (rail on, en 0) is cycled too and comes back on
  mock set /sys/bus/platform/devices/node3-power/state enabled
  run 0 node 3 power reset
  expect "node3: partial -> on (rail off, off 2.0s, rail on, en=1)"
  # dry run: prints the cycle, changes nothing
  mock clear
  run 0 -n node 2 power reset
  expect "would: echo disabled > /sys/bus/platform/devices/node2-power/state"
  expect "would: sleep 2000ms"
  expect "would: echo enabled > /sys/bus/platform/devices/node2-power/state"
  expect "would: gpioset -t0 node2-en=1"
  expect "node2: on -> on"
  expect_changes 0
  run 1 node 1 power on delay 3
  expect "delay only goes with reset"
  run 1 node 1 power reset delay x
  expect "delay: expected seconds"
  run 1 node 1 power reset timeout 3
  expect "timeout only goes with shutdown"

  #--- node msd: RK1 storage as a block device, exported by the BMC gadget
  fresh "$BMCLI_BOARD"
  if [ "$BMCLI_BOARD" = v2_4 ]; then
    run 0 node 1 power on
    mock clear
    run 0 -t node 1 msd
    expect "node1: msd /dev/sda (31.3 GB, Rockusb device, rockusb), exported on musb-hdrc.2.auto"
    # the order bmcd uses: off, route, mux, boot pin, settle, on, pin released
    if mock log | tr '\n' ' ' | grep -q "node1-power/state disabled .*gpiochip0:197=1 .*usb-port-power/state disabled .*gpiochip0:195=1 .*node1-rpiboot=1 .*node1-power/state enabled .*node1-en=1 .*node1-rpiboot=0 .*rkdeveloptool db .*lun.0/file /dev/sda .*ln -s .*UDC musb-hdrc.2.auto"; then ok; else
      current="msd order"; fail "$(mock log | tr '\n' ' ')"; fi
    t="$(sed -n 's/.* \([0-9]*\)ms$/\1/p' "$tmp/out")"
    if [ "${t:-0}" -ge 3000 ]; then ok; else current="msd settle"; fail "took ${t}ms"; fi
    run 0 node 1
    expect "node1 on       on    1    msd /dev/sda (rockusb), exported"
    run 0 board
    expect "node1 on       on    1    msd /dev/sda (rockusb), exported"
    expect_not "node2 off      off   0    msd"
    # again: the LUN is replaced, not linked twice
    mock clear
    run 0 node 1 msd
    expect "node1: msd /dev/sda"
    if [ "$(mock log | grep -c '^ln -s')" = 1 ] && mock log | grep -q '^rm .*configs/c.1/mass_storage.0'; then ok; else
      current="msd twice"; fail "$(mock log | tr '\n' ' ')"; fi
    # stop: gadget released, node off, boot pin released
    mock clear
    run 0 node 1 msd stop
    expect "node1: msd stopped (gadget lun released, power off)"
    expect_changes 8
    run 0 node 1
    expect "node1 off      off   0  "
    expect_not "msd"
    mock clear
    run 0 node 1 msd stop
    expect "node1: msd stopped"
    expect_not "gadget"
    # noexport: the block device only
    mock clear
    run 0 node 1 msd noexport
    expect "node1: msd /dev/sda"
    expect_not "exported"
    run 0 node 1
    expect "node1 on       on    1    msd /dev/sda (rockusb)"
    expect_not "exported"
    if mock log | grep -q 'ln -s'; then current="msd noexport"; fail "linked"; else ok; fi
    run 0 node 1 msd stop
    # CM4: rpiboot with the msd firmware, the eMMC as RPi-MSD- disk
    mock clear
    run 0 node 3 msd
    expect "node3: msd /dev/sda (63.9 GB, 0001, rpiboot), exported on musb-hdrc.2.auto"
    run 0 node 3
    expect "node3 on       on    1    msd /dev/sda (rpiboot), exported"
    if mock log | tr '\n' ' ' | grep -q "gpiochip0:193=1 gpioset gpiochip0:194=1 gpioset gpiochip0:192=0 gpioset gpiochip0:195=0 .*node3-rpiboot=1 .*rpiboot -d /opt/rpiboot/share/rpiboot/msd .*lun.0/file /dev/sda"; then ok; else
      current="msd cm4"; fail "$(mock log | tr '\n' ' ')"; fi
    if mock log | grep -q rkdeveloptool; then current="msd cm4 rkdeveloptool"; fail "rkdeveloptool called"; else ok; fi
    run 0 node 3 msd stop
    expect "node3: msd stopped (gadget lun released, power off)"
    # CM4: rpiboot with usbboot mass-storage-gadget64 (0a5c:0104, the
    # disk named in the vendor field)
    mkdir -p "$tmp/mass-storage-gadget64"
    BMCLI_RPIBOOT_DIR="$tmp/mass-storage-gadget64" run 0 node 3 msd
    expect "node3: msd /dev/sda (63.9 GB, mmcblk0, rpiboot), exported on musb-hdrc.2.auto"
    run 0 node 3
    expect "node3 on       on    1    msd /dev/sda (rpiboot), exported"
    run 0 node 3 msd stop
    # CM4: the mass-storage-gadget64 bootfiles.bin is preferred if present,
    # linked into the run dir; BMCLI_CM4_MSG64="" uses the legacy firmware
    : > "$tmp/msg64.bin"
    mock clear
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 -v node 3 msd
    expect "node3: msd /dev/sda (63.9 GB, mmcblk0, rpiboot), exported"
    expect "mass-storage-gadget64 loaded"
    if mock log | grep -q "rpiboot -d $tmp/run/rpiboot-msg64"; then ok; else current="msd msg64 dir"; fail "$(mock log | grep rpiboot)"; fi
    current="msd msg64 link"
    if [ "$(readlink "$tmp/run/rpiboot-msg64/bootfiles.bin")" = "$tmp/msg64.bin" ]; then ok; else fail "$(ls -l "$tmp/run/rpiboot-msg64")"; fi
    run 0 node 3 msd stop
    # again: the link is replaced, also a dangling one
    ln -sfn "$tmp/gone.bin" "$tmp/run/rpiboot-msg64/bootfiles.bin"
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RUN_DIR="$tmp/run" run 0 node 3 msd
    expect "node3: msd /dev/sda (63.9 GB, mmcblk0, rpiboot), exported"
    run 0 node 3 msd stop
    mock clear
    BMCLI_CM4_MSG64="" BMCLI_RUN_DIR="$tmp/run" run 0 -v node 3 msd
    expect "node3: msd /dev/sda (63.9 GB, 0001, rpiboot), exported"
    expect "msd firmware loaded"
    run 0 node 3 msd stop
    # BMCLI_RPIBOOT_DIR wins over the gadget
    mock clear
    BMCLI_CM4_MSG64="$tmp/msg64.bin" BMCLI_RPIBOOT_DIR=/opt/rpiboot/share/rpiboot/msd run 0 node 3 msd
    expect "node3: msd /dev/sda (63.9 GB, 0001, rpiboot), exported"
    run 0 node 3 msd stop
    # a node without a module that boots from USB: timeout, left on
    run 2 node 2 msd
    expect "node2: no USB boot device (RK1, CM4) after 15s"
    expect "bmcli node 2 msd stop"
    run 0 node 2 msd stop
    # boot files missing
    BMCLI_RPIBOOT_DIR=/nonexistent run 2 node 3 msd
    expect "rpiboot: /nonexistent missing"
    run 0 node 3 msd stop
    # dry run: prints the sequence, changes nothing
    mock clear
    run 0 -n node 1 msd
    expect "would: gpioset -t0 -c gpiochip0 193=0 194=0 192=1 195=1"
    expect "would: gpioset -t0 node1-rpiboot=0"
    expect "node1: msd (dry run)"
    expect_changes 0
  else
    run 2 node 1 msd
    expect "msd: not supported on Turing Pi 2 (v2.5) yet"
  fi
  run 1 node msd
  expect "msd: give exactly one node"
  run 1 node 1,2 msd
  expect "msd: give exactly one node"
  run 1 node 1 msd foo
  expect "expected stop, noexport or a node id"

  #--- state not writable (read-only overlay): the switch counts, a warning
  fresh "$BMCLI_BOARD"
  : > "$tmp/ro"
  BMCLI_STATE="$tmp/ro/state" run 0 node 1 power on
  expect "node1: off -> on (rail on, en=1)"
  expect "W: state not saved:"
  BMCLI_STATE="$tmp/ro/state" run 0 node 1 power reset delay 0
  expect "node1: on -> on"
  expect "W: state not saved:"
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
  run 0 node 2 power on
  expect "node2: partial -> on (en=1)"
done

#--- mdev hook (etc/mdev.d/node-storage): links the storage of a node in
# msd as /dev/nodeN/mmcblk0*, matched by the USB ids of its device
md="$tmp/mdev"
mkdir -p "$md/dev" "$md/sys/block"
# disk, USB device, ids, SCSI vendor (8 bytes) and model (16 bytes)
for x in "sda 2-1 2207 350b Rockchip:Rockusb_device__" "sdb 1-1 0a5c 0001 RPi-MSD-:0001____________" \
    "sdc 3-1 2207 350a Rockchip:Rockusb_device__" "sdd 4-1 0781 5567 SanDisk_:Cruzer_Blade____" \
    "sde 5-1 0a5c 0104 mmcblk0_:________________" "sdf 5-1 0a5c 0104 nvme0n1_:________________" \
    "sdg 5-1 0a5c 0104 sda_____:________________" "sdh 5-1 0a5c 0104 mmcblk0b:oot0____________" \
    "sdi 5-1 0a5c 0104 ________:________________"; do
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
[ -n "\$MSD_DEV" ] && echo "node1 on       on    1    msd \$MSD_DEV (rockusb), exported"
echo "node2 off      off   0  "
EOS
chmod +x "$md/bmcli"
hook() {
  current="mdev hook: $*"
  NODE_STORAGE_RETRY_S=0 ACTION="$1" MDEV="$2" SYSFS="$md/sys" DEVDIR="$md/dev" BMCLI="$md/bmcli" MSD_DEV="${3-$md/dev/sda}" \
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
# other ids (another Rockchip id, a USB stick): not linked
hook add sdc sdc; hook add sdd sdd
expect_nolink node1
# no node in msd: not linked
hook add sda ""
expect_nolink node1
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
    BMC_KEXEC_REGULATORS="$kx/reg" BMC_KEXEC_DIR="$kx/run" \
    sh -c '. "$1"; shift; "$@"' sh "$conf/kexec-load" "$@" > "$tmp/out" 2>&1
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
