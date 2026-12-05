#!/bin/sh
# (C) 2025,2026 Joerg Jungermann, GPLv2 see LICENSE
set -eu
umask 022

# usage: gen-multi-rootfs-sd-img.sh ROOTFS.rootfs.tar.zst IMAGE [TARBALL]
#        TARBALL can be given as environment variable, too
#
#  * partition 1, $BOOT_FS LABEL=alpine: the multi rootfs layout
#      /sbin/busybox (busybox static), /sbin/init -> ../boot/mmcblk.preinit
#      (the init of the layout, in /boot of the image, recipe
#      alpine/SBC+openrc-init+overlay), /sbin/preinit -> init
#      /ROOTFS.<version>/root.$ROFSTYPE (ROOTFS.$ROFSTYPE next to ROOTFS)
#      /ROOTFS.<version>/boot (/boot of ROOTFS)
#      /CURRENT -> ROOTFS.<version>, /boot -> CURRENT/boot
#    OS update adds ROOTFS.* and moves CURRENT
#  * partition 2, $DATA_FS LABEL=mmc-data, only if TARBALL is given: TARBALL
#    (.tar[.zst|.gz|.xz]) extracted to it. sbin/mount_overlay takes it for
#    the overlay (/overlay) and the mmc service mounts it to /mmc.
#    lib/preinit.d/050_grow_mmc_data.once grows it to the end of the SD card
#    on first boot.
#    Without TARBALL mount_overlay creates it (f2fs) on first boot as before.
#  * U-Boot (/boot/uboot.img of the image) at 8K

#---
MIN_FREE_MB=${MIN_FREE_MB:-128}
DATA_MIN_FREE_MB=${DATA_MIN_FREE_MB:-64}
IMAGE_SIZE_KB_MIN=${IMAGE_SIZE_KB_MIN:-$(( 640 * 1024 ))} # 640M
#IMAGE_SIZE_KB_MIN=$(( 1024 * 1024 )) # 1G

BOOT_FS=ext4
DATA_FS=ext4
ROFSTYPE=${ROFSTYPE:-sqfs}

abspath() {
  case "$1" in
    /* ) echo "$1" ;;
    * ) echo "$PWD/$1" ;;
  esac
}

SRC="$(abspath "$1")"
IMAGE="$(abspath "$2")"
TARBALL="${3:-${TARBALL:-}}"
TARBALL="${TARBALL:+$(abspath "$TARBALL")}"

decompressor() {
  case "$1" in
    *.zst ) echo "zstd -cd" ;;
    *.gz | *.tgz ) echo "gzip -cd" ;;
    *.xz ) echo "xz -cd" ;;
    *.tar ) echo "cat" ;;
    * )
      echo "${0}: unknown archive format '$1'" >&2
      return 1
      ;;
  esac
}

# uncompressed size of an archive in KiB
usage_kb() {
  local d
  d="$(decompressor "$1")"
  $d < "$1" | wc -c | awk '{printf "%d\n", $1/1024 + 1}'
}

#--- calculate image size
case "$SRC" in
  *.rootfs.tar.zst ) ;;
  * )
    echo "${0}: unknown archive format '$SRC'" >&2
    exit 1
    ;;
esac

# auto adjust image size
USAGE_KB="$( usage_kb "$SRC" )"

IMAGE_SIZE_KB="$(( IMAGE_SIZE_KB_MIN ))"
if [ "$USAGE_KB" -gt "$(( IMAGE_SIZE_KB_MIN - MIN_FREE_MB*1024 ))" ]; then
  IMAGE_SIZE_KB=$(( USAGE_KB + MIN_FREE_MB*1024 ))
fi
# whole MiB, partitions stay aligned
IMAGE_SIZE_KB=$(( (IMAGE_SIZE_KB + 1023) / 1024 * 1024 ))
# partition 1 from 1M to the end of the image as before
ROOT_SIZE_KB=$(( IMAGE_SIZE_KB - 1024 ))

DATA_SIZE_KB=0
if [ -n "$TARBALL" ]; then
  TARBALL_DECOMPRESSOR="$(decompressor "$TARBALL")"
  TARBALL_USAGE_KB="$( usage_kb "$TARBALL" )"
  # + 10% for the ext4 metadata (inode tables, journal)
  DATA_SIZE_KB=$(( TARBALL_USAGE_KB + TARBALL_USAGE_KB / 10 + DATA_MIN_FREE_MB*1024 ))
  DATA_SIZE_KB=$(( (DATA_SIZE_KB + 1023) / 1024 * 1024 ))
  IMAGE_SIZE_KB=$(( IMAGE_SIZE_KB + DATA_SIZE_KB ))
fi

#--- safe cleanup
cleanup() {
  local rs=$?
  local d
  cd /
  for m in /mnt.rofs /mnt.data /mnt/part* /mnt; do
    ! grep -q " $m " /proc/mounts || \
      df -h "$m" | sed -nr -e 's|/dev[^1234567890]+|USAGE /dev/disk|' -e 's|/mnt\.data$|/mmc| p' -e 's|/mnt/?$|/| p'
    umount "$m" 2> /dev/null || :
  done
  for d in ${DEVS:-}; do
    if [ -b "/dev/mapper/$d" ]; then
      dmsetup remove "/dev/mapper/$d" 2> /dev/null || :
    fi
    if [ -b /dev/"${d%p*}" ]; then
      losetup -d "/dev/${d%p*}" 2> /dev/null || :
    fi
    d="${d%p*}"
    if [ -b "/dev/loop/${d#*loop}" ]; then
      losetup -d "/dev/loop/${d#*loop}" 2> /dev/null || :
    fi
  done
  if [ ! $rs = 0 ]; then
    rm -f "$IMAGE"
  fi
  trap '' EXIT
  exit $rs
}
trap cleanup EXIT TERM HUP INT USR1 USR2

echo "EMPTY $IMAGE"
#--- generate sparse image
: > "$IMAGE"
dd if=/dev/zero bs=1024 count=0 seek=$IMAGE_SIZE_KB of="$IMAGE" status=none
#--- partition it

echo "FDISK $IMAGE"
if [ -n "$TARBALL" ]; then
  sfdisk "$IMAGE" > /dev/null <<EOF
  label: dos
  1: type=83 start=2048 size=${ROOT_SIZE_KB}KiB bootable
  2: type=83
EOF
else
  # 1st part will only be as large as the current image size
  sfdisk "$IMAGE" > /dev/null <<EOF
  label: dos
  1: type=83 start=2048 bootable
EOF
fi

[ -z "${OWNER:-}" ] || \
  chown "$OWNER${GROUP:+:$GROUP}" "$IMAGE"

DEVS="$(kpartx -av "$IMAGE" | grep -oE 'loop[^ ]+' | sort -u)"

P1="$(echo $DEVS | grep -E -o "[^ ]+p1")"
mkdir -p /mnt/

echo "MKFS $IMAGE"
mkfs.$BOOT_FS -q -L alpine /dev/mapper/$P1
mount -t $BOOT_FS /dev/mapper/$P1 /mnt

#--- write uboot for sdcard boot
echo "UBOOT $IMAGE"
dd if=/target/boot/uboot.img bs=1024 seek=8 of="$IMAGE" status=none conv=notrunc

#--- prepare rootfs with subdirs
mkdir -p /mnt/sbin /mnt/proc /mnt/dev
cp /target.busybox.static /mnt/sbin/busybox
chmod 755 /mnt/sbin/busybox
# the init comes with /boot of ROOTFS, so with every ROOTFS.* (OS update)
ln -s ../boot/mmcblk.preinit /mnt/sbin/init
ln -s init /mnt/sbin/preinit
ln -s CURRENT/boot /mnt/boot

ROFS="${SRC%.rootfs.tar.zst}.$ROFSTYPE"
case "$ROFSTYPE" in
  sqfs | erofs ) ;;
  * )
    echo "E: unknown ROFSTYPE='$ROFSTYPE'" >&2
    exit 1
  ;;
esac

# version: /boot/build.meta of ROFS (lib/img-mangler/gen-sqfs.sh), so
# CURRENT is named as OS update names it (it finds the running ROOTFS by
# /rom/boot/build.meta), else $IMAGENAME.<date>-<git rev>[+dirty], eg.
# turingpi2-alpine.2026-12-04-20.39-4ded58b; IMAGENAME defaults to the
# name of ROOTFS (output/turingpi2-alpine.rootfs.tar.zst: turingpi2-alpine)
VERSION=
mkdir -p /mnt.rofs
if mount -o loop,ro "$ROFS" /mnt.rofs 2> /dev/null; then
  VERSION="$( cat /mnt.rofs/boot/build.meta 2> /dev/null || : )"
  umount /mnt.rofs
fi
VERSION="${VERSION##*/}"
if [ -z "$VERSION" ]; then
  IMAGENAME="${IMAGENAME:-$( basename "$SRC" .rootfs.tar.zst )}"
  GITREV="$( cd /src ; git log HEAD^..HEAD --oneline | awk '$0=$1' )"
  DATE="$( date +%Y-%m-%d-%H.%M )"
  VERSION=$IMAGENAME.$DATE-$GITREV+dirty
  ( cd /src; git status --short ) | grep -q ^ || \
    VERSION="${VERSION%+dirty}"
fi

ROOTDIR="ROOTFS.$VERSION"
mkdir -p "/mnt/$ROOTDIR"
ln -s "$ROOTDIR" /mnt/CURRENT

# TODO:
#   * handle ROOTFS in a subdir
#   * handle ROOTFS/root.sqfs
#     * extract /boot to ROOTFS/boot
#     * do we need /lib/modules, too?

#- use plain FS
  #echo "COPY $IMAGE <- $SRC"
  #tar xf "$SRC" -C /mnt/CURRENT --atime-preserve --acls --xattrs
  #
  ## seed time for initial boot
  #touch /mnt/CURRENT/var/lib/misc/openrc-shutdowntime
  #
  #rm -f /mnt/CURRENT/etc/resolv.conf
  #ln -s ../run/resolv.conf /mnt/CURRENT/etc/resolv.conf
  #
  #cd /mnt/CURRENT/etc
  #git add .
  #git commit -m "${0} finish"

# use sqfs and extract /boot
echo "COPY $IMAGE <- $SRC::/boot"
tar xf "$SRC" -C /mnt/CURRENT --atime-preserve --acls --xattrs ./boot
echo "$VERSION" > /mnt/CURRENT/boot/build.meta
if [ ! -x /mnt/CURRENT/boot/mmcblk.preinit ]; then
  echo "E: $SRC has no executable /boot/mmcblk.preinit (recipe alpine/SBC+openrc-init+overlay), the image would not boot" >&2
  exit 1
fi
echo "COPY $IMAGE <- $ROFS"
cp "$ROFS" "/mnt/CURRENT/root.$ROFSTYPE"

if [ -n "$TARBALL" ]; then
  P2="$(echo $DEVS | grep -E -o "[^ ]+p2")"
  echo "MKFS $IMAGE mmc-data"
  # ext4 -T default: 4K blocks; the "small" profile mke2fs takes for this size
  # (1K blocks, an inode per 4K) would stay when it is grown to the SD card
  case "$DATA_FS" in
    ext[234] ) DATA_MKFS_OPTS="${DATA_MKFS_OPTS:--T default}" ;;
  esac
  mkfs.$DATA_FS -q ${DATA_MKFS_OPTS:-} -L mmc-data /dev/mapper/$P2
  mkdir -p /mnt.data
  mount -t $DATA_FS /dev/mapper/$P2 /mnt.data
  echo "COPY $IMAGE mmc-data <- $TARBALL"
  $TARBALL_DECOMPRESSOR < "$TARBALL" | tar xf - -C /mnt.data --numeric-owner
fi

#--- adapt uboot scripts
PARTUUID=
eval "$(blkid -o export /dev/mapper/$P1)"
echo "UBOOT BOOT PREP PARTUUID=$PARTUUID"
if [ -z "$PARTUUID" ]; then
  echo "E: PARTUUID of data partition not found"
  exit 1
fi
if [ -f /mnt/boot/boot.cmd ]; then
  ( cd /mnt/boot
    sed -i -r -e "/setenv[ ]+rootdev / s/rootdev.*/rootdev PARTUUID=$PARTUUID/" boot.cmd
    mkimage -A arm -T script -d boot.cmd boot.scr > /dev/null
  )
fi

# vim: ts=2 sw=2 ft=sh et
