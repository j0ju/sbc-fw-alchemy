#!/bin/sh
# (C) 2025,2026 Joerg Jungermann, GPLv2 see LICENSE
set -e
umask 022
PS4="> ${0##*/}: "
set -x

#- as I am running as UID=0 in container, but with thumb screws (seccomp, no capabilities)
  export FORCE_UNSAFE_CONFIGURE=1

#- host packages of buildroot 2023.02 are older than the gcc 14 of the
#  container, which makes these errors by default (implicit declarations in
#  util-linux 2.38 and libffi 3.4.4), keep them warnings as gcc 12 did;
#  buildroot takes HOST_CFLAGS from the environment (HOST_CFLAGS ?= -O2)
  export HOST_CFLAGS="-O2 -Wno-error=implicit-function-declaration -Wno-error=implicit-int -Wno-error=int-conversion -Wno-error=incompatible-pointer-types"

#- kernel: the latest of LTS series 6.1, not 6.1.82 of buildroot 2023.02.11
  LINUX_VERSION=6.1.196

#- !!!! /root is volatile, home is moved via img-wangler/IRun
  cd /workspace

  if ! [ -d AetherX6100Buildroot/.git ]; then
    git clone https://github.com/gdyuldin/AetherX6100Buildroot
  fi

  ( cd AetherX6100Buildroot
  #- check out OSS buildroot for x6100
    git submodule init
    git submodule update

  #- patch buildroot config config
    cp "${0%/*}"/linux_defconfig   br2_external/board/X6100/linux/sun8i-r16-x6100_defconfig
    cp "${0%/*}"/uboot_defconfig   br2_external/board/X6100/u-boot/sun8i-r16-x6100_defconfig
  #- patches rebased on $LINUX_VERSION replace those of upstream, same name
    cp -r "${0%/*}"/patches/.      br2_external/board/X6100/patches/

    ./br_config.sh
  #- the rootfs tarball for the import, upstream only builds rootfs.ext4
    echo BR2_TARGET_ROOTFS_TAR=y >> build/.config
  #- the kernel at $LINUX_VERSION; the toolchain keeps the headers of
  #  buildroot's 6.1 (6.1.82), so it is not rebuilt, as it would be with
  #  BR2_KERNEL_HEADERS_AS_KERNEL
    cat >> build/.config <<EOF
# BR2_LINUX_KERNEL_LATEST_VERSION is not set
BR2_LINUX_KERNEL_CUSTOM_VERSION=y
BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE="$LINUX_VERSION"
# BR2_KERNEL_HEADERS_AS_KERNEL is not set
BR2_KERNEL_HEADERS_6_1=y
EOF
    cd build
    make olddefconfig
    grep -qx "BR2_LINUX_KERNEL_VERSION=\"$LINUX_VERSION\"" .config
  #- modules of an earlier kernel stay in target/ otherwise, so in rootfs.tar
    for d in target/lib/modules/*; do
      [ ! -e "$d" ] || [ "${d##*/}" = "$LINUX_VERSION" ] || rm -rf "$d"
    done
    make
  )

#- prepare rootfile system tarball for import
  TARGET=/src/input/x6100-buildroot.tar
  cp /workspace/AetherX6100Buildroot/build/images/rootfs.tar "$TARGET"
  cp /workspace/AetherX6100Buildroot/build/images/u-boot-sunxi-with-spl.bin /workspace/AetherX6100Buildroot/build/images/uboot.img
  rm -f /workspace/AetherX6100Buildroot/build/images/boot
  ln -s . /workspace/AetherX6100Buildroot/build/images/boot
  tar --append --file "$TARGET" -h -C /workspace/AetherX6100Buildroot/build/images ./boot/uboot.img

#- fix permissions if container UID != host UID
  [ -z "$OWNER" ] || \
    chown -R "$OWNER${GROUP:+:$GROUP}" "$TARGET"
