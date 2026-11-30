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
| Payload loaded via Maskrom | ~1.5 MB (SPL + TF-A + U-Boot) | ~9.4 MB (U-Boot + kernel FIT) |
| Boot to disk visible on BMC | **~7.5 s** measured | **~16 s** measured (36 s before boot time tuning) |
| eMMC read throughput | 17 MB/s | **38 MB/s** |
| NVMe read throughput | 37 MB/s | 38 MB/s |
| Devices per boot | one device type (`mmc`, `nvme`, ...) | any number of LUNs, mixed types |
| Read-only export | no (protect on the BMC with `blockdev --setro`) | yes, per LUN (`lun.N/ro`) |
| Robustness | basic | full Linux block / error handling |
| Effort | small, mainline U-Boot + config fragment | kernel config, initramfs, DT override |

This document covers:

1. the measurements that led to the decision,
2. the **U-Boot ums** loader that is built from this repository
   (`output/turingpi2-rk1-uboot-ums-eMMC`, `output/turingpi2-rk1-uboot-ums-NVMe`),
3. how to reproduce the Linux gadget measurement on a running node,
4. the **Linux ramboot** loader: minimal Armbian current kernel + initramfs,
   booted via Maskrom, exporting all disks read-only (`output/turingpi2-rk1-linux-ums`).

## Results

All numbers are measured on the BMC with `dd ... iflag=direct` against the
exported disk, the node is connected via `tpi usb device|flash -n 1 --bmc`.
The USB link between node and BMC is USB 2.0 high-speed (RK1 USB0 is USB2 only
on the TuringPi2), so ~37 MB/s is the practical ceiling.

| Read from BMC | U-Boot ums eMMC | U-Boot ums NVMe | Linux ramboot eMMC | Linux ramboot NVMe | Linux gadget NVMe (running node, ro) | Linux gadget RAM file |
|---|---|---|---|---|---|---|
| 1 GiB @0, bs=1M | 17.0 MB/s | 36.1 MB/s | **37.7 MB/s** | 31.4 MB/s | 36.9 MB/s | 37.2 MB/s |
| 1 GiB @ other offset, bs=1M | 17.1 MB/s | 37.9 MB/s | **37.8 MB/s** | 38.0 MB/s | 36.7 MB/s | – |
| 512 MiB, bs=64k | 12.5 MB/s | 32.7 MB/s | **32.7 MB/s** | 32.9 MB/s | 32.3 MB/s | 33.3 MB/s |
| Write 512 MiB, bs=1M, fsync | not tested | not tested | not tested | not tested | not tested | 36.7 MB/s |

"Linux ramboot" is the Maskrom-booted minimal kernel from Part 3; "Linux gadget
(running node)" is the configfs setup of Part 2 on the installed Armbian.

Linux ramboot on **node 3** (k3s agent, drained for the test; three disks,
SATA HDD Seagate ST1000DM003 on the board's PCIe AHCI controller), all LUNs
exported read-only in one boot:

| Read from BMC, node 3 | eMMC (`sda`) | NVMe (`sdb`) | SATA HDD (`sdc`) |
|---|---|---|---|
| 1 GiB @0, bs=1M | 37.7 MB/s | 37.9 MB/s | 37.2 MB/s |
| 1 GiB @16GiB, bs=1M | 37.7 MB/s | 38.0 MB/s | 37.5 MB/s |
| 512 MiB @24GiB, bs=64k | 32.7 MB/s | 32.8 MB/s | 32.7 MB/s |

Boot on node 3: 18.8 s / 18.5 s total (power-on → Maskrom 0.8 s, `db` 5.3 / 3.2 s,
`db` → disks 12.6 / 14.5 s); kernel → gadget bound ~6.6 s instead of ~4.3 s on
node 1, mostly SATA link/HDD spin-up (`ata2: EH complete` at 3.6 s, AHCI "SSS"
staggered spin-up).

Boot timing of the U-Boot ums loader (measured on the BMC, `/proc/uptime`):

| Phase | eMMC | NVMe |
|---|---|---|
| `tpi power on` → Maskrom device visible | 0.82 s | 0.83 s |
| `rkdeveloptool db` (3 MB loader) | 1.61 s | 1.60 s |
| `db` → `/dev/sda` on BMC (incl. 1 s bootdelay, NVMe incl. PCIe init) | 5.50 s | 5.04 s |
| **Total** | **7.9 s** | **7.5 s** |

Boot timing of the Linux ramboot loader (eMMC + NVMe exported):

| Phase | Linux ramboot |
|---|---|
| Phase | first build | tuned (current) |
|---|---|---|
| `tpi power on` → Maskrom device visible | 0.84 s | 0.85–0.96 s |
| `rkdeveloptool db` (usb471 + ~9.3 MB usb472) | 7.98 s | 4.05 s (\*) |
| `db` → `/dev/sda` on BMC | 27.0 s | 11.1–11.6 s |
| **Total** | **35.8 s** | **16.0–16.6 s** |

(\*) `db` varied between 4 and 10.6 s over the runs; it got stable at ~4 s after
freeing the BMC's tmpfs (only 117 MB RAM, old loaders were kept in `/tmp`).

Where the time went (serial console log with timestamps, `initcall_debug`,
see "Boot time analysis" below):

| Finding | Cost | Fix (now default) |
|---|---|---|
| RK3588 **big cores (A76) run at 24 MHz** until cpufreq starts (~14 s into boot); boot work landing on CPU4–7 is ~40× slower | kernel → gadget 10.9 s vs 4.3 s | `maxcpus=4` (only the A55 cores, ~1 GHz) – no effect on throughput |
| Synchronous serial console at 115200 baud: every kernel message is printed, the whole log is printed twice when switching from `earlycon` to the real console | ~2.5 s | `quiet` |
| `jent_mod_init`: jitterentropy RNG self-calibration, pulled in via ECDH/ECC/GENIV and NVMe in-band auth (DH) → `RNG_DEFAULT` → `DRBG` | 2.8 s | disabled in `linux-ums/kernel.config` |
| `/init` waited for a stable device list for 3 s | 2 s | 1 s |
| U-Boot `bootdelay=1` | 1 s | `bootdelay=0` for the Linux variant |
| `db` done → SPL banner (boot ROM handling the 9.3 MB 472 payload) | ~3.7 s | open: shrink payload |
| PCIe link training of both controllers, sequential | ~1.3 s | `driver_async_probe=rockchip-dw-pcie` tested: no gain |

Remaining `db` → disk (~11 s): boot ROM → SPL ~3.7 s, SPL + U-Boot + gunzip ~0.9 s,
kernel → gadget bound ~4.3 s, USB enumeration on the BMC ~1–2 s.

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

## Part 3: Linux ramboot loader (minimal kernel, Maskrom, RAM only)

Boots a minimal Linux from RAM that exports **all** whole disks of the node
(eMMC, NVMe, SATA if present) as LUNs of one USB mass storage gadget,
**read-only by default**.

### Build – where: build host, repository root

Prerequisite: Armbian's patched `current` (rockchip64) kernel sources in
`input/armbian/cache/sources/linux-kernel-worktree/*__rockchip64__arm64` and
`input/armbian/config/kernel/linux-rockchip64-current.config`, i.e. an Armbian
RK1 build was run before (`lib/Armbian.Makefile`, e.g. `rk1-armbian` image).

```sh
make output/turingpi2-rk1-linux-ums     # or: make turingpi2-rk1-linux-ums
```

This builds three directories (rules in `images/turingpi2-buildroot.Workspace.d/Makefile.ext`,
scripts in `images/turingpi2-buildroot.Workspace.d/linux-ums/`, all run in the
`img-mangler` container with the `sbc-turingpi2-buildroot` volume):

| Target | Script | Content |
|---|---|---|
| `output/turingpi2-rk1-linux-ums-kernel` | `build-kernel.sh`, `build-initramfs.sh` | `Image`, `rk3588-turing-rk1-ums.dtb`, `initramfs.cpio.zst`, `kernel.config` |
| `output/turingpi2-rk1-uboot-ums-Linux` | `uboot-ums/build.sh Linux` | U-Boot whose bootcmd is `bootm 0x00200000` |
| `output/turingpi2-rk1-linux-ums` | `build-fit.sh` | **`rk3588-linux-ums-loader.bin`** for `rkdeveloptool db`, `kernel.itb`, `bmc-ums-run.sh` |

**Kernel** (`build-kernel.sh`, fragment `linux-ums/kernel.config`):

* copies the Armbian worktree without build artifacts to `/workspace/linux-ums/src`
  (the Armbian worktree contains an in-tree build, `O=` builds refuse it),
* takes `linux-rockchip64-current.config`, **turns all `=m` into "not set"**
  (with `CONFIG_MODULES=n` Kconfig would otherwise build all ~2700 modules in),
  merges the fragment and builds `Image` + `rockchip/rk3588-turing-rk1.dtb`,
* fragment: no modules, initramfs/devtmpfs/configfs, 8250-dw console,
  RK3588 clocks/pinctrl/power domains/PMIC (RK806 SPI, RK8602 via fan53555)/regulators,
  USB2/USBDP/combo/PCIe3 PHYs, eMMC (`sdhci-of-dwcmshc`), PCIe (`pcie-dw-rockchip`) +
  NVMe, AHCI (`ahci-dwc`) + `sd`, dwc3 gadget + configfs mass storage;
  disabled: networking, DRM, sound, media, HID, filesystems, `VSI_IOMMU`
  (Armbian patch, does not compile with GCC 14), jitterentropy and the crypto
  options pulling it in (`ECDH`, `ECHAINIV`, `SEQIV`, `NVME_AUTH`, `KEY_DH_OPERATIONS`, ...),
* result: 6.18.60-rk1-ums, `Image` 15 MB (5.9 MB gzip), Armbian's full kernel is ~47 MB.

**DTB** (`build-initramfs.sh`): `rk3588-turing-rk1.dtb` from the same build,
`fdtput -t s ... /usb@fc000000 dr_mode peripheral` → `rk3588-turing-rk1-ums.dtb`.
Console stays as given by the DT (`stdout-path = serial9:115200n8`).

**initramfs** (`build-initramfs.sh`, `linux-ums/init`): static busybox
(Debian `busybox-static`) + `/init`, zstd compressed, ~0.9 MB. `/init`:

* mounts proc/sys/devtmpfs/configfs,
* waits for the disks (requested ones, or `auto`: list stable for 1 s, max `ums.wait`),
* creates gadget `rk1ums` with one LUN per disk; the SCSI inquiry string is
  `RK1 <devname>` so the BMC can tell `sdX` apart (`/sys/block/sdX/device/model`),
* binds the UDC and keeps a respawning shell on the serial console.

Kernel command line (set in U-Boot `CONFIG_BOOTARGS`), default
`earlycon quiet maxcpus=4 ums.devices=auto ums.ro=1`. `quiet` and `maxcpus=4`
are boot time tunings (see Results), `/init` understands:

| Option | Default | Meaning |
|---|---|---|
| `ums.devices=auto\|dev[,dev...]` | `auto` | export all whole disks, or e.g. `mmcblk0,nvme0n1` |
| `ums.ro=1\|0` | `1` | export read-only |
| `ums.wait=<s>` | `15` | max. wait for devices |

**U-Boot and memory layout** (`uboot-ums/build.sh Linux`, `build-fit.sh`):
the boot ROM loads `usb472` to DRAM address 0. `usb472` is SPL + U-Boot FIT,
padded to 2 MiB, followed by the kernel FIT:

| DRAM address | Content |
|---|---|
| `0x00000000` | SPL (from usb472) |
| `0x00200000` | **kernel FIT** (appended to usb472, ≤ 46 MiB) |
| `0x03000000` | U-Boot FIT, moved here by SPL (`CONFIG_SPL_LOAD_FIT_ADDRESS`) |
| `0x03400000` | U-Boot proper (`CONFIG_TEXT_BASE`) |
| `0x04000000` | kernel load address (gzip decompressed by `bootm`) |
| `0x12000000` / `0x12180000` | DTB / initramfs load addresses |

SPL's ramboot loader `memmove`s only its own U-Boot FIT (size from binman
symbols) to `0x03000000`, so the appended kernel FIT stays untouched; U-Boot's
`bootcmd` is `bootm 0x00200000`.

### Run – where: node, then BMC

Same procedure as Part 1:

```sh
# build host
ssh root@<bmc> mkdir -p /tmp/linux-ums
scp output/turingpi2-rk1-linux-ums/rk3588-linux-ums-loader.bin \
    output/turingpi2-rk1-linux-ums/bmc-ums-run.sh  root@<bmc>:/tmp/linux-ums/
# node: shut down the installed OS
systemctl poweroff
# BMC
cd /tmp/linux-ums
sh bmc-ums-run.sh 1 rk3588-linux-ums-loader.bin nobench
for d in /sys/block/sd*; do echo "${d##*/}: $(cat $d/device/model) ro=$(cat $d/ro)"; done
#   sda: mmcblk0  ro=1
#   sdb: nvme0n1  ro=1
```

`bmc-ums-run.sh` waits for and sets `/dev/sda` read-only only; with several
LUNs also run `blockdev --setro` on the others (they are already exported
read-only by the gadget with `ums.ro=1`). Return to normal operation as in Part 1
(`tpi power off`, `tpi usb device -n 1 --bmc`, `tpi power on`).

The node's serial console (`/dev/ttyS1` on the BMC for node 1, 115200 baud)
shows the boot and offers a busybox shell (`rk1-ums:~#`) for debugging.

### Boot time analysis – where: BMC

Mapping node → BMC tty (from `bmcd`): node1 `/dev/ttyS1` … node4 `/dev/ttyS4`
(on boards where `ttyS3` is not a node UART: `ttyS2, ttyS1, ttyS4, ttyS5`).
Close interactive users of the tty (e.g. `picocom`) first.

Timestamped capture, line by line (no pipe buffering in between, otherwise the
timestamps are those of buffer flushes):

```sh
cat > /tmp/linux-ums/capture.sh << "EOF"
stty -F /dev/ttyS1 115200 raw -echo -echoe -echok
while IFS= read -r l; do echo "[$(cut -d" " -f1 /proc/uptime)] $l"; done < /dev/ttyS1
EOF
sh /tmp/linux-ums/capture.sh > console.log 2>&1 < /dev/null & echo $! > capture.pid
sh bmc-ums-run.sh 1 rk3588-linux-ums-loader.bin nobench
kill $(cat capture.pid)
```

Different kernel command lines without rebuilding: stop U-Boot via the serial
line (`bootdelay=0` still checks for a key once) by sending spaces to
`/dev/ttyS1` right after `rkdeveloptool db`, then
`printf 'setenv bootargs "... initcall_debug"\rboot\r' > /dev/ttyS1`.
`initcall_debug` messages are `KERN_DEBUG`, read them afterwards from the
gadget's shell on the serial console:
`dmesg | grep -o "initcall .* after [0-9]* usecs" | sort -k6 -n -r | head`.

Notes from the PoC: run long jobs on the BMC detached (`nohup ... &`), SSH
sessions to the BMC were dropped several times; don't `pkill -f` a pattern
that also matches your own SSH command line; keep the BMC's `/tmp` (tmpfs) small.

## Next steps / later extensions

* **SATA/AHCI**:
  * TuringPi2 node 3: the board's two SATA ports are on a **PCIe AHCI controller**
    (`0001:31:00.0` behind `pcie@fe180000` / `pcie2x1l1`, 2 ports, "SSS" staggered
    spin-up). The Linux ramboot exports disks there out of the box (generic PCI
    `ahci` driver, tested above). Node 1 has the same PCIe device, without disk.
  * U-Boot ums for SATA (later extension): `CONFIG_AHCI_PCI`/`CONFIG_SCSI_AHCI`
    and `bootcmd` `pci enum; scsi scan; ums 0 scsi 0`. Not implemented yet.
  * The RK3588's own SATA controllers (`sata0..2`, `ahci-dwc`, sharing combo PHYs
    with PCIe 2.0 lanes, Armbian overlays `turing-rk1-sata2` /
    `rockchip-rk3588-sata2`) are not used by the TuringPi2 and stay disabled.
* U-Boot eMMC speed: try `CONFIG_MMC_SDHCI_ADMA=y`, `CONFIG_MMC_HS400_ES_SUPPORT=y`.
* Linux ramboot boot time: shrink the usb472 payload (boot ROM → SPL takes
  ~3.7 s for 9.3 MB, plus `db` time): drop more of the Armbian base config
  (iommus, video codec/NPU power domains, ...), better kernel compression
  (LZMA in U-Boot), less padding; check deferred probes (`-517` of the power
  domain supplies).
* Testing a node that runs k3s: `kubectl drain <node> --ignore-daemonsets
  --delete-emptydir-data --pod-selector='longhorn.io/component!=instance-manager'`
  (Longhorn's instance-manager PDB allows 0 disruptions, OK only without
  Longhorn volumes), shut down the OS, test, restore (`tpi usb device -n 1 --bmc`,
  `tpi power on`), `kubectl uncordon <node>`. Pods requiring node-local devices
  (here jellyfin: `dev.local/rkmpp`, `rkopencl-mali` of the vendor kernel) stay
  Pending while the node is away.
* Linux ramboot: read-write mode for imaging (`ums.ro=0`) is untested.
* `rkboot_pack.py`: drop the unused `FlashData`/`FlashBoot` loader entries, they
  double the loader file size (not the transfer size).
* Integrate into the BMC image (`turingpi2-alpine*`): ship loaders and
  `bmc-ums-run.sh`.
* Verify on TuringPi2 v2.5 (USB hub architecture instead of the v2.4 mux).
