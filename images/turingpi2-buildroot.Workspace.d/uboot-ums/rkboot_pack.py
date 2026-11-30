#!/usr/bin/env python3
# (C) 2026 Joerg Jungermann, GPLv2 see LICENSE
"""Pack Rockchip 471/472 maskrom blobs into an RKBOOT loader (as rkdeveloptool/boot_merger),
but with RC4 disabled and payload stored in plain (like rkbin's RC4_OFF=true).

`rkdeveloptool pack` cannot be used for RK3588: it always RC4-encrypts the payload,
has no [FLAG] RC4_OFF support and an off-by-one in LOADERn parsing.
Layout follows rkdeveloptool's boot_merger.h (rk_boot_header / rk_boot_entry).

usage: rkboot_pack.py <chip e.g. RK3588> <usb471.bin> <usb472.bin> <out.bin>
"""
import os
import struct
import sys
import time

ENTRY_ALIGN = 2048
SMALL_PACKET = 512
TAG = 0x544F4F42  # "BOOT"
MERGER_VERSION = 0x01030000
ENTRY_471, ENTRY_472, ENTRY_LOADER = 1, 2, 4
HDR_FMT = "<IHII" + "HBBBBB" + "I" + "BIB" + "BIB" + "BIB" + "BB" + "57s"
ENT_FMT = "<BI40sIII"
HDR_SIZE = struct.calcsize(HDR_FMT)   # 102
ENT_SIZE = struct.calcsize(ENT_FMT)   # 57


def crc_table():
    tab = []
    for i in range(256):
        c = i << 24
        for _ in range(8):
            c = ((c << 1) ^ 0x04C10DB7) if c & 0x80000000 else (c << 1)
        tab.append(c & 0xFFFFFFFF)
    return tab


TAB = crc_table()


def rk_crc32(data):
    acc = 0
    for b in data:
        acc = ((acc << 8) ^ TAB[(acc >> 24) ^ b]) & 0xFFFFFFFF
    return acc


def align(n, a):
    return (n + a - 1) // a * a


def wide_name(name):
    name = name[:19]
    return name.encode("utf-16-le").ljust(40, b"\0")


def main():
    chip, f471, f472, out = sys.argv[1:5]
    d471 = open(f471, "rb").read()
    d472 = open(f472, "rb").read()
    # (type, name, data, delay, fix)
    entries = [
        (ENTRY_471, os.path.splitext(os.path.basename(f471))[0], d471, 1, False),
        (ENTRY_472, os.path.splitext(os.path.basename(f472))[0], d472, 1, False),
        (ENTRY_LOADER, "FlashData", d471, 0, True),
        (ENTRY_LOADER, "FlashBoot", d472, 0, True),
    ]
    t = time.localtime()
    c = chip[2:6].encode().ljust(4, b"\0")
    chiptype = c[0] << 24 | c[1] << 16 | c[2] << 8 | c[3]
    off471 = HDR_SIZE
    off472 = off471 + 1 * ENT_SIZE
    offldr = off472 + 1 * ENT_SIZE
    hdr = struct.pack(HDR_FMT, TAG, HDR_SIZE, 0x0100, MERGER_VERSION,
                      t.tm_year, t.tm_mon, t.tm_mday, t.tm_hour, t.tm_min, t.tm_sec,
                      chiptype,
                      1, off471, ENT_SIZE,
                      1, off472, ENT_SIZE,
                      2, offldr, ENT_SIZE,
                      0, 1,  # signFlag, rc4Flag=1 -> RC4 disabled
                      b"\0" * 57)
    assert len(hdr) == HDR_SIZE == 102 and ENT_SIZE == 57
    data_off = HDR_SIZE + len(entries) * ENT_SIZE
    ents, blobs = b"", b""
    for typ, name, data, delay, fix in entries:
        size = len(data)
        if fix:
            size = align(size, SMALL_PACKET)
        size = align(size, ENTRY_ALIGN)
        ents += struct.pack(ENT_FMT, ENT_SIZE, typ, wide_name(name), data_off, size, delay)
        blobs += data.ljust(size, b"\0")
        data_off += size
    img = hdr + ents + blobs
    img += struct.pack("<I", rk_crc32(img))
    open(out, "wb").write(img)
    print(f"{out}: {len(img)} bytes, crc ok")


if __name__ == "__main__":
    main()
