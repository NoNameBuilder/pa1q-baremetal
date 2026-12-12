#!/usr/bin/env python3
"""Synthetic-fixture test for btparse.py, modeled on the shipped blobs.

Builds the two shapes the pa1q BT firmware actually comes in:
  - hmtbtfw20.tlv shape: type-1 word, 24-byte patch header, payload
    carrying the BTFW. build string;
  - hmtnv20.bXX shape: type-2 word, tag sequence (build string tag,
    BD-address tag, HCI tag) filling the file exactly;
plus the type-4 wrapped NVM set btqca.c accepts. Then refuses, by
name: an ELF patch, a truncated header, an unknown type, a declared
length that does not fill the file, patch data past EOF, a tag past
the NVM end, trailing bytes after the last tag, and a type-4 header
wrapping something that is not an NVM. The CLI extraction path is
checked byte for byte.
"""
import importlib.util
import os
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "btparse.py")

spec = importlib.util.spec_from_file_location("btparse", TOOL)
btparse = importlib.util.module_from_spec(spec)
spec.loader.exec_module(btparse)


def word(ftype, length):
    return struct.pack("<I", (length << 8) | ftype)


def patch_blob(payload, total_adjust=0):
    body_len = 24 + len(payload)
    patch_hdr = struct.pack(
        "<IIBBBBHHHHI", body_len - 32 + total_adjust, len(payload),
        1, 0, 3, 0, 0x19, 0x200, 0x7C95, 0, 0)
    return word(1, body_len) + patch_hdr + payload


def tag(tag_id, payload):
    return struct.pack("<HHII", tag_id, len(payload), 0, 0) + payload


def nvm_blob(tags, wrap=False):
    body = b"".join(tags)
    inner = word(2, len(body)) + body
    if wrap:
        return word(4, len(inner)) + inner
    return inner


PAYLOAD = b"BTFW.HAMILTON_C.2.0.1-00353-PATCHZ-2.90463.38\0" + \
    bytes(16) + bytes(range(200))
BD_ADDR = bytes.fromhex("ad5a00000000")
HCI_TAG = bytes([0x01, 0x02, 0x03, 0x04, 0x05, 0x06])


def refused(data, needle):
    try:
        btparse.parse(data)
    except btparse.FwError as error:
        assert needle in str(error), (needle, str(error))
        return
    raise AssertionError("parse accepted a file that must refuse: %s"
                         % needle)


def main():
    blob = patch_blob(PAYLOAD)
    info = btparse.parse(blob)
    assert info["type_name"] == "patch"
    p = info["patch"]
    assert p["total_size"] == len(blob) - 4 - 32
    assert p["data_length"] == len(PAYLOAD)
    assert p["format_version"] == 1 and p["signature"] == 0
    assert p["download_mode"] == 3
    assert p["product_id"] == 0x19 and p["rom_build"] == 0x200
    assert p["patch_version"] == 0x7C95 and p["entry"] == 0
    assert any(text.startswith("BTFW.HAMILTON_C.2.0.1")
               for _at, text in info["strings"])
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "hmtbtfw20.tlv")
        out = os.path.join(tmp, "out")
        open(src, "wb").write(blob)
        run = subprocess.run([sys.executable, TOOL, src,
                              "--extract", out],
                             capture_output=True, text=True)
        assert run.returncode == 0, run.stderr
        assert "TLV patch length=" in run.stdout
        assert "download_mode=3" in run.stdout
        assert open(os.path.join(out, "patch-data.bin"),
                    "rb").read() == PAYLOAD

    tags = [tag(1, b"BTFW.TEST.1\0" + bytes(52)), tag(2, BD_ADDR),
            tag(17, HCI_TAG), tag(36, b"P" * 60)]
    blob = nvm_blob(tags)
    info = btparse.parse(blob)
    assert info["type_name"] == "nvm" and not info["wrapped"]
    assert [t["id"] for t in info["tags"]] == [1, 2, 17, 36]
    assert info["tags"][1]["len"] == 6
    assert any(text == "BTFW.TEST.1" for _at, text in info["strings"])
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "hmtnv20.b20")
        out = os.path.join(tmp, "out")
        open(src, "wb").write(blob)
        run = subprocess.run([sys.executable, TOOL, src,
                              "--extract", out],
                             capture_output=True, text=True)
        assert run.returncode == 0, run.stderr
        assert "TLV nvm length=" in run.stdout and "tags=4" in run.stdout
        assert open(os.path.join(out, "tag002-0x0050.bin"),
                    "rb").read() == BD_ADDR
        assert open(os.path.join(out, "tag036-0x0074.bin"),
                    "rb").read() == b"P" * 60

    # Type-4 wrapped NVM set: same tags, one enclosing header.
    info = btparse.parse(nvm_blob(tags, wrap=True))
    assert info["type_name"] == "nvm" and info["wrapped"]
    assert [t["id"] for t in info["tags"]] == [1, 2, 17, 36]

    # ELF patch (.mbn shape): refused by name.
    refused(b"\x7fELF\x01\x01\x01\x00" + bytes(48), "ELF patch")
    # Truncated header, unknown type.
    refused(b"\x01\x02", "truncated TLV header")
    refused(word(9, 4) + bytes(4), "unknown TLV type 9")
    # Declared length does not fill the file (patch and NVM).
    bad = bytearray(patch_blob(PAYLOAD))
    struct.pack_into("<I", bad, 0, (10 << 8) | 1)
    refused(bytes(bad), "does not fill the file")
    bad = bytearray(nvm_blob(tags))
    struct.pack_into("<I", bad, 0, (10 << 8) | 2)
    refused(bytes(bad), "does not fill the file")
    # Patch header truncated, patch data past EOF.
    refused(word(1, 10) + bytes(10), "truncated patch header")
    body = struct.pack("<IIBBBBHHHHI", 0, 0x1000, 1, 0, 0, 0,
                       0x19, 0x200, 1, 0, 0)
    refused(word(1, 24 + 8) + body + bytes(8),
            "runs past end of file")
    # Tag past the NVM end, and trailing bytes after the last tag.
    over = tag(1, b"")[:-12] + struct.pack("<HHII", 9, 0x100, 0, 0) + \
        bytes(4)
    refused(word(2, len(over)) + over, "runs past end of NVM")
    trail = bytearray(nvm_blob(tags) + bytes(5))
    struct.pack_into("<I", trail, 0, ((len(trail) - 4) << 8) | 2)
    refused(bytes(trail), "trailing bytes after last tag")
    # Type-4 header wrapping a patch, not an NVM.
    inner_patch = patch_blob(PAYLOAD)
    refused(word(4, len(inner_patch)) + inner_patch, "not an NVM")

    # CLI refuses the same way, rc 1, naming the file.
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "msbtfw11.mbn")
        open(src, "wb").write(b"\x7fELF\x01\x01\x01\x00" + bytes(48))
        run = subprocess.run([sys.executable, TOOL, src],
                             capture_output=True, text=True)
        assert run.returncode == 1, run.stdout
        assert "FAIL" in run.stderr and "ELF patch" in run.stderr

    print("bt-fw: pass")
    return 0


if __name__ == "__main__":
    sys.exit(main())
