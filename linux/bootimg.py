#!/usr/bin/env python3
"""Android boot image header parser (v0-v4), read-only.

    linux/bootimg.py BOOTIMG

Layouts follow the on-disk references: boot_img_hdr_v1 in
a71-mainline/linux-android/init/sar_ramdisk/bootimg.h (v0/v1 common
part, header_size at 1644) and the v2 extension in
a71-mainline/tmp/make_bootimg_min.py (dtb_size at 1648, dtb_addr at
1652, header 1660). v3/v4 use the AOSP layout: kernel/ramdisk sizes
and addrs, os_version, page_size, header_version, 1536-byte cmdline,
signature_size (total 1576).

Sections follow the header page in order kernel, ramdisk, second,
recovery_dtbo (v1+), dtb (v2+), each page-aligned. Malformed headers
refuse by name with rc 1, pack.py style. Join into a harvest with
linux/harvest.py DTB --bootimg BOOTIMG.
"""
import argparse
import json
import struct
import sys

MAGIC = b"ANDROID!"
COMMON = 1632  # through extra_cmdline


class Refusal(Exception):
    pass


def os_version_decode(word):
    return {
        "raw": word,
        "version": f"{(word >> 25) & 0x7F}.{(word >> 18) & 0x7F}.{(word >> 11) & 0x7F}",
        "patch_level": f"{2000 + ((word >> 4) & 0x7F)}-{(word & 0xF):02d}",
    }


def cstring(raw):
    return raw.split(b"\0")[0].decode("utf-8", "replace")


def page_count(size, page):
    return ((size + page - 1) // page) * page


def parse_bootimg(data, name):
    if len(data) < 48:
        raise Refusal(f"{name}: truncated boot image header ({len(data)} of 48 bytes)")
    if data[:8] != MAGIC:
        raise Refusal(f"{name}: bad boot image magic {data[:8]!r}, want ANDROID!")
    word40, = struct.unpack_from("<I", data, 40)
    info = {"source": name, "file_size": len(data)}
    if word40 in (3, 4):
        # v3/v4 layout; the version word there sits at offset 32.
        if len(data) < 36:
            raise Refusal(f"{name}: truncated v3 boot image header")
        hv32, = struct.unpack_from("<I", data, 32)
        if hv32 != word40:
            raise Refusal(
                f"{name}: header version word@40={word40} disagrees with "
                f"v3 header_version@32={hv32} (vendor-zeroed header?)")
        (kernel_size, kernel_addr, ramdisk_size, ramdisk_addr,
         os_version, page_size, header_version) = struct.unpack_from("<7I", data, 8)
        if len(data) < 1576:
            raise Refusal(f"{name}: truncated v4 boot image header ({len(data)} of 1576 bytes)")
        cmdline = cstring(data[36:36 + 1536])
        sig_size = struct.unpack_from("<I", data, 1572)[0]
        info.update({
            "format": "v3" if header_version == 3 else "v4",
            "header_version": header_version,
            "header_size": 1576,
            "kernel_size": kernel_size, "kernel_addr": kernel_addr,
            "ramdisk_size": ramdisk_size, "ramdisk_addr": ramdisk_addr,
            "second_size": 0, "second_addr": 0, "tags_addr": 0,
            "page_size": page_size, "os_version": os_version_decode(os_version),
            "name": "", "cmdline": cmdline, "signature_size": sig_size,
            "recovery_dtbo_size": 0, "recovery_dtbo_offset": 0,
            "dtb_size": 0, "dtb_addr": 0,
        })
    elif word40 in (0, 1, 2):
        version = word40
        if len(data) < COMMON:
            raise Refusal(f"{name}: truncated boot image header ({len(data)} of {COMMON} bytes)")
        (kernel_size, kernel_addr, ramdisk_size, ramdisk_addr, second_size,
         second_addr, tags_addr, page_size, _hv, os_version) = \
            struct.unpack_from("<10I", data, 8)
        rec_size = rec_off = header_size = dtb_size = dtb_addr = 0
        header_len = COMMON
        if version >= 1:
            if len(data) < 1648:
                raise Refusal(f"{name}: truncated v1 boot image header ({len(data)} of 1648 bytes)")
            rec_size, rec_off, header_size_v1 = struct.unpack_from("<IQI", data, 1632)
            header_size = header_size_v1
            header_len = 1648
        if version >= 2:
            if len(data) < 1660:
                raise Refusal(f"{name}: truncated v2 boot image header ({len(data)} of 1660 bytes)")
            dtb_size, dtb_addr = struct.unpack_from("<IQ", data, 1648)
            header_len = 1660
        info.update({
            "format": f"v{version}",
            "header_version": version,
            "header_size": header_len,
            "kernel_size": kernel_size, "kernel_addr": kernel_addr,
            "ramdisk_size": ramdisk_size, "ramdisk_addr": ramdisk_addr,
            "second_size": second_size, "second_addr": second_addr,
            "tags_addr": tags_addr, "page_size": page_size,
            "os_version": os_version_decode(os_version),
            "name": cstring(data[48:64]),
            "cmdline": cstring(data[64:576]) + cstring(data[608:1632]),
            "signature_size": 0,
            "recovery_dtbo_size": rec_size, "recovery_dtbo_offset": rec_off,
            "dtb_size": dtb_size, "dtb_addr": dtb_addr,
        })
        if version >= 1 and header_size not in (0, header_len):
            raise Refusal(
                f"{name}: v{version} header_size field {header_size} "
                f"disagrees with the v{version} layout size {header_len}")
    else:
        raise Refusal(f"{name}: unknown boot image header version word {word40} at offset 40")

    page = info["page_size"]
    if page < 512 or page & (page - 1):
        raise Refusal(f"{name}: page_size {page} is not a power of two >= 512")
    sections = []
    at = page
    for key, size_key in (("kernel", "kernel_size"), ("ramdisk", "ramdisk_size"),
                          ("second", "second_size"), ("recovery_dtbo", "recovery_dtbo_size"),
                          ("dtb", "dtb_size")):
        size = info[size_key]
        if size:
            sections.append({"name": key, "offset": at, "size": size})
            at += page_count(size, page)
        else:
            sections.append({"name": key, "offset": 0, "size": 0})
    info["sections"] = sections
    end = at if any(s["size"] for s in sections) else page
    info["sections_end"] = end
    if end > len(data):
        bad = next(s["name"] for s in sections
                   if s["size"] and s["offset"] + page_count(s["size"], page) > len(data))
        raise Refusal(f"{name}: {bad} section runs past end of file "
                      f"(sections end {end}, file {len(data)})")
    return info


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("bootimg")
    args = parser.parse_args(argv)
    try:
        with open(args.bootimg, "rb") as handle:
            data = handle.read()
    except OSError as exc:
        print(f"linux/bootimg: refusal: {args.bootimg}: {exc.strerror or exc}",
              file=sys.stderr)
        return 1
    try:
        info = parse_bootimg(data, args.bootimg)
    except Refusal as exc:
        print(f"linux/bootimg: refusal: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(info, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
