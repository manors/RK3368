#!/usr/bin/env python3
"""
Safely patch `bootdelay=0` -> `bootdelay=<0..9>` inside a Rockchip RK3368
LOADER  uboot.img (4 redundant 1 MiB copies) and recompute BOTH the
Rockchip custom CRC32 (poly 0x04c10db7, init 0) and SHA1 header fields.
"""
import argparse
import gzip
import hashlib
import struct
from pathlib import Path

COPY_SIZE = 0x100000
NUM_COPIES = 4
PAYLOAD_OFF = 0x800
NEEDLE_PREFIX = b"bootcmd=bootrk\x00bootdelay="
# SHA256 of the verified stock HiMedia RK3368 U-Boot 2014.10 (Nov 26 2015) image
EXPECTED_ORIG_SHA256 = "3750c172448c50bfb05e5cd0d5983557e83af5c9482008568cce4843dbe39b29"

CRC_TBL = []
for _i in range(256):
    _v = _i << 24
    for _ in range(8):
        _v = ((_v << 1) ^ 0x04C10DB7) & 0xFFFFFFFF if (_v & 0x80000000) else (_v << 1) & 0xFFFFFFFF
    CRC_TBL.append(_v)


def rk_crc32(data: bytes) -> int:
    v = 0
    for b in data:
        v = ((v << 8) ^ CRC_TBL[((v >> 24) ^ b) & 0xFF]) & 0xFFFFFFFF
    return v


def patch_copy(copy: bytearray, new_delay: str) -> bytearray:
    magic, ver, res, load_addr, size, old_crc, hash_len = struct.unpack_from("<8sIIIIII", copy, 0)
    if magic != b"LOADER  ":
        raise ValueError(f"Unexpected magic: {magic!r}")
    if hash_len != 20:
        raise ValueError(f"Unexpected hash_len: {hash_len}")

    payload_old = bytes(copy[PAYLOAD_OFF : PAYLOAD_OFF + size])
    assert rk_crc32(payload_old) == old_crc, "Original CRC32 mismatch!"
    old_hash = hashlib.sha1(payload_old + struct.pack("<III", load_addr, size, hash_len)).digest()
    assert bytes(copy[32:52]) == old_hash, "Original SHA1 mismatch!"

    idx = copy.find(NEEDLE_PREFIX, PAYLOAD_OFF, PAYLOAD_OFF + size)
    if idx < 0:
        raise ValueError("Could not find bootdelay= in default environment")
    digit_off = idx + len(NEEDLE_PREFIX)
    if copy[digit_off + 1] != 0:
        raise ValueError("Expected single-digit bootdelay followed by NUL")

    old_digit = chr(copy[digit_off])
    copy[digit_off] = ord(new_delay)

    # Also bypass board_late_init() forcing bootdelay back to "0":
    #   20e408: b40000c0  cbz x0, 0x20e420  ->  14000006  b 0x20e420
    override_off = PAYLOAD_OFF + (0x20E408 - 0x200000)
    old_insn = struct.unpack_from("<I", copy, override_off)[0]
    if old_insn != 0xB40000C0:
        raise ValueError(f"Unexpected insn at {override_off:#x}: {old_insn:#x}")
    struct.pack_into("<I", copy, override_off, 0x14000006)

    # Force bootdelay inside autoboot_command():
    #   2110ac: b948e834  ldr w20, [x1, #2280]  ->  mov w20, #new_delay
    autoboot_off = PAYLOAD_OFF + (0x2110AC - 0x200000)
    old_ab = struct.unpack_from("<I", copy, autoboot_off)[0]
    if old_ab != 0xB948E834:
        raise ValueError(f"Unexpected insn at {autoboot_off:#x}: {old_ab:#x}")
    new_ab = 0x52800014 | (int(new_delay) << 5)
    struct.pack_into("<I", copy, autoboot_off, new_ab)

    # Require Ctrl+C (0x03) to abort autoboot instead of any byte, so floating
    # UART1 RX noise when the TTL adapter is unplugged never stops at rkboot #:
    # (w19 is already 1 from `mov w19, w0` at 0x2110fc when tstc() != 0)
    #   211108: 52800033  mov w19, #0x1   ->  71000c1f  cmp w0, #0x03
    #   21110c: 52800014  mov w20, #0x0   ->  540001a0  b.eq 0x211140
    #   211110: 14000008  b 0x211130      ->  52800013  mov w19, #0x0
    ctrlc_off = PAYLOAD_OFF + (0x211108 - 0x200000)
    old_ctrlc = struct.unpack_from("<III", copy, ctrlc_off)
    if old_ctrlc != (0x52800033, 0x52800014, 0x14000008):
        raise ValueError(f"Unexpected insns at {ctrlc_off:#x}: {[hex(x) for x in old_ctrlc]}")
    struct.pack_into("<III", copy, ctrlc_off, 0x71000C1F, 0x540001A0, 0x52800013)

    # Skip single-shot zero-delay HDMI HPD check so cold boots do not
    # prematurely fall back to CVBS before the monitor asserts HPD:
    #   221ad0: 37080100  tbnz w0, #1, 0x221af0  ->  14000008  b 0x221af0
    hdmi_hpd_off = PAYLOAD_OFF + (0x221AD0 - 0x200000)
    old_hpd = struct.unpack_from("<I", copy, hdmi_hpd_off)[0]
    if old_hpd != 0x37080100:
        raise ValueError(f"Unexpected insn at {hdmi_hpd_off:#x}: {old_hpd:#x}")
    struct.pack_into("<I", copy, hdmi_hpd_off, 0x14000008)

    # Extend HDMI PHY PLL lock busy-wait timeout (exits immediately once locked):
    #   2224d4: 5284e224  mov w4, #0x2711 (~0.5ms) -> 52a00204  mov w4, #0x100000 (~50ms)
    hdmi_pll_off = PAYLOAD_OFF + (0x2224D4 - 0x200000)
    old_pll = struct.unpack_from("<I", copy, hdmi_pll_off)[0]
    if old_pll != 0x5284E224:
        raise ValueError(f"Unexpected insn at {hdmi_pll_off:#x}: {old_pll:#x}")
    struct.pack_into("<I", copy, hdmi_pll_off, 0x52A00204)

    payload_new = bytes(copy[PAYLOAD_OFF : PAYLOAD_OFF + size])
    new_crc = rk_crc32(payload_new)
    new_hash = hashlib.sha1(payload_new + struct.pack("<III", load_addr, size, hash_len)).digest()

    struct.pack_into("<I", copy, 24, new_crc)
    copy[32:52] = new_hash
    print(
        f"  patched bootdelay {old_digit}->{new_delay} @{digit_off:#x}, "
        f"override @{override_off:#x}, autoboot @{autoboot_off:#x} ({old_ab:#x}->{new_ab:#x}), "
        f"crc {old_crc:#x}->{new_crc:#x}, sha1 {old_hash.hex()[:12]}->{new_hash.hex()[:12]}"
    )
    return copy


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--in", dest="inp", required=True, type=Path)
    p.add_argument("--out", required=True, type=Path)
    p.add_argument("--delay", default="5", choices=[str(i) for i in range(10)])
    p.add_argument(
        "--skip-sha256",
        action="store_true",
        help="Skip strict SHA256 match against the known stock uboot.img",
    )
    args = p.parse_args()

    raw = gzip.decompress(args.inp.read_bytes()) if args.inp.suffix == ".gz" else args.inp.read_bytes()
    if len(raw) != COPY_SIZE * NUM_COPIES:
        raise ValueError(f"Expected {COPY_SIZE * NUM_COPIES} bytes, got {len(raw)}")

    in_sha256 = hashlib.sha256(raw).hexdigest()
    print(f"Input SHA256: {in_sha256}")
    if not args.skip_sha256 and in_sha256 != EXPECTED_ORIG_SHA256:
        raise ValueError(
            f"Input uboot.img SHA256 mismatch!\n"
            f"  got:      {in_sha256}\n"
            f"  expected: {EXPECTED_ORIG_SHA256}\n"
            f"Refusing to patch unknown binary (pass --skip-sha256 only if you verified offsets)."
        )

    out = bytearray()
    for i in range(NUM_COPIES):
        print(f"Copy {i}:")
        out += patch_copy(bytearray(raw[i * COPY_SIZE : (i + 1) * COPY_SIZE]), args.delay)

    args.out.write_bytes(bytes(out))
    print(f"Wrote {args.out} ({len(out)} bytes), sha256={hashlib.sha256(out).hexdigest()}")


if __name__ == "__main__":
    main()
