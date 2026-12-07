# Turing Pi 2: boot loaders for a node from the BMC via USB boot, PoC (RK1)

Question: can the BMC boot a node via its USB boot mode (RK1: maskrom +
`rkdeveloptool db`, CM4/CM5: `rpiboot`), like the storage gadget, but into
a boot loader (U-Boot, iPXE, GRUB) that finds the node's disks and its
network, in RAM only, independent of what is installed on the node?

**Result (2026-12-06, lab board tipi, v2.4, node 1 = RK1 32 GB, eMMC + NVMe):
yes for the RK1.** One loader file boots mainline U-Boot with a boot menu
for U-Boot's own boot (bootstd), iPXE and GRUB. All three print on the
node's console (BMC `/dev/ttyS1` for node 1), take input there, and see the
NIC and the disks:

| | console | disks | NIC | network tested |
|---|---|---|---|---|
| U-Boot `bootflow scan` / shell | yes | eMMC (HS200), NVMe; SATA (AHCI) and USB scanned, none on node 1 | `eth0` (GMAC + RTL8211F), link up | `ping6` to the BMC's link-local address |
| iPXE (EFI, SNP) | yes (with `NAP_NULL`, see Findings) | - (iPXE does not list local disks; `exit` goes back to U-Boot) | `net0` via U-Boot's SNP, link up | SLAAC from the lab router, ping to the BMC (link-local and routed) |
| GRUB (EFI, standalone) | yes, also its menu | `(hd0)` NVMe, `(hd1)` eMMC with `gpt1` (FAT) / `gpt2` (ext4), files listed | `efinet0` | `net_ipv6_autoconf`: SLAAC address and default route |

**Not tested yet**: network *boot* (DHCP/TFTP/PXE, netgrub, iPXE chain).
The node segment of the lab board tipi has no DHCPv4 server; it is to be
tested in the tp24/tp25 lab, which has one (blocked for now). CM4/CM5
(`rpiboot`) are not covered.

Nothing is written to the node: the loader runs from RAM, U-Boot's
environment is nowhere, EFI variables are not stored
(`CONFIG_EFI_VARIABLE_NO_STORE`; the defconfig would write `ubootefi.var` to
an ESP on the node's disks).

## Build – where: build host, repository root

```sh
make output/turingpi2-alpine.RK1.usbboot-loader.bin
# default menu entry and its timeout (s):
make TURINGPI2_RK1_LOADER_DEFAULT=1 TURINGPI2_RK1_LOADER_DELAY=3 output/turingpi2-alpine.RK1.usbboot-loader.bin
```

`images/turingpi2-alpine.Dockerfile.d/rk1-usbboot-loader.build.sh`, its
files in `rk1-usbboot-loader.build.sh.d/`:

| file | what |
|---|---|
| `u-boot.config` | fragment on top of `turing-rk1-rk3588_defconfig`: `EFI_VARIABLE_NO_STORE`, `CMD_BOOTMENU`, `CMD_WGET`, `CMD_EFIDEBUG`, `IPV6` + `CMD_PING6`, `BOOTDELAY=1` |
| `ipxe.general.h` | iPXE `config/local/general.h`: IPv6, ping, ipstat, nslookup, reboot, poweroff, ntp |
| `ipxe.nap.h` | iPXE `config/local/nap.h`: `NAP_NULL` (see Findings) |
| `ipxe.embed` | iPXE's embedded script: `ifstat`, `dhcp`, `route`; with a boot file from DHCP: 5 s for Ctrl-B, else `autoboot`; else the iPXE shell |
| `grub.cfg` | GRUB's embedded config: lists disks and NICs, menu: netboot (`net_bootp`, then `(tftp)/grub/grub.cfg`), first disk with `/boot/grub/grub.cfg`, list again, back to U-Boot, reboot |

Same build environment as the RK1 storage gadget (img-mangler,
`turingpi2-buildroot` volume): rkbin shared in `/workspace/rk1-msg64`, its
own U-Boot tree (with the gadget's zstd patch) and iPXE in
`/workspace/rk1-loader`; GRUB from Debian's `grub-efi-arm64-bin` (2.12),
`grub-mkstandalone` with a module list; iPXE `bin-arm64-efi/snp.efi` from
git (SNP only: the network driver is U-Boot's). `rkboot_pack.py` of the
storage gadget packs the loader.

Layout: the boot ROM loads `usb472` to DRAM 0. `usb472` = SPL + U-Boot FIT
(as the gadget: `SPL_LOAD_FIT_ADDRESS` 0x3000000, `TEXT_BASE` 0x3400000),
padded to 0x200000, iPXE (349 KB), padded to 64 KiB, GRUB (2.0 MB, at
0x260000). U-Boot starts them with `bootefi ADDR:SIZE`. Loader file 9.2 MB
(the RKBOOT container holds the payload twice), ~4.6 MB transferred.

The boot menu (`bootcmd`, U-Boot `bootmenu`, default entry 0 after 5 s):

| entry | command |
|---|---|
| 1. U-Boot: disks and network | `bootflow scan -lb` (efi_mgr, mmc, nvme, ahci/scsi, usb, ethernet: DHCP/PXE) |
| 2. iPXE | `run scan_disks; bootefi 0x200000:<size>` |
| 3. GRUB | `run scan_disks; bootefi 0x260000:<size>` |
| 4. U-Boot shell | `echo` |

`scan_disks` = `pci enum; nvme scan; scsi scan; usb start`.

## Run – where: BMC

Manually, as bmcli's `node msd` does it for the gadget:

```sh
bmcli node power off 1
bmcli node usb route bmc 1
gpioset --strict -t0 node1-rpiboot=1
bmcli node power on 1                     # maskrom: lsusb shows 2207:350b
rkdeveloptool db RK1.usbboot-loader.bin
gpioset --strict -t0 node1-rpiboot=0
picocom -b 115200 /dev/ttyS1              # the boot menu
```

The PoC script
[BMC-USBBoot-Options-PoC.d/bmc-usbboot-poc.sh](BMC-USBBoot-Options-PoC.d/bmc-usbboot-poc.sh)
does the same, logs the console with timestamps, picks a menu entry and
types commands (`wait:REGEX`, `key:...`, `sleep:N`, command lines), and
switches the node off at the end. It switches power only for the node on
its command line:

```sh
scp docs/TuringPi2-Alpine/BMC-USBBoot-Options-PoC.d/bmc-usbboot-poc.sh tipi:/tmp/
ssh tipi 'nohup sh /tmp/bmc-usbboot-poc.sh run 1 /mmc/poc-usbboot/RK1.usbboot-loader.bin 2 \
  "wait:GNU GRUB:40" "sleep:1" "key:c" "wait:grub> :10" "ls" "net_ls_cards" "exit" \
  > /tmp/usbboot-poc.run.log 2>&1 &'
# entry: 0 bootflow scan, 1 iPXE, 2 GRUB, 3 U-Boot shell, - no key (default)
```

The console must be free (no picocom on `/dev/ttySN`). The loader of the PoC
is on tipi in `/mmc/poc-usbboot/`.

## Results (node 1, 2026-12-06)

Timing (BMC `/proc/uptime`, final loader, 4.6 MB transferred):

| phase | time |
|---|---|
| power on → maskrom → `db` done | 4.5 s |
| `db` done → U-Boot banner | 2.9 s |
| U-Boot → boot menu | 1.4 s |
| **power on → boot menu** | **8.9 s** |
| menu → GRUB menu (incl. `scan_disks`, PHY autonegotiation) | 8 s |
| menu → iPXE shell (incl. `dhcp`: SLAAC, no DHCPv4) | 24 s |
| default entry, `bootflow scan -lb` with nothing bootable → U-Boot prompt | 113 s (2 × DHCPv4 timeout) |

With GRUB at a fixed 8 MiB offset (10.5 MB transferred) the same was 5.8 s
+ 5.5 s: the boot ROM's transfer scales with the payload, as with the
storage gadget.

U-Boot shell (excerpt):

```
=> mmc info
Device: mmc@fe2e0000 ... Mode: HS200 (200MHz) ... Capacity: 29.1 GiB
=> nvme info
Device 0: Vendor: 0x1e4b ... Capacity: 1953514.3 MB = 1907.7 GB (4000797360 x 512)
=> scsi scan
scanning bus for devices...
=> usb start
Bus usb@fc800000: 1 USB Device(s) found ... 0 Storage Device(s) found
=> net list
eth0 : ethernet@fe1c0000 <mac> active
=> ping6 <BMC link-local>
ethernet@fe1c0000 Waiting for PHY auto negotiation to complete....... done
host <BMC link-local> is alive
=> bootdev hunt -l
   6        ethernet         eth_bootdev
   2        mmc              mmc_bootdev
   4        nvme             nvme_bootdev
   4        ahci             sata_bootdev
   4        scsi             scsi_bootdev
   5        usb              usb_bootdev
```

`bootflow scan -l mmc` found no bootflow on node 1's eMMC, correctly: its
Armbian `/boot` (FAT, `armbi_boot`) has `Image`, `uInitrd`,
`armbianEnv.txt`, but the boot script is in `boot.disabled/` (the node has
"only U-Boot", on purpose).

iPXE:

```
iPXE 2.0.0+ (g27440) -- Open Source Network Boot Firmware -- https://ipxe.org
net0: <mac> using SNP on SNP-0x... (Ethernet) [closed]
  [Link:up, TX:0 TXE:0 RX:0 RXE:0]
Configuring (net0 <mac>).................. ok
net0: <prefix>:<eui64>/64 gw <router link-local>
iPXE> ping --count 3 <BMC link-local>%net0
64 bytes from <BMC link-local>%net0: seq=1 ...
iPXE> exit
=>
```

GRUB:

```
== GRUB on U-Boot EFI, RK1 booted by the BMC via maskrom ==
-- disks and partitions:
(memdisk) (hd0) (hd1) (hd1,gpt2) (hd1,gpt1)
-- network cards:
efinet0 <mac>
grub> ls (hd1,gpt1)/
dtb/ uInitrd ... armbianEnv.txt ... Image ...
grub> net_ipv6_autoconf
grub> net_ls_addr
efinet0:slaac:0 <mac> <prefix>:<eui64>
efinet0:link <mac> fe80::<eui64>
grub> exit
=>
```

## Findings

* **`bootefi ADDR` refuses an image already in RAM**: "No UEFI binary known
  at 0x00200000" (v2026.10 accepts a bare address only for an image that a
  load command put there). `bootefi ADDR:SIZE` works.
* **iPXE hangs at every wait for a key** (`prompt`, the shell's line editor;
  `dhcp` works): iPXE's EFI `cpu_nap()` is a `wfi` on arm64, and U-Boot runs
  without interrupts, so nothing wakes the CPU. Fix: `NAP_NULL`
  (`ipxe.nap.h`, busy polling). Suspected first and ruled out: the TPL of
  U-Boot's `WaitForKey` event (iPXE runs at `TPL_CALLBACK`; it drops the TPL
  on every timer tick, so U-Boot runs the queued notify then). A U-Boot
  patch raising it to `TPL_NOTIFY` (as EDK2 does) did not help alone and is
  not needed.
* **EFI applications see only the block devices U-Boot has probed**: GRUB
  saw the eMMC, not the NVMe, until the menu entries ran `pci enum; nvme
  scan; scsi scan; usb start` before `bootefi`. GRUB's `hdN` numbering
  follows U-Boot's probe order (here NVMe `hd0`, eMMC `hd1`).
* **EFI variables**: the defconfig's `EFI_VARIABLE_FILE_STORE` writes
  `ubootefi.var` to an ESP of the node's disks ("Failed to persist EFI
  variables" with Armbian's U-Boot on node 1); the loader uses
  `EFI_VARIABLE_NO_STORE`. `efi_mgr` then finds no boot option and the scan
  goes on with the disks.
* GRUB's `ls` on a device without a filesystem prints "file
  `/boot/grub/arm64-efi/<fs>.mod` not found" for each filesystem module not
  embedded (the autoload list is complete, the memdisk is not): cosmetic.
* iPXE's `ifstat` shows ~15 RX errors (0x440e6083) on the lab segment:
  frames of protocols iPXE does not handle; no effect.
* U-Boot's `bootflow scan` without a DHCPv4 server spends ~45 s per DHCP
  attempt on the ethernet bootdev (`NET_RETRY_COUNT=5`), twice.

## Network boot (next, tp24/tp25 lab)

What to expect there (a dnsmasq with DHCPv4 and TFTP that gives ARM64 EFI
clients, client-arch 11, a netgrub):

* entry 1, U-Boot: the ethernet bootdev does DHCP + PXE (client arch 0x0b);
  `efi` bootmeth fetches the boot file and runs it, `pxe` looks for
  `pxelinux.cfg/`.
* entry 2, iPXE: `dhcp` gets an address and a boot file, `autoboot` chains
  it (Ctrl-B within 5 s for the shell).
* entry 3, GRUB: menu entry 1 does `net_bootp` and
  `configfile (tftp)/grub/grub.cfg` from the DHCP server.

To test: the boot file of each path, `wget`/HTTP in U-Boot, iPXE's HTTP,
IPv6 netboot (DHCPv6/RA), and booting `input/RK1-armbian-current.img` this
way (eg. GRUB `linux`/`devicetree`/`initrd` from TFTP/HTTP, or an iSCSI/NBD
root).

## bmcli: what to change, where (not done)

bmcli is not changed by this PoC.

* `lib/bmcli/ops.lua`: msd's start (route, boot pin, power on, wait for
  the maskrom device, `rkdeveloptool db`) as its own step, eg.
  `ops:usbboot(n, file)`; msd then waits for the disks, a new `node boot`
  releases the boot pin and returns (the node is in its boot menu).
* `lib/bmcli/cli.lua`: `bmcli node boot loader NODES [uboot|ipxe|grub|shell]`;
  without a choice the loader's default entry.
* Choosing the entry: the loader takes no arguments from the BMC (only
  `db`). Options: (a) bmcli types it on the node's console (arrow keys +
  Enter while "U-Boot Boot Menu" shows, as the PoC script does), (b) one
  loader per default entry (`TURINGPI2_RK1_LOADER_DEFAULT`), (c) bmcli
  patches `bootmenu_default N` in a copy of the loader (same length; the
  RKBOOT CRC must be recomputed, `rkboot_pack.py`).
* `lib/bmcli/config.lua` / `etc/bmcli/bmcli.conf`: `BMCLI_RK1_LOADER`,
  default `/mmc/TP2/RK1.usbboot-loader.bin`, else `/opt/bmcli/lib`, as the
  gadget.
* `lib/bmcli/board/*.lua`: nothing board specific beyond what msd uses (v2.4:
  one node on USB at a time; v2.5: one Rockusb device at a time for
  rkdeveloptool).
* `images/turingpi2-alpine.Dockerfile.d/Makefile.ext`: add the loader to the
  mmc-data seed (`output/turingpi2-alpine.mmc-data.seed.tar`, as
  `TP2/RK1.usbboot-loader.bin`).

## Idea, low prio: CDC network over the node's USB to the BMC (not done)

A USB network link (CDC ECM/NCM) between a node and the BMC, beside the
ACM console the storage gadgets already have (`ACM+MSD`), for a network
boot over the BMC's USB (not only the lab segment) and for the gadget's
shell over IP. Estimated only, nothing implemented (2026-12-07); sizes from
builds on tpn4 (Linux 6.18.66 allnoconfig + kernel.config, U-Boot
v2026.10), runtime untested.

| image | to add | size |
|---|---|---|
| CM4 storage gadget | the kernel has networking; `u_ether usb_f_ecm` (+ `usb_f_ncm`) in `MODULES` | +13 KB (ECM), +19 KB (ECM+NCM), zstd in the initramfs |
| RK1 storage gadget | kernel.config has `CONFIG_NET` off: `NET INET UNIX PACKET NETDEVICES`, `USB_CONFIGFS_ECM`/`_NCM` | Image 7.86 → 9.41 MB, zstd 2.74 → 3.38 MB (+643 KB, +23 %) |
| RK1 usbboot loader (U-Boot) | `USB_ETHER USB_ETH_CDC CMD_BIND` | +7.7 KB |
| CM4 usbboot loader (U-Boot) | the same + `USB_GADGET USB_GADGET_DWC2_OTG` | +16.9 KB |

* RK1 gadget: the network stack is the cost, not the CDC function; the
  FIT stays far below its limit (46 MB); estimated +0.2..0.3 s for `db`.
* U-Boot: gadget ethernet is ECM or RNDIS, no NCM/EEM, and it is the only
  function (no composite with `ums` or ACM). Not bound by itself on
  Rockchip or Raspberry Pi: `bind usb_gadget 0 usb_ether` (`CMD_BIND`) or a
  board hook before `dhcp`/`tftp`. iPXE (snp.efi) and GRUB (efinet) should
  use it via U-Boot's EFI SNP, unchecked.
* CM4 U-Boot: the dwc2 host and the dwc2 gadget driver both match
  `brcm,bcm2835-usb`; the loader would have to pick a mode (DT `dr_mode`)
  for its only USB2 controller, the bus to the BMC.
* CM4 gadget: dwc2 has few endpoints; ACM (3) + one mass storage function
  per disk (2) + ECM (3) may run out at 2..3 disks, to check.
* BMC: no kernel change; the buildroot `linux_defconfig` has `usbnet`,
  `cdc_ether`, `cdc_ncm`, `cdc_eem`, `rndis_host` as modules, the Alpine
  image gets all modules (`Dockerfile.seed`). Missing: loading the module
  when the node shows up, addresses (static IPv4 per node or IPv6 link
  local), a DHCP/TFTP server for netboot (busybox `udhcpd` or dnsmasq).
* bmcli: matches the configuration string `ACM+MSD` (`hal/mock.lua`,
  `tests/run.sh`); another function changes it.
* Throughput: USB 2.0, ~37 MB/s, shared with the mass storage.
* If done: ECM everywhere (the common protocol of U-Boot and Linux, one
  host driver `cdc_ether` on the BMC); NCM only if Linux to Linux
  throughput matters.
