#!/usr/bin/env python3
"""Synthetic-fixture test for fwparse.py, modeled on the shipped blobs.

Builds the two shapes the pa1q firmware actually comes in:
  - amss20.bin shape: ELF32, no sections, several LOADs (one with
    paddr != vaddr), a NULL header segment, version strings inside;
  - bdwlan.elf shape: one LOAD and named sections (.data/.shstrtab).
Then refuses, by name: non-ELF (the regdb.bin shape), ELF64, a program
header table past EOF, a LOAD past EOF, filesz > memsz, a bad
e_shstrndx, an unterminated section name, and a section past EOF.
The CLI extraction path is checked byte for byte.
"""
import importlib.util
import os
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "fwparse.py")

spec = importlib.util.spec_from_file_location("fwparse", TOOL)
fwparse = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fwparse)


def ehdr(phnum, shoff=0, shnum=0, shstrndx=0, entry=0x1000, machine=40,
         phoff=52):
    ident = b"\x7fELF" + bytes([1, 1, 1, 0]) + bytes(8)
    return ident + struct.pack(
        "<HHIIIIIHHHHHH", 2, machine, 1, entry, phoff, shoff, 0,
        52, 32, phnum, 40 if shnum else 0, shnum, shstrndx)


def phdr(ptype, offset, vaddr, paddr, filesz, memsz, flags=5, align=0x1000):
    return struct.pack("<IIIIIIII", ptype, offset, vaddr, paddr,
                       filesz, memsz, flags, align)


def shdr(name, stype, addr, offset, size):
    return struct.pack("<IIIIIIIIII", name, stype, 0, addr, offset,
                       size, 0, 0, 1, 0)


def amss_shape():
    seg1 = b"A" * 16
    seg2 = b"IMAGE_VARIANT_STRING=7850.test\0" + b"B" * 8
    header = ehdr(3, entry=0x1792000)
    phdrs = b"".join([
        phdr(0, 0, 0, 0, 0xB4, 0, flags=0),              # Qualcomm NULL
        phdr(1, 0x1000, 0x2000, 0x2000, len(seg1), len(seg1)),
        phdr(1, 0x2000, 0x3000, 0x800, len(seg2), len(seg2), flags=6),
    ])
    blob = bytearray(0x2000 + len(seg2))
    blob[:len(header) + len(phdrs)] = header + phdrs
    blob[0x1000:0x1000 + len(seg1)] = seg1
    blob[0x2000:0x2000 + len(seg2)] = seg2
    return bytes(blob), seg1, seg2


def bdwlan_shape():
    payload = bytes(range(64))
    strtab = b"\0.data\0.shstrtab\0"
    shoff = 0x480
    header = ehdr(1, shoff=shoff, shnum=3, shstrndx=2, entry=0x8000)
    phdrs = phdr(1, 0x400, 0x1000, 0x1000, len(payload), len(payload),
                 flags=6, align=0x400)
    secs = b"".join([
        shdr(0, 0, 0, 0, 0),
        shdr(1, 1, 0x1000, 0x400, len(payload)),
        shdr(7, 3, 0, 0x440, len(strtab)),
    ])
    blob = bytearray(shoff + len(secs))
    blob[:len(header) + len(phdrs)] = header + phdrs
    blob[0x400:0x400 + len(payload)] = payload
    blob[0x440:0x440 + len(strtab)] = strtab
    blob[shoff:shoff + len(secs)] = secs
    return bytes(blob), payload


def refused(data, needle):
    try:
        fwparse.parse(data)
    except fwparse.FwError as error:
        assert needle in str(error), (needle, str(error))
        return
    raise AssertionError("parse accepted a file that must refuse: %s"
                         % needle)


def main():
    blob, seg1, seg2 = amss_shape()
    info = fwparse.parse(blob)
    assert info["machine_name"] == "ARM"
    assert info["entry"] == 0x1792000
    assert [s["type_name"] for s in info["segments"]] == \
        ["NULL", "LOAD", "LOAD"]
    assert info["segments"][2]["paddr"] == 0x800
    assert info["segments"][2]["vaddr"] == 0x3000
    assert info["sections"] == []
    assert any(text.startswith("IMAGE_VARIANT_STRING=7850.test")
               for _at, text in info["version_strings"])
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "amss20.bin")
        out = os.path.join(tmp, "out")
        open(src, "wb").write(blob)
        run = subprocess.run([sys.executable, TOOL, src,
                              "--extract", out],
                             capture_output=True, text=True)
        assert run.returncode == 0, run.stderr
        assert "ELF32 LE ARM EXEC" in run.stdout
        assert open(os.path.join(out, "seg01-0x00002000.bin"),
                    "rb").read() == seg1
        assert open(os.path.join(out, "seg02-0x00000800.bin"),
                    "rb").read() == seg2

    blob, payload = bdwlan_shape()
    info = fwparse.parse(blob)
    assert [s["name"] for s in info["sections"]] == \
        ["", ".data", ".shstrtab"]
    assert info["sections"][1]["addr"] == 0x1000
    assert info["sections"][1]["size"] == len(payload)

    # regdb.bin shape: no magic at all.
    refused(b"\x45\x95\x04\x00\x3e\x00\x00AF\x00AF\x00" + bytes(64),
            "not an ELF")
    # ELF64: refused, only the known 32-bit blobs parse.
    bad = bytearray(blob)
    bad[4] = 2
    refused(bytes(bad), "not ELF32")
    # Program header table past EOF.
    refused(ehdr(9) + bytes(32), "program header table runs past")
    # LOAD past EOF, and filesz > memsz.
    def one_load(filesz, memsz, size):
        data = bytearray(0x1000 + size)
        data[:52] = ehdr(1)
        data[52:84] = phdr(1, 0x1000, 0x1000, 0x1000, filesz, memsz)
        return bytes(data)
    refused(one_load(0x100, 0x100, 0), "runs past end of file")
    refused(one_load(0x100, 0x80, 0x200), "filesz")
    # Bad e_shstrndx, unterminated section name, section past EOF.
    data = bytearray(bdwlan_shape()[0])
    struct.pack_into("<H", data, 50, 7)          # e_shstrndx
    refused(bytes(data), "e_shstrndx")
    data = bytearray(bdwlan_shape()[0])
    data[0x440 + 16] = ord("x")                  # last strtab byte, no NUL
    refused(bytes(data), "no NUL")
    data = bytearray(bdwlan_shape()[0])
    shoff = struct.unpack_from("<I", data, 32)[0]
    struct.pack_into("<I", data, shoff + 40 + 20, 0x99999)  # .data size
    refused(bytes(data), "section 1 file range")

    # CLI refuses the same way, rc 1, naming the file.
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "regdb.bin")
        open(src, "wb").write(b"\x45\x95\x04\x00FA\x00FA\x00" + bytes(32))
        run = subprocess.run([sys.executable, TOOL, src],
                             capture_output=True, text=True)
        assert run.returncode == 1, run.stdout
        assert "FAIL" in run.stderr and "not an ELF" in run.stderr

    print("wifi-fw: pass")
    return 0


if __name__ == "__main__":
    sys.exit(main())
