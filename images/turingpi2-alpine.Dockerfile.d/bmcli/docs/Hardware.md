# Turing Pi 2: the hardware bmcli drives

What the BMC of a Turing Pi 2 (v2.4, v2.5) controls and how, as far as
bmcli uses it. Sources: the board's device trees (BMC-Firmware), bmcd
(the vendor's daemon), and tests with bmcli on both revisions. See also the
[usage](README.md) and the [REST API](API.md).

## The BMC

- SoC Allwinner T113 (2× Cortex-A7, 128 MB RAM, about 116 MB usable),
  NAND and an SD card slot; this firmware runs from the SD card
  (`/rom`: squashfs, `/overlay`: changes, read-only after boot with
  `RO=yes` in `/etc/conf.d/mmc`), the NAND can hold a second system.
- One Ethernet MAC (EMAC, RMII PHY RTL8201F towards the switch's CPU
  port, `eth0`), the DSA conduit of the board switch (below).
- Two USB controllers: USB0 (musb, OTG on v2.4, device only on v2.5),
  bound to an ACM gadget for a console; USB1 (EHCI1/OHCI1, host only),
  the BMC's end of the node USB bus.
- A reboot by `reboot` is a kexec into the next kernel by default (the
  node power stays as it is); a SoC reset (watchdog, U-Boot) loses the
  node rails on v2.4. `bmcli board` shows which kind started the BMC.

## Node power

Per node (slot) 1..4:

| what | v2.4 | v2.5 |
|---|---|---|
| rail | `regulator-fixed` slot1..4 on PD7/PD6/PD5/PD4, supplied by `atx-psu` (PD3); a userspace consumer `nodeN-power` on top | the same regulators, their GPIOs behind a gpio-latch (shadowed in SoC SRAM across warm resets) |
| en | `nodeN-en` on the gpio-aggregator chip "nodes" | the same, through the latch |
| USB boot | `nodeN-rpiboot` PD12..PD15, active low: boot from USB at the next power on (CM4 nRPIBOOT, RK1 maskrom) | the same |

- On: rail on, 100 ms, en driven 1 (as bmcd). Off: en 0, rail off.
- After a BMC boot the en lines are undriven inputs that read 1 through a
  pull-up. Undriven is not driven: an RK1 then boots, but its console
  does not reach the BMC. bmcli counts only a driven line (`1*` in the
  status), `board sync` drives them.
- RK1: en is its power button. A falling edge starts a clean shutdown
  (`power shutdown`; the switch port link drops a few seconds later).
  CM4: what en does is not known, `power shutdown` is not meant for it.
- The USB boot lines are undriven after a BMC boot and read asserted:
  power on would boot a CM4 from USB. sync and power on drive them to 0.
- v2.5: after a BMC reset the latch keeps the rails, while the
  regulators read "disabled"; bmcli takes the rail state from the latch
  shadow and adopts it.

## Node consoles

The UARTs of the nodes are `/dev/ttyS1`..`/dev/ttyS4` = nodes 1..4 on
both revisions (DT aliases serial1..4), 115200 by default
(`bmcli node serial`).

## USB routing (USB 2.0 of the nodes)

Only each module's USB0/OTG port is routed; other USB ports of the nodes
(eg. node 4's USB 3 ports, a VIA VL805 on the RK1's PCIe) are not.

- v2.4: one node at a time. Two 2:1 switches (SEL1/OE1 PG1/PG2, SEL2/OE2
  PG0/PG3) pick the node, `USB_SWITCH` PG5 sends it to the BMC (1) or the
  USB-A port (0), PG4 is the USB-A port's VBUS. `nodeN-usbotg-dev` sets
  the node's role (1 device, 0 host). bmcli: `msd` for one node at a time
  (`msd_max` 1), `usb route bmc`, `usb release`.
- v2.5: a USB 2.0 hub (05e3:0608), node N on hub port N, all four at
  once. PG2 connects the hub's upstream to the BMC (1) or the USB-C port
  (0); PG0/PG1 put node 1 on the hub (0,0) or its USB-A port (1,1). msd
  for several nodes, no `usb release`.
- The nodes boot into a storage gadget over USB (rpiboot for CM4/CM5,
  rockusb for RK1, l4tboot (tegrarcm) for a Jetson Orin) and export their eMMC/NVMe/SATA disks as USB mass
  storage: `/dev/nodeN/<disk>` on the BMC.

## The board switch

A Realtek RTL8370MB, managed by Linux DSA (driver `rtl8365mb`, over a
bit-banged SMI). Ports as network interfaces on the BMC:

| port | what |
|---|---|
| `node1`..`node4` | the nodes' Ethernet |
| `ge0`, `ge1` | the two 1 GbE uplinks (RJ45 on the board) |
| CPU port | to the BMC's EMAC, conduit `eth0` |

The image bridges them in `sw0` (VLAN aware, no default VLAN). The BMC
itself is `mgmt`, VLAN 4094 on `sw0`; by default every port has VID 4094
as its untagged PVID, so nodes, uplinks and the BMC share one LAN.

### VLANs

The kernel carries BMC-Firmware's net-dsa patches: bridge, VLAN and FDB
offload, so the switch forwards between ports itself, not through the
BMC's CPU. Per port: one PVID (untagged, ingress and egress) and any
number of tagged VIDs 1..4094 (`bmcli node vlan`, `bmcli board network
vlan`). A port leaving the bridge loses its VLANs (bmcli puts them back
when it changes the mode).

### Uplinks: bridge or bond

- bridge: `ge0` and `ge1` are two ports of `sw0`, each with its own
  VLANs (beware of loops when both go to the same LAN; STP is off).
- bond: `ge0` + `ge1` in `bond0`, `bond0` a port of `sw0`. The switch
  offloads a LAG only for transmit hash bond modes: **802.3ad** (LACP,
  the LACPDUs are trapped to the CPU) and **balance-xor** (static), with
  `xmit_hash_policy` **layer2** or **layer2+3** (the switch hashes the
  MACs, with layer2+3 also the IPs, and the ingress port); one hash for
  all LAGs of the switch, at most 4 ports per trunk group, 2 groups.
  **active-backup** is offloaded by this image's kernel (patch 0021,
  from BMC-Firmware PR 270): the switch keeps the backup port's spanning
  tree gate closed and opens it when the bond makes that port the active
  one (miimon). The kernel shows
  `/sys/devices/platform/ethernet-switch/tp2_active_backup`, and only
  then does bmcli offer the mode; it has no hash and no LACP. Seen on a
  v2.5.1 board: "active-backup: port 5 under ASIC gate control" for each
  member in the kernel log.
  Other bond modes (balance-rr, broadcast, balance-tlb/alb) and hashes
  (layer3+4, encap) are not offloaded: DSA would fall back to a software
  bond with all uplink traffic through the BMC's CPU port. bmcli offers
  only the offloaded ones (`bmcli board network set`), miimon 100.
- Changing the mode or the uplink VLANs can cut the BMC off its network:
  bmcli applies it at once and reverts it after a timeout (default
  120 s) unless confirmed (`bmcli board network confirm`), like `netplan
  try`. A reboot before the confirmation boots the old config.

### Known problem, fixed in this image

The SMI accessor took a spinlock and then a mutex in the GPIO/pinctrl
code ("scheduling while atomic" under GPIO load, eg. many `gpioget`
calls). The image's kernel uses a mutex for the SMI command lock.
