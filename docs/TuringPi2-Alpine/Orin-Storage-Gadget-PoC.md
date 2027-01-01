# PoC: `bmcli node msd` for a Jetson Orin NX (RCM boot of a storage gadget)

Status 12/2026: **in bmcli** (driver `tegrarcm`, type `ORIN`, see
"bmcli: the tegrarcm driver" below); this page keeps how it was found. A Jetson Orin NX 16GB
(p3767-0000, Super config) in a Turing Pi 2 v2.5 slot was booted by the BMC
over the module's USB recovery mode (RCM) into a small Linux that exports
its NVMe as USB mass storage. On the BMC the disk showed up as a node disk
(`/dev/node1/nvme0n1` + partitions, linked by the existing mdev hook;
`bmcli node msd status` listed it), reading at 37 MB/s, the same as the
CM4 and RK1 storage gadgets.

The idea is the CM4/CM5 code path: the module waits in its boot ROM for a
loader, the BMC sends a kernel and initramfs, the initramfs exports the
module's disks over USB.

## The chain

1. `bmcli node msd start N` (unchanged) sets the boot pin and powers the
   node on: the Orin comes up in RCM as `0955:7323 NVIDIA Corp. APX`
   (Orin NX 16GB; according to NVIDIA's docs the NX 8GB is `7423`, the Nano
   8GB `7523`, the Nano 4GB `7623`). (Before the tegrarcm driver bmcli
   gave up after 15 s and left the node on in RCM.)
2. `l4tboot` (`images/turingpi2-alpine.Dockerfile.d/l4tboot/`, in the image
   as `/usr/local/bin/l4tboot`) sends the RCM images from the BMC, natively
   and streaming: a few hundred KB of memory whatever the blob size. One
   call for both stages:

   ```sh
   l4tboot -v [-p PORT] -C <blob dir> \
     --download bct_br br_bct_BR.bct \
     --download mb1 mb1_t234_prod_aligned_sigheader.bin.encrypt \
     --download psc_bl1 psc_bl1_t234_prod_aligned_sigheader.bin.encrypt \
     --download bct_mb1 mb1_bct_MB1_sigheader.bct.encrypt \
     --download bct_mem mem_rcm_sigheader.bct.encrypt \
     --download blob blob.bin
   ```

   Without `--download` it takes those of `<blob dir>/rcmbootcmd.txt`
   (tegraflash's rcmboot output). The 79 MB blob goes over in 4.6 s
   (19 MB/s, the BMC's SD card), the RSS stays at ~0.6 MB, no swap.

   It replaces NVIDIA's `tegrarcm_v2` (Linux_for_Tegra/bootloader, i386,
   statically linked), which the PoC first ran under `qemu-i386` (Debian's
   static `qemu-user` armhf; Alpine has none for armv7) in two calls
   (`--new_session --uid` with the first four images, `--pollbl` with the
   other two, from a writable cwd for its `rcm_state`). It reads each image
   whole into RAM: the 88 MB blob got OOM-killed, the 79 MB one needed swap.

   The protocol (from `tegrarcm_v2`, L4T r38; not stripped, with debug
   info; the BMC kernel has no usbmon for a capture):
   - the chip UID is the device's serial string (descriptor 3), its bytes
     reversed (`BR_CID`);
   - boot ROM: `bct_br`, `mb1`, `psc_bl1`, `bct_mb1`, in this order, each
     as plain bulk OUT transfers: no header, no answer, no zero length
     packet (`tegrarcm_v2` sends 16 KB transfers, `l4tboot` 64 KB);
     `mb1`, `psc_bl1` and `bct_mb1` start with `NVDA` (signed header);
   - MB1 (`--pollbl`): one bulk IN, 68 bytes: version string (64 bytes),
     `last_boot_error` (u32), eg. `1.0.1.17-t234-54845784-9b0d5809`, 0;
   - MB1: `bct_mem`, `blob`, the same way; the device stays the same
     (no re-enumeration between the stages).

   The boot ROM loads MB1 (`Boot_device: RCM`, SDRAM init, 16 GB), MB1 takes
   `blob.bin`: MB2, BPMP, OP-TEE, UEFI and the kernel `boot.img`. UEFI's
   L4TLauncher boots it (`L4TLauncher: Attempting RCM Boot`).
3. The kernel (stock L4T 6.8.12-tegra) runs the initramfs: the RK1 storage
   gadget's `/init` unchanged (`rk1-mass-storage-gadget64.build.sh.d/init`,
   it loads `/lib/modules/order`), with these L4T modules (and their
   dependencies): `tegra-xudc`, `libcomposite`, `usb_f_mass_storage`,
   `u_serial`, `usb_f_acm`, `nvme-core`, `nvme`, `pcie-tegra194`,
   `phy-tegra194-p2u` (`phy-tegra-xusb` is built in). Static busybox,
   1.2 MB gzip'd. NVMe is there ~7 s after the kernel starts, the gadget
   binds to `3550000.usb` at ~9 s.
4. **The USB role has to be set**: the xudc only connects (pull-up) once the
   port's role switch reports device mode, nothing on the Turing Pi carrier
   does that (the devkit DT has a Type-C controller, fusb301, for it).
   `echo device > /sys/class/usb_role/usb2-0-role-switch/role` made the
   gadget appear on the BMC at once. The PoC ran with a DT patched as for
   the RK1 (usb2-0 `mode = "peripheral"`, `usb-role-switch` deleted); the
   role switch existed anyway, so the stock DT plus the `echo` is probably
   enough (not tried).

## Making the gadget dirs (build host, no device needed)

`make input/turingpi2-alpine.ORIN.storage-gadget.tar`
(`images/turingpi2-alpine.Dockerfile.d/orin-storage-gadget.build.sh`, in
img-mangler, the BSP `TURINGPI2_ORIN_BSP` (default
`input/NVidia-Tegra-Jetson-Linux-39.2.1.BSP.tar.bz2`) unpacked once into the
turingpi2-buildroot volume; NVIDIA's i386 tools through qemu-i386 binfmt on
arm64 hosts; ~10 min). The module is not fused (no secure boot), so the
images carry no per-device data: one set per variant. A fused module would
need its keys.

1. BSP patches: no CVB EEPROM (`cvb_eeprom_read_size = <0x0>`, as
   `images/l4t-jetpack7.2.1.Dockerfile.d/010_l4t_unpack.sh`), no DSA host
   key in flash.sh's recovery ramdisk (current OpenSSH has none).
2. initramfs: static busybox (Debian, arm64), the RK1 gadget's `/init`
   (`soc=` from `nvidia,tegra*`, sets the USB role switch to `device`),
   the L4T modules (`kernel_supplements.tbz2`); `boot.img` with the BSP's
   uncompressed `Image` (mkbootimg, `console=ttyTCU0,115200 ums.wait=20`),
   in the output `storage-gadget.common/kernel.bootimg` (an Android boot
   image, not an initrd; `.img` is what bmcli lists as a disk image).
3. Per variant: `USER=root BOARDID=3767 BOARDSKU=<sku> FAB=301 BOARDREV=G.1
   RAMCODE=1 ./flash.sh --no-flash --rcm-boot -r jetson-orin-nano-devkit-super
   internal` (values from `docs/L4T/braindump.md`), `l4tboot --split` of
   its `blob.bin`; kernel and kernel DTB replaced by ours (the variant's DTB,
   usb2-0 `mode = "peripheral"`, no `usb-role-switch`). No second tegraflash
   run: both are unsigned.
4. What all variants share goes to `ORIN/storage-gadget.common/`, the rest
   to `ORIN/storage-gadget.<variant>.usbboot/` with a `blob.list` and an
   `rcmbootcmd.txt` (`l4tboot -C <dir>`); 129 MB, 61 MB shared + 16 MB per
   variant. On the BMC: `tar -xf ... -C /mmc`; part of the mmc-data seed
   (`output/turingpi2-alpine.mmc-data.seed.tar.zst`), not copied to NAND.

Tested from these dirs on the NX 16GB: 16 GB SDRAM, NVMe at 5.6 s, the
disk on the BMC ~20 s after `l4tboot` without any manual step, 37.7 MB/s.
Once (of ~10 boots) the NVMe timed out in the gadget (`I/O tag ... QID 0
timeout`, probe failed after 60 s): the gadget binds with no disk ("E: no
devices exported"); bmcli should treat that as a failed load.

## Module variants: USB ids, what differs, blob lists

The RCM USB id tells the module (NVIDIA's `nvautoflash.sh`; low byte =
chip, 0x23 = Tegra234; all four fit the Turing Pi 2, same protocol):

| USB id | module | p3767 SKU | bmcli variant |
|---|---|---|---|
| `0955:7323` | Orin NX 16GB | 0000, 0002 | `NX16` (tested) |
| `0955:7423` | Orin NX 8GB | 0001 | `NX8` |
| `0955:7523` | Orin Nano 8GB | 0003, 0005 | `NANO8` |
| `0955:7623` | Orin Nano 4GB | 0004 | `NANO4` |

Older Jetsons in the same slot (Nano `7f21`, TX2 NX `7c18`, Xavier NX
`7e19`: T210/T186/T194) are not covered by JetPack 7 nor `l4tboot`. The
board EEPROM (BOARDID/SKU) is not readable in RCM; the gadget reports the
model once it runs.

The stock RCM blobs of all five SKUs (flash.sh, BOARDSKU=0000 ... 0005),
compared entry by entry:

| part | signed | size | per SKU |
|---|---|---|---|
| `kernel` (boot.img: kernel + initramfs) | no | 53-63 MB | same |
| 13 firmware entries (MB2, OP-TEE, PSC, SPE, NVDEC, PVA, RCE, APE, ...) | yes | ~8 MB | same |
| stage 1: `bct_br`, `mb1`, `psc_bl1`, `bct_mb1` | yes | 0.4 MB | same |
| `kernel_dtb` | no | 0.2 MB | differs |
| `bpmp_fw_dtb` (clocks, rails, thermal) | yes | 0.4 MB | differs (0003 = 0005) |
| `bootloader` (UEFI with its DTB) | yes | 3.3 MB | differs |
| `dce_fw` (display firmware, the kernel DTB appended) | yes | 12.4 MB | differs |
| `bct_mem` (RAM, not in the blob) | yes | 67 KB | 0000 / 0001, 0003, 0005 / 0004 |

So one kernel and initramfs for all, ~16 MB per variant. `l4tboot` takes a
**blob list** in place of `blob.bin` ("TYPE FILE" lines, relative to the
list) and builds the header while it sends; `l4tboot --split blob.bin DIR`
makes the parts and the list from a blob, `-o FILE` writes the assembled
blob (byte for byte the original, but the random field and its SHA-512).
The parts have to go out as one stream of full USB packets (`l4tboot`
buffers): a short packet at the end of a part (eg. after the 0x450 byte
header) ends the transfer for MB1, the next write times out.

**Firmware cannot be left out**: MB2 loads every firmware and stops at the
first one missing (tested on the NX 16GB): NVDEC (`RCM_BLOB: image 7 not
found`), RCE (`bin_type 35`), DCE (`bin_type 31`), PVA (`bin_type 59`).
APE, XUSB, TSEC, EKS were not tried on their own (< 1 MB together).

**A failed RCM boot falls back to a normal boot**: MB2 errors reset the
module, it boots from its QSPI flash and starts the OS on the NVMe (it
mounts the disk the BMC wants to export). bmcli has to power the node off
when the load or the gadget fails.

## Blockers for bmcli

- ~~Memory~~: solved by `l4tboot` (streams). Still: blob size is load
  time on the BMC's SD card (~19 MB/s) and space on `/mmc`; without
  `boot.img` the blob is ~25 MB (firmware; `display-t234-dce` alone is
  12 MB).
- **The kernel has to be an EFI PE image**: L4TLauncher starts the kernel as
  an EFI application, `Image.gz` fails with `Failed to boot image:
  Unsupported`. The stock uncompressed `Image` (53 MB) works; a slim
  kernel of our own (like the RK1 gadget's `kernel.config`: xudc, padctl,
  PCIe, NVMe, configfs gadget, built in; `CONFIG_EFI_ZBOOT` for a compressed
  PE image) would make the blob small, no longer a must.
- **Redistribution**: the firmware in the blob is NVIDIA's (L4T license).
  Check before the image or the mmc seed carries it; otherwise build the
  blob dir on the user's side (`make` target with the BSP from `input/`).
  `l4tboot` is our own code, it needs nothing of NVIDIA's.
- **Console**: the Orin's debug UART (`ttyTCU0`, also MB1/MB2/UEFI output)
  is what the BMC sees. If it is wired to the BMC's own console UART, the
  BMC's kernel messages go to the node (`dmesg -n 1`) and line noise when the
  module resets reaches the BMC as a serial BREAK: Magic SysRq fired once
  (`sysrq: HELP`). Disable SysRq (`/proc/sys/kernel/sysrq` 0) while doing
  that.

## bmcli: the tegrarcm driver

- `board/common.lua`: usbboot driver `tegrarcm`, boot ids `0955:7323`,
  `7423`, `7523`, `7623` (variants NX16, NX8, NANO8, NANO4); `7e19`
  (Xavier NX), `7f21` (Nano), `7c18` (TX2 NX) known but refused; disk and
  named id `1d6b:0104`, the RK1 gadget's: the drivers claiming a named id
  are told apart by `soc=` in its configuration string (`chips`:
  `TEGRA234` -> ORIN, `RK3588` -> RK1).
- The load: `timeout 60 l4tboot -C <dir>/ORIN/storage-gadget.<variant>.usbboot
  -p <port>` (the first of `/mmc`, `/opt/bmcli/lib` with its
  `rcmbootcmd.txt`; `BMCLI_ORIN_GADGET`: that dir); the disks: up to 30 s
  (the board's timeout, as the others; ~15 s after l4tboot measured).
- Every failure (no gadget dir, l4tboot fails, no disk, an unsupported
  Jetson, `node boot` of another image than the storage gadget): the node
  is switched off, the message ends in ", node switched off".
- Inventory: type ORIN, chip TEGRA234, RAM, serial, model from the
  configuration string; `mac=` stays empty (no `aliases/ethernet0` in the
  L4T DT).
- The gadget's `/init` is the RK1's (`soc=` from `nvidia,tegra234`, the
  USB role switched to `device`).
- NAND: `NAND flash` does not copy the ORIN (and CM5) files into the NAND
  overlay (`NAND_SEED_SKIP`); msd of an Orin needs the SD/MMC system.
- Tests: the mock's `orin` (RCM `0955:7323`) and `xaviernx` modules, an
  `l4tboot` simulation (`/mock/l4tboot_fail`).

## The QSPI flash

The module's QSPI (64 MiB) holds what the boot ROM starts after RCM: the
BCT, MB1, MB2, BPMP firmware, UEFI (`cpu-bootloader`), OP-TEE
(`secure-os`), each in slot A and B, the UEFI variables and version
records (`A_VER`: `R39, REVISION: 2.1, BOARDID=3767 BOARDSKU=0000`). The
L4T kernel has MTD, mtdblock and SPI-NOR built in and the kernel DTB enables
the controller (`nvidia,tegra234-qspi`, a `jedec,spi-nor` flash); only the
controller driver `spi-tegra210-quad` is a module. With it in the gadget's
initramfs the QSPI is `mtdblock0` and gets exported as a second disk, bus
`mtd` (inquiry revision): `/dev/nodeN/mtdblock0` on the BMC, 64 MiB read in
1.9 s (35 MB/s). This is NVIDIA's own way too (initrd flash: an RCM booted
Linux writes the QSPI through MTD); the flashing applet behind
`tegradevflash_v2` would be a second protocol to reverse engineer, not
needed.

Its GPT is only at the end (the BCT is at sector 0, no primary GPT), so the
BMC kernel makes no partition devices: partitions by offset from the backup
GPT (60 entries), or the whole image.

### Writing the QSPI from the BMC (tested, 01/2027)

A full rewrite of the QSPI was done by hand on the Orin NX 16GB:

1. `bmcli node msd N`, then the whole `/dev/nodeN/mtdblock0` saved on the
   BMC with `dd` (the backup, 64 MiB).
2. On the gadget's serial console (the node's UART or ACM): the MTD erased
   with mtd-utils (`/dev/mtd0`).
3. Power cycle: the Orin's console showed no boot at all any more (the boot
   ROM finds no BCT in the QSPI). RCM still works, it is in the boot ROM:
   an erased or broken QSPI can always be recovered this way.
4. `bmcli node msd N` again; the exported disk read back on the BMC as all
   `0xFF`: erased.
5. The backup written back from the BMC with `dd` to
   `/dev/nodeN/mtdblock0`, `bs=128k`: a multiple of the erase size that
   `/proc/mtd` on the module reports (4 KiB), so each write covers whole
   erase blocks and mtdblock does not read-modify-write a block per
   sector.

Writing to `mtdblock0` without erasing first works too (mtdblock erases
and rewrites each block it touches), but it is not safe against power loss:
a block erased and not yet written back is lost. Erasing first, checking
for `0xFF`, then writing, makes a failure visible; keep the backup until
the module has booted from the new contents.
