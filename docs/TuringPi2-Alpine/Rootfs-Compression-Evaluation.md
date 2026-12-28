# TuringPi2 - Alpine: root image compression

Why the root image is squashfs, zstd, 256k blocks; the layout around it:
[ReadOnly-Rootfs-Overlay.md](ReadOnly-Rootfs-Overlay.md).

## Decision: squashfs, zstd 19, 256k blocks

`output/turingpi2-alpine.sqfs` is the root image on SD (`CURRENT/root.sqfs`)
and, as it is, on NAND (UBI volume `rootfs`); U-Boot loads
`/boot/turing-pi2.itb` from it. Set in
`images/turingpi2-alpine.Dockerfile.d/Makefile.ext` (`SQFS_COMPRESSOR`,
`SQFS_COMPRESSOR_OPTS`, `SQFS_BLOCKSIZE`); other images keep xz with 512k blocks.

 * **zstd, level 19**: U-Boot's squashfs reads gzip, lzo and zstd, not xz or
   lzma; zstd also decompresses about twice as fast on the BMC's two
   Cortex-A7 cores. Level 15 is 8% larger than 19, 22 not smaller.
 * **256k blocks** (design decision 12/2026): RAM and speed before flash
   space. Small files share fragment blocks; reading one decompresses the
   whole block, and the kernel keeps only 3 of them
   (`SQUASHFS_FRAGMENT_CACHE_SIZE=3`). Bigger blocks mean more work and more
   cache RAM per read, on a BMC with 116 MB RAM. May go back to bigger blocks
   if the flash gets tight.

## Measurements

Measured 12/2026 on a v2.4 BMC (tp2 image `2026-12-05-17.56-42db9b8`, same
content in every variant; sshd: after the start of `BootToRam`, the image in
RAM, so decompression only, two runs; read all: every file, cold cache):

| image | size | sshd in RAM | read all | free RAM |
|---|---|---|---|---|
| xz, 512k (before) | 37.3 MB | | 21.8 s | |
| zstd 19, 128k | 42.1 MB | 13.3 / 14.1 s | 7.5 s | 48 MB |
| **zstd 19, 256k** | 41.2 MB | 13.5 / 14.1 s | 8.1 s | 48 MB |
| zstd 19, 512k | 40.3 MB | 14.9 / 14.2 s | 10.0 s | 41 MB |
| zstd 19, 1M (max) | 39.7 MB | 15.9 / 16.3 s | 13.1-16.7 s | 37-43 MB |

Booted from SD (kexec reboot), xz against zstd at 512k: sshd at 15 s against
11 s after kernel start. The xz read-all time was taken from SD, not RAM.

## Before 12/2026

The root image was xz with 512k blocks, as in the other images; U-Boot
cannot read it, so the NAND held an erofs around the multi rootfs layout
(see [NAND.md](NAND.md)). With zstd the NAND gets the same squashfs as the
SD card, and `NAND flash` aborts if U-Boot cannot read the image's
compression (xz, lzma, lz4).
