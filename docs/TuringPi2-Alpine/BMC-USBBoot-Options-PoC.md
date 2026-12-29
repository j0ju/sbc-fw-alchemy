# Turing Pi 2: boot loaders for a node from the BMC via USB boot, PoC (RK1, CM4)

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

**Yes for the CM4 too** (2026-12-06, lab board tp24, v2.4, node 3 = CM4
8 GB without eMMC, SD card; section [CM4](#cm4-rpiboot)): the same loader
for `rpiboot`, U-Boot `rpi_arm64` with the same menu, iPXE and GRUB:

| CM4 | console | disks | NIC | network tested |
|---|---|---|---|---|
| U-Boot shell | yes (PL011) | SD card (`mmc 0`, 64 GB, exFAT); PCIe link up, ASM1061 AHCI found, no SATA disk seen (see CM4) | `eth0` (GENET) | `dhcp` from the lab's DHCP server |
| iPXE | yes | - | `net0` via SNP, link up | DHCP: address, next-server and boot file (`grub/arm64-efi.0`) |
| GRUB | yes, its command line with `CHAR_DELAY` (see Findings) | `(hd0,msdos1)` exFAT | `efinet0` | `net_bootp`: address and next-server |

**Network boot of a netgrub (2026-12-07, tp24 lab, a dnsmasq handing
ARM64 EFI clients a netgrub, `grub-mknetdir`'s `core.efi`)**, section
[Network boot](#network-boot-netgrub-tp24-lab):

| path | result |
|---|---|
| U-Boot: `dhcp`, `tftpboot` the boot file, `bootefi` | works (RK1), the netgrub menu comes up |
| U-Boot → iPXE → netgrub (iPXE `autoboot`, TFTP) | netgrub hangs silently after the download, no output; cause open |
| U-Boot → iPXE → GRUB over HTTP | GRUB finds no network card: Debian's GRUB switches to the firmware's network protocols for an `http://` boot path, which U-Boot does not have |

Decision (user, 2026-12-07): netgrub is booted directly by U-Boot, without
iPXE: `netgrub.usbboot.bin` per module type, `bmcli node boot netgrub`,
tested on an RK1 and a CM4 (section
[Netgrub images](#netgrub-images-bmcli-node-boot-netgrub-done)). CM5 is
not covered: mainline U-Boot has no driver for its Ethernet (RP1).

Nothing is written to the node: the loader runs from RAM, U-Boot's
environment is nowhere, EFI variables are not stored
(`CONFIG_EFI_VARIABLE_NO_STORE`; the defconfig would write `ubootefi.var` to
an ESP on the node's disks).

## Build – where: build host, repository root

```sh
make output/turingpi2-alpine.RK1.usbboot-loader.bin
# default menu entry and its timeout (s):
make TURINGPI2_RK1_LOADER_DEFAULT=1 TURINGPI2_RK1_LOADER_DELAY=3 output/turingpi2-alpine.RK1.usbboot-loader.bin
# iPXE with debug output on the console (iPXE's DEBUG=, RK1 and CM4 loader):
make -B TURINGPI2_IPXE_DEBUG=efi_snp,efi_image output/turingpi2-alpine.RK1.usbboot-loader.bin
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

To use the loader by hand, `load` boots the node into it and leaves it on,
without touching the console; `off` switches it off again:

```sh
sh /tmp/bmc-usbboot-poc.sh load 2 /tmp/turingpi2-alpine.RK1.usbboot-loader.bin
picocom -b 115200 /dev/ttyS2
sh /tmp/bmc-usbboot-poc.sh off 2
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
* **iPXE exits when a command of its embedded script fails** (QEMU, no
  NIC: `ifstat` failed, "Application failed, r = 7", back to U-Boot): the
  script uses `ifstat || goto nonet`, so without a NIC it ends in the iPXE
  shell.
* **GRUB on the CM4 loses typed characters** (a command line sent at once
  comes through as `net_ls_car` + the next command): GRUB echoes each
  character with cursor escapes and polls the console slowly, U-Boot's
  PL011 driver has no RX buffer. U-Boot and iPXE take the same input. The
  PoC script types one character at a time with `CHAR_DELAY=0.05`; by hand
  it does not matter. The RK1 (16550 UART) is not affected.
* **GRUB 2.12's `net_bootp` names the interface `efinet0:dhcp`**, the
  variables are `net_efinet0_dhcp_*` (`net_efinet0_dhcp_next_server`); the
  netboot entry of `grub.cfg` read `net_efinet0_next_server` and would not
  have found the TFTP server. Fixed (both names).
* GRUB modules `exfat`, `ntfs` added: SD cards come with exFAT (node 3's).
* GRUB's `ls` on a device without a filesystem prints "file
  `/boot/grub/arm64-efi/<fs>.mod` not found" for each filesystem module not
  embedded (the autoload list is complete, the memdisk is not): cosmetic.
* iPXE's `ifstat` shows ~15 RX errors (0x440e6083) on the lab segment:
  frames of protocols iPXE does not handle; no effect.
* U-Boot's `bootflow scan` without a DHCPv4 server spends ~45 s per DHCP
  attempt on the ethernet bootdev (`NET_RETRY_COUNT=5`), twice.

## Network boot: netgrub (tp24 lab)

The lab's dnsmasq gives ARM64 EFI clients (client arch 11) DHCPv4 and a
netgrub (`grub-mknetdir`'s `core.efi`, Debian GRUB 2.12) over TFTP; the
netgrub loads its modules and `grub.cfg` from the same server.

**U-Boot directly: works** (RK1, tp24 node 2: modules and `grub.cfg` over
TFTP, the lab menu shown), from the U-Boot shell (menu entry 4):

```
setenv autoload no; dhcp; tftpboot ${kernel_addr_r} ${serverip}:${bootfile}; bootefi ${kernel_addr_r}
```

**U-Boot → iPXE → GRUB: no network in GRUB**, the same on the RK1 (node 2)
and the CM4 (node 3), iPXE's script stopped with Ctrl-B:

* iPXE `chain http://<BMC>:8080/grub.efi` (the loader's own GRUB, served
  once by busybox `nc` on the BMC): GRUB comes up, `net_ls_cards` is empty,
  `net_bootp` does nothing; `echo $grub_netfs_type` says `efi`. Cause:
  Debian's GRUB patches `support-uefi-networking-protocols` and
  `efinet-also-use-the-firmware-acceleration-for-http` (2.12-9+deb13u4)
  switch GRUB's network to the firmware's UEFI protocols (IP4/IP6 config,
  DHCP, HTTP) when the device path of the boot device ends in a `URI()`
  node starting with `http://` or `https://`. iPXE (current master) gives
  every image it starts such a device: `.../MacAddr()/MacAddr()/URI(http://
  .../grub.efi)`, a handle of its own with the PXE base code, iPXE's
  download and file protocols. U-Boot has none of those UEFI network
  protocols, so GRUB's EFI network finds no card; GRUB's own `efinet`
  (SNP) is not even tried. Started by U-Boot, the device path has no URI,
  `grub_netfs_type` is `grub` and `efinet0` is there.
* iPXE `autoboot` (DHCP boot file over TFTP, as the lab gives it): the
  netgrub is downloaded, then nothing on the console for 3+ minutes (the
  netgrub prints nothing before its menu). A `tftp://` URI does not trigger
  the switch above, so the cause is something else, not found: a test of
  the loader's own GRUB over TFTP needs a TFTP server on the BMC (busybox
  has none; Alpine's `tftp-hpa`).
* Not the cause: the debug build of iPXE (`TURINGPI2_IPXE_DEBUG=efi_snp,
  efi_image`) shows no `Start`/`Initialize` from GRUB on iPXE's SNP, but
  iPXE's SNP is already initialized then, so GRUB would not call them
  anyway. `lsefi` in GRUB lists both SNP handles (U-Boot's NIC and iPXE's
  child of it).

Ways around it, not taken: a GRUB without those two Debian patches (only
for the loader's own GRUB, not the lab's netgrub); iPXE loading GRUB over
TFTP only (depends on the open TFTP case).

To test: IPv6 netboot (DHCPv6/RA), `wget`/HTTP in U-Boot, and booting
`input/RK1-armbian-current.img` this way (eg. GRUB `linux`/`devicetree`/
`initrd` from TFTP/HTTP, or an iSCSI/NBD root).

## Netgrub images: `bmcli node boot netgrub` (done)

The decision of the network boot above, built and in bmcli (12/2026):
`<type>/netgrub.usbboot.bin` (on the BMC `/mmc/RK1/`, `/mmc/CM4/`, in the
mmc-data seed), `bmcli node boot netgrub NODES` boots the node from USB into
it, releases its USB and returns, the node stays on (bmcli's README,
"Network boot").

```sh
make output/turingpi2-alpine.RK1.netgrub.usbboot.bin   # 3.2 MB
make output/turingpi2-alpine.CM4.netgrub.usbboot.bin   # 4.9 MB, a bootfiles.bin
```

The loaders' build scripts with `LOADER=netgrub`: the same U-Boot, no menu,
no iPXE, no GRUB; its boot command is
`rk1-usbboot-loader.build.sh.d/netgrub.bootcmd` (both types): `scan_disks`,
then up to 3 tries of `dhcp`, `tftpboot ${kernel_addr_r}
${serverip}:${bootfile}`, `bootefi ${kernel_addr_r}`; the U-Boot shell after
that. Nothing is written to the node (as the loaders: no environment, EFI
variables not stored).

Tested 2026-12-07 on tp24 (v2.4), `bmcli node boot netgrub` with the files
in `/mmc/<type>/`:

| node | bmcli | then netgrub's menu | GRUB |
|---|---|---|---|
| 2, RK1 | 3.4 s (`db` 2.0 s) | 11-12 s | `grub_netfs_type` `grub`, `efinet0` with its DHCP address, prefix `(tftp,<server>)/grub` |
| 3, CM4 | 10.3-11.0 s (rpiboot 9 s) | 10-11 s | the same |

* **CM4: U-Boot's lwIP DHCP got no boot file**: `rpi_arm64_defconfig` uses
  the lwIP network stack, whose DHCP request has no client architecture
  (option 93); the lab's DHCP server picks the boot file by it (ARM64 EFI,
  11) and sent none ("netgrub: no boot file in the DHCP answer", 3 tries).
  The CM4 netgrub image uses U-Boot's legacy stack (`CONFIG_NET_LEGACY`), as
  the RK1's defconfig: it sends option 93, the boot file came. The CM4 menu
  loader keeps lwIP (its `dhcp` has the same gap; iPXE and GRUB send the
  option themselves).
* CM5: no image, mainline U-Boot (v2026.10, master of 12/2026: device tree
  bindings only) has no driver for RP1, the CM5's Ethernet.
* node 3's SATA disk: the CM4 storage gadget (Linux) shows a 500 GB disk on
  the ASM1061, U-Boot's AHCI does not ("SATA link 1 timeout", also in the
  netgrub image): an EFI application started by U-Boot does not see it.

## bmcli: what to change, where (for the menu loaders, not done)

bmcli has `node boot netgrub` (above); the menu loaders are not in bmcli.

* `lib/bmcli/ops.lua`: done for netgrub: `ops:usbboot_start()` (msd's
  start up to the USB boot device), `ops:boot(n, name)` loads
  `<type>/<name>.usbboot.bin`; a menu loader would be one more name.
* `lib/bmcli/cli.lua`: `bmcli node boot loader NODES [uboot|ipxe|grub|shell]`
  next to `boot netgrub`; without a choice the loader's default entry.
* Choosing the entry: the loader takes no arguments from the BMC (only
  `db`). Options: (a) bmcli types it on the node's console (arrow keys +
  Enter while "U-Boot Boot Menu" shows, as the PoC script does), (b) one
  loader per default entry (`TURINGPI2_RK1_LOADER_DEFAULT`), (c) bmcli
  patches `bootmenu_default N` in a copy of the loader (same length; the
  RKBOOT CRC must be recomputed, `rkboot_pack.py`).
* `lib/bmcli/config.lua` / `etc/bmcli/bmcli.conf`: `BMCLI_RK1_LOADER`,
  default `/mmc/RK1/usbboot-loader.usbboot.bin`, else `/opt/bmcli/lib`, as the
  gadget; CM4: `BMCLI_CM4_LOADER`, `/mmc/CM4/usbboot-loader.usbboot.bin`, linked
  as `bootfiles.bin` into an rpiboot dir of its own, as `ops:rpiboot_dir()`
  does for the gadget (`gadgets[id]`: `dir`, `env`).
* `lib/bmcli/board/*.lua`: nothing board specific beyond what msd uses (v2.4:
  one node on USB at a time; v2.5: one Rockusb device at a time for
  rkdeveloptool).
* `images/turingpi2-alpine.Dockerfile.d/Makefile.ext`: add the loader to the
  mmc-data seed (`output/turingpi2-alpine.mmc-data.seed.tar.zst`, as
  `RK1/usbboot-loader.usbboot.bin`, `CM4/usbboot-loader.usbboot.bin`).

## CM4 (rpiboot)

```sh
make output/turingpi2-alpine.CM4.usbboot-loader.bin   # same TURINGPI2_RK1_LOADER_DEFAULT, _DELAY
```

`images/turingpi2-alpine.Dockerfile.d/cm4-usbboot-loader.build.sh`, its
U-Boot fragment in `cm4-usbboot-loader.build.sh.d/u-boot.config`; iPXE and
GRUB are built from the RK1 loader's `.d` (`ipxe.*`, `grub.cfg`), iPXE's
sources shared.

Delivery as the CM4 storage gadget: the output is a `bootfiles.bin` (tar)
for `rpiboot -d DIR`: usbboot's bootloader files (`2711/`, pinned as the
gadget), `2711/config.txt` with `boot_ramdisk=1`, and `2711/boot.img`
(FAT) that the bootloader loads as RAM disk and `start4.elf` boots from:

| in boot.img | |
|---|---|
| `config.txt` | `arm_64bit=1`, `kernel=u-boot.bin`, `initramfs efi-apps.bin 0x10000000`, `enable_uart=1`, `uart_2ndstage=1` |
| `u-boot.bin` | mainline v2026.10, `rpi_arm64_defconfig` + fragment |
| `efi-apps.bin` | iPXE (349 KB) at 0x10000000, padded to 64 KiB, GRUB (2.0 MB) at 0x10060000 |
| `start4.elf`, `fixup4.dat`, `bcm2711-rpi-cm4.dtb` | from usbboot's `mass-storage-gadget64/boot.img` |

U-Boot cannot read the firmware's RAM disk, so iPXE and GRUB come in as the
firmware's `initramfs` at a fixed address and U-Boot starts them with
`bootefi ADDR:SIZE`, as on the RK1. U-Boot runs from the firmware's DT
(`OF_BOARD`), the console is `serial0` (GPIO 14/15, the node UART of the
Turing Pi 2).

The fragment on `rpi_arm64_defconfig`:

* no environment on the node: the defconfig keeps it in FAT on `mmc 0:1`
  (the eMMC/SD): `ENV_IS_IN_FAT` off, `ENV_IS_NOWHERE`; EFI variables not
  stored, as on the RK1,
* NVMe (`NVME_PCI`, `CMD_NVME`: M.2 of nodes 1/2) and AHCI over PCIe
  (`AHCI_PCI`, `SCSI_AHCI`, `CMD_SCSI`: node 3's ASM1061 SATA), not in the
  defconfig; GENET, PCIe (brcmstb), SD/eMMC, xHCI-PCI (node 4's VL805) are,
* `CMD_BOOTMENU`, `BOOTDELAY=1`, prompt `=> ` (defconfig `U-Boot> `); the
  network is the defconfig's lwIP stack (DHCP, TFTP, wget/HTTP).

Loader file 7.4 MB.

### Smoke test in QEMU (build host)

QEMU 10 `raspi4b` runs the same `u-boot.bin` with the CM4 DTB; it has no
GENET and no PCIe (QEMU disables both in the DT), the SD card is on
`mmc 1` there (the real CM4: eMMC/SD on `mmc 0`, emmc2). `efi-apps.bin`
comes in with QEMU's loader device at the address of `config.txt`:

```sh
tar -xf output/turingpi2-alpine.CM4.usbboot-loader.bin 2711/boot.img
# u-boot.bin, efi-apps.bin, bcm2711-rpi-cm4.dtb out of 2711/boot.img (mtools or a loop mount)
qemu-img create -f qcow2 -b $PWD/input/RK1-armbian-current.img -F raw sd.qcow2 4G   # SD: a power of 2
qemu-system-aarch64 -M raspi4b -display none -serial stdio -serial null -monitor none \
  -kernel u-boot.bin -dtb bcm2711-rpi-cm4.dtb \
  -device loader,file=efi-apps.bin,addr=0x10000000,force-raw=on \
  -drive file=sd.qcow2,if=sd,format=qcow2
```

Results (2026-12-06): U-Boot boot menu after 1.5 s; U-Boot shell: `mmc 1`
the SD card with the test image's `bootfs`/`rootfs`, files listed, `bootcmd`
as built; GRUB: `(hd0)` with `gpt1`/`gpt2` and files, no NIC (QEMU);
iPXE: "no network device", its shell takes input, a timed `prompt` expires
(`NAP_NULL`), `exit` back to U-Boot.

### On a CM4 (lab board tp24, node 3, 2026-12-06)

```sh
scp output/turingpi2-alpine.CM4.usbboot-loader.bin docs/TuringPi2-Alpine/BMC-USBBoot-Options-PoC.d/bmc-usbboot-poc.sh BMC:/tmp/
ssh BMC 'nohup sh /tmp/bmc-usbboot-poc.sh run 3 /tmp/turingpi2-alpine.CM4.usbboot-loader.bin 3 \
  "wait:=> :20" "mmc info" "pci enum" "pci" "scsi scan" "sleep:40" "scsi info" "net list" "dhcp" \
  > /tmp/usbboot-poc.run.log 2>&1 &'
# GRUB's command line: one character at a time
ssh BMC 'CHAR_DELAY=0.05 nohup sh /tmp/bmc-usbboot-poc.sh run 3 /tmp/turingpi2-alpine.CM4.usbboot-loader.bin 2 \
  "wait:GNU GRUB:60" "sleep:1" "key:c" "wait:grub> :10" "ls" "net_ls_cards" "net_bootp" "net_ls_addr" "exit" \
  > /tmp/usbboot-poc.run.log 2>&1 &'
```

The PoC script takes a loader that is a tar with `2711/` for `rpiboot -d`
(waits for `0a5c:2711`), anything else for `rkdeveloptool db`.

Results:

* boot: rpiboot hands over `config.txt` and `boot.img`, the bootloader
  loads `boot.img` as RAM disk ("Loading boot.img ... FAT16"), `start4.elf`
  loads `efi-apps.bin` to 0x10000000 ("initramfs (efi-apps.bin) loaded"),
  `u-boot.bin` to 0x80000 and the DT; U-Boot: "RPI Compute Module 4
  (0xd03141)", DRAM 7.9 GiB, console on the PL011 (the firmware sets it
  up, `serial0`), `Loading Environment from nowhere`.
* timings: power on → rpiboot done 11.0 s, → U-Boot 0.5 s, → boot menu
  1.5 s: 13 s (RK1: 9 s).
* disks: `mmc 0` the SD card (SD High Speed, 59.5 GiB, MBR, one exFAT
  partition, empty); no eMMC on this CM4. PCIe: "link up, 5.0 Gbps x1",
  `pci`: the BCM2711 bridge and the ASM1061 (1b21:0611); `scsi scan`: "AHCI
  0001.0200 32 slots 2 ports 6 Gbps", "SATA link 1 timeout", "timeout exit!",
  no device (takes ~30 s). Node 3 has a SATA disk (500 GB, seen by the CM4
  storage gadget's Linux, 2026-12-07): U-Boot's AHCI on the ASM1061 misses
  it, open (Linux needs `pcie_aspm=off` there). "PCI: Failed autoconfig bar 10..20" at start is
  the bridge's BARs, as on Raspberry Pi 4 U-Boot generally.
* USB: "No USB controllers found": the CM4's own USB2 (dwc2) is the bus to
  the BMC and left off, node 3 has no xHCI on PCIe.
* network: `eth0` GENET, `dhcp` gets an address from the lab's server (6
  ms); iPXE `net0` link up, DHCP with next-server and boot file; GRUB
  `efinet0`, `net_bootp`. U-Boot of this build has no `ping6`.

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
