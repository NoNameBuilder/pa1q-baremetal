#!/usr/bin/env python3
"""Inventory and extract the SM-S931B/pa1q Bluetooth firmware TLV blobs.

The stock BT firmware for this board ships as Qualcomm TLV files
(hmtbtfw20.tlv, hmtnv20.b20/b39/b3c): one little-endian word whose low
byte is the type (1 patch, 2 NVM configuration, 4 enclosing header for a
multi-set NVM) and whose upper three bytes are the length of what
follows the word. A patch then carries the 24-byte patch header Linux's
btqca.c reads (total size, data length, format version, signature,
download mode, product id, ROM build, patch version, entry -- btqca.h
``struct tlv_type_patch``), the NVM a sequence of fixed 12-byte tag
headers (id, length, two reserved words) each followed by its payload
(``struct tlv_type_nvm``). btqca sends a patch file verbatim in segments
of at most 243 bytes; this tool validates the same structure strictly
(bounds everywhere, declared length must fill the file exactly) and can
write the patch data, or each NVM tag's payload, out byte for byte.

ELF patches (.mbn, the WCN6750 shape) are refused by name: they are a
different container and nothing here guesses at them.

  btparse.py FILE [--extract DIR]

Exit 0 on a clean parse, 1 on a refused file, 2 on a usage error.
Standard library only.
"""
import os
import struct
import sys

TYPE_NAMES = {1: "patch", 2: "nvm", 4: "enclosing"}
HDR = 4            # sizeof(struct tlv_type_hdr)
PATCH_HDR = 24     # sizeof(struct tlv_type_patch)
NVM_TAG_HDR = 12   # sizeof(struct tlv_type_nvm)
STRING_KEY = b"BTFW."
VENDOR_KEYS = (b"IMAGE_VARIANT_STRING=", b"OEM_IMAGE_VERSION_STRING=",
               b"QC_IMAGE_VERSION_STRING=")


class FwError(Exception):
    pass


def _unpack(fmt, data, offset, what):
    size = struct.calcsize(fmt)
    if offset < 0 or offset + size > len(data):
        raise FwError("%s runs past end of file" % what)
    return struct.unpack_from(fmt, data, offset)


def _declared(word):
    return word & 0xFF, word >> 8


def _parse_nvm_tags(data, start, end):
    """Walk the tag sequence in data[start:end]; it must fill exactly."""
    tags = []
    offset = start
    while offset < end:
        if end - offset < NVM_TAG_HDR:
            raise FwError("%d trailing bytes after last tag at %#x"
                          % (end - offset, offset))
        tag_id, tag_len = _unpack("<HH", data, offset, "NVM tag header")
        data_off = offset + NVM_TAG_HDR
        if data_off + tag_len > end:
            raise FwError("tag %d at %#x runs past end of NVM "
                          "(%d bytes past %#x)"
                          % (tag_id, offset, tag_len, end))
        tags.append({
            "id": tag_id, "len": tag_len,
            "offset": offset, "data_off": data_off,
        })
        offset = data_off + tag_len
    return tags


def find_strings(data):
    """The firmware's own build/version lines, as (offset, text) pairs."""
    found = []
    for key in (STRING_KEY,) + VENDOR_KEYS:
        at = data.find(key)
        while at >= 0 and len(found) < 16:
            end = data.find(b"\0", at)
            if end < 0 or end - at > 256:
                break
            text = data[at:end]
            if all(32 <= byte < 127 for byte in text):
                found.append((at, text.decode("ascii")))
            at = data.find(key, at + 1)
    found.sort()
    return found


def parse(data):
    """Strict TLV parse. Returns a dict of type, patch header, tags."""
    if data[:4] == b"\x7fELF":
        raise FwError("ELF patch (.mbn), not a TLV file; only the "
                      "WCN7850 TLV blobs are known here")
    if len(data) < HDR:
        raise FwError("truncated TLV header (%d bytes)" % len(data))
    word, = _unpack("<I", data, 0, "TLV header")
    ftype, length = _declared(word)
    if ftype == 4:
        # Enclosing header: one more header word, then a type-2 NVM set
        # (btqca.c qca_tlv_check_data, TLV_TYPE_NVM case).
        if length != len(data) - HDR:
            raise FwError("declared length %d does not fill the file "
                          "(%d bytes follow the header)"
                          % (length, len(data) - HDR))
        if len(data) < 2 * HDR:
            raise FwError("truncated enclosing TLV header")
        inner, = _unpack("<I", data, HDR, "inner TLV header")
        itype, ilength = _declared(inner)
        if itype != 2:
            raise FwError("enclosing type-4 header wraps type %d, "
                          "not an NVM (type 2)" % itype)
        if ilength != len(data) - 2 * HDR:
            raise FwError("inner declared length %d does not fill the "
                          "file (%d bytes follow the inner header)"
                          % (ilength, len(data) - 2 * HDR))
        return {
            "type": 2, "type_name": "nvm", "wrapped": True,
            "length": ilength, "patch": None,
            "tags": _parse_nvm_tags(data, 2 * HDR, len(data)),
            "strings": find_strings(data),
        }
    if ftype not in TYPE_NAMES:
        raise FwError("unknown TLV type %d" % ftype)
    if length != len(data) - HDR:
        raise FwError("declared length %d does not fill the file "
                      "(%d bytes follow the header)"
                      % (length, len(data) - HDR))
    if ftype == 1:
        if len(data) < HDR + PATCH_HDR:
            raise FwError("truncated patch header (%d bytes)"
                          % len(data))
        (total_size, data_length, format_version, signature,
         download_mode, _reserved1, product_id, rom_build,
         patch_version, _reserved2, entry) = _unpack(
            "<IIBBBBHHHHI", data, HDR, "patch header")
        data_off = HDR + PATCH_HDR
        if data_off + data_length > len(data):
            raise FwError("patch data (%d bytes at %#x) runs past end "
                          "of file (%#x bytes)"
                          % (data_length, data_off, len(data)))
        return {
            "type": 1, "type_name": "patch", "wrapped": False,
            "length": length,
            "patch": {
                "total_size": total_size, "data_length": data_length,
                "format_version": format_version,
                "signature": signature, "download_mode": download_mode,
                "product_id": product_id, "rom_build": rom_build,
                "patch_version": patch_version, "entry": entry,
                "data_off": data_off,
            },
            "tags": [],
            "strings": find_strings(data),
        }
    return {
        "type": 2, "type_name": "nvm", "wrapped": False,
        "length": length, "patch": None,
        "tags": _parse_nvm_tags(data, HDR, len(data)),
        "strings": find_strings(data),
    }


def show(info):
    if info["patch"] is not None:
        p = info["patch"]
        print("TLV patch length=%d total_size=%d data_length=%d "
              "format_version=%d signature=%#04x download_mode=%d "
              "product_id=%#06x rom_build=%#06x patch_version=%#06x "
              "entry=%#x"
              % (info["length"], p["total_size"], p["data_length"],
                 p["format_version"], p["signature"],
                 p["download_mode"], p["product_id"], p["rom_build"],
                 p["patch_version"], p["entry"]))
    else:
        print("TLV nvm length=%d tags=%d%s"
              % (info["length"], len(info["tags"]),
                 " (type-4 wrapped)" if info["wrapped"] else ""))
        for tag in info["tags"]:
            print("tag %d len=%d off=%#x"
                  % (tag["id"], tag["len"], tag["offset"]))
    for at, text in info["strings"]:
        print("string %#x %s" % (at, text))


def extract(data, info, outdir):
    """Write the patch data, or each NVM tag's payload, to outdir."""
    os.makedirs(outdir, exist_ok=True)
    written = []
    if info["patch"] is not None:
        p = info["patch"]
        path = os.path.join(outdir, "patch-data.bin")
        with open(path, "wb") as handle:
            handle.write(data[p["data_off"]:p["data_off"] +
                              p["data_length"]])
        written.append(path)
    else:
        for tag in info["tags"]:
            name = "tag%03d-%#06x.bin" % (tag["id"], tag["offset"])
            path = os.path.join(outdir, name)
            with open(path, "wb") as handle:
                handle.write(data[tag["data_off"]:tag["data_off"] +
                                  tag["len"]])
            written.append(path)
    return written


USAGE = "usage: btparse.py FILE [--extract DIR]"


def main(argv):
    args = argv[1:]
    extract_dir = None
    files = []
    index = 0
    while index < len(args):
        if args[index] == "--extract":
            if index + 1 >= len(args):
                print(USAGE, file=sys.stderr)
                return 2
            extract_dir = args[index + 1]
            index += 2
        elif args[index].startswith("-"):
            print(USAGE, file=sys.stderr)
            return 2
        else:
            files.append(args[index])
            index += 1
    if len(files) != 1:
        print(USAGE, file=sys.stderr)
        return 2
    try:
        with open(files[0], "rb") as handle:
            data = handle.read()
    except OSError as error:
        print("bt-fw: FAIL: %s" % error, file=sys.stderr)
        return 1
    try:
        info = parse(data)
    except FwError as error:
        print("bt-fw: FAIL: %s: %s" % (files[0], error), file=sys.stderr)
        return 1
    show(info)
    if extract_dir is not None:
        for path in extract(data, info, extract_dir):
            print("extracted %s" % path)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
