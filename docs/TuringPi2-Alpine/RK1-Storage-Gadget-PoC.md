# RK1 storage gadget PoC – expose RK1 block devices as USB storage to the TuringPi2 BMC

Status: proof of concept, verified 2026-11-30 on a TuringPi2 **v2.4** board with
Turing RK1 (RK3588) modules and an Alpine based BMC image (kernel 6.12, `bmcd`/`tpi`).

## Motivation

Rescue, inspection and (re-)imaging of a node's storage (eMMC, NVMe, later SATA)
should be possible from the BMC **without** depending on the OS installed on the
node, and without touching the node's storage for booting.

Idea: Boot a small workload on the RK1 via its USB Maskrom mode from the BMC
(`rkdeveloptool db`, RAM only, nothing is written to the node), which turns the
RK1's USB0 OTG port into a USB device and exports the node's block devices as
USB mass storage. The BMC then sees them as plain `/dev/sdX` and can read or
write images with `dd`, `bmaptool`, etc.

Two workloads were evaluated:

| | U-Boot `ums` | Linux kernel + initramfs, configfs `mass_storage` gadget |
|---|---|---|
| Payload loaded via Maskrom | ~1.5 MB (SPL + TF-A + U-Boot) | kernel + DTB + initramfs (larger, slower `db`) |
| Boot to disk visible on BMC | **~7.5 s** measured | not measured yet (estimate 10–20 s) |
| Devices per boot | one device type (`mmc`, `nvme`, ...) | any number of LUNs, mixed types |
| Read-only export | no (protect on the BMC with `blockdev --setro`) | yes, per LUN (`lun.N/ro`) |
| Robustness | basic | full Linux block / error handling |
| Effort | small, mainline U-Boot + config fragment | kernel config, initramfs, DT override |

This document covers:

1. the measurements that led to the decision,
2. the **U-Boot ums** loader that is built from this repository
   (`output/turingpi2-rk1-uboot-ums-eMMC`, `output/turingpi2-rk1-uboot-ums-NVMe`),
3. how to reproduce the Linux gadget measurement on a running node.

## Results

All numbers are measured on the BMC with `dd ... iflag=direct` against the
exported disk, the node is connected via `tpi usb device|flash -n 1 --bmc`.
The USB link between node and BMC is USB 2.0 high-speed (RK1 USB0 is USB2 only
on the TuringPi2), so ~37 MB/s is the practical ceiling.

| Read from BMC | U-Boot ums eMMC | U-Boot ums NVMe | Linux gadget NVMe (ro) | Linux gadget RAM file |
|---|---|---|---|---|
| 1 GiB, bs=1M | 17.0 MB/s | **36.1 MB/s** | 36.9 MB/s | 37.2 MB/s |
| 1 GiB @ other offset, bs=1M | 17.1 MB/s | **37.9 MB/s** | 36.7 MB/s | – |
| 512 MiB, bs=64k | 12.5 MB/s | **32.7 MB/s** | 32.3 MB/s | 33.3 MB/s |
| Write 512 MiB, bs=1M, fsync | not tested | not tested | not tested | 36.7 MB/s |

Boot timing of the U-Boot ums loader (measured on the BMC, `/proc/uptime`):

| Phase | eMMC | NVMe |
|---|---|---|
| `tpi power on` → Maskrom device visible | 0.82 s | 0.83 s |
| `rkdeveloptool db` (3 MB loader) | 1.61 s | 1.60 s |
| `db` → `/dev/sda` on BMC (incl. 1 s bootdelay, NVMe incl. PCIe init) | 5.50 s | 5.04 s |
| **Total** | **7.9 s** | **7.5 s** |

Findings:

* The **U-Boot USB gadget is not the bottleneck**: with NVMe it reaches the same
  ~37 MB/s as the Linux gadget.
* The **eMMC under U-Boot is slow** (17 MB/s). U-Boot's `ums` is not pipelined
  (read from storage, then send via USB), so storage latency adds up, and the
  RK1 defconfig runs the eMMC in HS200 with SDMA (`CONFIG_MMC_SDHCI_ADMA` and
  `CONFIG_MMC_HS400_ES_SUPPORT` are off, although the DT allows HS400ES).
  Enabling those is the next thing to try.
* Imaging time is dominated by the USB2 link: 8 GB ≈ 3.6 min at 37 MB/s,
  ≈ 8 min at 17 MB/s. A full 2 TB NVMe takes ~15 h – this is a rescue / imaging
  path for OS images, not for bulk data.

## What is needed on a TuringPi2 v2.4

* **BMC side**: nothing beyond `tpi usb device -n N --bmc` (or `tpi usb flash -n N --bmc`
  for Maskrom). On v2.4 the node is enumerated by the BMC's **EHCI host
  (`4200000.usb`)**, not by the T113 MUSB OTG port. The MUSB role
  (`/sys/bus/platform/devices/musb-hdrc.2.auto/mode`) and the `bmc-otg` ACM gadget
  can stay as they are. BMC kernel needs `USB_STORAGE`, `BLK_DEV_SD`, EHCI
  (already in `images/turingpi2-buildroot.Workspace.d/linux_defconfig`).
* **Node side**: RK1 USB0 (`usb@fc000000`, dwc3) must be in **device/peripheral**
  role.
  * Armbian **vendor** kernel 6.1: DT has `dr_mode = "host"` → needs the
    overlay `rk3588-dwc3-peripheral` (see below).
  * Armbian **current** (mainline 6.18): DT has `dr_mode = "otg"`, dwc3 already
    reports `device` mode in `/sys/kernel/debug/usb/fc000000.usb/mode`.
  * U-Boot (mainline v2026.10): works out of the box with
    `turing-rk1-rk3588_defconfig`.
* `tpi` on this BMC image talks to `bmcd` on port 8443: `export TPI_PORT=8443`.

## Part 1: U-Boot ums loader (Maskrom, RAM only)

### Build – where: build host, repository root

```sh
make output/turingpi2-rk1-uboot-ums-eMMC   # bootcmd: ums 0 mmc 0
make output/turingpi2-rk1-uboot-ums-NVMe   # bootcmd: pci enum; nvme scan; ums 0 nvme 0
make turingpi2-rk1-uboot-ums               # both
```

The targets are defined in `images/turingpi2-buildroot.Workspace.d/Makefile.ext`.
They run `images/turingpi2-buildroot.Workspace.d/uboot-ums/build.sh` inside the
`img-mangler` container with the `sbc-turingpi2-buildroot` volume at `/workspace`
(same as `bin/IRun images/turingpi2-buildroot.Workspace.d`). The build:

* installs U-Boot build deps into the (volatile) container
  (`bison flex swig python3-pyelftools python3-libfdt libgnutls28-dev ...`),
* clones U-Boot `v2026.10` and a sparse rkbin (`bin/rk35`) into
  `/workspace/uboot-ums/` (cached in the volume),
* builds `turing-rk1-rk3588_defconfig` plus a fragment:
  ```
  CONFIG_ROCKCHIP_MASKROM_IMAGE=y      # -> u-boot-rockchip-usb471.bin / usb472.bin
  CONFIG_CMD_USB_MASS_STORAGE=y
  CONFIG_USE_BOOTCOMMAND=y
  CONFIG_BOOTCOMMAND="... ums 0 <dev>"
  CONFIG_BOOTDELAY=1
  ```
  with `ROCKCHIP_TPL=rk3588_ddr_lp4_2112MHz_lp5_2400MHz_v1.24.bin` and
  `BL31=rk3588_bl31_v1.56.elf` from rkbin,
* packs `usb471.bin` (DDR init) and `usb472.bin` (SPL + FIT with TF-A and U-Boot,
  SPL loads the FIT from RAM) into an RKBOOT loader for `rkdeveloptool db` with
  `uboot-ums/rkboot_pack.py`.

Overrides via environment of `build.sh`: `UBOOT_TAG`, `UBOOT_REPO`, `RKBIN_REPO`,
`RKBIN_DDR`, `RKBIN_BL31`.

Output directory `output/turingpi2-rk1-uboot-ums-<variant>/`:

| File | Purpose |
|---|---|
| `rk3588-uboot-ums-<variant>-loader.bin` | loader for `rkdeveloptool db` |
| `usb471.bin`, `usb472.bin` | raw Maskrom stages (e.g. for `xrock maskrom`) |
| `bmc-ums-run.sh` | helper to run on the BMC |
| `u-boot.config`, `ums.config`, `VERSION`, `SHA256SUMS` | provenance |

Why an own packer: the `rkdeveloptool pack` on the BMC is not usable for RK3588:
it always RC4-encrypts the payload (the RK3588 boot ROM expects plain data, rkbin
uses `RC4_OFF=true`), does not know the `[FLAG]` section, and has an off-by-one
when parsing `LOADER1=`/`LOADER2=`. `rkdeveloptool unpack` can therefore not be
used to verify loaders either. `rkdeveloptool db` itself checks tag and CRC.

### Copy to the BMC – where: build host

```sh
ssh root@<bmc> mkdir -p /tmp/uboot-ums
scp output/turingpi2-rk1-uboot-ums-NVMe/rk3588-uboot-ums-NVMe-loader.bin \
    output/turingpi2-rk1-uboot-ums-NVMe/bmc-ums-run.sh  root@<bmc>:/tmp/uboot-ums/
```

`/tmp` on the BMC is tmpfs, the files are gone after a BMC reboot.

### Run – where: node, then BMC

1. **Node**: shut down the installed OS cleanly (`systemctl poweroff`).
2. **BMC**:
   ```sh
   cd /tmp/uboot-ums
   # boot, wait for the disk, set it read-only, run read benchmark, restore normal boot
   nohup sh bmc-ums-run.sh 1 rk3588-uboot-ums-NVMe-loader.bin bench restore > run.log 2>&1 < /dev/null &
   tail -f run.log
   ```
   Arguments: `<node> <loader> [bench|nobench] [restore]`. Without `restore` the
   node stays in U-Boot ums and the disk stays attached to the BMC for manual work.

   Run long jobs detached (`nohup`): during the tests an interactive SSH session
   to the BMC was dropped in the middle of a `dd` run (the BMC itself kept running).

   Manual equivalent of the helper:
   ```sh
   export TPI_PORT=8443
   tpi power off -n 1
   tpi usb flash -n 1 --bmc          # Maskrom on next power-on, USB routed to BMC
   tpi power on -n 1
   rkdeveloptool ld                  # -> "... Maskrom"
   rkdeveloptool db rk3588-uboot-ums-NVMe-loader.bin
   # ~5 s later:
   blockdev --setro /dev/sda         # U-Boot ums has no read-only mode
   lsblk /dev/sda
   ```
3. **BMC**, to return to normal operation:
   ```sh
   tpi power off -n 1
   tpi usb device -n 1 --bmc         # clears the Maskrom/rpiboot line
   tpi power on -n 1
   ```

Serial console of the node (to watch U-Boot) is available on the BMC via
`tpi uart -n 1` / the node UART device.

### Safety notes

* Nothing is written to the node for booting; U-Boot runs from RAM.
* U-Boot `ums` exports **read-write**. Set the disk read-only on the BMC
  (`blockdev --setro /dev/sdX`) unless you intend to write. The BMC image does
  not auto-mount.
* Only power off the node via `tpi` after its OS was shut down.

## Part 2: Linux configfs gadget (reproduce on a running node)

This measures the Linux side without Maskrom: the node runs its normal OS and
turns USB0 into a gadget.

### Node: switch USB0 to peripheral – where: node (Armbian vendor kernel)

```sh
sudo cp -a /boot/armbianEnv.txt /boot/armbianEnv.txt.pre-dwc3-peripheral
echo "overlays=rk3588-dwc3-peripheral" | sudo tee -a /boot/armbianEnv.txt   # or append to an existing overlays= line
sudo reboot
# after reboot:
tr -d '\0' < /proc/device-tree/usbdrd3_0/usb@fc000000/dr_mode   # -> peripheral
ls /sys/class/udc                                                # -> fc000000.usb
```

The overlay `rk3588-dwc3-peripheral.dtbo` is shipped by Armbian's vendor DTB
package and sets `dr_mode = "peripheral"` on `usbdrd_dwc3_0`. On the mainline
(current) kernel no overlay is needed; for a ramboot image use
`&usb_host0_xhci { dr_mode = "peripheral"; };` in the DTB.

Undo: restore `/boot/armbianEnv.txt.pre-dwc3-peripheral` and reboot.

### BMC: route the node – where: BMC

```sh
export TPI_PORT=8443
tpi usb device -n 1 --bmc
```

### Node: create the gadget – where: node, as root

```sh
mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
G=/sys/kernel/config/usb_gadget/rk1ums; mkdir -p $G; cd $G
echo 0x1d6b > idVendor; echo 0x0104 > idProduct
mkdir -p strings/0x409 functions/mass_storage.0 configs/c.1
echo rk1-ums > strings/0x409/product
L=functions/mass_storage.0/lun.0
echo 0 > $L/removable
echo 1 > $L/ro                     # read-only export!
echo /dev/nvme0n1 > $L/file        # or a test file, see below
ln -s functions/mass_storage.0 configs/c.1/
echo fc000000.usb > UDC
cat /sys/class/udc/fc000000.usb/state   # -> configured
```

* For a link-only test use a RAM backed file
  (`truncate -s 1G /dev/shm/ums-test.img`, `ro=0`); the vendor kernel has `brd`
  built in with a fixed 4 MiB size.
* **Never export the node's mounted root disk read-write.**
* More LUNs: `mkdir functions/mass_storage.0/lun.1` etc. (up to 8).

### BMC: benchmark – where: BMC

```sh
lsblk -d -o NAME,SIZE,RO,MODEL,TRAN          # File-Stor Gadget, TRAN usb
dd if=/dev/sda of=/dev/null bs=1M count=1024 iflag=direct
dd if=/dev/sda of=/dev/null bs=1M count=1024 skip=512000 iflag=direct
dd if=/dev/sda of=/dev/null bs=64k count=8192 iflag=direct
# only with a scratch/RAM backed LUN:
dd if=/dev/zero of=/dev/sda bs=1M count=512 oflag=direct conv=fsync
```

### Node: tear down – where: node, as root

```sh
G=/sys/kernel/config/usb_gadget/rk1ums
echo "" > $G/UDC; rm $G/configs/c.1/mass_storage.0
rmdir $G/configs/c.1 $G/functions/mass_storage.0 $G/strings/0x409 $G
```

## Next steps / later extensions

* **SATA/AHCI** (later extension): on the RK1, SATA2 shares `combphy2_psu` with
  `pcie2x1l1` (Armbian overlays `turing-rk1-sata2` / `rockchip-rk3588-sata2`
  disable `pcie2x1l1` and enable `sata2`). For U-Boot this needs a DT fragment
  doing the same (e.g. via `CONFIG_DEVICE_TREE_INCLUDES`), `CONFIG_DWC_AHCI`
  and `bootcmd` `scsi scan; ums 0 scsi 0`. On the TuringPi2 only node 3 has
  SATA ports wired. Not implemented or tested yet.
* U-Boot eMMC speed: try `CONFIG_MMC_SDHCI_ADMA=y`, `CONFIG_MMC_HS400_ES_SUPPORT=y`.
* Linux ramboot variant (kernel + DTB with `dr_mode = "peripheral"` + initramfs
  with the configfs script, loaded as an extra FIT loadable via the Maskrom
  U-Boot, then `bootm`): multiple LUNs, per LUN read-only, measure boot time.
* Integrate into the BMC image (`turingpi2-alpine*`): ship loaders and
  `bmc-ums-run.sh`.
* Verify on TuringPi2 v2.5 (USB hub architecture instead of the v2.4 mux).
