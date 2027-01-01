#!/bin/sh
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# this does:
#  * the ORIN storage gadget for bmcli node msd (Jetson Orin NX / Orin Nano,
#    Tegra234, booted by the BMC over RCM with l4tboot), from NVIDIA's L4T
#    BSP: per module variant the RCM images of tegraflash's rcmboot (flash.sh
#    --no-flash --rcm-boot), with our kernel and initramfs in the blob:
#      - kernel: the BSP's (an uncompressed Image: L4TLauncher boots PE
#        images only), in an Android boot image (mkbootimg: kernel,
#        initramfs, command line), kernel.bootimg: not .img, which bmcli
#        lists as a disk image
#      - initramfs: static busybox (Debian busybox-static, arm64), the RK1
#        storage gadget's /init, inittab, profile, autologin
#        (rk1-mass-storage-gadget64.build.sh.d; host name orin-ums, a
#        getty on ttyTHS1 too), the L4T modules for the USB device
#        controller, configfs gadgets and NVMe; the LIO target, iblock and
#        the UAS function f_tcm (UNMAP), which the L4T kernel lacks: built
#        as modules for it from kernel.org sources of its series with the
#        storage gadgets' f_tcm patches, against the BSP's kernel headers
#      - kernel DTB: the variant's, USB port usb2-0 peripheral (no role
#        switch)
#  * splits the blobs (l4tboot --split) and keeps what all variants share
#    once: storage-gadget.common/ (kernel, firmware, stage 1), per variant
#    storage-gadget.<variant>.usbboot/ (RAM BCT, UEFI, DCE, BPMP DTB, kernel
#    DTB, a blob list, rcmbootcmd.txt for l4tboot -C)
#
# Variants, by the module's RCM USB id (bmcli maps it):
#   NX16  0955:7323  p3767-0000  Orin NX 16GB (tested)
#   NX8   0955:7423  p3767-0001  Orin NX 8GB
#   NANO8 0955:7523  p3767-0005  Orin Nano 8GB (0005: the devkit module, its
#                                DT has the SD slot; 0003 shares the USB id)
#   NANO4 0955:7623  p3767-0004  Orin Nano 4GB
#
# The firmware is NVIDIA's (L4T license); this output is part of the
# mmc-data seed (Makefile.ext), not copied to NAND (NAND_SEED_SKIP).
#
# see docs/TuringPi2-Alpine/Orin-Storage-Gadget-PoC.md
#
# Runs in img-mangler (Debian; NVIDIA's i386 tools need qemu-i386 binfmt on
# arm64 hosts) with the turingpi2-buildroot volume at /workspace (the
# unpacked BSP cached in /workspace/orin-gadget).
#
# usage: orin-storage-gadget.build.sh <output tar> <L4T BSP tar.bz2>
# env:   ORIN_VARIANTS="NX16:0000 ...", ORIN_CMDLINE, TCM_VERSION, TCM_SHA256

#- debug
  trap 'exit $?' EXIT
  PS4='> ${0##*/}: '
  set -x

#- settings
  OUT="${1:-}"
  BSP="${2:-}"
  [ -n "$OUT" ] && [ -f "$BSP" ] || { echo "E: usage: $0 <output tar> <L4T BSP tar.bz2>" >&2; exit 1; }
  D="$(cd "${0%/*}" && pwd)"
  GSRC="$D/rk1-mass-storage-gadget64.build.sh.d"
  W=/workspace/orin-gadget
  L4T="$W/Linux_for_Tegra"
  BL="$L4T/bootloader"
  VARIANTS="${ORIN_VARIANTS:-NX16:0000 NX8:0001 NANO8:0005 NANO4:0004}"
  CONF=jetson-orin-nano-devkit-super
  CMDLINE="${ORIN_CMDLINE:-console=ttyTCU0,115200 ums.wait=20}"
  # the gadget's modules (and what they depend on), in load order;
  # spi-tegra210-quad: the QSPI flash (MTD, mtdblock, SPI-NOR are built in),
  # exported as mtdblock0 (64 MiB: BCT, boot chains A/B, UEFI variables)
  # target_core_iblock, usb_f_tcm: ours (TCM_VERSION, below), the UAS
  # function with UNMAP; usb_f_mass_storage stays for ums.uas=0
  MODULES="tegra-xudc usb_f_mass_storage usb_f_acm libcomposite target_core_iblock usb_f_tcm nvme pcie-tegra194 phy-tegra194-p2u phy-tegra-xusb spi-tegra210-quad"
  # the L4T kernel's series (6.8.12-*-tegra: Ubuntu's noble kernel on
  # 6.8.12): LIO and f_tcm from that kernel.org release
  TCM_VERSION="${TCM_VERSION:-6.8.12}"
  TCM_SHA256="${TCM_SHA256:-19b31956d229b5b9ca5671fa1c74320179682a3d8d00fc86794114b21da86039}"
  TCM_URL="https://cdn.kernel.org/pub/linux/kernel/v${TCM_VERSION%%.*}.x/linux-$TCM_VERSION.tar.xz"
  # the storage gadgets' f_tcm patches (UNMAP, at most 256 KiB per command)
  KPATCHES="$GSRC/kernel.patches"
  # usb2-0: the port to the BMC (Turing Pi 2), the devkit's Type-C one
  USB_PORT=/bus@0/padctl@3520000/ports/usb2-0

#- packages: flash.sh --no-flash --rcm-boot, initramfs
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    binutils bzip2 lbzip2 cpio cpp device-tree-compiler file gcc kmod libc6-dev \
    libxml2-utils lz4 make openssh-client openssl patch python3 python3-yaml python-is-python3 \
    uuid-runtime wget ca-certificates xmlstarlet xxd xz-utils zstd > /dev/null
  [ -e /etc/lsb-release ] || echo DISTRIB_RELEASE=24.04 > /etc/lsb-release

#- BSP: unpacked once per tarball
  STAMP="${BSP##*/} $(stat -c %s "$BSP")"
  if [ "$(cat "$W/.bsp" 2> /dev/null)" != "$STAMP" ]; then
    rm -rf "$W"
    mkdir -p "$W"
    tar -C "$W" -I lbzip2 -xf "$BSP"
    echo "$STAMP" > "$W/.bsp"
  fi
  # Turing Pi 2: no carrier board EEPROM (as images/l4t-jetpack7.2.1)
  sed -i -e 's/cvb_eeprom_read_size = <0x100>/cvb_eeprom_read_size = <0x0>/g' \
    "$BL/generic/BCT/tegra234-mb2-bct-misc-p3767-0000.dts"
  # OpenSSH dropped DSA keys (flash.sh's recovery ramdisk; as l4t-jetpack7.2.1)
  sed -i -e '/ssh-keygen -t dsa/ d' "$L4T/tools/ota_tools/version_upgrade/ota_make_recovery_img_dtb.sh"
  BSP_VERSION="$(. "$L4T/nv_tegra/bsp_version" && echo "$BSP_VERSION")"

#- l4tboot (this host) for --split
  TMP="$W/tmp"
  rm -rf "$TMP"
  mkdir -p "$TMP"
  gcc -O2 -Wall -o "$TMP/l4tboot" "$D/l4tboot/l4tboot.c"

#- static arm64 busybox: Debian busybox-static
  BB="$TMP/busybox"
  ( cd "$TMP" && apt-get -qq download busybox-static:arm64 && dpkg-deb -x busybox-static_*_arm64.deb bb )
  for f in "$TMP/bb/bin/busybox" "$TMP/bb/usr/bin/busybox"; do   # merged /usr or not
    [ -f "$f" ] && cp "$f" "$BB" && break
  done
  file "$BB" | grep -q 'ELF 64-bit.*aarch64.*statically linked' || { echo "E: $BB: $(file -b "$BB")" >&2; exit 1; }

#- LIO target (target_core_mod), iblock, f_tcm (usb_f_tcm) for the L4T
#  kernel: not in it, built as external modules against the BSP's kernel
#  headers (its .config and Module.symvers: the kernel's ABI, modversions;
#  no randstruct) from the kernel.org release of its series, with the
#  storage gadgets' f_tcm patches; not signed (signatures are checked but
#  not enforced: the kernel is tainted, nothing else)
  DL=/workspace/dl
  mkdir -p "$DL"
  TARBALL="$DL/linux-$TCM_VERSION.tar.xz"
  if ! echo "$TCM_SHA256  $TARBALL" | sha256sum -c - > /dev/null 2>&1; then
    wget -q -O "$TARBALL.part" "$TCM_URL"
    mv "$TARBALL.part" "$TARBALL"
    echo "$TCM_SHA256  $TARBALL" | sha256sum -c -
  fi
  # the headers tree with host tools for this machine
  case "$(uname -m)" in
    aarch64 ) HTREE='linux-headers-*-ubuntu*_aarch64' ;;
    * )       HTREE='linux-headers-*-linux_x86_64'; export CROSS_COMPILE=aarch64-linux-gnu-
              apt-get install -y -qq --no-install-recommends gcc-aarch64-linux-gnu > /dev/null ;;
  esac
  mkdir -p "$TMP/kh" "$TMP/tcm"
  tar -C "$TMP/kh" -I lbzip2 -xf "$L4T/kernel/kernel_headers.tbz2" --wildcards "$HTREE/*"
  KH="$(ls -d "$TMP"/kh/linux-headers-*/3rdparty/canonical/linux-noble)"
  [ -f "$KH/Module.symvers" ] && [ -f "$KH/.config" ] || { echo "E: no kernel headers tree in $L4T/kernel/kernel_headers.tbz2" >&2; exit 1; }
  tar -C "$TMP/tcm" --strip-components=1 -xJf "$TARBALL" \
    --wildcards "linux-$TCM_VERSION/drivers/target/target_core_*" \
    "linux-$TCM_VERSION/drivers/usb/gadget/configfs.h" \
    "linux-$TCM_VERSION/drivers/usb/gadget/function/f_tcm.c" \
    "linux-$TCM_VERSION/drivers/usb/gadget/function/tcm.h" \
    "linux-$TCM_VERSION/drivers/usb/gadget/function/u_tcm.h"
  for p in "$KPATCHES"/*.patch; do
    [ -f "$p" ] || continue
    patch -s -p1 -d "$TMP/tcm" < "$p"
  done
  # drivers/target/Makefile: target_core_mod, target_core_iblock
  cat > "$TMP/tcm/Kbuild" << 'EOF2'
obj-m := target_core_mod.o target_core_iblock.o usb_f_tcm.o
target_core_mod-y := $(patsubst %,drivers/target/target_core_%.o,configfs device fabric_configfs \
  fabric_lib hba pr alua tmr tpg transport sbc spc ua rd stat xcopy)
target_core_iblock-y := drivers/target/target_core_iblock.o
usb_f_tcm-y := drivers/usb/gadget/function/f_tcm.o
ccflags-y := -I$(src)/drivers/target -I$(src)/drivers/usb/gadget
EOF2
  make -s -C "$KH" ARCH=arm64 M="$TMP/tcm" -j"$(nproc)" modules
  for m in target_core_mod target_core_iblock usb_f_tcm; do
    modinfo -F vermagic "$TMP/tcm/$m.ko"
  done

#- initramfs: busybox, the L4T modules, the RK1 gadget's /init and friends
  R="$TMP/initramfs"
  mkdir -p "$R/bin" "$R/dev" "$R/proc" "$R/sys" "$R/tmp" "$R/root" "$R/etc" "$R/lib/modules" "$TMP/sup"
  tar -C "$TMP/sup" -I lbzip2 -xf "$L4T/kernel/kernel_supplements.tbz2" lib/modules
  KVER="$(ls "$TMP/sup/lib/modules")"
  M="$TMP/sup/lib/modules/$KVER"
  # ours (LIO, f_tcm) next to them
  mkdir -p "$M/extra"
  cp "$TMP/tcm"/*.ko "$M/extra/"
  depmod -b "$TMP/sup" "$KVER"
  modinfo -F vermagic "$M/extra/usb_f_tcm.ko" | grep -q "^$KVER " || { echo "E: usb_f_tcm.ko is not for $KVER" >&2; exit 1; }
  : > "$TMP/order"
  for m in $MODULES; do
    grep -q "/$m.ko" "$M/modules.builtin" && continue
    modprobe -d "$TMP/sup" -S "$KVER" --show-depends "$m" | sed -n 's,^insmod \([^ ]*\).*,\1,p' >> "$TMP/order"
  done
  awk '!s[$0]++' "$TMP/order" | while read -r f; do
    b="${f##*/}"
    case "$b" in
      *.ko.zst ) zstd -q -d -c "$f" > "$R/lib/modules/${b%.zst}" ;;
      *.ko.xz )  xz -d -c "$f" > "$R/lib/modules/${b%.xz}" ;;
      * )        cp "$f" "$R/lib/modules/$b" ;;
    esac
    b="${b%.zst}"; b="${b%.xz}"
    echo "${b%.ko}"
  done > "$R/lib/modules/order"
  [ -s "$R/lib/modules/order" ] || { echo "E: no modules for $MODULES" >&2; exit 1; }
  cp "$BB" "$R/bin/busybox"
  install -m 0755 "$GSRC/init" "$R/init"
  # the RK1 gadget's inittab and profile, host name orin-ums; a getty on
  # ttyTHS1 too (UART, built in), none while it is missing (no respawn loop)
  {
    echo "::sysinit:/bin/hostname orin-ums"
    cat "$GSRC/inittab"
    echo "::respawn:/bin/sh -c '[ -c /dev/ttyTHS1 ] && exec /bin/getty -n -l /bin/autologin -L 115200 ttyTHS1 vt100; exec /bin/sleep 3600'"
  } > "$R/etc/inittab"
  sed 's/rk1-ums/orin-ums/g' "$GSRC/profile" > "$R/etc/profile"
  chmod 0644 "$R/etc/inittab" "$R/etc/profile"
  install -m 0755 "$GSRC/autologin" "$R/bin/autologin"
  ( cd "$R" && find . | sort | cpio --quiet -H newc -o -R 0:0 ) | gzip -9 > "$TMP/initrd.gz"

#- boot.img: the BSP's kernel (uncompressed: a PE image) + our initramfs
  "$BL/mkbootimg" --kernel "$L4T/kernel/Image" --ramdisk "$TMP/initrd.gz" \
    --board internal --cmdline "$CMDLINE" -o "$TMP/boot.img"

#- per variant: tegraflash's rcmboot images (signed for an unfused module),
#  the blob split, kernel and kernel DTB ours
  P="$TMP/parts"
  for v in $VARIANTS; do
    name="${v%%:*}" sku="${v#*:}"
    rm -rf "$BL/rcmboot_blob"
    ( cd "$L4T" && USER=root BOARDID=3767 BOARDSKU="$sku" FAB=301 BOARDREV=G.1 RAMCODE=1 \
        ./flash.sh --no-flash --rcm-boot -r "$CONF" internal ) > "$TMP/flash-$name.log" 2>&1 || {
      tail -40 "$TMP/flash-$name.log" >&2
      exit 1
    }
    RB="$BL/rcmboot_blob"
    mkdir -p "$P/$name"
    "$TMP/l4tboot" --split "$RB/blob.bin" "$P/$name/blob" > /dev/null
    # the kernel DTB of this variant, usb2-0 peripheral (as the RK1 gadget)
    dtb="$(sed -n 's/.*kernel_dtb \([^ ";]*\).*/\1/p' "$BL/flashcmd.txt" | head -1)"
    [ -f "$BL/$dtb" ] || { echo "E: $name: no kernel DTB ($dtb)" >&2; exit 1; }
    cp "$BL/$dtb" "$P/$name/kernel.dtb"
    chmod u+w "$P/$name/kernel.dtb"
    fdtput -t s "$P/$name/kernel.dtb" "$USB_PORT" mode peripheral
    fdtput -d "$P/$name/kernel.dtb" "$USB_PORT" usb-role-switch 2> /dev/null || :
    [ "$(fdtget "$P/$name/kernel.dtb" "$USB_PORT" mode)" = peripheral ]
    # blob list: kernel and kernel DTB ours, the rest as tegraflash made it
    while read -r t f; do
      case "$t" in
        \#* | "" ) continue ;;
        kernel )     echo "kernel $TMP/boot.img" ;;
        kernel_dtb ) echo "kernel_dtb $P/$name/kernel.dtb" ;;
        * )          echo "$t $P/$name/blob/$f" ;;
      esac
    done < "$P/$name/blob/blob.list" > "$P/$name/parts.list"
    # stage 1 and the RAM BCT, by the names of rcmbootcmd.txt
    tr ' ' '\n' < "$RB/rcmbootcmd.txt" | awk '/^--download$/ { getline t; getline f; print t, f }' |
      while read -r t f; do
        [ "$t" = blob ] && continue
        cp "$RB/$f" "$P/$name/$f"
        echo "$t $P/$name/$f"
      done > "$P/$name/rcm.list"
  done

#- common or per variant: what is the same in all variants once
  G="$TMP/out/ORIN"
  C="$G/storage-gadget.common"
  rm -rf "$TMP/out"
  mkdir -p "$C"
  # file name in the output: by type, kernel and DTB by what they are
  oname() {
    case "$1" in
      kernel )     echo kernel.bootimg ;;
      kernel_dtb ) echo kernel.dtb ;;
      * )          echo "${2##*/}" | sed 's/^[0-9][0-9]-//' ;;
    esac
  }
  same() {   # same <list name> <type>: the file is the same in all variants
    local _s _h _f _v
    _s=
    for _v in $VARIANTS; do
      _f="$(awk -v t="$2" '$1 == t { print $2 }' "$P/${_v%%:*}/$1")"
      _h="$(sha256sum < "$_f")"
      [ -z "$_s" ] || [ "$_s" = "$_h" ] || return 1
      _s="$_h"
    done
  }
  for v in $VARIANTS; do
    name="${v%%:*}"
    V="$G/storage-gadget.$name.usbboot"
    mkdir -p "$V"
    for l in parts.list rcm.list; do
      while read -r t f; do
        o="$(oname "$t" "$f")"
        if same "$l" "$t"; then
          [ -f "$C/$o" ] || cp "$f" "$C/$o"
          echo "$t ../storage-gadget.common/$o"
        else
          cp "$f" "$V/$o"
          echo "$t $o"
        fi
      done < "$P/$name/$l" > "$V/$l.out"
    done
    {
      echo "# blob list for l4tboot (TYPE FILE, relative to this file): $name, L4T $BSP_VERSION"
      cat "$V/parts.list.out"
    } > "$V/blob.list"
    {
      printf -- '--chip 0x23 0'
      awk '{ printf " --download %s %s", $1, $2 }' "$V/rcm.list.out"
      printf -- ' --download blob blob.list\n'
    } > "$V/rcmbootcmd.txt"
    rm -f "$V/parts.list.out" "$V/rcm.list.out"
  done
  # check: each variant's RAM BCT and BPMP DTB are its own
  for v in $VARIANTS; do
    name="${v%%:*}"
    cmp -s "$G/storage-gadget.$name.usbboot/bpmp_fw_dtb.bin" "$(awk '$1 == "bpmp_fw_dtb" { print $2 }' "$P/$name/parts.list")" &&
    cmp -s "$G/storage-gadget.$name.usbboot/mem_rcm_sigheader.bct.encrypt" "$P/$name/mem_rcm_sigheader.bct.encrypt" ||
      { echo "E: $name: per-variant files are not its own" >&2; exit 1; }
  done
  cat > "$C/README" <<EOF
ORIN storage gadget (bmcli node msd), shared parts of the variants
storage-gadget.<variant>.usbboot/; boot one with: l4tboot -C <variant dir>
L4T BSP: ${BSP##*/} ($BSP_VERSION), kernel $KVER
variants: $VARIANTS
kernel command line: $CMDLINE
kernel.bootimg: an Android boot image (mkbootimg): kernel, initramfs, command line
firmware: NVIDIA's, see the L4T license (Tegra_Software_License_Agreement)
EOF
  ( cd "$G/.." && find ORIN -type f | sort | xargs ls -la ) >&2
  du -sh "$G" "$G"/* >&2

#- output
  mkdir -p "${OUT%/*}"
  tar -C "$TMP/out" -cf "$OUT.tmp" --owner=0 --group=0 --mode=u=rwX,go=rX --sort=name ORIN
  mv -f "$OUT.tmp" "$OUT"
  [ -z "${OWNER:-}" ] || chown "$OWNER${GROUP:+:$GROUP}" "$OUT"
  rm -rf "$TMP"
