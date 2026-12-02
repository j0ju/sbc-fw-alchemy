# bmcli – board management CLI for the Turing Pi 2 BMC

`bmcli` controls the Turing Pi 2 (v2.4, v2.5) from its BMC. It is meant to
replace `bmcd`/`tpi` on the Alpine image in the long run. It is written in
Lua 5.4 and is **not a daemon**: it writes sysfs and sets GPIO lines through
the libgpiod v2 tools, then exits.

Status: proof of concept, node power and board state only.

* code: `images/turingpi2-alpine.Dockerfile.d/bmcli/`
* recipe: `recipes/alpine/bmcli/` (needs the image to be `meta: onestep`)
* plan and hardware findings: Claude project "bmcli", `claude/bmcli-plan.md`

## Usage

Syntax follows `ip` from iproute2: `bmcli OBJECT [ID] [VERB] [ARGS]`.
Names can be abbreviated if unique (`bmcli n 2 p of`). IDs are `1`..`4`,
`all`, lists and ranges (`1,3`, `2-4`). Without an ID a command applies to all nodes.

```
bmcli node                      # status of all nodes
bmcli node 2 power on           # idempotent: "unchanged" if already on
bmcli node set 1,3 power off    # iproute2 style, same thing
bmcli node power off 4
bmcli board                     # board and node status
bmcli board save                # snapshot -> /var/lib/bmcli/state
bmcli board restore             # apply saved state, see below
bmcli board sync                # front panel power LED from actual state
bmcli -n node all power off     # dry run, prints what it would do
bmcli -t node 2 power on        # with timing
bmcli -v board                  # with latch shadow, LED and line errors
```

Exit codes: 0 ok, 1 usage error, 2 hardware or state file error.

## Status columns

| column | source |
|---|---|
| `RAIL`  | regulator `/sys/bus/platform/devices/nodeN-power/state` |
| `EN`    | line `nodeN-en`, read with `gpioget --as-is` (does not change it to input) |
| `LATCH` | v2.5 only: latch shadow word `/sys/bus/platform/devices/gpio-latch/shadow`, decoded like bmcd |
| `POWER` | `on` = rail on and en 1, `off` = rail off, `partial` = rail on but en 0 |

A `! latch says …` note means the latch and the rail/line disagree.

## Power sequencing

The order is taken from bmcd. To switch on: rail `enabled`, wait 100 ms, then
`nodeN-en=1`. To switch off: rail `disabled`, wait 100 ms, then `nodeN-en=0`. A
step is skipped when it is already in place, so repeated calls change nothing.
After a change the power LED is synced and the changed nodes are merged into
the saved state (`BMCLI_AUTOSAVE=0` turns that off). Only the touched nodes
are merged, so a command run after a cold boot does not overwrite the desired
state of the other nodes before `board restore` ran.

## State

`/var/lib/bmcli/state`, a shell-sourceable `key=value` file:

```
# bmcli state
board=v2_5
node1_power=on
node2_power=off
```

`board restore` reads `/var/lib/bmcli/state`. If that file does not exist it
reads the image default `/etc/bmcli/state`. If neither exists, it changes
nothing. Nodes missing from the file are left alone. Nodes switched on wait
`stagger` ms (default 1000) after the previous one, to spread the inrush.
`board save` writes nothing when the content did not change, to save flash writes.

## Service

`/etc/init.d/bmcli` (OpenRC) runs `board restore` and `board sync` on start,
and `board save` on stop. It refuses to act while `bmcd` is enabled in the default
runlevel, because both would fight over the lines. The recipe installs it but
enables it only with `BMCLI_ENABLE=yes`. Options are in `/etc/conf.d/bmcli`.

## Tests

```
images/turingpi2-alpine.Dockerfile.d/bmcli/tests/run.sh
```

These run every command against a simulated board (`BMCLI_HAL=mock`) for v2.4
and v2.5, including warm and cold reboots. They need `lua5.4` and `luac5.4`.
The simulated reboot behaviour is what we **expect**; the hardware PoC below
checks it.

## Hardware proof of concept: does the state survive a reboot?

Run it on each board revision.

1. Copy the bmcli directory to the BMC, eg.
   `scp -r images/turingpi2-alpine.Dockerfile.d/bmcli root@<bmc>:/root/`.
2. On the BMC, install the tools: `apk add lua5.4 libgpiod`.
3. Stop bmcd, which holds the lines and applies its own state:
   `rc-service bmcd stop; rc-update del bmcd default`.
4. Run `cd /root/bmcli; tests/hw-poc.sh preflight`.
5. Measure the timing on a node you may power cycle:
   `tests/hw-poc.sh timing 4 3`.
6. Test persistence: `tests/hw-poc.sh before "1=on 2=off 3=on 4=off"`,
   then `reboot`, then `tests/hw-poc.sh after`.
   * Keep the bmcli service disabled for this test, so you see what the
     hardware keeps by itself.
   * Set `POC_SSH_NODE<n>=root@<node>` for both runs. Then `after` also shows
     whether a node was power cycled during the reboot, even briefly.
7. Repeat step 6 with a cold boot (ATX off/on).
8. Repeat step 6 with the service enabled (`rc-update add bmcli boot`)
   and compare.

Expected results, to be confirmed by the PoC:

| | v2.4 | v2.5 |
|---|---|---|
| warm BMC reboot | lost: the SoC pins reset, so the nodes are switched off; the service restores them | kept by the latch |
| cold boot | off; restored by the service | off: the SPL clears the latch; restored by the service |
