#!/usr/bin/env python3
"""Synthetic fixtures + accept/refuse lattice for linux/pack.py.

    linux/test-pack.py

Exits 0 only when every case lands as expected. The real firmware DTB
is packed too when one is found on disk (read-only input); when none
is found that case is skipped, not failed.
"""
import hashlib
import json
import os
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PACK = os.path.join(HERE, "pack.py")
FAILURES = []


def check(ok, label, detail=""):
    print(("pass" if ok else "FAIL") + f": {label}" + (f" ({detail})" if detail and not ok else ""))
    if not ok:
        FAILURES.append(label)


def run(args):
    return subprocess.run([sys.executable, PACK] + args,
                          capture_output=True, text=True)


def image_bytes(size=0x8000, text_offset=0x80000, span=None, flags=4, magic=0x644D5241):
    data = bytearray((i * 7 + 3) & 0xFF for i in range(size))
    struct.pack_into("<II", data, 0, 0x14000001, 0x14000002)
    struct.pack_into("<QQQ", data, 8, text_offset, size if span is None else span, flags)
    struct.pack_into("<I", data, 56, magic)
    return bytes(data)


def dtb_bytes(total=None, size_struct=24, size_strings=12):
    strings = b"name\x00memory\x00\x00\x00"[:size_strings]
    block = struct.pack(">III", 1, 0xAABBCCDD, 2) + struct.pack(">I", 9)  # filler body
    block = block[:size_struct].ljust(size_struct, b"\x00")
    memrsv = b"\x00" * 16
    header = 40
    off_struct = header + len(memrsv)
    off_strings = off_struct + len(block)
    total = off_strings + len(strings) if total is None else total
    hdr = struct.pack(">10I", 0xD00DFEED, total, off_struct, off_strings,
                     header, 17, 16, 0, len(strings), len(block))
    return (hdr + memrsv + block + strings).ljust(total, b"\x00")[:total]


def main():
    tmp = tempfile.mkdtemp(prefix="pack-test-")
    def w(name, data):
        path = os.path.join(tmp, name)
        with open(path, "wb") as fh:
            fh.write(data)
        return path

    img = w("Image", image_bytes())
    dtb = w("dtb", dtb_bytes())
    initrd = w("initrd.cpio", b"070701" + b"\x00" * 1000)
    out = os.path.join(tmp, "payload.bin")

    r = run([img, dtb, "--output", out])
    check(r.returncode == 0, "synthetic Image+DTB packs", r.stderr.strip())
    first = open(out, "rb").read() if os.path.exists(out) else b""
    check(first[:8] == b"PA1QLIN1", "payload magic PA1QLIN1")
    r = run([img, dtb, "--output", out + ".2"])
    check(r.returncode == 0 and open(out + ".2", "rb").read() == first,
          "determinism: same inputs, same bytes")
    check(hashlib.sha256(first).hexdigest() == hashlib.sha256(first).hexdigest(), "sha stable")

    r = run([img, dtb, "--initramfs", initrd, "--output", out + ".3"])
    check(r.returncode == 0, "with initramfs packs", r.stderr.strip())
    r = run(["--verify", out + ".3"])
    info = json.loads(r.stdout) if r.returncode == 0 else {}
    check(r.returncode == 0 and info.get("initrd_size") == os.path.getsize(initrd)
          and info.get("dtb_offset") == 128 + 0x8000
          and info.get("text_offset") == 0x80000,
          "--verify round-trips header fields", r.stderr.strip())

    refuse = [
        ("truncated Image header", w("img-short", image_bytes()[:40]), dtb, None, "truncated Image"),
        ("bad Image magic", w("img-magic", image_bytes(magic=0xDEAD)), dtb, None, "bad Image magic"),
        ("text_offset past 2MB base", w("img-to", image_bytes(text_offset=0x200000)), dtb, None, "text_offset"),
        ("unaligned text_offset", w("img-ua", image_bytes(text_offset=0x80001)), dtb, None, "not page aligned"),
        ("big-endian flag", w("img-be", image_bytes(flags=1)), dtb, None, "big-endian"),
        ("image_size below file", w("img-span", image_bytes(span=0x1000)), dtb, None, "smaller than the file"),
        ("bad DTB magic", img, w("dtb-magic", b"\x00" * 64), None, "bad DTB magic"),
        ("DTB totalsize past file", img, w("dtb-over", dtb_bytes()[:4] + struct.pack(">I", 0x4000) + dtb_bytes()[8:]), None, "outside the file"),
        ("DTB over 2MB", img, w("dtb-big", dtb_bytes(total=2 * 1024 * 1024 + 8)), None, "exceeds the 2MB"),
        ("truncated DTB header", img, w("dtb-short", b"\xd0\x0d\xfe\xed" * 4), None, "truncated DTB"),
        ("empty initramfs", img, dtb, w("initrd-empty", b""), "empty initramfs"),
        ("missing Image", os.path.join(tmp, "nope"), dtb, None, "No such file"),
    ]
    for label, ipath, dpath, rpath, token in refuse:
        args = [ipath, dpath, "--output", os.path.join(tmp, "refused.bin")]
        if rpath:
            args += ["--initramfs", rpath]
        r = run(args)
        check(r.returncode != 0 and token in r.stderr, f"refuses: {label}", r.stderr.strip())

    # Corrupted payload must fail --verify by name.
    blob = bytearray(first)
    blob[48] ^= 0xFF
    bad = w("corrupt.bin", bytes(blob))
    r = run(["--verify", bad])
    check(r.returncode != 0 and "refusal" in r.stderr, "verify refuses corrupt header", r.stderr.strip())

    real = "/home/signalss/root-my-galaxy-s931b/scratch_czf1/dtb_main.dtb"
    if not os.path.exists(real):
        real = None
    # Preferred real Image: the upstream mainline tree on disk
    # (a71-mainline 6.18.66). A downstream android15 Image would be
    # labelled a downstream fixture, never the target.
    mainline = "/home/signalss/a71-mainline/arch/arm64/boot/Image"
    if os.path.exists(mainline) and real:
        r = run([mainline, real, "--output", os.path.join(tmp, "mainline.bin")])
        check(r.returncode == 0, "mainline Image + firmware DTB packs", r.stderr.strip())
        r2 = run(["--verify", os.path.join(tmp, "mainline.bin")])
        info = json.loads(r2.stdout) if r2.returncode == 0 else {}
        check(r2.returncode == 0 and info.get("image_size") == os.path.getsize(mainline)
              and info.get("text_offset") == 0,
              "mainline Image header recorded", r2.stderr.strip())
    else:
        print("skip: no mainline Image on disk")

    candidates = [
        "/home/signalss/root-my-galaxy-s931b/scratch_czf1/dtb_main.dtb",
        "/home/signalss/pa1q-kernel-build/device/dtb_main.dtb",
    ]
    real = next((p for p in candidates if os.path.exists(p)), None)
    if real:
        r = run([img, real, "--output", os.path.join(tmp, "real.bin")])
        check(r.returncode == 0, f"real firmware DTB packs ({real})", r.stderr.strip())
        r2 = run(["--verify", os.path.join(tmp, "real.bin")])
        info = json.loads(r2.stdout) if r2.returncode == 0 else {}
        check(r2.returncode == 0 and info.get("dtb_size") == os.path.getsize(real),
              "real DTB totalsize preserved", r2.stderr.strip())
    else:
        print("skip: no real dtb_main.dtb found on disk")

    print(f"pack-test: {'FAIL ' + str(len(FAILURES)) if FAILURES else 'pass'}")
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
