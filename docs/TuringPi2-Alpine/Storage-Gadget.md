# Node storage gadgets: CM4, CM5, RK1 and Jetson Orin disks on the BMC

`bmcli node msd N` boots node N from the BMC over USB into a small Linux
that runs from RAM and exports every disk of the node as USB mass storage.
The BMC sees them as `/dev/sdX`, linked as the node names them:

```
/dev/node1/mmcblk0      /dev/node1/mmcblk0p1
/dev/node3/sda          /dev/node3/nvme0n1
```

Nothing is written to the node, its installed OS does not matter. Done on
branch `bmcli` (12/2026), replacing bmcd's `tpi` msd. The gadgets also feed
`bmcli node inventory` (model, RAM, serial, disks).

Since 01/2027 (branch `tpi2-gadget-uas`) the gadgets export the disks over
UAS (USB Attached SCSI: the gadget function `f_tcm` on the kernel's LIO
target) and support UNMAP: `fstrim`, `blkdiscard` and `mount -o discard`
on the BMC reach the node's eMMC, NVMe and SATA disks. See "UAS and UNMAP"
below.

Modules: CM4 and CM5 (rpiboot, one gadget built per chip), RK1 (maskrom),
Jetson Orin NX/Nano (RCM, `l4tboot`; the RK1 gadget's `/init` on NVIDIA's
L4T kernel). Older Jetsons (Nano, TX2 NX, Xavier NX) are refused.

## Supported modules

| | CM4 (BCM2711) | CM5 (BCM2712) | RK1 (RK3588) | Orin NX/Nano (Tegra234) |
|---|---|---|---|---|
| USB boot mode | rpiboot (`0a5c:2711`) | rpiboot (`0a5c:2712`) | maskrom (`2207:350b`) | RCM (`0955:7323` NX 16GB, `7423` NX 8GB, `7523` Nano 8GB, `7623` Nano 4GB) |
| loaded by | `rpiboot -d DIR` (`-p <port>` on v2.5) | the same | `rkdeveloptool db` | `l4tboot -C DIR` (`-p <port>`), bmcli driver `tegrarcm` |
| file on the BMC | `/mmc/CM4/storage-gadget.usbboot.bin` (~11.7 MB) | `/mmc/CM5/storage-gadget.usbboot.bin` (~9.5 MB) | `/mmc/RK1/storage-gadget.usbboot.bin` (~11 MB) | dirs `/mmc/ORIN/storage-gadget.common/` + `storage-gadget.<variant>.usbboot/` (`NX16`, `NX8`, `NANO8`, `NANO4`; 129 MB: 61 MB shared + 16 MB per variant) |
| build | `make input/turingpi2-alpine.CM4.mass-storage-gadget64.bin` | `make input/turingpi2-alpine.CM5.mass-storage-gadget64.bin` | `make input/turingpi2-alpine.RK1.mass-storage-gadget64.bin` | `make input/turingpi2-alpine.ORIN.storage-gadget.tar` (needs the L4T BSP in `input/`, ~10 min) |
| build script | `cm4-mass-storage-gadget64.build.sh` (+ `.d/`) | the same, chip `2712` | `rk1-mass-storage-gadget64.build.sh` (+ `.d/`) | `orin-storage-gadget.build.sh` |
| what is in it | our kernel (Raspberry Pi 6.18 with usbboot's config + LIO and `f_tcm`, no modules); usbboot's firmware, DTB, `dwc2` overlay (`dr_mode=peripheral`); initramfs: static busybox, `/init` | the CM4's kernel and initramfs, usbboot's 2712 bootloader files, the CM5 DTBs, `overlays/bcm2712d0.dtbo` | mainline U-Boot (rkbin DDR init, TF-A) + FIT with an own minimal 6.18 kernel (no modules; LIO and `f_tcm` built in), `rk3588-turing-rk1` DTB with USB0 as peripheral, busybox initramfs, `/init` | NVIDIA's RCM blob (MB1/MB2, firmware, UEFI) as parts + blob list; `kernel.bootimg`: L4T 6.8 `Image`, the RK1 `/init`, L4T modules (xudc, configfs gadget, NVMe, PCIe, QSPI) and our LIO, iblock and `f_tcm` modules; DTB with usb2-0 as peripheral |
| gadget USB id | `0a5c:0104` | `0a5c:0104` | `1d6b:0104` | `1d6b:0104` (told from the RK1 by `soc=`) |
| disks | eMMC/SD, SATA (node 3), USB | as the CM4 (tested without storage only) | eMMC, NVMe, SATA (node 3), USB | NVMe, the QSPI boot flash (`mtdblock0`, bus `mtd`) |
| UNMAP (discard) | eMMC, SATA (tested: a RAM disk LUN) | as the CM4 (UAS not tested on a CM5 yet) | eMMC, NVMe (tested on the NVMe) | NVMe (tested); not the QSPI |
| `msd N` (v2.4/v2.5) | ~18-20 s (eMMC + SATA) | ~30 s (CM5 Lite without storage, v2.4) | ~14-16 s (eMMC, NVMe) | ~22-25 s (NVMe; l4tboot ~5 s, then ~20 s to the disk; v2.5) |
| fallback if the file is missing | legacy VideoCore msd firmware (eMMC only, `0a5c:0001`) | none, `msd` fails | Rockchip usbplug loader + `rockusb` (eMMC only) | none, the node is switched off |
| tested on | CM4 (v2.4, v2.5) | CM5 Lite (v2.4) | RK1 (v2.4, v2.5) | Orin NX 16GB (v2.5) |

CM5 (12/2026): a D0 stepping stops silently after loading `boot.img`
without `overlays/bcm2712d0.dtbo`. Without storage the gadget is up ~16 s
after rpiboot (`/init` waits `ums.wait` for a disk that never comes);
inventory type `CM5` (also for a CM5 Lite, the model line names it).

Orin (12/2026): the module is not fused, so the RCM images carry no
per-device data, one set per variant (by the RCM USB id). Every failure
(no gadget dir, `l4tboot` fails, no disk, an unsupported Jetson) switches
the node off: a failed RCM boot falls back to booting the module's own OS
from its QSPI. The ORIN (and CM5) files are not copied to NAND, msd of an
Orin needs the SD/MMC system. Details: `Orin-Storage-Gadget-PoC.md`.

The gadgets have the same interface; CM4 and CM5 share one `/init`, the
RK1's is derived from it, the Orin uses the RK1's:

- every whole disk of the node (eMMC/SD, NVMe, SATA on node 3, USB disks on
  the node, eg. node 4's board USB 3 ports) as one LUN, read-write; the
  node's device name in the SCSI inquiry string, the bus (`mmc`, `sata`,
  `nvme`, `usb`, `mtd`: an MTD flash as `mtdblock`, the Orin's QSPI) in
  its revision,
- UAS: one function (`f_tcm`), each disk a LUN of it (LIO iblock
  backstore), UNMAP where the disk can discard; BOT as its alternate
  setting for hosts without `uas`. A kernel without LIO (or `ums.uas=0`):
  `f_mass_storage`, one function per disk, no UNMAP (as before 01/2027),
- the USB configuration string carries the inventory:
  `ACM+UAS;luns=N;rev=;mem=;mac=;model=` (CM4, CM5) resp.
  `ACM+UAS;luns=N;soc=;mem=;mac=;model=` (RK1, Orin: `soc=tegra234`);
  `luns=`: the number of disks, bmcli waits for that many; with
  `f_mass_storage` `ACM+MSD;...` without `luns=`; the USB serial is the
  module's serial,
- an ACM serial console (ttyGS0 on the node, a shell) and a shell on the
  node's UART,
- kernel command line: `ums.devices=auto|dev,...`, `ums.ro=1`, `ums.wait=`,
  `ums.settle=`, `ums.uas=0|1`; `usb_storage.delay_use=0` so USB disks on
  the node are seen at once.

How a node gets there (bmcli): node off, its USB routed to the BMC (v2.4: USB
mux, one node at a time; v2.5: the node's port on the hub, several at once),
boot pin `nodeN-rpiboot` set, power on, load the gadget (rpiboot,
rkdeveloptool or l4tboot, by the boot USB id), release the boot pin,
wait for as many disks as the gadget has LUNs (`luns=`, else storage
interfaces). The mdev hook
`/etc/mdev.d/node-storage` links them to `/dev/nodeN/` (v2.5: node from the
hub port, v2.4: from `/run/bmcli/msd`). Details: `bmcli/README.md`.

## Why a Linux based gadget

What was there before: bmcd used Rockchip's usbplug for the RK1 and the
VideoCore msd firmware (or usbboot's full `mass-storage-gadget64`) for the
CM4; CM5 and Orin had no msd. An RK1 PoC with U-Boot `ums` was also measured
(`RK1-Storage-Gadget-PoC.md`).

- **All disks, not only eMMC.** usbplug, the VideoCore msd firmware and
  U-Boot `ums` export the eMMC (or one device type); the Linux gadgets export
  eMMC, NVMe, SATA and USB disks of the node at the same boot, each as its
  own LUN (on the Orin also its QSPI boot flash).
- **Faster where it counts.** RK1 eMMC read 38 MB/s vs. 17 MB/s with U-Boot
  ums, the USB 2.0 limit. CM4: 20 s instead of 25 s with usbboot's own
  gadget (30 MB), with SATA, which the legacy firmware cannot. Orin NVMe
  37.7 MB/s.
- **Read-only per LUN** (`ums.ro=1`: iblock `readonly=1`, resp. `lun.N/ro`
  with `f_mass_storage`), in the gadget itself.
- **UNMAP** (UAS, LIO): discard of the node's disks from the BMC.
- **Disks named as the node names them** (`/dev/nodeN/nvme0n1`), so scripts
  do not depend on the BMC's `sdX` order.
- **Inventory without the node's OS**: model, SoC/revision, RAM, serial,
  disks with size and bus, from the USB strings alone.
- **A shell on the node** (ACM console, UART): `blkdiscard`, `dmesg`,
  debugging, without network.
- **Several RK1s at once** on v2.5: `rkdeveloptool` handles one Rockusb
  device at a time; once the gadget runs, the RK1 is no Rockusb device any
  more, so the next one can load. usbplug blocks it.
- **Full Linux block and error handling**, reproducible builds from pinned
  sources (kernel sha256, usbboot commit), no vendor binaries in the data
  path but the boot loaders.
- **Survives a BMC reboot**: the gadgets run independently of the BMC; with
  the kexec reboot (`BMC-KExec.md`) nodes in msd keep running and their
  disks come back.

Costs: the gadgets are not in the rootfs (they are in the mmc-data partition of
`output/turingpi2-alpine.img`, else unpack `output/turingpi2-alpine.mmc-data.seed.tar.zst` into `/mmc`), and boot takes longer than the eMMC-only loaders (RK1 U-Boot
ums 7.5 s, CM4 legacy msd 15 s). The Orin gadget carries NVIDIA's firmware
(L4T license) and is the largest part of the seed (~130 MB as tar); it is
built from the BSP in `input/`.

## Requirements

### BMC userland and kernel

- Kernel: `USB_STORAGE`, `SCSI`, `BLK_DEV_SD`, EHCI/OHCI host (the node
  enumerates on the BMC's EHCI `4200000.usb`, not on the MUSB OTG port), in
  `images/turingpi2-buildroot.Workspace.d/linux_defconfig`.
- `rpiboot` (built from usbboot, `/opt/rpiboot`, with the legacy msd files
  as fallback): `build_rpiboot.sh`, `100_install_rpiboot.sh`.
- `rkdeveloptool` and the RK3588 usbplug loader (fallback, inventory):
  `build_rkdevelop.sh`, `100_install_rkdevloptool.sh`.
- `l4tboot` (own code, streams NVIDIA's RCM protocol, for the Orin):
  `build_l4tboot.sh`, `100_install_l4tboot.sh`.
- `uas` (`CONFIG_USB_UAS=m`, there since 12/2026; loaded by mdev's modalias
  rule when a gadget enumerates). Without it `usb-storage` takes the BOT
  setting of the UAS function and sees every LUN, but the SCSI layer skips
  the VPD pages of USB storage: no discard.
- bmcli (`lua5.4`, `libgpiod` tools) for routing, boot pin, power, waits:
  `150_bmcli_install_pkgs.sh`, `350_bmcli_add_files.sh`.
- mdev hook `/etc/mdev.d/node-storage` with the rule
  `sd[a-z][0-9]* root:disk 660 */etc/mdev.d/node-storage` in `/etc/mdev.conf`
  (installed by `350_bmcli_add_files.sh`).
- The gadget files `<type>/storage-gadget.usbboot.bin` (type RK1, CM4, CM5)
  and the dirs `ORIN/storage-gadget.*` in `/mmc/`, else in
  `/opt/bmcli/lib/`; all four in
  `make output/turingpi2-alpine.mmc-data.seed.tar.zst` (`BMCLI_CM4_MSG64`,
  `BMCLI_CM5_MSG64`, `BMCLI_RK1_GADGET`, `BMCLI_ORIN_GADGET` override the
  paths). Each type has
  a directory for its USB boot images, next to its OS images (`/mmc/RK1/`,
  since 12/2026): `storage-gadget.usbboot.bin`, `netgrub.usbboot.bin` for
  `bmcli node boot netgrub` (RK1, CM4; see bmcli's README), for the RK1
  also `uboot.mmcblk0.img.xz` (Armbian's U-Boot for its eMMC, see README). The old names
  `/mmc/TP2/<type>.storage-gadget.usbboot.bin` still work, with a warning.
  To move them on a BMC:
  `cd /mmc && for t in RK1 CM4 CM5; do [ -f TP2/$t.storage-gadget.usbboot.bin ] && mkdir -p $t && mv TP2/$t.storage-gadget.usbboot.bin $t/storage-gadget.usbboot.bin; done`

### Node kernels

The gadgets bring their own kernel, the node's installed kernel is not used.
What each needs:

**CM4, CM5** (our kernel since 01/2027: `rpi-msg64-kernel.build.sh`,
`make input/turingpi2-alpine.CM.storage-gadget.kernel8.img`, ~12 min the
first time: raspberrypi/linux `rpi-6.18.y` at a pinned commit, usbboot's
`bcm2711_minimal_defconfig` of raspberrypi/buildroot pinned by sha256, plus
`rpi-msg64-kernel.build.sh.d/kernel.config`; usbboot's own kernel has no
LIO, no `f_tcm` and no embedded config to build modules for; the same
kernel and initramfs for both chips):

- built in: `xhci-pci`, `usb-storage` (node 4's VL805 USB 3 ports),
  `CONFIG_COMPAT` (the initramfs busybox is armv7), and what usbboot has as
  modules: `dwc2`, configfs gadget, ACM, mass storage, `ahci` (+ SATA PMP);
  LIO (`TARGET_CORE`, `TCM_IBLOCK`) and `USB_CONFIGFS_F_TCM`; no modules
  in the initramfs (the build script without the kernel argument takes
  usbboot's kernel and its 8 modules: `f_mass_storage` only),
- `dtoverlay=dwc2,dr_mode=peripheral`, `boot_ramdisk=1` in `config.txt`,
- `pcie_aspm=off` on the command line: node 3's ASM1061 SATA controller
  panics the kernel in ~1 of 4 boots otherwise,
- CM5: the BCM2712 bootloader reads `config.txt` (`[pi5]`: node UART
  uart0) and needs `overlays/bcm2712d0.dtbo` on a D0 stepping.

**RK1** (own config, `rk1-mass-storage-gadget64.build.sh.d/kernel.config`
on top of `allnoconfig`, no modules):

- USB gadget: `USB_DWC3`, `USB_DWC3_DUAL_ROLE`, `USB_GADGET`,
  `USB_LIBCOMPOSITE`, `USB_CONFIGFS`, `USB_CONFIGFS_MASS_STORAGE`,
  `USB_CONFIGFS_ACM`, `CONFIGFS_FS`; PHYs `PHY_ROCKCHIP_INNO_USB2`
  (needs `EXTCON`), `PHY_ROCKCHIP_USBDP` (needs `TYPEC`); the DTB sets
  `dr_mode = "peripheral"` on `usb@fc000000`,
- disks: eMMC (`MMC_SDHCI_OF_DWCMSHC`), PCIe + NVMe
  (`PCIE_ROCKCHIP_DW_HOST`, `PHY_ROCKCHIP_SNPS_PCIE3`,
  `PHY_ROCKCHIP_NANENG_COMBO_PHY`, `BLK_DEV_NVME`), SATA on node 3
  (`ATA`, `SATA_AHCI`, `BLK_DEV_SD`),
- USB host for disks on the node: `USB_XHCI_PCI`, `USB_XHCI_PLATFORM`,
  EHCI/OHCI platform, `USB_STORAGE`, `USB_UAS` (+404 KiB),
- SoC basics: RK3588 clocks, SCMI, pinctrl, GPIO, PM domains, I2C/SPI,
  RK8xx PMIC and regulators, PL330 DMA, GICv3 ITS, SMMUv3,
- initramfs with zstd, devtmpfs, tmpfs, 8250 DW console,
- LIO and UAS: `TARGET_CORE`, `TCM_IBLOCK`, `USB_CONFIGFS_F_TCM` (+216 KiB),
- off: `MODULES`, `NET`, `CPU_FREQ`, `CPU_IDLE`, `WATCHDOG`.
- `maxcpus=4` (A55 only: without cpufreq the A76 cores run at 24 MHz),
  `ums.ro=0`, set in U-Boot `CONFIG_BOOTARGS`.

**Orin** (stock L4T 6.8.12-tegra `Image`, uncompressed: L4TLauncher
starts it as an EFI application, `Image.gz` fails):

- as modules, from the BSP's `kernel_supplements.tbz2`: `tegra-xudc`,
  `libcomposite`, `usb_f_mass_storage`, `u_serial`, `usb_f_acm`,
  `nvme-core`, `nvme`, `pcie-tegra194`, `phy-tegra194-p2u`,
  `spi-tegra210-quad` (QSPI; MTD, mtdblock, SPI-NOR are built in),
- the USB role switch set to `device` by `/init` (the xudc connects only
  then, nothing on the Turing Pi 2 carrier sets it); DTB usb2-0
  `mode = "peripheral"`,
- `console=ttyTCU0,115200 ums.wait=20`,
- LIO, iblock and `f_tcm` are not in the L4T kernel: built as external
  modules (`target_core_mod`, `target_core_iblock`, `usb_f_tcm`, in
  `lib/modules/.../extra`) by `orin-storage-gadget.build.sh` from kernel.org
  6.8.12 (the L4T kernel's series, sha256 pinned) with our `f_tcm` patches,
  against the BSP's `kernel_headers.tbz2` (the aarch64 headers tree: its
  `.config`, `Module.symvers`; modversions, no randstruct); not signed, the
  kernel checks signatures but does not enforce them (tainted). 6.8's
  `f_tcm` predates the UAS fixes of 6.14 (one command at a time); it works.

To use a node's own OS kernel as a gadget instead (Part 2 of
`RK1-Storage-Gadget-PoC.md`): RK1 Armbian vendor 6.1 needs the
`rk3588-dwc3-peripheral` overlay, Armbian current/mainline has `dr_mode =
"otg"` and works; plus configfs mass storage in that kernel.

## Not done

- Export of the node's disks on the BMC's own OTG gadget to a PC
  (`tpi advanced msd`): removed, never tested on hardware.
- UAS on a CM5: built (the CM4's kernel), not tested on hardware yet.
- The `dwc2` bug behind the 256 KiB limit (below) is worked around, not
  fixed.
- QSPI of the Orin: no discard (`mtdblock`), reads ~4.5 MB/s on the node
  itself as well as on the BMC.
- Older Jetsons (Nano `0955:7f21`, TX2 NX `7c18`, Xavier NX `7e19`):
  not in JetPack 7 nor `l4tboot`, refused.
- Fused (secure boot) Orin modules: the RCM images would need their keys.
- A slim Orin gadget kernel of our own (the stock `Image` is 53 MB).

## UAS and UNMAP (01/2027)

Why UAS: `f_mass_storage` has no UNMAP, and the BMC's `usb-storage` driver
reads no VPD pages (the SCSI layer skips them for USB storage), so the host
never learns about thin provisioning. `f_tcm` hands the SCSI commands to
the LIO target, which implements UNMAP (iblock: a discard of the node's
disk); with `uas` on the BMC the host reads the logical block provisioning
VPD page and sets `provisioning_mode=unmap` on its own.

What it takes:

- gadget kernels: LIO (`TARGET_CORE`, `TCM_IBLOCK`) and `f_tcm`
  (`USB_CONFIGFS_F_TCM`): RK1 config lines, a kernel of our own for
  CM4/CM5, modules for the Orin's L4T kernel (see above); the BMC has
  `uas` already,
- two `f_tcm` patches (`rk1-mass-storage-gadget64.build.sh.d/kernel.patches`,
  applied to all three kernels):
  - `0001`: UNMAP, WRITE SAME and WRITE SAME(16) in `f_tcm`'s
    opcode-to-direction table; without it the gadget fails UNMAP with
    ILLEGAL REQUEST ("Unknown data direction for SCSI Opcode 0x42"),
  - `0002`: at most 256 KiB per command (`max_data_sg_nents`): on the CM4
    (`dwc2` without scatter-gather) a 512 KiB READ never completed, the BMC
    reset the device and took the LUN offline; 508 KiB worked. LIO reports
    the limit in the block limits VPD page, the host keeps to it,
- `/init`: the order configfs needs (the `tcm` function, the target portal
  group, LUNs, nexus, enable, then the function into the configuration,
  then the UDC); a unit serial per LUN (`wwn/vpd_unit_serial`, the module's
  serial and the disk's name): without it LIO lists no VPD pages, the host
  falls back to WRITE SAME (16) and gets no UNMAP; `emulate_tpu` only
  where the node's disk can discard,
- bmcli: `luns=` from the configuration string, the number of disks
  counted on every poll (the LUNs come one after the other; the RK1's
  maskrom device can still be there at the first poll).

Measured on a v2.5 board (01/2027), reads with `dd iflag=direct bs=1M`
over UAS:

| | first disk | second disk |
|---|---|---|
| RK1 (eMMC, NVMe) | 38.8 MB/s | 40.8 MB/s |
| CM4 (eMMC, SATA) | 25.5 MB/s (buffered 32.9) | 39.2 MB/s |
| Orin (QSPI, NVMe) | 4.4 MB/s | 35.2 MB/s |

The CM4's eMMC reads faster over BOT (`ums.uas=0`: 34.5 MB/s); UAS costs
there, the discard is the gain.

UNMAP checked end to end: the discard counters of the node's NVMe (RK1,
Orin; unpartitioned sectors only) and a RAM disk LUN on the CM4 (random
data, discarded, read back as zeros). Several nodes at once (two RK1s,
4 LUNs): fine.

See also: `RK1-Storage-Gadget-PoC.md` (measurements, build details),
`Orin-Storage-Gadget-PoC.md` (RCM protocol, variants, QSPI),
`bmcli/README.md` (msd, inventory), `TuringPi2-USB-Routing.md`.
