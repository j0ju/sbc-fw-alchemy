# Turing Pi 2 v2.4: the BMC as USB storage device of a node (reverse USB), PoC

Question: can the BMC (T113) act as a USB device gadget, eg. mass storage
with `input/RK1-armbian-current.img`, to a node that is USB **host**, over
the node USB bus the board routes to the BMC? Use case: a node with only
U-Boot deployed (`usb` in `boot_targets`) boots an image the BMC offers,
without writing the node's storage first.

**Result (2026-12-06, lab board tipi, v2.4, node 1 = RK1 with U-Boot): no.**
The node bus does not reach the BMC's only device-capable USB controller.
Nothing on the BMC side (bmcli, bmcd, DT) can change that; it needs other
wiring. On top, the node's U-Boot (Armbian 2024.04 on node 1) has no
working USB host controller: `usb start` gives "No working controllers
found", although `usb` is in `boot_targets`. Details and the measurements below; the PoC script is
[BMC-Reverse-USB-Storage-POC.d/bmc-reverse-usb-poc.sh](BMC-Reverse-USB-Storage-POC.d/bmc-reverse-usb-poc.sh)
(runs on the BMC).

## Why not: the T113's USB controllers

```
  T113 (BMC)
  USB0 PHY  musb  4100000.usb  OTG (host or device)  -- not the node bus (tested below);
                                                        VBUS PG12, connector unknown
  USB1 PHY  EHCI1/OHCI1 4200000.usb  host only       -- node bus switch (v2.4: PG5 = 1),
                                                        v2.5: hub upstream
```

* A USB gadget needs a device controller (UDC). The T113 has one, the musb
  on the USB0 PHY (`musb-hdrc.2.auto`, our image binds the ACM gadget `g1`
  there, service `otg`).
* The node bus on v2.4 (the 2:1 mux switches + USB_SWITCH PG5, see
  [TuringPi2-USB-Routing.md](TuringPi2-USB-Routing.md)) ends at the USB1
  PHY = EHCI1/OHCI1, host only, or at the USB-A port. On v2.5 the hub's
  upstream goes to the same EHCI1 or the USB-C port.
* The USB1 PHY cannot be given to the musb (Allwinner can route PHY0 to a
  host controller, not the other way round).

So a node as host towards the BMC sees a second host (EHCI1) on the same
wires, or nothing when EHCI1 is unbound. bmcd's `Node(N, Bmc)` /
`tpi usb -n N -b host` does exactly this (node host, switch to the BMC) and
cannot work either.

## Tests

All on the BMC with `bmc-reverse-usb-poc.sh`, node 1 (RK1), the BMC's
EHCI1/OHCI1 unbound during the tests (`hc unbind`) and bound again after.

### 1. Wiring: does the node bus reach the musb at all? (`probe 1`)

The node as a known good USB device (RK1 maskrom, `node1-rpiboot` = 1,
2207:350b), the musb forced to host (`echo host >
/sys/bus/platform/devices/musb-hdrc.2.auto/mode`, PHY0 to host, VBUS PG12 on):

| route | musb (host) | after binding EHCI1 again |
|---|---|---|
| node bus to the BMC (PG5 = 1, mux node 1) | stays `a_wait_vrise`, DevCtl 0x19 (session, VBUS valid, no connect), no device | 2207:350b at once on bus 2 (EHCI1) |
| node bus to the USB-A port (PG5 = 0) | same, no device | (PG5 = 1 again) 2207:350b on EHCI1 |

The maskrom device was there all the time; the musb never saw a connect on
either end of the switch: USB0 is wired neither to the BMC end nor to the
USB-A end of the node switch.

### 2. The intended setup: node as host, BMC as mass storage gadget (`uboot 1 FILE ...`)

* `node1-usbotg-dev` = 0 (host, as bmcd's host mode), mux to node 1,
  PG5 = 1, EHCI1/OHCI1 unbound.
* Gadget `g2` (configfs `mass_storage`, LUN 0 read-only, `removable`),
  bound to `musb-hdrc.2.auto` in place of `g1`, musb `b_peripheral`. Test
  LUN: a 1 MiB file in `/dev/shm`, enough to see an enumeration.
* Node 1 powered on, U-Boot's autoboot stopped on its console
  (`/dev/ttyS1`), then the commands below.

UDC state after every command: `not attached` (DevCtl 0x99: B-device,
session, no host). Node 1's console (second run, 2026-12-06):

```
=> version
U-Boot 2024.04_armbian-2024.04-S2504-P8577-H21f7-V7c9f-Bbf55-R448a (Nov 07 2025 - 04:24:06 +0000)
=> printenv boot_targets
boot_targets=mmc1 nvme scsi usb mmc0 pxe dhcp spi
=> usb start
starting USB...
No working controllers found
=> usb tree
USB is stopped. Please issue 'usb start' first.
```

So the node side fails too: this U-Boot has no USB host controller driver
for the RK1's USB0 (`usb@fc000000`, dwc3, `dr_mode = "otg"` in the DT; U-Boot's
dwc3 glue doesn't start xHCI for otg/peripheral, or `CONFIG_USB_XHCI_DWC3`
is not enabled), and `usb` in `boot_targets` finds nothing. With a board
that wires the musb in, U-Boot would also need USB0 as host: `dr_mode =
"host"` for `usb_host0_xhci` in U-Boot's `-u-boot.dtsi` and
`CONFIG_USB_XHCI_HCD`/`CONFIG_USB_XHCI_DWC3`/`CONFIG_USB_STORAGE` (not
tested). The RK1's other USB ports (USB 3 host, node 4's VL805 on the
board) are not on the node bus.

Without stopping autoboot (`boot 1 FILE 60`): U-Boot (bootstd) went
`efi_mgr` → `nvme` (no controller) → `mmc` → ethernet (BOOTP, no answer,
"Retry time exceeded; starting again", loops); within 60 s it did not get
to `usb` (it has no controller anyway, see above).

`input/RK1-armbian-current.img` as LUN: not used in the end. The copy to
the BMC (`/mmc`, 3.7 GB) was stopped at 1.4 GB and removed: with neither
side connecting, the LUN content does not matter; a 1 MiB file in
`/dev/shm` stood in for it. `gadget-on /mmc/.../RK1-armbian-current.img`
takes it as it is (`/mmc` is mounted read-only, the LUN is read-only).

## What would work instead

| way | what | state |
|---|---|---|
| BMC as host, node as device (the existing direction) | `bmcli node msd start 1`, write the image to `/dev/node1/mmcblk0` (or NVMe), node boots it | **[tested]**, in use (RK1 storage gadget, ~37 MB/s) |
| network boot | U-Boot already tries BOOTP/PXE (seen above); the BMC (or another host) answers DHCP/TFTP/HTTP on the node's network, or Linux on the node uses NBD/iSCSI from the BMC | **[open]**, no PoC |
| a cable to USB0 | node as host on the USB-A port (`tpi usb -n N host` / bmcd `Node(N, AlternativePort)`, port power on) and a cable to wherever the T113 USB0 is wired, if that is a connector | **[open]**: where USB0 goes is unknown ([TuringPi2-USB-Routing.md](TuringPi2-USB-Routing.md), open question 1); with VBUS from both sides check before plugging |
| board change | USB0 D+/D- to the node bus (eg. a third switch position) | hardware |

## bmcli: what to change, where (not done)

bmcli is not changed by this PoC. Since no board revision can do it, the
change is a clear refusal, kept as data:

* `lib/bmcli/board/v2_4.lua`, `v2_5.lua`: in `c.usb { ... }` a key
  `bmc_device = false` (reason "the node bus ends at the BMC's EHCI1, host
  only; the musb (USB0) is not on it"). A future revision that wires the
  musb in names it: `bmc_device = { udc = "musb-hdrc.2.auto", route = ... }`.
* `lib/bmcli/ops.lua`, `route_bmc_lines`: a role parameter (`device`
  today, `usbotg-dev` 1; `host` = `usbotg-dev` 0 for the selected node);
  refuse `host` when `usb.bmc_device` is false.
* `lib/bmcli/hal/linux.lua`: only if a revision can do it: the configfs
  gadget (as `gadget_on`/`gadget_off` of the PoC script, `g1` unbound and
  bound again), EHCI1/OHCI1 unbind/bind (`hc`), the musb mode.
* `lib/bmcli/cli.lua`: eg. `bmcli node usb route bmc-device NODES FILE`,
  with the refusal message on v2.4/v2.5.
* [TuringPi2-USB-Routing.md](TuringPi2-USB-Routing.md): the v2.4 table row
  "node N - BMC, host, BMC as device" changes from **[open]** to
  **[tested]: not possible** (this document), open question 3 answered.

## Incident during the PoC (do not repeat)

* The first version of the script looped `for n in 1 2 3 4` in `status`
  and `restore` without `local`: `n` (the node of the run) became 4, and
  the cleanup's `bmcli node power off $n` switched off **node 4** (tpn4,
  the host this work ran on). Fixed: `local` everywhere, and power goes
  through `node_power`, which refuses any node but the one on the command
  line.
* `gpioget` without `--as-is` turns output lines into inputs: once on PG0..PG5
  it dropped the routing ("to the USB-A port, no node selected"), fixed with
  `bmcli node usb route bmc 1`. The script uses `--as-is` only.
* The BMC's `/` (overlay on `/mmc`) is read-only unless `RW`; bmcli then
  warns "state not saved" on power changes. Leave it `RO` after a test.
* SSH sessions to the BMC got closed by the BMC twice during the image copy
  and a test run (117 MB RAM, see the memory notes): run tests detached
  (`nohup ... > /tmp/log &`) and poll.

## Run it

```sh
scp docs/TuringPi2-Alpine/BMC-Reverse-USB-Storage-POC.d/bmc-reverse-usb-poc.sh tipi:/tmp/
ssh tipi 'dd if=/dev/zero of=/dev/shm/lun.img bs=1M count=1'
ssh tipi 'sh /tmp/bmc-reverse-usb-poc.sh probe 1'      # wiring test
ssh tipi 'nohup sh /tmp/bmc-reverse-usb-poc.sh uboot 1 /dev/shm/lun.img \
  "usb start" "usb tree" "usb storage" > /tmp/poc-uboot.log 2>&1 &'
ssh tipi 'sh /tmp/bmc-reverse-usb-poc.sh status; sh /tmp/bmc-reverse-usb-poc.sh restore'
```

`/dev/ttySN` (node N's console) must be free (no picocom on it).
