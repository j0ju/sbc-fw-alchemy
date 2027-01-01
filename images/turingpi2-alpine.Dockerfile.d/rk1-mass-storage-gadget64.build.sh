#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does:
#  * a loader for "rkdeveloptool db" that boots a Turing RK1 (RK3588) in
#    maskrom on the Turing Pi 2 into a storage gadget, in RAM only: a minimal
#    Linux that exports each block device of the RK1 (mmcblk0, nvme0n1,
#    sda, ...) as USB storage, the interface of the CM4 storage gadget
#    (cm4-mass-storage-gadget64.build.sh): USB 1d6b:0104, the device name
#    in the SCSI inquiry string, an ACM console, the configuration string
#    "ACM+MSD;soc=;mem=;model=" (bmcli node msd, node inventory)
#      - kernel: kernel.org release (KERNEL_VERSION, sha256 checked), or
#        Armbian's patched sources of the same series (6.18 of 6.18.71) if
#        an Armbian RK1 build left them in input/armbian, never another
#        series; allnoconfig + kernel.config, no modules,
#      - DTB: rk3588-turing-rk1 with USB0 (dwc3 @ fc000000) as peripheral,
#      - initramfs: static busybox (Debian busybox-static, arm64), /init
#        (rk1-mass-storage-gadget64.build.sh.d),
#      - U-Boot (mainline, turing-rk1 defconfig, rkbin DDR init and TF-A)
#        that bootm's the kernel FIT appended to its own usb472 payload,
#      - rkboot_pack.py: usb471 + usb472 into an RKBOOT loader.
#
# Memory layout: the boot ROM loads usb472 to DRAM 0; usb472 is SPL + U-Boot
# FIT, padded to KERNEL_FIT_ADDR, then the kernel FIT. SPL moves only its
# own U-Boot FIT to SPL_LOAD_FIT_ADDRESS, the kernel FIT stays where it is.
#
# Kernel command line (U-Boot CONFIG_BOOTARGS, BOOTARGS): quiet, maxcpus=4
# (the A76 cores run at 24 MHz until cpufreq, which is not built in) are boot
# time tunings; ums.* options see .d/init.
#
# Design decisions (12/2026), keep them unless measured otherwise:
#  * maxcpus=4, the A55 cores only; no pinning of PID 1, its children,
#    kernel threads or IRQs to the A76 ("performance") cores. Without cpufreq
#    the A76 cores stay at 24 MHz (neither U-Boot nor TF-A raise the big
#    cluster PLLs), ~40x slower than the A55s at ~1 GHz: all 8 cores online
#    took 10.9 s from kernel to gadget, maxcpus=4 4.3 s (PoC). Pinning from
#    /init would come too late anyway: the boot time is initcalls and
#    deferred probes before /init, the data path is the f_mass_storage
#    kernel thread, the block layer and IRQs. Making the A76s fast needs
#    SCMI cpufreq plus the big core regulators (RK8602 via I2C): late,
#    deferred probes and a bigger kernel (db time), for a transfer that is
#    capped by USB 2.0 (~37 MB/s), which the A55s already reach.
#  * no mitigations=off: the gadget does its I/O in the kernel (no syscall
#    or context switch heavy work), the A55s are not affected by Spectre v2,
#    the costly one; nothing to gain. Same for the CM4 gadget and the BMC
#    (Cortex-A7: all "Not affected" but Spectre v1, which is built in and
#    not switched by mitigations=off).
#  * the remaining boot time is boot ROM -> SPL (~2.5 s), SPL -> U-Boot
#    (~1.6 s), the PCIe link timeout without an NVMe (~1 s), USB enumeration
#    (bmcli's own waits are cut down already); tune those, not the CPUs.
#
# see docs/TuringPi2-Alpine/RK1-Storage-Gadget-PoC.md (Part 3)
#
# Runs in img-mangler (Debian, amd64: cross compiles, busybox-static via
# multiarch) with the turingpi2-buildroot volume at /workspace (sources and
# builds cached in /workspace/rk1-msg64).
#
# usage: rk1-mass-storage-gadget64.build.sh <output file>
# env:   KERNEL_COMP=zstd|lzma|gzip, KERNEL_ZSTD_ARGS, KERNEL_VERSION,
#        KERNEL_SHA256, KSRC_ARMBIAN, UBOOT_TAG, UBOOT_REPO, RKBIN_REPO,
#        RKBIN_DDR, RKBIN_BL31, BOOTARGS

#- debug
  trap 'exit $?' EXIT
  PS4='> ${0##*/}: '
  set -x

#- settings
  OUT="${1:-}"
  [ -n "$OUT" ] || { echo "E: usage: $0 <output file>" >&2; exit 1; }
  SRC="$(cd "${0%/*}" && pwd)/${0##*/}.d"
  W=/workspace/rk1-msg64

  KERNEL_VERSION="${KERNEL_VERSION:-6.18.71}"
  KERNEL_SHA256="${KERNEL_SHA256:-d11c81147c62c5e79497a5b21c53e157cc76ffca768b677f52d8433664896536}"
  KERNEL_URL="${KERNEL_URL:-https://cdn.kernel.org/pub/linux/kernel/v${KERNEL_VERSION%%.*}.x/linux-$KERNEL_VERSION.tar.xz}"
  # Armbian keeps a worktree per series (6.18__..., 7.3__...): take the one of
  # KERNEL_VERSION, the gadget stays on this LTS series
  KSRC_ARMBIAN="${KSRC_ARMBIAN:-/src/input/armbian/cache/sources/linux-kernel-worktree/${KERNEL_VERSION%.*}__rockchip64__arm64}"
  KERNEL_COMP="${KERNEL_COMP:-zstd}"
  KERNEL_ZSTD_ARGS="${KERNEL_ZSTD_ARGS:--19 --zstd=wlog=17}"

  UBOOT_TAG="${UBOOT_TAG:-v2026.10}"
  UBOOT_REPO="${UBOOT_REPO:-https://github.com/u-boot/u-boot.git}"
  UBOOT_DEFCONFIG=turing-rk1-rk3588_defconfig
  RKBIN_REPO="${RKBIN_REPO:-https://github.com/rockchip-linux/rkbin.git}"
  RKBIN_DDR="${RKBIN_DDR:-rk3588_ddr_lp4_2112MHz_lp5_2400MHz_v1.24.bin}"
  RKBIN_BL31="${RKBIN_BL31:-rk3588_bl31_v1.56.elf}"
  # usb_storage.delay_use=0: a USB disk on the node is scanned at once, not
  # 1 s after it was found
  BOOTARGS="${BOOTARGS:-earlycon quiet maxcpus=4 ums.devices=auto ums.ro=0 ums.settle=1 usb_storage.delay_use=0}"

  # DRAM layout, see above
  KERNEL_FIT_ADDR=0x00200000
  SPL_LOAD_FIT_ADDRESS=0x03000000
  UBOOT_TEXT_BASE=0x03400000
  KERNEL_LOAD=0x04000000
  FDT_LOAD=0x12000000
  RAMDISK_LOAD=0x12180000

  # applets /init and inittab need
  APPLETS="sh mount mkdir ln cat ls head tr sleep printf echo sed init getty reboot"

#- build dependencies, the container is volatile
  export DEBIAN_FRONTEND=noninteractive
  PKGS="bison flex bc cpio kmod libssl-dev libelf-dev xz-utils zstd rsync device-tree-compiler
    swig python3-dev python3-pyelftools python3-libfdt python3-setuptools libgnutls28-dev uuid-dev
    gcc libc6-dev make git wget ca-certificates file"
  if [ "$(uname -m)" != aarch64 ]; then
    PKGS="$PKGS gcc-aarch64-linux-gnu libc6-dev-arm64-cross"
    export CROSS_COMPILE=aarch64-linux-gnu-
    dpkg --print-foreign-architectures | grep -qx arm64 || dpkg --add-architecture arm64
  fi
  apt-get -qq update
  apt-get -qq install -y --no-install-recommends $PKGS > /dev/null

#- work dir
  mkdir -p "$W/dl"
  TMP="$(mktemp -d)"
  [ -n "$TMP" ] && [ -d "$TMP" ] || { echo "E: mktemp failed" >&2; exit 1; }
  chmod 0755 "$TMP"   # apt downloads as _apt
  trap 'rc=$?; case "$(readlink -f "$TMP")" in "" | / ) ;; * ) rm -rf "$TMP" ;; esac; exit $rc' EXIT

#- kernel sources: Armbian's if there, else the kernel.org release
  KBUILD="$W/build-linux"
  mkdir -p "$KBUILD"
  if [ -f "$KSRC_ARMBIAN/Makefile" ]; then
    # a clean copy: the Armbian worktree has an in-tree build, O= builds refuse it
    KSOURCE="$KSRC_ARMBIAN"
    KSRC="$W/linux-armbian"
    rsync -a --delete \
      --exclude=/.git --exclude='*.o' --exclude='*.a' --exclude='*.cmd' --exclude='*.ko' \
      --exclude='.tmp_*' --exclude=/.config --exclude=/.config.old \
      --exclude=/vmlinux --exclude=/vmlinux.* --exclude=/System.map --exclude=/Module.symvers \
      "$KSRC_ARMBIAN/" "$KSRC/"
    make -s -C "$KSRC" mrproper
  else
    KSOURCE="$KERNEL_URL"
    KSRC="$W/linux-$KERNEL_VERSION"
    TARBALL="$W/dl/linux-$KERNEL_VERSION.tar.xz"
    if ! echo "$KERNEL_SHA256  $TARBALL" | sha256sum -c - > /dev/null 2>&1; then
      wget -q -O "$TARBALL.part" "$KERNEL_URL"
      mv "$TARBALL.part" "$TARBALL"
      echo "$KERNEL_SHA256  $TARBALL" | sha256sum -c -
    fi
    if [ ! -f "$KSRC/.extracted" ]; then
      case "$KSRC" in "$W"/linux-?* ) rm -rf "$KSRC" ;; * ) echo "E: odd KSRC '$KSRC'" >&2; exit 1 ;; esac
      tar -C "$W" -xJf "$TARBALL"
      : > "$KSRC/.extracted"
    fi
  fi

#- kernel patches (kernel.patches/*.patch), applied once: the source is
  #  a fresh copy (Armbian) or extracted once (kernel.org)
  for p in "$SRC"/kernel.patches/*.patch; do
    [ -f "$p" ] || continue
    ( cd "$KSRC" && { git apply --check --reverse "$p" 2> /dev/null || git apply "$p"; } )
  done

#- kernel: allnoconfig + fragment, everything not in the fragment stays off
  rm -f "$KBUILD/.config"
  make -s -C "$KSRC" O="$KBUILD" ARCH=arm64 KCONFIG_ALLCONFIG="$SRC/kernel.config" allnoconfig
  # every requested option made it into .config (missing dependencies)
  grep -E '^(CONFIG_[A-Z0-9_]+=|# CONFIG_[A-Z0-9_]+ is not set)' "$SRC/kernel.config" | while read -r opt; do
    case "$opt" in
      "# "* ) sym="${opt#\# }"; sym="${sym%% *}"
              if grep -qE "^$sym=[ym]" "$KBUILD/.config"; then echo "W: $sym still enabled" >&2; fi ;;
      * )     if ! grep -qxF "$opt" "$KBUILD/.config"; then echo "W: '$opt' not in .config" >&2; fi ;;
    esac
  done || :
  make -s -C "$KSRC" O="$KBUILD" ARCH=arm64 -j"$(nproc)" Image rockchip/rk3588-turing-rk1.dtb
  KERNEL_RELEASE="$(make -s -C "$KSRC" O="$KBUILD" ARCH=arm64 kernelrelease)"

#- DTB: RK1 USB0 (dwc3 @ fc000000) as USB device towards the BMC
  DTB="$TMP/rk1.dtb"
  cp "$KBUILD/arch/arm64/boot/dts/rockchip/rk3588-turing-rk1.dtb" "$DTB"
  fdtput -t s "$DTB" /usb@fc000000 dr_mode peripheral
  fdtput -d   "$DTB" /usb@fc000000 usb-role-switch 2> /dev/null || :
  [ "$(fdtget "$DTB" /usb@fc000000 dr_mode)" = peripheral ]

#- static arm64 busybox: Debian busybox-static
  BB="$TMP/busybox"
  ( cd "$TMP" && apt-get -qq download busybox-static:arm64 && dpkg-deb -x busybox-static_*_arm64.deb bb )
  for f in "$TMP/bb/bin/busybox" "$TMP/bb/usr/bin/busybox"; do   # merged /usr or not
    [ -f "$f" ] && cp "$f" "$BB" && break
  done
  file "$BB" | grep -q 'ELF 64-bit.*aarch64.*statically linked' || { echo "E: $BB: $(file -b "$BB")" >&2; exit 1; }
  if [ "$(uname -m)" = aarch64 ] || [ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    for a in $APPLETS; do
      "$BB" --list | grep -qx "$a" || { echo "E: busybox lacks $a" >&2; exit 1; }
    done
  fi

#- initramfs: busybox, /init, inittab, profile, autologin
  R="$TMP/initramfs"
  mkdir -p "$R/bin" "$R/dev" "$R/proc" "$R/sys" "$R/tmp" "$R/root" "$R/etc"
  cp "$BB" "$R/bin/busybox"
  install -m 0755 "$SRC/init" "$R/init"
  install -m 0644 "$SRC/inittab" "$R/etc/inittab"
  install -m 0644 "$SRC/profile" "$R/etc/profile"
  install -m 0755 "$SRC/autologin" "$R/bin/autologin"
  ( cd "$R" && find . | sort | cpio --quiet -H newc -o -R 0:0 ) | zstd -q -19 > "$TMP/initramfs.cpio.zst"

#- U-Boot and rkbin sources, cached; local patches applied once
  UBOOT_DIR="$W/u-boot-$UBOOT_TAG"
  RKBIN_DIR="$W/rkbin"
  UBUILD="$W/build-u-boot"
  if [ ! -d "$UBOOT_DIR/.git" ]; then
    rm -rf "$UBOOT_DIR"
    git -c advice.detachedHead=false clone -q --depth 1 -b "$UBOOT_TAG" "$UBOOT_REPO" "$UBOOT_DIR"
  fi
  for p in "$SRC"/u-boot.patches/*.patch; do
    [ -f "$p" ] || continue
    git -C "$UBOOT_DIR" apply --check --reverse "$p" 2> /dev/null || git -C "$UBOOT_DIR" apply "$p"
  done
  if [ ! -d "$RKBIN_DIR/.git" ]; then
    rm -rf "$RKBIN_DIR"
    git clone -q --depth 1 --filter=blob:none --sparse "$RKBIN_REPO" "$RKBIN_DIR"
    git -C "$RKBIN_DIR" sparse-checkout set bin/rk35
  fi
  for f in "$RKBIN_DDR" "$RKBIN_BL31"; do
    [ -f "$RKBIN_DIR/bin/rk35/$f" ] || { echo "E: rkbin blob $f missing" >&2; exit 1; }
  done

#- U-Boot: maskrom images (usb471/usb472), bootm of the appended kernel FIT
  #  ZSTD without minify: with u-boot.patches/0001 decompression < 0.2 s
  FRAGMENT="$TMP/u-boot.config"
  cat > "$FRAGMENT" << EOF
CONFIG_ROCKCHIP_MASKROM_IMAGE=y
CONFIG_USE_BOOTCOMMAND=y
CONFIG_BOOTCOMMAND="echo === RK1 storage gadget kernel ===; bootm $KERNEL_FIT_ADDR"
CONFIG_BOOTDELAY=0
CONFIG_SPL_LOAD_FIT_ADDRESS=$SPL_LOAD_FIT_ADDRESS
CONFIG_TEXT_BASE=$UBOOT_TEXT_BASE
CONFIG_ZSTD=y
# CONFIG_ZSTD_LIB_MINIFY is not set
# CONFIG_CMD_UNLZ4 is not set
# CONFIG_LZ4 is not set
CONFIG_USE_BOOTARGS=y
CONFIG_BOOTARGS="$BOOTARGS"
EOF
  case "$UBUILD" in "$W"/build-* ) rm -rf "$UBUILD" ;; esac
  ( cd "$UBOOT_DIR"
    make -s O="$UBUILD" "$UBOOT_DEFCONFIG"
    scripts/kconfig/merge_config.sh -m -O "$UBUILD" "$UBUILD/.config" "$FRAGMENT" > /dev/null
    make -s O="$UBUILD" olddefconfig
  )
  while read -r opt; do
    grep -qxF "$opt" "$UBUILD/.config" || { echo "E: '$opt' not set in U-Boot .config" >&2; exit 1; }
  done < "$FRAGMENT"
  make -s -C "$UBOOT_DIR" O="$UBUILD" -j"$(nproc)" \
    ROCKCHIP_TPL="$RKBIN_DIR/bin/rk35/$RKBIN_DDR" \
    BL31="$RKBIN_DIR/bin/rk35/$RKBIN_BL31"
  MKIMAGE="$UBUILD/tools/mkimage"

#- kernel FIT: kernel (compressed), DTB, initramfs
  case "$KERNEL_COMP" in
    zstd ) zstd -q $KERNEL_ZSTD_ARGS --no-check < "$KBUILD/arch/arm64/boot/Image" > "$TMP/Image.comp" ;;
    lzma ) xz -9e --format=lzma < "$KBUILD/arch/arm64/boot/Image" > "$TMP/Image.comp" ;;
    gzip ) gzip -9n < "$KBUILD/arch/arm64/boot/Image" > "$TMP/Image.comp" ;;
    * ) echo "E: unknown KERNEL_COMP=$KERNEL_COMP" >&2; exit 1 ;;
  esac
  cat > "$TMP/kernel.its" << EOF
/dts-v1/;

/ {
	description = "RK1 storage gadget kernel";
	#address-cells = <1>;

	images {
		kernel {
			description = "Linux kernel";
			data = /incbin/("Image.comp");
			type = "kernel";
			arch = "arm64";
			os = "linux";
			compression = "$KERNEL_COMP";
			load = <$KERNEL_LOAD>;
			entry = <$KERNEL_LOAD>;
			hash { algo = "sha256"; };
		};
		fdt {
			description = "RK1 DTB, USB0 peripheral";
			data = /incbin/("rk1.dtb");
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			load = <$FDT_LOAD>;
			hash { algo = "sha256"; };
		};
		ramdisk {
			description = "initramfs";
			data = /incbin/("initramfs.cpio.zst");
			type = "ramdisk";
			arch = "arm64";
			os = "linux";
			compression = "none";
			load = <$RAMDISK_LOAD>;
			hash { algo = "sha256"; };
		};
	};

	configurations {
		default = "conf";
		conf {
			description = "RK1 storage gadget";
			kernel = "kernel";
			fdt = "fdt";
			ramdisk = "ramdisk";
		};
	};
};
EOF
  ( cd "$TMP" && "$MKIMAGE" -f kernel.its kernel.itb > /dev/null )

#- usb472 = SPL + U-Boot FIT, padded, + kernel FIT; packed with usb471
  size_472=$(stat -c %s "$UBUILD/u-boot-rockchip-usb472.bin")
  size_fit=$(stat -c %s "$TMP/kernel.itb")
  [ "$size_472" -le $((KERNEL_FIT_ADDR)) ] || { echo "E: usb472 larger than the kernel FIT offset" >&2; exit 1; }
  [ "$size_fit" -le $((SPL_LOAD_FIT_ADDRESS - KERNEL_FIT_ADDR)) ] || { echo "E: kernel FIT too large ($size_fit)" >&2; exit 1; }
  cp "$UBUILD/u-boot-rockchip-usb471.bin" "$TMP/usb471.bin"
  cp "$UBUILD/u-boot-rockchip-usb472.bin" "$TMP/usb472.bin"
  truncate -s $((KERNEL_FIT_ADDR)) "$TMP/usb472.bin"
  cat "$TMP/kernel.itb" >> "$TMP/usb472.bin"
  ( cd "$TMP" && python3 -I "$SRC/rkboot_pack.py" RK3588 usb471.bin usb472.bin loader.bin )

#- output
  mkdir -p "${OUT%/*}"
  cp "$TMP/loader.bin" "$OUT"
  cat << EOF
kernel:   $KERNEL_RELEASE ($KSOURCE, allnoconfig + kernel.config, $KERNEL_COMP)
u-boot:   $UBOOT_TAG ($(git -C "$UBOOT_DIR" rev-parse --short HEAD))
rkbin:    $(git -C "$RKBIN_DIR" rev-parse --short HEAD) $RKBIN_DDR $RKBIN_BL31
fit:      $size_fit bytes at $KERNEL_FIT_ADDR
bootargs: $BOOTARGS
loader:   $OUT $(stat -c %s "$OUT") bytes
EOF
  if [ -n "${OWNER:-}" ]; then
    chown "$OWNER:${GROUP:-$OWNER}" "$OUT"
  fi
