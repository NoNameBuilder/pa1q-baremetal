#!/usr/bin/env python3
"""Pack a Linux boot payload: arm64 kernel Image + DTB + optional initramfs.

    linux/pack.py IMAGE DTB [--initramfs PATH] --output PAYLOAD
    linux/pack.py --verify PAYLOAD

One deterministic blob for the loader. There is no timestamp and no
padding randomness: identical inputs always produce identical bytes.
Sections are laid out in fixed order (header, Image, DTB, initramfs),
each starting on an 8-byte boundary, zero padded between sections.

Header (128 bytes, little endian), magic "PA1QLIN1":

    offset  size  field
    0       8     magic "PA1QLIN1"
    8       4     header_size (128)
    12      4     version (1)
    16      8     image_offset
    24      8     image_size        (file bytes stored)
    32      8     image_text_offset (from the Image header)
    40      8     image_span        (Image header image_size, may be 0)
    48      8     dtb_offset
    56      8     dtb_size          (DTB totalsize bytes stored)
    64      8     initrd_offset     (0 when absent)
    72      8     initrd_size       (0 when absent)
    80      8     total_size
    88      8     align             (section alignment, 8)
    96      32    reserved, zero

Validation follows the upstream mainline tree's
Documentation/arch/arm64/booting.rst (a71-mainline 6.18.66 on disk):
Image header magic 0x644d5241 at offset 56 (booting.rst:88),
text_offset is the load offset from a 2MB-aligned base
(booting.rst:138-140), the DTB sits on an 8-byte boundary and is
at most 2MB (booting.rst:53-54), an initrd must share a 1GB-aligned
window with the Image (booting.rst:148-150), and x0 = DTB physical
address at entry (booting.rst:165). The android15-6.6 copy on disk
wording is identical at its :50-51,85,135-136,162. This packer only
assembles and checks the blob; placing it in RAM and jumping is the
loader's job.
"""
import argparse
import json
import struct
import sys

MAGIC = b"PA1QLIN1"
HEADER_SIZE = 128
ALIGN = 8
IMAGE_HDR = 64
IMAGE_MAGIC = 0x644D5241  # "ARM\x64", little endian at offset 56
DTB_MAGIC = 0xD00DFEED
DTB_MAX = 2 * 1024 * 1024


class Refusal(Exception):
    pass


def align_up(value, align):
    return (value + align - 1) // align * align


def check_image(data, name):
    if len(data) < IMAGE_HDR:
        raise Refusal(f"{name}: truncated Image header ({len(data)} of 64 bytes)")
    magic, = struct.unpack_from("<I", data, 56)
    if magic != IMAGE_MAGIC:
        raise Refusal(f"{name}: bad Image magic 0x{magic:08x}, want 0x{IMAGE_MAGIC:08x}")
    text_offset, image_size, flags = struct.unpack_from("<QQQ", data, 8)
    if flags & 1:
        raise Refusal(f"{name}: big-endian kernel flag set, only little-endian supported")
    if text_offset & 0xFFF:
        raise Refusal(f"{name}: text_offset 0x{text_offset:x} is not page aligned")
    if text_offset >= 2 * 1024 * 1024:
        raise Refusal(f"{name}: text_offset 0x{text_offset:x} reaches past the 2MB placement base")
    if image_size and image_size < len(data):
        raise Refusal(f"{name}: header image_size {image_size} is smaller than the file ({len(data)})")
    return text_offset, image_size


def check_dtb(data, name):
    if len(data) < 40:
        raise Refusal(f"{name}: truncated DTB header ({len(data)} of 40 bytes)")
    fields = struct.unpack_from(">10I", data, 0)
    magic, totalsize = fields[0], fields[1]
    off_struct, off_strings = fields[2], fields[3]
    size_strings, size_struct = fields[8], fields[9]
    if magic != DTB_MAGIC:
        raise Refusal(f"{name}: bad DTB magic 0x{magic:08x}, want 0xd00dfeed")
    if totalsize > DTB_MAX:
        raise Refusal(f"{name}: DTB totalsize {totalsize} exceeds the 2MB boot limit")
    if totalsize < 40 or totalsize > len(data):
        raise Refusal(f"{name}: DTB totalsize {totalsize} outside the file ({len(data)} bytes)")
    if off_struct > totalsize or size_struct > totalsize - off_struct:
        raise Refusal(f"{name}: DTB structure block outside totalsize")
    if off_strings > totalsize or size_strings > totalsize - off_strings:
        raise Refusal(f"{name}: DTB strings block outside totalsize")
    return totalsize


def layout(sizes):
    """Section offsets for [image, dtb, initrd?]; disjoint by construction."""
    offsets = []
    at = HEADER_SIZE
    for size in sizes:
        if at % ALIGN:
            raise Refusal("internal: unaligned section offset")
        offsets.append(at)
        at += align_up(size, ALIGN)
    spans = sorted(zip(offsets, sizes))
    for (start, size), (nxt, _) in zip(spans, spans[1:]):
        if start + size > nxt:
            raise Refusal("internal: overlapping sections")
    return offsets, at


def read_named(path, what):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError as exc:
        raise Refusal(f"{what} {path}: {exc.strerror or exc}")


def pack(image_path, dtb_path, initrd_path):
    image = read_named(image_path, "image")
    dtb_raw = read_named(dtb_path, "dtb")
    text_offset, image_span = check_image(image, image_path)
    dtb_size = check_dtb(dtb_raw, dtb_path)
    dtb = dtb_raw[:dtb_size]
    initrd = b""
    if initrd_path:
        initrd = read_named(initrd_path, "initramfs")
        if not initrd:
            raise Refusal(f"{initrd_path}: empty initramfs")
    sizes = [len(image), len(dtb)] + ([len(initrd)] if initrd else [])
    offsets, total = layout(sizes)
    header = bytearray(HEADER_SIZE)
    header[0:8] = MAGIC
    struct.pack_into("<II", header, 8, HEADER_SIZE, 1)
    struct.pack_into("<QQQQQQQQQ", header, 16,
                     offsets[0], len(image), text_offset, image_span,
                     offsets[1], len(dtb),
                     offsets[2] if initrd else 0, len(initrd), total)
    struct.pack_into("<Q", header, 88, ALIGN)
    blob = bytearray(total)
    blob[:HEADER_SIZE] = header
    for offset, data in zip(offsets, [image, dtb] + ([initrd] if initrd else [])):
        blob[offset:offset + len(data)] = data
    return bytes(blob)


def verify(data, name):
    if len(data) < HEADER_SIZE:
        raise Refusal(f"{name}: truncated payload header ({len(data)} of 128 bytes)")
    if data[:8] != MAGIC:
        raise Refusal(f"{name}: bad payload magic, want PA1QLIN1")
    header_size, version = struct.unpack_from("<II", data, 8)
    if header_size != HEADER_SIZE or version != 1:
        raise Refusal(f"{name}: unsupported payload header size {header_size} version {version}")
    (image_off, image_size, text_offset, image_span, dtb_off, dtb_size,
     initrd_off, initrd_size, total) = struct.unpack_from("<QQQQQQQQQ", data, 16)
    align, = struct.unpack_from("<Q", data, 88)
    if align != ALIGN:
        raise Refusal(f"{name}: payload alignment {align}, want {ALIGN}")
    if total != len(data):
        raise Refusal(f"{name}: header total_size {total} != file size {len(data)}")
    sections = [("image", image_off, image_size), ("dtb", dtb_off, dtb_size)]
    if initrd_size:
        sections.append(("initrd", initrd_off, initrd_size))
    elif initrd_off:
        raise Refusal(f"{name}: initrd offset set with zero size")
    spans = sorted((off, off + size) for _, off, size in sections)
    for _, off, size in sections:
        if size == 0 or off % ALIGN or off + size > total:
            raise Refusal(f"{name}: {off} section outside the payload")
    for (_, end), (start, _) in zip(spans, spans[1:]):
        if end > start:
            raise Refusal(f"{name}: overlapping sections in payload")
    if spans[0][0] < HEADER_SIZE:
        raise Refusal(f"{name}: a section overlaps the payload header")
    check_image(data[image_off:image_off + image_size], "stored image")
    if check_dtb(data[dtb_off:dtb_off + dtb_size], "stored dtb") != dtb_size:
        raise Refusal(f"{name}: stored DTB totalsize disagrees with the header")
    return {"image_offset": image_off, "image_size": image_size,
            "text_offset": text_offset, "image_span": image_span,
            "dtb_offset": dtb_off, "dtb_size": dtb_size,
            "initrd_offset": initrd_off, "initrd_size": initrd_size,
            "total_size": total}


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("image", nargs="?")
    parser.add_argument("dtb", nargs="?")
    parser.add_argument("--initramfs")
    parser.add_argument("--output", "-o")
    parser.add_argument("--verify", metavar="PAYLOAD",
                        help="check a packed payload and print its header as JSON")
    args = parser.parse_args(argv)
    try:
        if args.verify:
            info = verify(read_named(args.verify, "payload"), args.verify)
            print(json.dumps(info, indent=2, sort_keys=True))
            return 0
        if not args.image or not args.dtb:
            parser.error("IMAGE and DTB are required (or use --verify PAYLOAD)")
        if not args.output:
            parser.error("--output is required")
        blob = pack(args.image, args.dtb, args.initramfs)
        with open(args.output, "wb") as handle:
            handle.write(blob)
        print(f"linux/pack: wrote {args.output} ({len(blob)} bytes)")
        return 0
    except Refusal as exc:
        print(f"linux/pack: refusal: {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"linux/pack: refusal: {args.output or 'output'}: {exc.strerror or exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
