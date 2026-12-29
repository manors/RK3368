#!/usr/bin/env python3
"""
Pack an uncompressed ARM64 Image, optional gzipped cpio ramdisk, and DTB
into a Rockchip 2014.10 U-Boot compatible Android boot.img (16 KB page size)
with a Rockchip RSCE resource image containing rk-kernel.dtb as `second`.
"""
import argparse
import hashlib
import struct
from pathlib import Path

PAGE_SIZE = 16384
SECTOR_SIZE = 512

KERNEL_ADDR = 0x60408000
RAMDISK_ADDR = 0x62000000
SECOND_ADDR = 0x60F00000
TAGS_ADDR = 0x60088000


def align(n: int, alignment: int) -> int:
    return (n + alignment - 1) // alignment * alignment


def build_rsce(dtb_bytes: bytes, logo_bytes: bytes | None = None) -> bytes:
    """Build a Rockchip RSCE image with rk-kernel.dtb and optional logo BMP."""
    entries: list[tuple[str, bytes]] = [("rk-kernel.dtb", dtb_bytes)]
    if logo_bytes is not None:
        entries.append(("logo.bmp", logo_bytes))
        entries.append(("logo_kernel.bmp", logo_bytes))

    # Header (512 bytes):
    # magic(4s), resource_ver(H), index_tbl_ver(H), hdr_size(B), tbl_offset(B),
    # entry_size(B), tbl_entry_num(I)...
    # offset 8=0x01 (hdr_size=1 blk), offset 9=0x01 (tbl_offset=1 blk),
    # offset 10=0x01 (entry_size=1 blk), offset 12=tbl_entry_num
    hdr = bytearray(SECTOR_SIZE)
    struct.pack_into("<4sHHBBBB", hdr, 0, b"RSCE", 0, 0, 1, 1, 1, 0)
    struct.pack_into("<I", hdr, 12, len(entries))

    data_offset = 1 + len(entries)  # header(1) + table(len(entries))
    table = bytearray()
    payload = bytearray()
    logo_offset = None
    logo_len = None

    for name, data in entries:
        if name in ("logo.bmp", "logo_kernel.bmp") and logo_offset is not None:
            off = logo_offset
            length = logo_len
        else:
            off = data_offset
            length = len(data)
            padded = data + b"\x00" * (align(len(data), SECTOR_SIZE) - len(data))
            payload += padded
            data_offset += len(padded) // SECTOR_SIZE
            if name in ("logo.bmp", "logo_kernel.bmp"):
                logo_offset = off
                logo_len = length

        entry = bytearray(SECTOR_SIZE)
        name_bytes = name.encode("ascii")[:255]
        struct.pack_into("<4s256sII", entry, 0, b"ENTR", name_bytes, off, length)
        table += entry

    return bytes(hdr) + bytes(table) + bytes(payload)


def build_boot_img(
    kernel: bytes,
    ramdisk: bytes,
    dtb: bytes,
    cmdline: str = "",
    logo: bytes | None = None,
) -> bytes:
    second = build_rsce(dtb, logo)

    hdr = bytearray(PAGE_SIZE)
    struct.pack_into(
        "<8s10I",
        hdr,
        0,
        b"ANDROID!",
        len(kernel),
        KERNEL_ADDR,
        len(ramdisk),
        RAMDISK_ADDR,
        len(second),
        SECOND_ADDR,
        TAGS_ADDR,
        PAGE_SIZE,
        0,  # unused
        0,  # os_version
    )
    cmdline_bytes = cmdline.encode("ascii")[:511]
    hdr[64 : 64 + len(cmdline_bytes)] = cmdline_bytes

    sha = hashlib.sha1()
    for part in (kernel, ramdisk, second):
        sha.update(part)
        sha.update(struct.pack("<I", len(part)))
    hdr[576:596] = sha.digest()

    out = bytearray()
    out += hdr
    out += kernel + b"\x00" * (align(len(kernel), PAGE_SIZE) - len(kernel))
    if ramdisk:
        out += ramdisk + b"\x00" * (align(len(ramdisk), PAGE_SIZE) - len(ramdisk))
    out += second + b"\x00" * (align(len(second), PAGE_SIZE) - len(second))
    return bytes(out)


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--kernel", required=True, type=Path)
    p.add_argument("--dtb", required=True, type=Path)
    p.add_argument("--ramdisk", type=Path, default=None)
    p.add_argument("--logo", type=Path, default=None, help="Optional BMP logo embedded as logo.bmp and logo_kernel.bmp in RSCE")
    p.add_argument("--cmdline", default="")
    p.add_argument("--out", required=True, type=Path)
    args = p.parse_args()

    kernel = args.kernel.read_bytes()
    dtb = args.dtb.read_bytes()
    logo = args.logo.read_bytes() if args.logo else None
    if args.ramdisk:
        ramdisk = args.ramdisk.read_bytes()
    else:
        # Rockchip 2014.10 bootrk rejects ramdisk_size == 0; emit an empty gzipped newc cpio
        import gzip
        empty_cpio = (
            b"070701" + b"00000000" * 11 + b"0000000b" + b"00000000" + b"TRAILER!!!\x00"
        )
        empty_cpio += b"\x00" * (align(len(empty_cpio), 4) - len(empty_cpio))
        ramdisk = gzip.compress(empty_cpio)

    img = build_boot_img(kernel, ramdisk, dtb, args.cmdline, logo)
    args.out.write_bytes(img)
    print(f"Wrote {args.out} ({len(img)} bytes, {len(img) / 1024 / 1024:.2f} MiB)")


if __name__ == "__main__":
    main()
