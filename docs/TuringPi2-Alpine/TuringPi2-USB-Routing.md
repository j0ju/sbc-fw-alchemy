# Turing Pi 2: USB routing of the nodes (v2.4, v2.5)

What can be connected to what over USB 2.0, per board revision, and how
`bmcli` could drive it (`bmcli board usb ...`, proposals at the end).

Sources (12/2026), marked in the text:

* **[bmcd]** bmcd 2.3.7: `hal/pin_controller.rs` (`UsbMuxSwitch` v2.4,
  `UsbHub` v2.5), `app/bmc_application.rs` (`UsbConfig`), `api/legacy.rs`
  (the `tpi usb` API), `hal/gpio_definitions.rs`
* **[DTS]** BMC-Firmware `sun8i-t113s-turing-pi2{.dtsi,-v2.4,-v2.5,-v2.5.1}.dts`
* **[tested]** on a v2.4 and a v2.5.1 board with bmcli (msd, inventory,
  kexec reboots), see [bmcli/README.md](bmcli/README.md) and
  [bmcli/CLAUDE.md](bmcli/CLAUDE.md)
* **[open]** not known, not tested; hypotheses say so

Only the nodes' USB 2.0 (the module's OTG/USB0 port on the CM4/RK1/Jetson
connector) is routed. Other USB ports of the nodes (eg. USB 3) are not part
of this.

Node 4's USB 3 ports on the board (seen on v2.5 with an RK1): a VIA VL805
xHCI (1106:3483) on the RK1's PCIe (`fe180000.pcie`, pcie2x1l1, PCI domain
1), behind it a VIA hub (2109:3431), not one of the RK1's own USB
controllers. The RK1 storage gadget drives it (`CONFIG_USB_XHCI_PCI`) and
exports USB disks there too (bus `usb`).

## The BMC's USB controllers (T113, both revisions)

```
  T113 (BMC)
  +------------------------------------------------------------+
  | USB0  musb, OTG          4100000.usb   UDC musb-hdrc.2.auto |---- BMC's own port, see below
  | USB1  EHCI1 + OHCI1      4200000.usb   host only            |---- node USB bus (switch / hub)
  +------------------------------------------------------------+
```

* USB1 (EHCI1/OHCI1, host only) is the BMC's end of the node bus on both
  revisions **[tested]**: the nodes in msd appear as `2-1` (v2.4, bus 2 =
  EHCI1 there) and behind the hub `1-1` (v2.5, bus 1 = EHCI1 there). So on
  the node bus the BMC is always the **USB host**.
* USB0 (musb) **[DTS]**: v2.4 `dr_mode = "otg"`, `usb-role-switch`, VBUS
  switched by PG12 (`usb-otg-vbus`): host or device. v2.5: `dr_mode =
  "peripheral"` (dtsi default), no VBUS regulator: device only. Our image
  binds the ACM gadget `g1` (service `otg`) to it on both **[tested]**
  (UDC state "not attached" in the lab: nothing plugged in). Which
  connector USB0 reaches is **[open]** (not the node switch as far as we
  see: the nodes enumerate on EHCI1).

## v2.4: one node at a time, switch to the BMC or the USB-A port

```
                     2:1 switch 1
                   SEL1 PG1, OE1 PG2
  Node1 USB0 ----+  +------------+
                 +--|            |
  Node2 USB0 ----+--|  1 of 2    |--+
                    +------------+  |        USB_SWITCH PG5
                                    |        +------------+        +--------------------+
                                    +--------|            |-- 1 ---| T113 USB1, EHCI1   |
                                    |        |   switch   |        | (host only)        |
                    +------------+  |        |            |-- 0 ---+ USB-A port         |
  Node3 USB0 ----+--|  1 of 2    |--+        +------------+        | VBUS PG4           |
                 +--|            |                                 | (usb-port-power)   |
  Node4 USB0 ----+  +------------+                                 +--------------------+
                     2:1 switch 2
                   SEL2 PG0, OE2 PG3        per node: nodeN-usbotg-dev (role),
                                                      nodeN-rpiboot (boot from USB)
```

**[bmcd]**, **[DTS]**, bmcli's v2.4 profile (`board/v2_4.lua`):

| line | GPIO | meaning |
|---|---|---|
| SEL1, OE1, SEL2, OE2 | PG1, PG2, PG0, PG3 | the mux: node1 `0 0 1 1`, node2 `1 0 1 1`, node3 `1 1 0 0`, node4 `1 1 1 0` (OE active low: one switch on, the other off) |
| USB_SWITCH | PG5 | 1 = to the BMC (EHCI1), 0 = to the USB-A port |
| usb-port-power | PG4 (regulator) | VBUS of the USB-A port; bmcd: on with the USB-A route, off with the BMC route |
| `nodeN-usbotg-dev` | "nodes" aggregator | the node's role: 1 = device, 0 = host; bmcd sets the selected node 0 for host mode, all others 1 |
| `nodeN-rpiboot` | PD12..PD15 | boot from USB (CM4 nRPIBOOT, RK1 maskrom) at the next power on |

What can be connected (bmcd's `UsbConfig`, the `tpi usb` call and our
helper script):

| link | node role | other end | bmcd config / `tpi usb` | helper | state |
|---|---|---|---|---|---|
| node N - BMC | device | BMC host (EHCI1) | `Bmc(N)` / `-n N -b device` | `intusb N` | **[tested]**: bmcli msd, inventory (with the boot pin) |
| node N - BMC, USB boot | device + boot pin | BMC host | `Flashing(N, Bmc)` / `flash` | `msd N` | **[tested]**: bmcli msd |
| node N - USB-A | host | device on the USB-A port (stick, keyboard), VBUS on | `Node(N, AlternativePort)` / `-n N host` | `otg N` | **[open]** in our lab |
| node N - USB-A | device | a host on the USB-A port (PC, A-to-A cable) | `UsbA(N)` / `-n N device` | `extusb N` | **[open]**; bmcd switches the port's VBUS on here too: two hosts' 5 V on one cable, check before use |
| node N - BMC | host | BMC as device | `Node(N, Bmc)` / `-n N -b host` | - | **[tested]: not possible**: the switch's BMC end is EHCI1 (host only), the musb (USB0) is on neither end of the switch, see [BMC-Reverse-USB-Storage-POC.md](BMC-Reverse-USB-Storage-POC.md) |

Limits: exactly one node has a USB link at a time (the mux), the others
none. Several nodes in msd at once: not possible (bmcli refuses,
`usb.msd_max = 1`).

## v2.5 / v2.5.1: a hub, every node always on it

```
                    +---------------------+     upstream: USB_SWITCH_V2_5 PG2
  Node1 USB0 --+    |  GL850G USB 2.0 hub |       1 = BMC, 0 = USB-C
               |    |  05e3:0608          |     +-------------+        +------------------------+
               +----| port 1              |     |             |-- 1 ---| T113 USB1 EHCI1 (host) |
  Node2 USB0 -------| port 2     upstream |-----|   switch    |        +------------------------+
  Node3 USB0 -------| port 3              |     |             |-- 0 ---+ USB-C "4XNODE USB_OTG" |
  Node4 USB0 -------| port 4              |     +-------------+        | (a PC there: host of   |
                    +---------------------+                            |  all four nodes)       |
                                                                       +------------------------+
  Node 1 only: its USB goes either to hub port 1 or to its own USB-A port

                     PG0 (node1 output switch), PG1 (node1 source switch)
                     both 0: node 1 on the hub, both 1: node 1 on the USB-A port
               +--------+     +--------+
  Node1 USB ---| switch |-----| switch |---- hub port 1
               +--------+     +--------+
                    |
                    +---------------------- USB-A port (node 1 only)
```

**[bmcd]**, **[DTS]**, bmcli's v2.5 profile (`board/v2_5.lua`):

| line | GPIO | meaning |
|---|---|---|
| USB_SWITCH_V2_5 | PG2 | hub upstream: 1 = BMC (EHCI1), 0 = USB-C port **[tested]** (the hub enumerates on the BMC only with 1) |
| node1 output / source switch | PG0, PG1 | bmcd sets both together: `0 0` = node 1 on hub port 1, `1 1` = node 1 on its USB-A port; bmcli msd of node 1 sets `0 0` (mock only: node 1 of the lab board is not switched) **[bmcd]** |
| `node1-usbotg-dev` | "nodes" | exists only for node 1; bmcd does not touch it on v2.5 |
| `nodeN-rpiboot` | PD12..PD15 | as v2.4; after a BMC boot undriven and read asserted (v2.5), bmcli drives them 0 |
| - | - | no mux, no `usb-port-power`, no VBUS regulator for USB-C or USB-A in the DTS |

What can be connected:

| link | node role | other end | bmcd config / `tpi usb` | state |
|---|---|---|---|---|
| nodes 1-4 - BMC, all at once | device | BMC host via the hub | `Bmc(N)` (node ignored) / `-b device` | **[tested]**: nodes 3 and 4 in msd at once, each with all disks and its ACM console |
| node N - BMC, USB boot | device + boot pin | BMC host | `Flashing(N, Bmc)` | **[tested]**: bmcli msd, `rpiboot -p <hub port>`; rkdeveloptool handles one Rockusb device at a time |
| nodes 1-4 - USB-C | device | a PC on USB-C, host of all nodes | `UsbA(N)` (node ignored) / `device` | **[open]** (no PC on USB-C in the lab) |
| node 1 - its USB-A port | host (stick) or device | whatever is plugged in | `usb_node1` API, `set_node1_usb_route(true)` | **[open]**; who powers VBUS there is not in the DTS |
| node N as host on the hub | - | - | `Node(..)`: bmcd refuses, "HostModeNotSupported" | not possible: hub ports are downstream (device side) |
| BMC as device to a node | - | - | - | not possible on the hub (EHCI1 is host only, USB0 is not on the hub) |
| node 1 on USB-A and on the hub at once | | | | **[open]**, hypothesis from bmcd's drawing: two switches (PG0, PG1) could connect node 1's two USB lines (eg. a Jetson's) to the hub and the USB-A port at the same time with `0 1` / `1 0`; bmcd only uses `0 0` and `1 1` |

## Both revisions: state over a BMC reboot

* After a kexec reboot the routing GPIOs keep their levels (the pinmux is
  not touched): v2.4 the mux and USB_SWITCH (a node in msd stayed
  connected, its disks came back), v2.5 PG2 (the hub stayed on the BMC)
  **[tested]**. The lines are inputs then (nobody drives them); bmcli's
  status reads them.
* After a U-Boot boot (reset, power cycle) the pins are reset: the routing
  is lost **[open]**, expected.
* bmcd stored its `UsbConfig` and set it again at start; bmcli does not
  keep or restore the routing (msd sets what it needs, `msd stop` only
  powers the node off and releases the boot pin).

## Implemented: `bmcli node usb route bmc`, `release` (12/2026)

A first step of option B below, per node, nodes last as in every bmcli
command:

* `bmcli node usb [status] [NODES]`: the status view (routing header).
* `bmcli node usb route bmc NODES`: the node's USB to the BMC as USB
  device, the BMC host; power and boot pin untouched (msd adds those).
  v2.4: the switch to the BMC, USB-A port power off, the mux to the node,
  every node's role device (`usbotg-dev` 1); one node, refused while
  another node is in msd. v2.5: the hub's upstream to the BMC (all four
  nodes move), node 1 from its USB-A port to the hub when it is named.
  Idempotent ("unchanged"), `-n` dry run. This is `intusb N` / bmcd
  `Bmc(N)`.
* `bmcli node usb release NODES`: v2.4: the node is disconnected from USB
  and stays as it is (on, running): the mux off (OE1 = OE2 = 1, no node has
  a link; bmcd never does this), the USB-A port power off; only the node
  in the mux ("not routed, nodeM is"). A node in msd keeps running its
  storage gadget without USB (the msd mark is cleared, another node can go
  into msd); refused while one of its disks is mounted on the BMC. v2.5:
  "not available yet" (the hub keeps every node; back to USB-C or
  undriven is not decided).

msd shares the routing code (`ops:route_bmc_lines`).

## Proposals: `bmcli board usb ...`

Today the routing shows as the first line of every status view (`USB: to
the BMC, node3 selected (USB-A port power disabled)` on v2.4, `USB: hub 1-1
to the BMC, node 1 on the hub` on v2.5), and only msd changes it.

Goals: show and set the routing by what the user wants to connect, the same
words on both revisions, refuse what a revision cannot do with a clear
message, nothing revision specific in the hal (a later remote hal only
carries the calls).

### Option A: board wide routes (endpoints)

The user names where the node bus goes; per-node things are arguments.

```
bmcli board usb [status]              # routing only: lines, port power, hub, roles
bmcli board usb bmc [NODE]            # v2.4: NODE to the BMC (device); v2.5: hub to the BMC, NODE ignored/refused
bmcli board usb usb-a NODE [host|device]
                                      # v2.4: NODE to the USB-A port, default host (stick), port power on
bmcli board usb usb-c                 # v2.5: hub upstream to the USB-C port (a PC is host of all nodes)
bmcli board usb node1 hub|usb-a       # v2.5: where node 1's USB goes
bmcli board usb off                   # v2.4: mux off (OE1 = OE2 = 1), port power off; v2.5: -
```

+ short, matches the hardware's view (one bus, one switch)
- the node role on v2.4 hides in `usb-a NODE host|device`; `bmc` means
  different things on the two revisions (one node vs. all)

### Option B: node centric, like `tpi usb` (`bmcli node usb ...`)

```
bmcli node usb [status] [NODES]
bmcli node usb device bmc|usb-a|usb-c NODE
bmcli node usb host usb-a|bmc NODE
bmcli node usb port usb-a|hub 1       # v2.5, node 1
```

+ the helper scripts map 1:1 (`intusb` = `device bmc`, `extusb` = `device
  usb-a`, `otg` = `host usb-a`), familiar to tpi users
- on v2.5 the "NODE" of `device bmc|usb-c` is meaningless (all nodes move),
  `host bmc` cannot work on either revision

### Option C: links, declared by the board profile (recommended)

The board profile lists the links the revision can make, with the roles;
the cli offers exactly those (and the bash completion lists them), refuses
the rest naming what is possible. One verb, `link`:

```
bmcli board usb                       # status: the active links, eg.
                                      #   v2.4: node3 (device) - bmc (host)
                                      #   v2.5: hub (nodes 1-4, device) - bmc (host); node1 - hub
bmcli board usb link bmc NODE         # node device, BMC host (v2.4: NODE; v2.5: NODE optional, all)
bmcli board usb link usb-a NODE [host|device]   # v2.4 any node; v2.5 only node 1 (its port)
bmcli board usb link usb-c            # v2.5: hub to USB-C
bmcli board usb unlink [NODE|usb-a|usb-c]       # v2.4: mux off + port power off; v2.5 node1 back to the hub,
                                                # hub back to the BMC
bmcli board usb links                 # what this board can do (from the profile)
```

Profile data (sketch):

```lua
-- v2_4.lua
usb.links = {
  bmc   = { nodes = "one", roles = { "device" } },          -- EHCI1 host
  ["usb-a"] = { nodes = "one", roles = { "host", "device" }, power = "port_power" },
}
-- v2_5.lua
usb.links = {
  bmc   = { nodes = "all", roles = { "device" } },          -- hub upstream PG2 = 1
  ["usb-c"] = { nodes = "all", roles = { "device" } },      -- PG2 = 0
  ["usb-a"] = { nodes = { 1 }, roles = { "host", "device" } },  -- node1 source PG0/PG1
}
```

+ same words on both revisions, the differences are data (like `msd_max`,
  `u.hub`), the cli and the completion follow the profile, a remote hal needs
  no revision knowledge; "can this board do X" has one answer
  (`board usb links`)
+ errors explain: "v2.5: node 3 cannot reach the USB-A port (only node 1);
  possible: bmc (all nodes), usb-c (all nodes)"
- one more abstraction to learn; `link usb-a 1 host` is longer than `otg 1`
  (the helper scripts can stay as short aliases)

### Common to all options

* msd and inventory keep switching the routing themselves; `board usb`
  shows when a node is linked for msd (the status already shows the node
  in msd).
* Switching away from a node in msd (v2.4: another node, or USB-A) needs
  `msd stop` first, or `--force`: the disks would vanish under a mount.
* Optional: keep the routing in the state (`board save|restore`) as bmcd
  did; default: not kept (a kexec keeps the levels anyway, see above).
* `-n` (dry run) prints the lines and the port power it would set, as for
  power and msd.
* The helper scripts `intusb`, `extusb`, `otg` become one-liners on top
  (or go, see [TODO.md](TODO.md)).

## Open questions, test plan

1. Where the BMC's USB0 (musb) is wired on v2.4 and v2.5 (a connector? the
   v2.4 DTS gives it OTG with a VBUS switch, PG12). Test: plug a PC in, see
   `/sys/class/udc/musb-hdrc.2.auto/state` and the `g1` ACM serial.
2. v2.4 node as host on the USB-A port (`otg N`): a stick on the USB-A
   port, a node OS with USB host (RK1 Armbian vendor kernel: `dr_mode =
   "host"`), port power on.
3. v2.4 node as host towards the BMC (`Node(N, Bmc)`): with the node as
   host and routed to the BMC, does musb's UDC see anything? Expected: no
   (EHCI1 at the BMC end); **answered**: no, see
   [BMC-Reverse-USB-Storage-POC.md](BMC-Reverse-USB-Storage-POC.md).
4. v2.5 USB-C: a PC as host of all four nodes (msd from a PC with
   rpiboot/rkdeveloptool), and whether the hub needs VBUS from the PC.
5. v2.5 node 1's USB-A port: VBUS, both roles, and the mixed PG0/PG1
   combinations (node 1 on the hub and USB-A at once?).
