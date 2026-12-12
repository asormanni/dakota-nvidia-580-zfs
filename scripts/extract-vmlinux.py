#!/usr/bin/env python3
"""Extract the uncompressed vmlinux ELF payload from a compressed vmlinuz image.

Uses only Python standard library decompressors so it runs inside the minimal
dakota-base runtime image without extra tools (mirroring kernel_elf.py).
"""

import bz2
import lzma
import sys
import zlib


def _try_decompress(name: str, data: bytes) -> bytes | None:
    try:
        if name == "gzip":
            return zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(data)
        if name == "xz":
            return lzma.LZMADecompressor().decompress(data)
        if name == "bz2":
            return bz2.BZ2Decompressor().decompress(data)
    except Exception:
        return None
    return None


def extract_vmlinux(vmlinuz_path: str, out_path: str) -> None:
    with open(vmlinuz_path, "rb") as f:
        data = f.read()

    if data.startswith(b"\x7fELF"):
        with open(out_path, "wb") as out:
            out.write(data)
        return

    signatures = (
        ("gzip", b"\x1f\x8b\x08"),
        ("xz", b"\xfd7zXZ\x00"),
        ("bz2", b"BZh"),
    )

    for name, magic in signatures:
        offset = 0
        while True:
            idx = data.find(magic, offset)
            if idx == -1:
                break
            payload = _try_decompress(name, data[idx:])
            if payload and payload.startswith(b"\x7fELF") and len(payload) > 1024 * 1024:
                with open(out_path, "wb") as out:
                    out.write(payload)
                print(
                    f"==> Extracted vmlinux ({len(payload)} bytes, {name} @ {idx}) "
                    f"from {vmlinuz_path}",
                    file=sys.stderr,
                )
                return
            offset = idx + 1

    print(f"ERROR: Could not extract an ELF vmlinux payload from {vmlinuz_path}", file=sys.stderr)
    sys.exit(1)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <vmlinuz> <vmlinux-out>", file=sys.stderr)
        sys.exit(2)
    extract_vmlinux(sys.argv[1], sys.argv[2])
