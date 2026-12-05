# RK1 storage gadget – expose RK1 block devices as USB storage to the TuringPi2 BMC

Status: **in use** since 12/2026 as the RK1 storage gadget of bmcli
(`bmcli node msd`, `bmcli node inventory`), see Part 3 and
`docs/TuringPi2-Alpine/bmcli/README.md`. Built by
`images/turingpi2-alpine.Dockerfile.d/rk1-mass-storage-gadget64.build.sh`
(`make output/turingpi2-alpine.RK1.mass-storage-gadget64.bin`, all gadgets:
`make output/turingpi2-alpine.mmc-data.seed.tar`), on the BMC
`/mmc/TP2/RK1.storage-gadget.usbboot.bin`. Started as a proof of concept, verified 2026-11-30 on
a TuringPi2 **v2.4** board with Turing RK1 (RK3588) modules and an Alpine
based BMC image (kernel 6.12, then still with `bmcd`/`tpi`).

> **Implemented** in `images/turingpi2-alpine.Dockerfile.d/`, one build
> script per module, each with its files in a `.d` directory, both with the
> same gadget interface (one LUN per disk named by the inquiry string, ACM
> console, USB strings with serial, RAM, model):
>
> | module | build script | files | make target |
> |---|---|---|---|
> | RK1 | `rk1-mass-storage-gadget64.build.sh` | `rk1-mass-storage-gadget64.build.sh.d/` (`init`, `inittab`, `profile`, `autologin`, `kernel.config`, `rkboot_pack.py`, `u-boot.patches/`) | `output/turingpi2-alpine.RK1.mass-storage-gadget64.bin` |
> | CM4 | `cm4-mass-storage-gadget64.build.sh` | `cm4-mass-storage-gadget64.build.sh.d/` (`init`, `inittab`, `profile`, `autologin`) | `output/turingpi2-alpine.CM4.mass-storage-gadget64.bin` |
>
> Everything below about building refers to the RK1 script (Part 3); the
> make rules are in `images/turingpi2-alpine.Dockerfile.d/Makefile.ext`.

The PoC's build scripts (`images/turingpi2-buildroot.Workspace.d/linux-ums/`,
`uboot-ums/`, make targets `turingpi2-rk1-uboot-ums-*`,
`turingpi2-rk1-linux-ums*`, `bmc-ums-run.sh`) were replaced by that one
script (commit 555d2eb); the last commit with them is 2303059.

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
| Boot to disk visible on BMC | **~7.5 s** measured | **~13 s** measured (36 s before boot time tuning) |
| eMMC read throughput | 17 MB/s | **38 MB/s** |
| NVMe read throughput | 37 MB/s | 38 MB/s |
| Devices per boot | one device type (`mmc`, `nvme`, ...) | any number of LUNs, mixed types |
| Read-only export | no (protect on the BMC with `blockdev --setro`) | yes, per LUN (`lun.N/ro`) |
| Robustness | basic | full Linux block / error handling |
| Effort | small, mainline U-Boot + config fragment | kernel config, initramfs, DT override |

This document covers:

1. the measurements of the PoC that led to the decision (Results),
2. what a v2.4 board needs,
3. Part 1: the U-Boot ums loader of the PoC (removed, summary only),
4. Part 2: how to reproduce the Linux gadget on a running node,
5. Part 3: the **RK1 storage gadget** as it is used by bmcli now: a minimal
   Linux + initramfs, booted via Maskrom, exporting all disks
   (`output/turingpi2-alpine.RK1.mass-storage-gadget64.bin`).

## Results

Measured in the PoC (2026-11-30, Armbian "current" kernel sources, LUNs
read-only, BMC with `bmcd`/`tpi`). The gadget of Part 3 runs the same
design; its own numbers are at the end of Part 3.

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

Linux ramboot on **node 3** (three disks, SATA HDD Seagate ST1000DM003 on the
board's PCIe AHCI controller), all LUNs exported read-only in one boot:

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

| Phase | first build (Armbian config, gzip) | tuned boot args (Armbian config, gzip) | **minimal kernel + zstd (current)** |
|---|---|---|---|
| usb472 payload | 9.3 MB | 9.3 MB | **5.7 MB** |
| `tpi power on` → Maskrom device visible | 0.84 s | 0.85–0.96 s | 0.83 s |
| `rkdeveloptool db` | 7.98 s | 4.05 s (\*) | 2.45 s |
| `db` → `/dev/sda` on BMC | 27.0 s | 11.1–11.6 s | 9.87–9.88 s |
| **Total** | **35.8 s** | **16.0–16.6 s** | **13.16 s** |

(\*) `db` varied between 4 and 10.6 s over the runs; it got stable at ~4 s after
freeing the BMC's tmpfs (only 117 MB RAM, old loaders were kept in `/tmp`).

Where the time went (serial console log with timestamps, `initcall_debug`,
see "Boot time analysis" below):

| Finding | Cost | Fix (now default) |
|---|---|---|
| RK3588 **big cores (A76) run at 24 MHz** until cpufreq starts (~14 s into boot); boot work landing on CPU4–7 is ~40× slower | kernel → gadget 10.9 s vs 4.3 s | `maxcpus=4` (only the A55 cores, ~1 GHz) – no effect on throughput |
| Synchronous serial console at 115200 baud: every kernel message is printed, the whole log is printed twice when switching from `earlycon` to the real console | ~2.5 s | `quiet` |
| `jent_mod_init`: jitterentropy RNG self-calibration, pulled in via ECDH/ECC/GENIV and NVMe in-band auth (DH) → `RNG_DEFAULT` → `DRBG` | 2.8 s | disabled in `linux-ums/kernel.config` (now `rk1-mass-storage-gadget64.build.sh.d/kernel.config`) |
| `/init` waited for a stable device list for 3 s | 2 s | 1 s |
| U-Boot `bootdelay=1` | 1 s | `bootdelay=0` for the Linux variant |
| `db` done → SPL banner (boot ROM handling the 472 payload, scales with its size) | ~3.7 s for 9.3 MB | minimal kernel (below) |
| Kernel built from Armbian's config (modules dropped): 15.3 MB `Image` | payload 9.3 MB | `allnoconfig` + fragment: 7.3 MB `Image`, 3.6 MB FIT, payload 5.7 MB: −3 s |
| PCIe link training of both controllers, sequential | ~1.3 s | `driver_async_probe=rockchip-dw-pcie` tested: no gain |
| zstd decompression in U-Boot ~10× too slow (`-mstrict-align`, see below) | 1.6–2.0 s for 15 MB | patch `uboot-ums/patches/0001-*` (now `rk1-mass-storage-gadget64.build.sh.d/u-boot.patches/`): < 0.2 s |

Remaining `db` → disk (~9.9 s, minimal kernel): boot ROM → SPL ~2.5 s,
SPL → U-Boot ~1.6 s (TF-A + U-Boot init), U-Boot FIT checks + zstd ~0.5 s,
kernel → gadget bound ~3.8 s, USB enumeration on the BMC ~1–2 s.

#### Linux ramboot vs. U-Boot ums, node 3 (minimal kernel + zstd)

Same session, two boots each, alternating; node 3 has eMMC, NVMe and a SATA
HDD on the PCIe AHCI controller:

| Loader | power-on → Maskrom | `db` | `db` → disk on BMC | **power-on → storage visible** | exported |
|---|---|---|---|---|---|
| U-Boot ums eMMC | 0.83 s | 1.60 s | 5.49 / 5.51 s | **7.92 / 7.94 s** | eMMC only, read-write, 17 MB/s |
| U-Boot ums NVMe | 0.82 / 1.04 s | 1.60 s | 5.26 s | **7.68 / 7.90 s** | NVMe only, read-write |
| Linux ramboot | 0.83 / 0.84 s | 2.44 / 2.46 s | 10.31 / 10.13 s | **13.59 / 13.42 s** | eMMC + NVMe + SATA, read-only, 37 MB/s each |

Linux needs ~5.6 s more than U-Boot, but exports all disks at once, read-only,
and reads the eMMC twice as fast. The minimal kernel's SATA support works
(`sdc` = HDD, 36.3 MB/s). The U-Boot ums loaders still have `bootdelay=1`
(~1 s could be saved there, too).

#### Read-write test, NVMe on node 1

Written from the BMC directly to the block device (offset ~1500 GiB, raw block
I/O, **destroys data** at that location), `dd` `oflag=direct conv=fsync` from
`/dev/zero`, integrity check with an 8/32 MiB 0xFF pattern (written, read back,
md5 compared):

| NVMe, node 1 | U-Boot ums | Linux ramboot (LUN switched to `ro=0`) |
|---|---|---|
| write 1 GiB, bs=1M | **37.4 MB/s** | 34.0 MB/s |
| write 512 MiB, bs=64k | **32.7 MB/s** | 30.7 MB/s |
| read 1 GiB, bs=1M | 37.9 MB/s | **38.4 MB/s** |
| integrity check | OK | OK |

The Linux gadget writes ~10% slower (buffered writes through the page cache on
the A55 cores without cpufreq). For the Linux test the LUN was switched to
read-write at runtime via the serial shell (setting `ums.ro=0` by interrupting
U-Boot via serial is timing-sensitive and failed once):

```sh
G=/sys/kernel/config/usb_gadget/rk1ums; F=$G/functions/mass_storage.0
echo > $G/UDC; echo > $F/lun.0/file; echo > $F/lun.1/file
echo 0 > $F/lun.0/ro; echo /dev/nvme0n1 > $F/lun.0/file
ls /sys/class/udc > $G/UDC
```

#### Break-even point: U-Boot ums vs. Linux ramboot

Time for an image of size *S* = boot time + *S* / throughput. With the measured
boot times (node 3, same session: U-Boot ≈ 7.8 s, Linux ≈ 13.5 s, Δ ≈ 5.7 s):

*S*<sub>break-even</sub> = Δ<sub>boot</sub> / (1/*v*<sub>U-Boot</sub> − 1/*v*<sub>Linux</sub>)

| Use case | U-Boot | Linux | **Break-even image size** | 1 GB image (U-Boot / Linux) | 8 GB image (U-Boot / Linux) |
|---|---|---|---|---|---|
| **eMMC read** (backup an eMMC image) | 17.0 MB/s | 37.7 MB/s | **≈ 180 MB**: above that Linux is faster | 67 s / 40 s | 478 s / 226 s |
| eMMC write (flash an eMMC image) | not measured | not measured | – (expected similar to read, to be measured) | – | – |
| NVMe read | 37.9 MB/s | 38.4 MB/s | **≈ 16 GB** (practically: U-Boot is faster for OS images) | 34 s / 40 s | 219 s / 222 s |
| **NVMe write** (flash an NVMe image) | 37.4 MB/s | 34.0 MB/s | **none**: U-Boot is always faster, the gap grows with size | 35 s / 43 s | 222 s / 249 s |

Summary: for **eMMC** use the Linux ramboot as soon as the image is larger than
~180 MB (i.e. for every OS image); for **NVMe** the U-Boot ums loader is faster
(by ~6 s for reads, by 6 s + 9% for writes). The Linux ramboot remains the
choice when several disks, SATA or a read-only export are needed.

#### Kernel compression in the FIT: gzip, zstd, LZMA

Same kernel per row, U-Boot v2026.10 on the RK3588's A55 (`maxcpus=4`),
decompression time from the timestamped serial log:

| Kernel / compression | FIT size | U-Boot decompression | Total power-on → disks |
|---|---|---|---|
| Armbian-based 15.3 MB `Image`, gzip -9 | 7.19 MB | 0.25 s | 15.95 s |
| same, zstd -19, U-Boot default (`ZSTD_LIB_MINIFY`, `-Os`, `-mstrict-align`) | 6.32 MB | 2.0 s | 17.5 s |
| same, zstd -19, no minify | 6.32 MB | 1.63 s | 16.6 s |
| same, zstd -19 `wlog=17` / `wlog=20` (smaller window) | 6.59 / 6.42 MB | 1.72 / 1.67 s | 17.2 / 16.9 s |
| same, zstd -19 `wlog=17`, `lib/zstd` with `-O2` | 6.59 MB | 1.57 s | 17.4 s |
| same, zstd -19 `wlog=17`, `-O2` **and without `-mstrict-align`** | 6.59 MB | **0.19 s** | 16.25 s |
| same, LZMA -9e | 5.63 MB | 1.82 s | 16.5 s |
| **minimal 7.3 MB `Image`, zstd -19 `wlog=17` (default)** | **3.61 MB** | **< 0.1 s** (below log resolution) | **13.16 s** (2 runs) |
| minimal 7.3 MB `Image`, LZMA -9e | 3.20 MB | 0.72 s | 13.49 s (2 runs) |

* zstd in U-Boot is only fast with the patch
  `images/turingpi2-alpine.Dockerfile.d/rk1-mass-storage-gadget64.build.sh.d/u-boot.patches/0001-lib-zstd-build-with-O2.patch`:
  U-Boot builds arm64 with `-mstrict-align` (early code runs with MMU off), which
  turns zstd's 8/16 byte (unaligned) loads and copies into byte loops and calls
  of the generic C `memcpy`. The patch drops `-mstrict-align` (via
  `ccflags-remove-y`) and uses `-O2` for `lib/zstd` only; decompression runs in
  `bootm` with MMU and caches on. gzip (byte oriented) is not affected.
* The zstd window size makes no difference for speed, `wlog=17` costs 5% size
  vs. the default 8 MB window and keeps the decoder's working set small.
* LZMA compresses 11% better (−0.41 MB → `db` −0.1 s), but decompresses ~0.7 s
  slower: **zstd wins by ~0.33 s**. U-Boot has GZIP, LZMA and ZSTD enabled
  (LZ4 and `unlz4` disabled), so the kernel compression can be switched without
  rebuilding U-Boot (PoC; now: `make TURINGPI2_RK1_MSG64_COMP=lzma output/turingpi2-alpine.RK1.mass-storage-gadget64.bin`).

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

* **BMC side**: the node's USB routed to the BMC, USB device mode and the
  Maskrom/boot pin set: `bmcli node msd N` does that (as `tpi usb flash -n N
  --bmc` did in the PoC). On v2.4 the node is enumerated by the BMC's **EHCI
  host (`4200000.usb`)**, not by the T113 MUSB OTG port; the MUSB role and the
  BMC's own `g1` ACM gadget stay as they are. BMC kernel needs `USB_STORAGE`,
  `BLK_DEV_SD`, EHCI (in `images/turingpi2-buildroot.Workspace.d/linux_defconfig`),
  plus `rkdeveloptool` in the image.
* **Node side**: RK1 USB0 (`usb@fc000000`, dwc3) must be in **device/peripheral**
  role.
  * the RK1 storage gadget: its DTB sets `dr_mode = "peripheral"` (Part 3),
  * Armbian **vendor** kernel 6.1: DT has `dr_mode = "host"` → needs the
    overlay `rk3588-dwc3-peripheral` (Part 2),
  * Armbian **current** / mainline: DT has `dr_mode = "otg"`, dwc3 already
    reports `device` mode in `/sys/kernel/debug/usb/fc000000.usb/mode`,
  * U-Boot (mainline v2026.10): works out of the box with
    `turing-rk1-rk3588_defconfig`.

## Part 1: U-Boot ums loader (PoC, removed)

Mainline U-Boot v2026.10 (`turing-rk1-rk3588_defconfig` plus
`CONFIG_ROCKCHIP_MASKROM_IMAGE=y`, `CONFIG_CMD_USB_MASS_STORAGE=y`, a
`bootcmd` of `ums 0 mmc 0` resp. `pci enum; nvme scan; ums 0 nvme 0`), rkbin's
DDR init and TF-A, packed with `rkboot_pack.py` into a loader for
`rkdeveloptool db`. One device per boot, read-write only (protect on the BMC
with `blockdev --setro`), eMMC at 17 MB/s (U-Boot's `ums` is not pipelined,
HS200 with SDMA), NVMe at 37 MB/s, ~7.5 s power-on to disk (see Results).

Not built any more: the Linux gadget exports all disks at once and reads the
eMMC twice as fast; above ~180 MB (every OS image) it is faster for eMMC
(Break-even). Its build (`uboot-ums/build.sh eMMC|NVMe`, `bmc-ums-run.sh`)
is in git history up to commit 2303059. Why an own packer
(`rkboot_pack.py`, kept for Part 3): `rkdeveloptool pack` on the BMC always
RC4-encrypts the payload (the RK3588 boot ROM expects plain data, rkbin uses
`RC4_OFF=true`), does not know the `[FLAG]` section and has an off-by-one
when parsing `LOADER1=`/`LOADER2=`; `rkdeveloptool db` itself checks tag and
CRC.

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

In the PoC with `bmcd` (`tpi` talks to it on port 8443):

```sh
export TPI_PORT=8443
tpi usb device -n 1 --bmc
```

The current BMC image has no `bmcd`, and bmcli routes the USB only as part of
`node msd` (which power cycles the node into Maskrom); a running node can be
routed by hand with the mux lines of `bmcli node msd` (see
`images/turingpi2-alpine.Dockerfile.d/bmcli/lib/bmcli/board.lua`, `usb`).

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

## Part 3: RK1 storage gadget (minimal Linux, Maskrom, RAM only)

Boots a minimal Linux from RAM that exports **all** whole disks of the node
(eMMC, NVMe, SATA if present) as LUNs of one USB mass storage gadget,
read-write. Nothing is written to the node for booting. The interface is the
one of the CM4 storage gadget
(`images/turingpi2-alpine.Dockerfile.d/cm4-mass-storage-gadget64.build.sh`),
so bmcli treats both alike:

| | RK1 storage gadget |
|---|---|
| USB id | `1d6b:0104` (CM4 gadget: `0a5c:0104`) |
| strings | manufacturer `Turing Machines`, product `RK1 storage gadget`, serial = the RK1's serial number (DT `serial-number`, set by U-Boot from the OTP) |
| configuration string | `ACM+MSD;soc=rk3588;mem=<MemTotal kB>;model=<DT model>` (bmcli node inventory: type, chip, RAM, model) |
| LUNs | one `mass_storage.usbN` function per whole disk, SCSI inquiry string = the device name on the node (`mmcblk0`, `nvme0n1`, `sda`) |
| console | ACM (`ttyGS0`, the BMC's `/dev/ttyACM0`) and the RK1 UART (BMC `/dev/ttyS1` for node 1, 115200): busybox shells with autologin |

### Build – where: build host, repository root

```sh
make output/turingpi2-alpine.RK1.mass-storage-gadget64.bin
# kernel compression in the FIT (default zstd):
make TURINGPI2_RK1_MSG64_COMP=lzma output/turingpi2-alpine.RK1.mass-storage-gadget64.bin
```

One script, `images/turingpi2-alpine.Dockerfile.d/rk1-mass-storage-gadget64.build.sh`,
its files in `rk1-mass-storage-gadget64.build.sh.d/` (`init`, `inittab`,
`profile`, `autologin`, `kernel.config`, `rkboot_pack.py`, `u-boot.patches/`).
It runs in `img-mangler` (Debian, amd64: cross compiles with
`gcc-aarch64-linux-gnu`) with the `turingpi2-buildroot` volume at
`/workspace`; sources and builds are cached in `/workspace/rk1-msg64`.
Environment overrides: `KERNEL_VERSION`/`KERNEL_SHA256`, `KSRC_ARMBIAN`,
`KERNEL_COMP`, `KERNEL_ZSTD_ARGS` (default `-19 --zstd=wlog=17`),
`UBOOT_TAG`, `UBOOT_REPO`, `RKBIN_REPO`, `RKBIN_DDR`, `RKBIN_BL31`, `BOOTARGS`.

**Kernel**: kernel.org 6.18.66 (tarball sha256 checked), or Armbian's patched
"current" sources if an Armbian RK1 build left them in
`input/armbian/cache/sources/linux-kernel-worktree/*__rockchip64__arm64` (the
PoC used those). `make KCONFIG_ALLCONFIG=kernel.config allnoconfig`:
everything not in the fragment stays off, the build warns about fragment
lines that did not make it (missing dependencies). The fragment follows the
drivers that were actually bound on a running gadget kernel: core (SMP, ELF +
script binfmt, PM/genpd, PSCI), initramfs/devtmpfs/configfs, 8250-dw console,
RK3588 clocks + SCMI clocks/resets + SRAM, pinctrl/GPIO, power domains,
I2C/SPI, PMIC (RK806 SPI, RK8602 via fan53555), regulators, PL330 DMA, GICv3
ITS, SMMUv3 (PCIe), USB2/USBDP (needs `EXTCON`/`TYPEC`)/combo/PCIe3 PHYs, eMMC
(`sdhci-of-dwcmshc`), PCIe (`pcie-dw-rockchip`) + NVMe, SATA via the PCIe AHCI
controller (`SATA_AHCI`) + `sd`, dwc3 gadget + configfs mass storage and ACM.
Explicitly off: modules, networking, USB host, cpufreq/cpuidle, watchdog,
Rockchip IOMMU (video/NPU), PCIe port services, jitterentropy (2.8 s boot
cost); `VT`/`INPUT` stay on, only switchable with `CONFIG_EXPERT`. Result:
`Image` 7.3 MB (2.4 MB zstd).

**DTB**: `rk3588-turing-rk1.dtb` of the same build with
`/usb@fc000000 dr_mode = "peripheral"` (`usb-role-switch` removed). Console as
given by the DT (`stdout-path = serial9:115200n8`).

**initramfs** (~0.9 MB zstd): static arm64 busybox (Debian `busybox-static`,
via multiarch) and `/init`:

* mounts proc/sys/devtmpfs/configfs,
* waits for the disks (requested ones, or `auto`: list unchanged for
  `ums.settle` seconds, at most `ums.wait`),
* creates the gadget (above), one function per disk, plus ACM, binds the UDC,
* puts the console's tty (`/sys/class/tty/console/active`) into
  `/etc/inittab` and execs busybox init: gettys with autologin on the console
  and on `ttyGS0`.

Kernel command line (U-Boot `CONFIG_BOOTARGS`, `BOOTARGS`), default
`earlycon quiet maxcpus=4 ums.devices=auto ums.ro=0 ums.settle=1`; `/init`
understands:

| Option | Default | Meaning |
|---|---|---|
| `ums.devices=auto\|dev[,dev...]` | `auto` | export all whole disks, or e.g. `mmcblk0,nvme0n1` |
| `ums.ro=1\|0` | `0` | export read-only (the PoC used `1`) |
| `ums.wait=<s>` | `15` | max. wait for devices |
| `ums.settle=<s>` | `2` (`1` in `BOOTARGS`) | `auto`: disk list unchanged that long |

**U-Boot and memory layout**: mainline U-Boot v2026.10,
`turing-rk1-rk3588_defconfig` plus a fragment (Maskrom image, `bootcmd` =
`bootm 0x00200000`, `bootdelay=0`, `BOOTARGS`, `ZSTD=y` without
`ZSTD_LIB_MINIFY`, `LZ4`/`CMD_UNLZ4` off, the addresses below); rkbin's
`rk3588_ddr_lp4_2112MHz_lp5_2400MHz_v1.24.bin` and `rk3588_bl31_v1.56.elf`.
The patch `u-boot.patches/0001-lib-zstd-build-with-O2.patch` makes zstd in
U-Boot fast (see "Kernel compression in the FIT"). The boot ROM loads `usb472`
to DRAM address 0; `usb472` is SPL + U-Boot FIT, padded to 2 MiB, followed by
the kernel FIT:

| DRAM address | Content |
|---|---|
| `0x00000000` | SPL (from usb472) |
| `0x00200000` | **kernel FIT** (appended to usb472, ≤ 46 MiB) |
| `0x03000000` | U-Boot FIT, moved here by SPL (`CONFIG_SPL_LOAD_FIT_ADDRESS`) |
| `0x03400000` | U-Boot proper (`CONFIG_TEXT_BASE`) |
| `0x04000000` | kernel load address (zstd decompressed by `bootm`) |
| `0x12000000` / `0x12180000` | DTB / initramfs load addresses |

SPL's ramboot loader `memmove`s only its own U-Boot FIT (size from binman
symbols) to `0x03000000`, so the appended kernel FIT stays untouched.
`rkboot_pack.py` packs `usb471.bin` (DDR init) and `usb472.bin` into the
loader (11.4 MB file, 5.7 MB transferred: the unused `FlashData`/`FlashBoot`
entries double the file).

### Design decisions (12/2026)

* `maxcpus=4`, the A55 cores only, no pinning of PID 1, its children,
  kernel threads or IRQs to the A76 cores: without cpufreq the A76 cores stay
  at 24 MHz (neither U-Boot nor TF-A raise the big cluster PLLs), ~40× slower
  than the A55s (~1 GHz); all 8 cores online took 10.9 s from kernel to
  gadget, `maxcpus=4` 4.3 s. Pinning from `/init` would come too late: the
  boot time is initcalls and deferred probes before `/init`, the data path is
  the `f_mass_storage` kernel thread, the block layer and IRQs. Fast A76s need
  SCMI cpufreq and the big core regulators (late probes, bigger kernel) for a
  transfer that USB 2.0 caps at ~37 MB/s, which the A55s reach.
* No `mitigations=off`: the I/O runs in the kernel, the A55s are not affected
  by Spectre v2; nothing to gain (same for the CM4 gadget and the BMC).
* Read-write by default, as the CM4 gadget: the BMC writes images. Protect a
  disk on the BMC with `blockdev --setro` if needed.

### Run – where: BMC

```sh
bmcli node msd 1            # node 1 off, Maskrom, rkdeveloptool db, waits for its disks
bmcli node msd              # = node status: USB routing, the gadget's strings, its disks
ls -l /dev/node1/           # mmcblk0 -> ../sda, mmcblk0p1 -> ../sda1, ... (mdev hook)
bmcli node inventory refresh 1  # boots it, reads type, chip, RAM, serial, disks, off again
bmcli node msd stop 1       # node off, boot pin released
```

bmcli takes `RK1.storage-gadget.usbboot.bin` in `/mmc/TP2`, else in
`/opt/bmcli/lib`, if it exists (`BMCLI_RK1_GADGET`, empty: the usbplug loader with the `rockusb`
driver, eMMC only, no RAM/serial). Manual equivalent: node off, USB routed to
the BMC with the boot pin set, node on, then
`rkdeveloptool db turingpi2-alpine.RK1.mass-storage-gadget64.bin`.

Which `/dev/sdX` is which RK1 device: bmcli's mdev hook links each disk as
the node names it, `/dev/nodeN/<name>` (from the inquiry string; `p` before
the partition number after a digit), `bmcli node msd` lists them. Without
bmcli: `cat /sys/block/sdX/device/vendor /sys/block/sdX/device/model` (the
name is split over vendor (8 chars) and model). `/dev/disk/by-id/` does not
exist on the BMC image (no udev); the `sdX` letters can change between boots.

### Measured with bmcli (12/2026, node 1, eMMC only)

| Phase | Time |
|---|---|
| bmcli: routing, power on (node was off; 0.5 s settle if msd switches it off) | ~0.2 s |
| power on → Maskrom device visible (boot pin held until then) | ~0.8 s |
| `rkdeveloptool db` (5.7 MB transferred) | 2.45 s |
| `db` → disk on the BMC (usb-storage `delay_use` 0 while msd starts) | ~10 s |
| mdev links (`/dev/node1/...`), bmcli waits for them | ~0.5 s |
| **`bmcli node msd 1`**, node off / on | **14.9–16.7 s / 15.5–16.7 s** (bmcd's waits: 20.2 s) |
| `bmcli node inventory refresh 1` (boot, read, off) | 22 s (before the shorter waits) |
| read, `dd bs=1M iflag=direct` | 37.2 MB/s |

bmcd's fixed waits, and what bmcli does instead (12/2026):

| bmcd | bmcli |
|---|---|
| 2 s off before the USB boot, always | 0.5 s, only if msd switches the node off (measured on v2.4: 0 ms is too short for RK1 and CM4, the cold boot does not read the boot pin; 250 ms works) |
| boot pin held 1 s after power on | held until the USB boot device is there |
| 1.5 s: disk list unchanged | a storage gadget has one mass storage interface per disk: wait for that many (the loaders: one disk); the settle only if the count is unknown |
| usb-storage `delay_use` 1 s before it scans | 0 while msd starts, then restored |
| mdev hook: `bmcli node` per disk/partition event (0.5 s each, in parallel) | the node from `/run/bmcli/msd`, written by msd; bmcli waits for the whole disk links |

CM4 (node 3, gadget, eMMC + SATA): 19.1–22.3 s, from off and from on alike.
The spread of ±1 s is on the node side (BMC idle; kernel log: Maskrom →
SPL ~4.9 s for DDR init and transfer, kernel → gadget bound 5.3 s, the
gadget sometimes connects twice), not in bmcli's waits.

Power-on to disk 15.8 s vs. 13.4 s in the PoC: node 1 has no NVMe at the
moment (its installed Armbian sees none either), the PCIe 3 link training
times out after ~1 s ("Device not found").

### Boot time analysis – where: BMC

Mapping node → BMC tty: node1 `/dev/ttyS1` … node4 `/dev/ttyS4` (on boards
where `ttyS3` is not a node UART: `ttyS2, ttyS1, ttyS4, ttyS5`). Close
interactive users of the tty (e.g. `picocom`) first.

Timestamped capture, line by line (no pipe buffering in between, otherwise the
timestamps are those of buffer flushes):

```sh
cat > /tmp/capture.sh << "EOF"
stty -F /dev/ttyS1 115200 raw -echo -echoe -echok
while IFS= read -r l; do echo "[$(cut -d" " -f1 /proc/uptime)] $l"; done < /dev/ttyS1
EOF
sh /tmp/capture.sh > /tmp/console.log 2>&1 < /dev/null & echo $! > /tmp/capture.pid
bmcli -t node msd 1
kill $(cat /tmp/capture.pid)
```

Phases on the BMC side: `dmesg` (`new high-speed USB device` = Maskrom, then
the gadget; `Attached SCSI disk`). Different kernel command lines without
rebuilding: stop U-Boot via the serial line (`bootdelay=0` still checks for a
key once) by sending spaces to `/dev/ttyS1` right after `rkdeveloptool db`,
then `printf 'setenv bootargs "... initcall_debug"\rboot\r' > /dev/ttyS1`.
`initcall_debug` messages are `KERN_DEBUG`, read them afterwards from the
gadget's shell on the serial console:
`dmesg | grep -o "initcall .* after [0-9]* usecs" | sort -k6 -n -r | head`.

Notes from the PoC: run long jobs on the BMC detached (`nohup ... &`), SSH
sessions to the BMC were dropped several times; don't `pkill -f` a pattern
that also matches your own SSH command line; keep the BMC's `/tmp` (tmpfs) small.

## Next steps / later extensions

* **SATA/AHCI**: TuringPi2 node 3 has its two SATA ports on a **PCIe AHCI
  controller** (`0001:31:00.0` behind `pcie@fe180000` / `pcie2x1l1`, 2 ports,
  "SSS" staggered spin-up); the gadget exports disks there (generic PCI
  `ahci`, tested in the PoC). Node 1 has the same PCIe device, without disk.
  The RK3588's own SATA controllers (`sata0..2`, `ahci-dwc`) are not used by
  the TuringPi2 and stay disabled.
* Boot time: skip the PCIe 3 link training when no NVMe is wanted (~1 s);
  less padding before the kernel FIT (usb472 is padded to 2 MiB, SPL + U-Boot
  FIT use ~1.5 MB); SPL → U-Boot ~1.6 s (TF-A/U-Boot init, not analysed);
  kernel → gadget ~3.8 s (deferred probes, `-517` of the power domain
  supplies); `CONFIG_EXPERT` to also drop `VT`/`INPUT`. (bmcli's own waits:
  done 12/2026, see "Measured with bmcli".)
* Write throughput of the eMMC through the gadget is not measured yet (NVMe:
  34 MB/s in the PoC).
* `rkboot_pack.py`: drop the unused `FlashData`/`FlashBoot` loader entries, they
  double the loader file size (not the transfer size).
* Export of the disks on the BMC's own USB gadget to a PC (as `tpi advanced
  msd`): an idea, with a loopback test plan, in
  `docs/TuringPi2-Alpine/bmcli/CLAUDE.md` ("Ideas"); needs USB host and
  `usb-storage` in the gadget kernel for that test.
* Verify on TuringPi2 v2.5 (USB hub architecture instead of the v2.4 mux;
  bmcli msd is v2.4 only).
