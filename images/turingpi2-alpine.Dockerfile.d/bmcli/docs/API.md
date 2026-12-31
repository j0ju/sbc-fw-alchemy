# bmcli REST API, v1

The REST API that `bmcli api start` serves (the bmc service with
`BMC_API=yes`, the default). Setup, listeners, logging and the service:
`README.md`, section REST API. This file is the reference for clients: the
routes, what they take, what they answer.

The examples are answers of the simulated board (`BMCLI_HAL=mock`), JSON
reformatted, long lists cut (`...`).

## Basics

- HTTP/1.1, one request per connection (`Connection: close`). The body
  needs `Content-Length` (no chunked transfer: 501). Limits: request head
  16 KiB (431), body 64 KiB (413), 10 s to send the request (408).
- Base: `/api/v1`. Trailing slashes are ignored (`/api/v1/` = `/api/v1`). Names are
  exact, no abbreviations or aliases as on the command line (`image`, not
  `img`; `list`, not `ls`).
- Reads are `GET`, the fields in the query: `?nodes=1,3`.
- Switches are `POST` with `Content-Type: application/json` (else 415) and
  a JSON object as body (else 400); an empty body is an empty object.
  Query fields work there too, the body wins.
- Unknown fields: 400. A route takes `nodes`, `dry` and the fields listed
  for it.
- Answers are JSON (`/metrics` excepted), objects with sorted keys. Node
  maps (keyed by node number) are objects with string keys (`"3"`), empty
  tables are `[]`.
- Switches run one at a time (the board lock, shared with the local CLI).
  A busy board answers 409 at once, there is no queue. Reads never wait.
- The request is synchronous: the answer comes when the action is done (an
  `msd start` of an RK1 takes ~10 s, a `shutdown` up to its `timeout`).

### Fields

| field | where | value |
|---|---|---|
| `nodes` | all node routes | `3`, `[1,3]`, `"1,3"`, `"2-4"`, `"all"`, `"1 3"`, `["1-2", 4]`; 1..N (N = `nodes` of `GET /api/v1`). Reads: none = all. Switches: required (400 without) |
| `dry` | all routes | `true`, `1`, `"1"`, `"true"`, `"yes"`: a dry run, nothing switched; the steps it would take come in `log` with `dry: true` |
| `delay` | `power/reset` | seconds off between off and on, 0..3600 |
| `timeout` | `power/shutdown` | seconds to wait for the node to go down before cutting the power, 0..3600 |
| `target` | `usb/route` | `"bmc"` (the only one so far) |
| `sbc` | `image` | `RK1`, `CM4`, `CM5`, `ORIN` (exact case); none = all |
| `kind` | `image` | `img`, `tar`, `usbboot`; none = all |
| `vids` | `vlan/add`, `del`, `set` | tagged VIDs 1..4094: `"10,20-23"`, `[10, "20-23"]`; `set` also `"none"` (no tagged VLANs) |
| `pvid` | `vlan/add`, `del`, `set` | the untagged VLAN: `add` a VID (only on a port without a PVID, else 409), `set` a VID or `"none"`, `del` `true` |
| `ports` | `network/vlan/...` | `"ge0 ge1"`, `["bond0"]`: the uplinks of the mode (bridge: `ge0`, `ge1`; bond: `bond0`) |
| `mode`, `bond`, `hash`, `lacp` | `network/set` | `bridge`/`bond`; `802.3ad`/`balance-xor`/`active-backup` (the kernel's offload); `layer2+3`/`layer2`; `slow`/`fast` |
| `try` | `network/set`, `network/vlan/...` | seconds until a tried change is reverted unless confirmed, 10..3600, default 120 |
| `id` | `network/confirm`, `revert` | only this try (else the pending one) |

`delay` and `timeout` are numbers or numeric strings, fractions allowed
(milliseconds). The board lock is held that long.

### Answer

```json
{
  "ok": true,
  "result": { ... },
  "log": [ { "level": "notice", "message": "power: node3 off -> on (rail on, en=1)" } ]
}
```

| key | |
|---|---|
| `ok` | `true` on success (HTTP 200), `false` otherwise |
| `result` | the action's result, see the routes. On a failure too, when the action got that far (what was done before it failed) |
| `log` | what the action reported, level `info` and above, in order: `notice` the changes (also in the server's syslog), `info` waits and steps, `warning`, `err`. `dry: true` marks the steps of a dry run. Not on login, logout, `GET /api/v1` and refusals before the action |
| `error` | on a failure: `kind`, `message`; from an action also `exitcode` (the CLI's exit code), and where it applies `limit` (422) or `holder` (409, who holds the board lock) |

### Errors

| HTTP | `kind` | when |
|---|---|---|
| 400 | `usage` | unknown field, bad node, bad seconds, malformed JSON, nodes missing on a switch, a bad `target`, `sbc` or `kind` |
| 401 | `unauthorized` | TCP without credentials, wrong ones, expired session (with `WWW-Authenticate: Basic realm=...`, not for a request with `X-Requested-With`: a script, eg. the GUI, shows its own login instead of the browser's dialog) |
| 403 | `forbidden` | a static token whose scopes do not cover the path |
| 404 | `notfound` | no such route (CLI only commands too: `board save`, ...) |
| 405 | `usage` | wrong method (`Allow:` names the right one) |
| 409 | `busy` | another switch runs (board lock), another node is in msd (v2.4) |
| 409 | `state` | the board state does not allow it |
| 413, 431, 408 | `usage` | request too large or too slow |
| 415 | `usage` | POST without `Content-Type: application/json` |
| 422 | `unsupported` | the board cannot do it: msd of several nodes on v2.4 (`limit.msd_max`), `usb release` on v2.5 |
| 429 | `busy` | TCP: too many failed logins from this address (`Retry-After: 60`) |
| 500 | `failed` | the action failed (eg. no USB boot device), internal error |
| 501 | `usage` | `Transfer-Encoding` sent |
| 503 | `busy` / `failed` | TCP: too many requests at once (`Retry-After: 60`); PAM helper not available |

```json
HTTP/1.1 422 Unprocessable Content
{"ok": false, "log": [],
 "error": {"kind": "unsupported", "exitcode": 1, "limit": {"msd_max": 1},
  "message": "msd start: Turing Pi 2 (v2.4) routes one node at a time to the BMC (USB mux), give one node"}}
```

```json
HTTP/1.1 409 Conflict
{"ok": false, "log": [], "result": {"nodes": []},
 "error": {"kind": "busy", "exitcode": 2,
  "message": "node3 is in msd; Turing Pi 2 (v2.4) routes one node at a time to the BMC (USB mux): bmcli node msd stop 3"}}
```

## Authentication

The unix socket (`/run/bmcli/api.sock`, mode 0600) needs none: its file
mode is the access control, the user is `unix`. Over TCP every request but
`POST /api/v1/login` needs one of these (setup: `README.md`):

| | send | access |
|---|---|---|
| Basic | `Authorization: Basic ...` (`curl -u user`), checked by PAM on each request | all |
| session | cookie `bmcli_session=TOKEN` or `Authorization: Bearer TOKEN`, from `POST /api/v1/login` | all |
| static token | `Authorization: Bearer TOKEN` from `/etc/bmcli/static.token.db` | its scopes |

Scopes are path prefixes: `node` = `/api/v1/node` and below, `board` =
`/api/v1/board...`, `image` = `/api/v1/image...`, `metrics` = `/metrics`, `*` = all. `GET /api/v1` is allowed for
every valid token. A failed login costs ~1 s (Basic with PAM ~3 s); 10
failed logins from an address within 60 s (`api_max_fail=`): 429 for the
rest of that minute.

### `POST /api/v1/login`

Body `{"user": "...", "password": "..."}`, checked by PAM.

```json
HTTP/1.1 200 OK
Set-Cookie: bmcli_session=TOKEN; Path=/; HttpOnly; SameSite=Strict
{"ok": true, "result": {"user": "admin", "token": "TOKEN", "idle_s": 1800, "max_s": 43200}}
```

`token`: 64 hex digits. The session ends after `idle_s` without a request,
after `max_s` at most, on logout, and when the user's `/etc/shadow` entry
changes. `Secure` is added to the cookie with `api_cookie_secure=yes`.
Errors: 400 (user or password missing), 401 (wrong), 503 (PAM helper
failed).

### `POST /api/v1/logout`

Ends the session the request came with, clears the cookie (`Max-Age=0`).
Empty body, `Content-Type: application/json`.

```json
{"ok": true, "result": {"user": "admin", "session": "ended"}}
```

`session` is `"none"` when the request was authenticated otherwise (Basic,
static token).

## Routes

| method | path | CLI | fields |
|---|---|---|---|
| GET | `/api/v1` | | |
| GET | `/api/v1/node`, `/api/v1/node/status` | `node` | nodes |
| GET | `/api/v1/node/power`, `.../power/status` | `node power` | nodes |
| POST | `/api/v1/node/power/on` | `node power on` | nodes |
| POST | `/api/v1/node/power/off` | `node power off` | nodes |
| POST | `/api/v1/node/power/reset` | `node power reset` | nodes, delay |
| POST | `/api/v1/node/power/shutdown` | `node power shutdown` | nodes, timeout |
| GET | `/api/v1/node/usb`, `.../usb/status` | `node usb` | nodes |
| POST | `/api/v1/node/usb/route` | `node usb route bmc` | nodes, target |
| POST | `/api/v1/node/usb/release` | `node usb release` | nodes |
| GET | `/api/v1/node/msd`, `.../msd/status` | `node msd` | nodes |
| POST | `/api/v1/node/msd/start` | `node msd start` | nodes |
| POST | `/api/v1/node/msd/stop` | `node msd stop` | nodes |
| GET | `/api/v1/node/inventory`, `.../status`, `.../list` | `node inventory` | nodes |
| GET | `/api/v1/node/inventory/show` | `node inventory show` | nodes (required) |
| POST | `/api/v1/node/inventory/refresh` | `node inventory refresh` | nodes |
| GET | `/api/v1/node/serial`, `.../status`, `.../serial/speed`, `.../speed/status` | `node serial speed` | nodes |
| POST | `/api/v1/node/serial/speed/set` | `node serial speed set` | nodes (required), speed |
| GET | `/api/v1/node/vlan`, `.../status`, `.../list` | `node vlan` | nodes |
| POST | `/api/v1/node/vlan/add`, `.../del`, `.../set` | `node vlan add\|del\|set` | nodes (required), vids, pvid |
| GET | `/api/v1/board`, `/api/v1/board/status` | `board` | |
| GET | `/api/v1/board/metrics` | `board metrics` | |
| GET | `/api/v1/board/network`, `.../status`, `.../show` | `board network` | |
| POST | `/api/v1/board/network/set` | `board network set` | mode, bond, hash, lacp, try |
| POST | `/api/v1/board/network/vlan/add`, `.../del`, `.../set` | `board network vlan ...` | ports, vids, pvid, try |
| POST | `/api/v1/board/network/confirm`, `.../revert` | `board network confirm\|revert` | id |
| GET | `/api/v1/image/list` | `image list` (`image`) | sbc, kind |
| GET | `/metrics` | | |
| GET, HEAD | `/`, `/gui/...`, `/docs/...` | | static files, no login |

Not in the API (local CLI only): `board save|flush|restore|sync`, `node
boot`, `node flash`, `node erase`, `api start`. TODO: `image add|upload`,
`image del|rm` (see the end).

### `GET /api/v1`

The board and the routes, generated from the command tables: a client
builds its UI from it.

```json
{"ok": true, "result": {
  "board": "v2_4", "model": "Turing Pi 2 (v2.4)", "nodes": 4,
  "limits": {"msd_max": 1, "mux": true, "hub": false},
  "routes": [
    {"method": "GET", "path": "/api/v1/board"},
    ...
    {"method": "POST", "path": "/api/v1/node/power/reset", "seconds": ["delay"]},
    {"method": "POST", "path": "/api/v1/node/usb/route", "fields": ["target"]},
    ...
  ]}}
```

| key | |
|---|---|
| `board` | `v2_4`, `v2_5` |
| `nodes` | number of node slots |
| `limits.msd_max` | nodes in msd at once: 1 on v2.4 (USB mux), 4 on v2.5 (USB hub) |
| `limits.mux`, `limits.hub` | how the node USB reaches the BMC: one at a time through the mux (v2.4), all through a hub (v2.5) |
| `routes[]` | `method`, `path`; `seconds`: fields in seconds; `fields`: other fields. `nodes` and `dry` are not listed |

### Status: `GET /api/v1/node` and `.../power`, `.../usb`, `.../msd`

The same answer on all four: the whole board status (all nodes, whatever
`nodes` says) plus the stored inventory of the selected nodes. `result.nodes`
is the selection, the CLI renders only those.

```json
{"ok": true, "log": [], "result": {
  "nodes": [1, 3],
  "inventory": {"3": {"type": "CM4", "disks": "mmcblk0:59.5GiB", "inventory": "2026-12-10T16:24:46Z"}},
  "status": {
    "board": "v2_4",
    "power_led": "0",
    "nodes": [
      {"node": 1, "power": "off", "rail": "off", "en": 0, "en_driven": true},
      ...
    ],
    "usb": {"to": "usb-a", "port_power": "disabled",
            "nodes": [{"boot": 0, "device": 0}, ...]},
    "msd": []
  }}}
```

`status`:

| key | |
|---|---|
| `nodes[]` | per slot, in order: `node`; `power` `on`, `off`, `partial` (rail on, en held low), `unknown`; `rail` `on`/`off`; `en` level 0/1; `en_driven` (the BMC drives the line); v2.5: `latch` `on`/`off`; `msd` (the node's msd entry when in msd) |
| `power_led` | `"0"`, `"1"` |
| `usb.to` | where the node USB goes: `usb-a` (v2.4 front port), `usb-c` (v2.5), `bmc` |
| `usb.node` | v2.4: the node on the mux, when one is routed |
| `usb.nodes[]` | per slot: `boot` (USB boot pin asserted), v2.4: `device` (1 device mode, 0 host) |
| `usb.port_power` | v2.4: the USB-A port power |
| `usb.node1`, `usb.hub` | v2.5: node 1's USB source (`hub`, ...), the hub's USB path |
| `latch` | v2.5: the power latch: per node `"1"`..`"4"`, `rail[]`, `shadow` (register value), `valid` |
| `msd[]` | the nodes in msd: `node`, `driver` (`rpiboot`, `rockusb`), `id` (USB id), `disk`, `disks[]` (`dev`, `name`, `node_name`, `model`, `size` bytes, `link` = `/dev/nodeN/NAME` when present), `usb` (manufacturer, product, serial), `routing`, `drv` (driver details) |

`inventory`: see `GET /api/v1/node/inventory`.

### `POST /api/v1/node/power/on`, `off`, `reset`, `shutdown`

`{"nodes": [1, 3]}`; `reset` takes `delay` (off time), `shutdown` takes
`timeout` (it presses the node's button, waits for its link to go down or
`timeout`, then cuts the rail).

```json
{"ok": true,
 "log": [{"level": "notice", "message": "power: node1 off -> on (rail on, en=1)"},
         {"level": "notice", "message": "power: node3 off -> on (rail on, en=1)"}],
 "result": {
   "action": "on",
   "nodes": [
     {"node": 1, "want": "on", "before": "off", "after": "on", "changed": true,
      "actions": ["rail on", "en=1"], "ms": 100},
     {"node": 3, ...}
   ],
   "saved": {"changed": true, "flushed": false, "cache": "/run/cache/bmcli/state",
             "path": "/var/lib/bmcli/state", "why": "not due, flushed 0s before the change"}}}
```

| key | |
|---|---|
| `action` | as asked |
| `nodes[]` | `node`, `want` (the action), `before`, `after` (power state), `changed` (something was switched; a reset changes, though on stays on), `actions` (the steps; `[]` when nothing to do), `ms` |
| `saved` | the board state after the change: `changed`, `cache`, `path`, `flushed` (written to `path`), `why` (not flushed), `flush_error`, `error`. `[]` in a dry run. Problems saving go to the server's log, not to the answer's `log` |

Already in the wanted state: 200, `changed: false`, no `saved`.

Dry run, `{"nodes": "3", "dry": true}`:

```json
{"ok": true,
 "log": [{"dry": true, "level": "info", "message": "would: echo disabled > /sys/bus/platform/devices/node3-power/state"},
         {"dry": true, "level": "info", "message": "would: sleep 100ms"},
         {"dry": true, "level": "info", "message": "would: gpioset -t0 node3-en=0"},
         {"level": "info", "message": "power: node3 on -> off (rail off, en=0)"}],
 "result": {"action": "off", "nodes": [{"node": 3, "before": "on", "after": "off", "changed": true, ...}],
            "saved": []}}
```

### `POST /api/v1/node/usb/route`, `release`

`{"nodes": [2], "target": "bmc"}`: the node's USB to the BMC. `release`
(v2.4 only, 422 on v2.5): the mux off.

```json
{"ok": true,
 "log": [{"level": "notice", "message": "usb: node2 to the BMC (usb to bmc, usb mux node2, role device)"}],
 "result": {"nodes": [{"node": 2, "changed": true, "actions": ["usb to bmc", "usb mux node2", "role device"]}]}}
```

v2.5 adds `hub: true` per node.

### `POST /api/v1/node/msd/start`, `stop`

`start`: the node's storage on the BMC as a block device (power off, USB
boot, the USB loader, the storage firmware). v2.4: one node, and none other
in msd (422, 409). v2.5: several, one after the other.

```json
{"ok": true,
 "log": [{"level": "notice", "message": "power: node3 on -> off (rail off, en=0)"},
         {"level": "notice", "message": "usb: node3 to the BMC, boot pin set"},
         ...
         {"level": "notice", "message": "usbboot: node3 msd firmware up, 0.0 seconds, 1 disk"}],
 "result": {"nodes": [{
   "node": 3, "ms": 700, "driver": "rpiboot",
   "actions": ["power off", "usb to bmc", "usb mux node3", "usb boot", "power on", "msd firmware loaded"],
   "disk": {"dev": "/dev/sda", "name": "sda", "node_name": "mmcblk0", "id": "0a5c:0001",
            "model": "0001", "size": 63864569856},
   "disks": [ ...the same... ],
   "inventory": {"node": 3, "type": "CM4", "disks": "mmcblk0:59.5GiB", "driver": "rpiboot",
                 "id": "0a5c:0001", "inventory": "2026-12-10T16:24:46Z",
                 "usb": {"manufacturer": "Broadcom", "product": "Compute Module"},
                 "warning": "legacy msd firmware: no type, RAM and serial (...)"}}]}}
```

Per node: `driver` (`rpiboot` CM4 and alike, `rockusb` RK1), `disk` (the
first), `disks[]` (`dev` on the BMC, `node_name` the node's name for it,
`size` bytes), `inventory` (as read now, see below), `actions`, `ms`;
`already: true` when it was in msd already. In a dry run `dry: true`.

`stop`: power off, USB back.

```json
{"ok": true,
 "log": [{"level": "notice", "message": "power: node3 on -> off (rail off, en=0)"},
         {"level": "notice", "message": "usb: node3 out of msd, boot pin released"}],
 "result": {"nodes": [{"node": 3, "actions": ["power off"]}]}}
```

### Inventory: `GET /api/v1/node/inventory`, `.../show`, `POST .../refresh`

`GET /api/v1/node/inventory` (and `/status`, `/list`): the stored inventory of
the selected nodes (all without `nodes`), never refreshed.

```json
{"ok": true, "log": [], "result": {
  "nodes": [1, 2, 3, 4],
  "inventory": {"3": {"type": "CM4", "disks": "mmcblk0:59.5GiB", "inventory": "2026-12-10T16:24:46Z"}}}}
```

Per node (what the module told): `type` (`CM4`, `RK1`, ...), `chip`
(`RK3588`), `ram`, `serial`, `flash`, `disks` (`NAME:SIZE`, comma
separated), `inventory` (when, UTC). Nodes never read are left out.

`GET /api/v1/node/inventory/show?nodes=3`: the same, `nodes` required, plus
`missing` (the asked nodes without an inventory).

`POST /api/v1/node/inventory/refresh` `{"nodes": [3]}`: reads the module (a node
that is off is started into msd and switched off again: that takes the
board lock and seconds per node).

```json
{"ok": true, "log": [ ... ],
 "result": {"nodes": [{"node": 3, "inventory": {"node": 3, "type": "CM4", "driver": "rpiboot",
   "id": "0a5c:0001", "disks": "mmcblk0:59.5GiB", "inventory": "2026-12-10T16:24:46Z",
   "usb": {...}, "warning": "..."}}]}}
```

A node that could not be read: `error` in its item, the answer 500 with
`message: "inventory incomplete"`.

### Node consoles: `GET /api/v1/node/serial/speed`, `POST .../speed/set`

`GET /api/v1/node/serial/speed?nodes=2` (also `/api/v1/node/serial`): per node its
tty, the speed stored (`baud`; `set` false: none stored, the default
115200) and the tty now (`actual`, `raw`; `missing` without the tty).

```json
{"ok": true, "log": [], "result": {"nodes": [
  {"node": 2, "tty": "/dev/ttyS2", "baud": 1500000, "set": true, "actual": 1500000, "raw": true}]}}
```

`POST /api/v1/node/serial/speed/set` `{"nodes": [2], "speed": 1500000}`: stored
as `nodeN_serial_speed`, the tty set at once (raw, no echo); `"speed":
"default"` removes it. Per node `baud`, `previous`, `stored`, `applied`
(the tty was set), `changed`; `saved` as after a power switch. A speed not
in 300 .. 3000000 (the standard rates) is a 400. The status
(`GET /api/v1/node`) has `serial`: per node `tty`, `baud`, `set`.

### Node VLANs: `GET /api/v1/node/vlan`, `POST .../add`, `.../del`, `.../set`

The VLANs of the node ports `node1`..`node4` on the board switch (`sw0`,
VLAN aware, offloaded to the RTL8370MB). `pvid` is the untagged VLAN
(`false`: none), `tagged` the other VIDs.

`GET /api/v1/node/vlan?nodes=2`: per node `pvid`, `tagged` (stored, else
as the switch has them), `set` (stored), `live` (the switch now: `pvid`,
`tagged`, `untagged` VIDs that are not the PVID), `differs` (the switch
is not as stored; `board sync` sets it), `missing` (no such port).

```json
{"ok": true, "log": [], "result": {"nodes": [
  {"node": 2, "port": "node2", "pvid": 4094, "tagged": [10, 20], "set": true,
   "live": {"pvid": 4094, "tagged": [10, 20]}, "differs": false}]}}
```

`POST /api/v1/node/vlan/add` `{"nodes": [2], "vids": "10,20"}`: applied at
once (`bridge vlan add|del`) and stored as `nodeN_vlan_pvid`,
`nodeN_vlan_tagged`. `{"pvid": 100}` only on a port without a PVID: else
409 (kind `state`) for the whole request, nothing changed. `del` takes
`vids` and `"pvid": true`; a VID that is not there is a warning in the
item. `set` replaces what is given (`"pvid": "none"`, `"vids": "none"`).
Per node `pvid`, `tagged`, `previous`, `changes` (`"add 10"`, `"del
4094"`, `"add 100 pvid untagged"`), `warnings`, `stored`, `changed`;
`saved` as after a power switch. The status (`GET /api/v1/node`) has
`vlan`: per node as above.

### Board network: `GET /api/v1/board/network`, `POST .../set`, `.../vlan/...`, `.../confirm`, `.../revert`

The uplinks of the switch: `bridge` mode (`ge0`, `ge1` one by one in
`sw0`) or `bond` mode (both in `bond0`, `bond0` in `sw0`). Bond modes
`802.3ad` (LACP) and `balance-xor`, hash `layer2+3` or `layer2`, and
`active-backup` (no `hash`, no `lacp`) with a kernel that offloads it:
what the switch aggregates in hardware (Hardware.md); others are refused
(400), so is `lacp` for a mode other than 802.3ad.

`GET /api/v1/board/network`: `mode` (stored, else as the switch is),
`mode_set`, `live_mode`, `bond` (`mode`, `hash`, `lacp`), `live_bond`
(also `active`: the active port of an active-backup bond), `bond_modes`
(the bond modes this board offers),
`uplinks[]` (`port`, `pvid`, `tagged`, `set`, `active` (a port of the
mode), `master`, `up`, `carrier`, `speed`, `live`, `differs`), `pending`
(a try: `id`, `what`, `remaining` seconds, `deadline` (epoch), `mode`).
`GET /api/v1/board` has it as `network`.

`POST /api/v1/board/network/set` `{"mode": "bond", "try": 60}` and
`POST /api/v1/board/network/vlan/add` `{"ports": "bond0", "vids": "30"}`
are tried: applied at once, reverted after `try` seconds (default 120)
unless `POST /api/v1/board/network/confirm` comes first, which stores the
config (`net_mode`, `net_bond_*`, `uplink_<port>_vlan_*`). A change may
cut the connection the request came through: confirm from where you can
reach the board afterwards; if you can't, it goes back by itself. One try
at a time: a second one is 409 (kind `busy`). Answer: `what`, `changed`,
`id`, `seconds`, `deadline`, `steps` (the `ip` commands), `vlans`;
`changed: false` when the config is already so (nothing tried). With
`dry`: the steps, nothing tried. `revert` undoes the try at once (`nothing:
true` when none is pending).

### `GET /api/v1/board/metrics`

The samples of `GET /metrics` as JSON, as `bmcli board metrics` prints
them when stdout is no terminal: `{ families = [ { name, type, help,
samples = [ { labels = [ [KEY, VALUE], ... ], value } ] } ] }`. Read only,
no lock; scope `board` (the web GUI's health tiles), `/metrics` stays the
scrapers' with scope `metrics`.

### `GET /api/v1/board`, `/api/v1/board/status`

The node status of all nodes (as `GET /api/v1/node`), the stored inventory, and
the board:

```json
{"ok": true, "log": [], "result": {
  "board": "v2_4", "model": "Turing Pi 2 (v2.4)",
  "boot": {"kind": "u-boot", "uptime_s": 10978},
  "nodes": [1, 2, 3, 4],
  "inventory": { ... },
  "status": { ... }}}
```

`boot.kind`: how the BMC was started, `kexec` (node power kept) or
`u-boot`; `uptime_s` of the BMC. `network`: as `GET /api/v1/board/network`
(left out when the switch can't be read).

### `GET /api/v1/image/list`

The image files below `/mmc/<SBC>/`, then the image's
`/opt/bmcli/lib/<SBC>/` (`README.md`, Images). Read only, no lock.
`?sbc=RK1&kind=img` filters; without them, all. Only this path: `bmcli
image` alone is `image list` on the CLI, `GET /api/v1/image` is 404.

```json
{"ok": true, "log": [], "result": {
  "dir": "/mmc",
  "images": [
    {"sbc": "RK1", "kind": "usbboot", "comp": "", "size": 1,
     "name": "storage-gadget.usbboot.bin", "path": "/mmc/RK1/storage-gadget.usbboot.bin"},
    {"sbc": "RK1", "kind": "img", "comp": "xz", "size": 10,
     "name": "uboot.mmcblk0.img.xz", "path": "/mmc/RK1/uboot.mmcblk0.img.xz"},
    {"sbc": "RK1", "kind": "usbboot", "comp": "", "size": 1, "shadowed": true,
     "name": "storage-gadget.usbboot.bin", "path": "/opt/bmcli/lib/RK1/storage-gadget.usbboot.bin"}
  ]}}
```

| key | |
|---|---|
| `images[]` | by SBC, then dir, then name: `sbc`; `kind` (`img`, `tar`, `usbboot`, by the file name); `comp` the compressor (`gzip`, `xz`, `zstd`, `bzip2`, `lz4`, `lzma`; `""` none); `size` bytes; `name` the path below the SBC dir (`test/try.usbboot.bin`); `path`; `shadowed: true` a `usbboot` image a former dir has too (not used) |
| `dir` | where images go (`/mmc`), for a "none found" hint |
| `sbc`, `kind` | the filters, when given |

`?sbc=rk1`: 400, `sbc: expected RK1, CM4, CM5, ORIN, got 'rk1'` (the CLI matches
case and abbreviations, the API not).

### Static files: `/`, `/gui/...`, `/docs/...`

The web GUI and the docs, files below `api_www=` (default
`/opt/bmcli/www`), served without a login: they hold no board data, the
GUI logs in through `POST /api/v1/login` itself. `/` answers 302 to
`/gui/`, a directory without the trailing slash 301 to it, a directory
serves its `index.html`. GET and HEAD only (else 405). Only paths of
`[A-Za-z0-9._/-]` after decoding, no `.` or `..` segment, regular files,
no symlinks: anything else is 404. Headers: `Content-Security-Policy:
default-src 'self'`, `X-Content-Type-Options: nosniff`, `X-Frame-Options:
DENY`, `Cache-Control: no-cache`; the type by extension (html, css, js,
svg, png, json, txt, woff2, else `application/octet-stream`).

### `GET /metrics`

Prometheus text format (`text/plain; version=0.0.4`), read only, no lock,
never an inventory refresh. Over TCP a static token with scope `metrics`.
The same as data on the command line: `bmcli board metrics` (a table on a
terminal, else JSON, `-y` YAML).

Names and labels as bmcd of the turingpi.xyz firmware (`bmcd/src/api/metrics.rs`,
v2.52.0), so dashboards and rules fit both: `node="node1"`..`"node4"`, switch
ports `port="nodeN",kind="node"`. A family without samples is left out.

| metric | labels | as bmcd |
|---|---|---|
| `bmcd_build_info` (always 1; version: first line of `/boot/build.meta`, else `unknown`) | version | yes |
| `bmcli_build_info` (the same as `bmcd_build_info`: bmcli, the `bmcd_` names are compatibility glue) | version | bmcli only |
| `bmcd_node_power_state` (0/1, unknown left out) | node | yes |
| `bmcd_node_usb_boot_armed` (every node, from its boot pin) | node | yes |
| `bmcd_node_power_on_seconds` (a node on, since bmcli switched its rail on: the boot clock within that boot, else the wall clock; no stamp: left out) | node | yes |
| `bmcd_usb_config` | node, mode (`host`, `device`, `flash`, `unknown`), route (`bmc`, `alternative-port`), bus_type (`Single bus`, `Usb hub`); v2.4 the node in the mux, v2.5 every node | yes |
| `bmcd_switch_port_present`, `bmcd_switch_port_link`, `bmcd_switch_port_speed_bits_per_second` | port, kind (`node1`..`node4` `node`, `ge0`, `ge1` `uplink`) | yes |
| `bmcd_switch_port_{rx,tx}_{bytes,errors}_total` | port, kind | yes |
| `bmcd_switch_port_{rx,tx}_octets_total` (the switch's MIB `ifInOctets`/`ifOutOctets`, FCS included, read at the scrape from `tp2_octets` (kernel patch 0020); rx = received by the switch on that port, a node's transmit; without the file left out) | port, kind | bmcli only |
| `bmcd_uptime_seconds` (`/proc/uptime`) | | yes |
| `bmcd_load1`, `bmcd_load5`, `bmcd_load15` (`/proc/loadavg`) | | yes |
| `bmcd_memory_total_bytes`, `bmcd_memory_free_bytes`, `bmcd_memory_available_bytes` (`/proc/meminfo`) | | yes |
| `bmcd_temperature_celsius` (`/sys/class/thermal/thermal_zoneN`, 0.1 C) | sensor (zone type, else `thermal_zoneN`) | yes |
| `bmcd_cooling_state`, `bmcd_cooling_state_max` (`/sys/class/thermal/cooling_deviceN`) | device (`cooling_deviceN`, a pwm-fan by its platform device, `-` as space, eg. `system fan`) | yes |
| `bmcd_cooling_overridden` (0/1: its thermal zone's `mode` is `disabled`, the governor paused; no zone: 0) | device | yes |
| `bmcd_rtc_present` (0/1, `/sys/class/rtc/rtcN`) | | yes |
| `bmcd_rtc_info` | device (`rtcN`), name (its `name` attribute) | yes |
| `bmcd_clock_synchronised` (0/1: the kernel's NTP state by busybox `adjtimex`, read only: not `TIME_ERROR` and `STA_UNSYNC` clear; any NTP client) | | yes |
| `bmcd_clock_stratum` (`chronyc -n tracking`, only with chronyd running) | | yes |
| `bmcd_clock_offset_seconds` (chrony's "System time", slow as negative: system clock minus true time) | | yes |
| `bmcd_clock_max_error_seconds` (adjtimex `maxerror`, us as s) | | bmcli only |
| `bmcd_clock_estimated_error_seconds` (adjtimex `esterror`, us as s) | | bmcli only |
| `bmcd_nand_eraseblocks` (`/sys/class/ubi/ubi0`, only with the NAND attached) | state (`total`, `available`, `bad`, `reserved`) | yes |
| `bmcd_nand_eraseblock_size_bytes` (LEB) | | yes |
| `bmcd_nand_available_bytes` (available LEBs * LEB size) | | yes |
| `bmcd_firmware_slot_info` (the systems in `/rom/mnt`: `running` the one booted, `rollback` the newest other `ROOTFS.*` not booted next) | slot, volume (`ROOTFS.<version>`), version | yes |
| `bmcd_firmware_slot_size_bytes` (its `root.sqfs`) | slot, volume | yes |
| `bmcd_firmware_update_staged` (0/1: `CURRENT`, the next boot, is not the running system) | | yes |
| `bmcd_process_resident_bytes`, `bmcd_process_threads` (`/proc/self/status`: the process serving the request) | | yes |
| `bmcd_switch_port_{rx,tx}_{packets,dropped}_total` | port, kind | bmcli only |
| `bmcd_board_info` | board, model | bmcli only |
| `bmcd_boot_info` | kind | bmcli only |
| `bmcd_power_led_on` | | bmcli only |
| `bmcd_node_power_status` | node, state (`on`, `off`, `partial`, `unknown`) | bmcli only |
| `bmcd_node_rail_on`, `bmcd_node_en`, `bmcd_node_en_driven` | node | bmcli only |
| `bmcd_node_usb_device`, `bmcd_node_msd` | node | bmcli only |
| `bmcd_node_info` | node, type, model, chip, serial, mac, revision (inventory) | bmcli only |
| `bmcd_node_ram_bytes` | node | bmcli only |
| `bmcd_node_disk_bytes` | node, disk, kind (bytes; from the inventory: 0.1 GiB steps, below 0.9 GiB whole MiB) | bmcli only |
| `bmcd_node_inventory_timestamp_seconds` | node | bmcli only |
| `bmcd_scrape_duration_seconds` | | bmcli only |

## Examples

```sh
S="--unix-socket /run/bmcli/api.sock"
J="-H Content-Type:application/json"
curl -s $S http://bmc/api/v1                                   # board, limits, routes
curl -s $S 'http://bmc/api/v1/node/power?nodes=1,3'
curl -s $S $J -d '{"nodes":[3]}' http://bmc/api/v1/node/power/on
curl -s $S $J -d '{"nodes":"2-4","dry":true}' http://bmc/api/v1/node/power/off
curl -s $S $J -d '{"nodes":[1],"delay":5}' http://bmc/api/v1/node/power/reset
curl -s $S $J -d '{"nodes":[3]}' http://bmc/api/v1/node/msd/start
curl -s $S 'http://bmc/api/v1/image/list?sbc=RK1&kind=img'

# over TCP: HTTPS (tls::443, BMC_TLS=yes), its self-signed certificate taken
# from the board once (/etc/ssl/bmcli/bmcli.pem, the certificate part), or -k;
# plain http:// only when the TLS setup failed or BMC_TLS=no
C="--cacert bmc.crt"
curl -s $C -u admin https://bmc/api/v1/board                  # Basic, PAM
TOKEN=$(curl -s $C $J -d '{"user":"admin","password":"..."}' https://bmc/api/v1/login | jq -r .result.token)
curl -s $C -H "Authorization: Bearer $TOKEN" https://bmc/api/v1/node
curl -s $C -H "Authorization: Bearer $TOKEN" $J -d '{}' https://bmc/api/v1/logout
curl -s $C -H "Authorization: Bearer METRICS_TOKEN" https://bmc/metrics
```

`ok` and the HTTP status say whether it worked; the CLI's exit code is in
`error.exitcode`.

## TODO

- `image add|upload`: put an image into `/mmc/<SBC>/`. The body limit is
  64 KiB now: either a streamed upload (`PUT /api/v1/image/<SBC>/<NAME>`, the
  body written as it comes, the size checked against the free space first)
  or copy by scp and only list here.
- `image del|rm`: remove an image (`DELETE /api/v1/image/<SBC>/<NAME>` or `POST
  /api/v1/image/rm`), under the board lock, never one a flash or boot uses.
- Both switch, so the scope `image` would allow writes too: a read-only
  scope is open (see the notes).
