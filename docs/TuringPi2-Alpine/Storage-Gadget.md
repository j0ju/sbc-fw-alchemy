# Node storage gadgets: CM4 and RK1 disks on the BMC

`bmcli node msd N` boots node N from the BMC over USB into a small Linux
that runs from RAM and exports every disk of the node as USB mass storage.
The BMC sees them as `/dev/sdX`, linked as the node names them:

```
/dev/node1/mmcblk0      /dev/node1/mmcblk0p1
/dev/node3/sda          /dev/node3/nvme0n1
```

Nothing is written to the node, its installed OS does not matter. Done on
branch `bmcli` (12/2026), replacing bmcd's `tpi` msd. Both gadgets also feed
`bmcli node inventory` (model, RAM, serial, disks).

## Supported modules

| | CM4 (BCM2711) | RK1 (RK3588) |
|---|---|---|
| USB boot mode | rpiboot (`0a5c:2711`) | maskrom (`2207:350b`) |
| loaded by | `rpiboot -d DIR` (`-p <port>` on v2.5) | `rkdeveloptool db` |
| file on the BMC | `/mmc/CM4/storage-gadget.usbboot.bin` (~11.7 MB) | `/mmc/RK1/storage-gadget.usbboot.bin` (~11 MB) |
| build | `make input/turingpi2-alpine.CM4.mass-storage-gadget64.bin` | `make input/turingpi2-alpine.RK1.mass-storage-gadget64.bin` |
| build script | `cm4-mass-storage-gadget64.build.sh` (+ `.d/`) | `rk1-mass-storage-gadget64.build.sh` (+ `.d/`) |
| what is in it | usbboot's `mass-storage-gadget64` kernel, firmware, DTB, `dwc2` overlay (`dr_mode=peripheral`); initramfs: static busybox, `/init`, 8 modules | mainline U-Boot (rkbin DDR init, TF-A) + FIT with an own minimal 6.18 kernel (no modules), `rk3588-turing-rk1` DTB with USB0 as peripheral, busybox initramfs, `/init` |
| gadget USB id | `0a5c:0104` | `1d6b:0104` |
| `msd N` (v2.4/v2.5) | ~19-20 s (eMMC + SATA) | ~14-16 s (eMMC, NVMe) |
| fallback if the file is missing | legacy VideoCore msd firmware (eMMC only, `0a5c:0001`) | Rockchip usbplug loader + `rockusb` (eMMC only) |

CM5 (BCM2712, rpiboot `0a5c:2712`, 12/2026): the CM4 gadget built for the
BCM2712, a file of its own: `/mmc/CM5/storage-gadget.usbboot.bin`
(~9.5 MB, `BMCLI_CM5_MSG64`), `make input/turingpi2-alpine.CM5.mass-storage-gadget64.bin`
(the same build script, chip `2712`): the same kernel and initramfs, usbboot's
2712 bootloader files, the CM5 DTBs and `overlays/bcm2712d0.dtbo` (a D0
stepping stops silently after loading `boot.img` without it). No legacy
fallback: without the file `msd` fails. Tested with a CM5 Lite without
storage on a v2.4 board: the gadget is up ~16 s after rpiboot (`/init`
waits `ums.wait` for a disk that never comes), `msd` ~30 s; inventory type
`CM5` (also for a CM5 Lite, the model line names it).

Both gadgets have the same interface, the `/init` of the RK1 one is derived
from the CM4's:

- every whole disk of the node (eMMC/SD, NVMe, SATA on node 3, USB disks on
  the node, eg. node 4's board USB 3 ports) as one LUN, read-write; the
  node's device name in the SCSI inquiry string, the bus (`mmc`, `sata`,
  `nvme`, `usb`, `mtd`: an MTD flash as `mtdblock`, the Jetson Orin's
  QSPI) in its revision,
- the USB configuration string carries the inventory:
  `ACM+MSD;rev=;mem=;model=` (CM4) resp. `ACM+MSD;soc=;mem=;model=` (RK1),
  the USB serial is the module's serial,
- an ACM serial console (ttyGS0 on the node, a shell) and a shell on the
  node's UART,
- kernel command line: `ums.devices=auto|dev,...`, `ums.ro=1`, `ums.wait=`,
  `ums.settle=`; `usb_storage.delay_use=0` so USB disks on the node are seen
  at once.

How a node gets there (bmcli): node off, its USB routed to the BMC (v2.4: USB
mux, one node at a time; v2.5: the node's port on the hub, several at once),
boot pin `nodeN-rpiboot` set, power on, load the gadget, release the boot pin,
wait for as many disks as the gadget has storage interfaces. The mdev hook
`/etc/mdev.d/node-storage` links them to `/dev/nodeN/` (v2.5: node from the
hub port, v2.4: from `/run/bmcli/msd`). Details: `bmcli/README.md`.

## Why a Linux based gadget

What was there before: bmcd used Rockchip's usbplug for the RK1 and the
VideoCore msd firmware (or usbboot's full `mass-storage-gadget64`) for the
CM4. An RK1 PoC with U-Boot `ums` was also measured
(`RK1-Storage-Gadget-PoC.md`).

- **All disks, not only eMMC.** usbplug, the VideoCore msd firmware and
  U-Boot `ums` export the eMMC (or one device type); the Linux gadgets export
  eMMC, NVMe, SATA and USB disks of the node at the same boot, each as its
  own LUN.
- **Faster where it counts.** RK1 eMMC read 38 MB/s vs. 17 MB/s with U-Boot
  ums, the USB 2.0 limit. CM4: 20 s instead of 25 s with usbboot's own
  gadget (30 MB), with SATA, which the legacy firmware cannot.
- **Read-only per LUN** (`ums.ro=1`, `lun.N/ro`), in the gadget itself.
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
ums 7.5 s, CM4 legacy msd 15 s).

## Requirements

### BMC userland and kernel

- Kernel: `USB_STORAGE`, `SCSI`, `BLK_DEV_SD`, EHCI/OHCI host (the node
  enumerates on the BMC's EHCI `4200000.usb`, not on the MUSB OTG port), in
  `images/turingpi2-buildroot.Workspace.d/linux_defconfig`.
- `rpiboot` (built from usbboot, `/opt/rpiboot`, with the legacy msd files
  as fallback): `build_rpiboot.sh`, `100_install_rpiboot.sh`.
- `rkdeveloptool` and the RK3588 usbplug loader (fallback, inventory):
  `build_rkdevelop.sh`, `100_install_rkdevloptool.sh`.
- bmcli (`lua5.4`, `libgpiod` tools) for routing, boot pin, power, waits:
  `150_bmcli_install_pkgs.sh`, `350_bmcli_add_files.sh`.
- mdev hook `/etc/mdev.d/node-storage` with the rule
  `sd[a-z][0-9]* root:disk 660 */etc/mdev.d/node-storage` in `/etc/mdev.conf`
  (installed by `350_bmcli_add_files.sh`).
- The gadget files `<type>/storage-gadget.usbboot.bin` (type RK1, CM4, CM5) in
  `/mmc/`, else in `/opt/bmcli/lib/`; all three in
  `make output/turingpi2-alpine.mmc-data.seed.tar.zst` (`BMCLI_CM4_MSG64`,
  `BMCLI_CM5_MSG64`, `BMCLI_RK1_GADGET` override the paths). Each type has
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

**CM4** (usbboot's `mass-storage-gadget64` kernel, 6.18 `-v8`, aarch64):

- built in: `xhci-pci`, `usb-storage` (node 4's VL805 USB 3 ports),
  `CONFIG_COMPAT` (the initramfs busybox is armv7),
- as modules, loaded by `/init` in this order: `dwc2 libcomposite u_serial
  usb_f_acm usb_f_mass_storage libata libahci ahci`,
- `dtoverlay=dwc2,dr_mode=peripheral`, `boot_ramdisk=1` in `config.txt`,
- `pcie_aspm=off` on the command line: node 3's ASM1061 SATA controller
  panics the kernel in ~1 of 4 boots otherwise.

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
- off: `MODULES`, `NET`, `CPU_FREQ`, `CPU_IDLE`, `WATCHDOG`.
- `maxcpus=4` (A55 only: without cpufreq the A76 cores run at 24 MHz),
  `ums.ro=0`, set in U-Boot `CONFIG_BOOTARGS`.

To use a node's own OS kernel as a gadget instead (Part 2 of
`RK1-Storage-Gadget-PoC.md`): RK1 Armbian vendor 6.1 needs the
`rk3588-dwc3-peripheral` overlay, Armbian current/mainline has `dr_mode =
"otg"` and works; plus configfs mass storage in that kernel.

## Not done

- Export of the node's disks on the BMC's own OTG gadget to a PC
  (`tpi advanced msd`): removed, never tested on hardware.
- Discard/TRIM: `f_mass_storage` has no UNMAP; use `blkdiscard` on the
  gadget's shell.
- Jetson Orin nodes (RCM boot, x86-only tools).

See also: `RK1-Storage-Gadget-PoC.md` (measurements, build details),
`bmcli/README.md` (msd, inventory), `TuringPi2-USB-Routing.md`.
