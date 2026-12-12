#!/usr/bin/env python3
"""Inventory and extract the SM-S931B/pa1q Wi-Fi firmware ELF blobs.

The stock WLAN firmware for this board ships as ELF32 images whose only
load description is the program header table (see README.md): amss20.bin
carries 26 program headers and no sections at all, bdwlan.elf carries one
LOAD plus sections, phy_ucode20.elf carries one LOAD over two sections.
This tool parses that table strictly (bounds everywhere), prints it the
way readelf would, reports the version strings the image carries about
itself, and can write each LOAD segment's file bytes out under its
physical address -- the address the on-device loader DMAes to.

regdb.bin is not an ELF (country entries, no header) and is refused by
name: its record format is not established, so nothing here guesses it.

  fwparse.py FILE [--extract DIR]

Exit 0 on a clean parse, 1 on a refused file, 2 on a usage error.
Standard library only.
"""
import os
import struct
import sys

PT_NAMES = {0: "NULL", 1: "LOAD", 2: "DYNAMIC", 3: "INTERP", 4: "NOTE",
            6: "PHDR", 7: "TLS"}
ET_NAMES = {0: "NONE", 1: "REL", 2: "EXEC", 3: "DYN", 4: "CORE"}
EM_NAMES = {3: "Intel 80386", 40: "ARM", 183: "AArch64"}
EHDR = 52          # sizeof(Elf32_Ehdr)
PHDR = 32          # sizeof(Elf32_Phdr)
SHDR = 40          # sizeof(Elf32_Shdr)
SHT_NOBITS = 8
VERSION_KEYS = (b"IMAGE_VARIANT_STRING=", b"OEM_IMAGE_VERSION_STRING=",
                b"QC_IMAGE_VERSION_STRING=")


class FwError(Exception):
    pass


def _unpack(fmt, data, offset, what):
    size = struct.calcsize(fmt)
    if offset < 0 or offset + size > len(data):
        raise FwError("%s runs past end of file" % what)
    return struct.unpack_from(fmt, data, offset)


def parse(data):
    """Strict ELF32 parse. Returns a dict of header, segments, sections."""
    if data[:4] != b"\x7fELF":
        raise FwError("not an ELF file (magic %s)" % data[:4].hex())
    if len(data) < EHDR:
        raise FwError("truncated ELF header (%d bytes)" % len(data))
    if data[4] != 1:
        raise FwError("not ELF32 (EI_CLASS=%d); only 32-bit firmware "
                      "blobs are known here" % data[4])
    if data[5] == 1:
        en = "<"
    elif data[5] == 2:
        en = ">"
    else:
        raise FwError("bad EI_DATA=%d" % data[5])
    if data[6] != 1:
        raise FwError("bad EI_VERSION=%d" % data[6])
    (_ident, e_type, e_machine, _ver, e_entry, e_phoff, e_shoff, _flags,
     e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum,
     e_shstrndx) = _unpack(en + "16sHHIIIIIHHHHHH", data, 0, "ELF header")
    if e_ehsize not in (0, EHDR):
        raise FwError("bad e_ehsize=%d" % e_ehsize)

    segments = []
    if e_phnum:
        if e_phentsize != PHDR:
            raise FwError("bad e_phentsize=%d (want %d)"
                          % (e_phentsize, PHDR))
        if e_phoff < EHDR:
            raise FwError("program header table starts inside the ELF "
                          "header (e_phoff=%#x)" % e_phoff)
        if e_phoff + e_phnum * PHDR > len(data):
            raise FwError("program header table runs past end of file "
                          "(%d headers at %#x, file is %#x bytes)"
                          % (e_phnum, e_phoff, len(data)))
        for index in range(e_phnum):
            (p_type, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz,
             p_flags, p_align) = _unpack(en + "IIIIIIII", data,
                                         e_phoff + index * PHDR,
                                         "program header %d" % index)
            if p_offset + p_filesz > len(data):
                raise FwError("segment %d (%s) file range %#x+%#x runs "
                              "past end of file"
                              % (index, PT_NAMES.get(p_type, p_type),
                                 p_offset, p_filesz))
            if p_type == 1 and p_filesz > p_memsz:
                raise FwError("LOAD segment %d filesz %#x exceeds memsz "
                              "%#x" % (index, p_filesz, p_memsz))
            segments.append({
                "index": index, "type": p_type,
                "type_name": PT_NAMES.get(p_type, "PT_%d" % p_type),
                "offset": p_offset, "vaddr": p_vaddr, "paddr": p_paddr,
                "filesz": p_filesz, "memsz": p_memsz, "flags": p_flags,
                "align": p_align,
            })

    sections = []
    if e_shoff:
        if e_shnum == 0:
            raise FwError("e_shoff set but e_shnum is 0")
        if e_shentsize != SHDR:
            raise FwError("bad e_shentsize=%d (want %d)"
                          % (e_shentsize, SHDR))
        if e_shoff + e_shnum * SHDR > len(data):
            raise FwError("section header table runs past end of file")
        raw = []
        for index in range(e_shnum):
            (sh_name, sh_type, _sflags, sh_addr, sh_offset, sh_size,
             _link, _info, _align, _entsize) = _unpack(
                 en + "IIIIIIIIII", data, e_shoff + index * SHDR,
                 "section header %d" % index)
            if sh_type != SHT_NOBITS and sh_offset + sh_size > len(data):
                raise FwError("section %d file range %#x+%#x runs past "
                              "end of file" % (index, sh_offset, sh_size))
            raw.append((sh_name, sh_type, sh_addr, sh_offset, sh_size))
        if e_shstrndx >= e_shnum:
            raise FwError("e_shstrndx=%d names no section header"
                          % e_shstrndx)
        _n, _t, _a, str_off, str_size = raw[e_shstrndx]
        if _t == SHT_NOBITS or str_off + str_size > len(data):
            raise FwError("section name string table runs past end of "
                          "file")
        strtab = data[str_off:str_off + str_size]
        for index, (sh_name, sh_type, sh_addr, sh_offset,
                    sh_size) in enumerate(raw):
            if sh_name >= len(strtab):
                raise FwError("section %d name offset %#x is outside the "
                              "string table (%#x bytes)"
                              % (index, sh_name, len(strtab)))
            end = strtab.find(b"\0", sh_name)
            if end < 0:
                raise FwError("section %d name has no NUL in the string "
                              "table" % index)
            sections.append({
                "index": index, "name": strtab[sh_name:end].decode(
                    "ascii", "replace"),
                "type": sh_type, "addr": sh_addr, "offset": sh_offset,
                "size": sh_size,
            })

    return {
        "elf_class": 1, "endian": "LE" if en == "<" else "BE",
        "type": e_type, "type_name": ET_NAMES.get(e_type, "ET_%d" % e_type),
        "machine": e_machine,
        "machine_name": EM_NAMES.get(e_machine, "EM_%d" % e_machine),
        "entry": e_entry, "phoff": e_phoff, "shoff": e_shoff,
        "segments": segments, "sections": sections,
        "version_strings": find_version_strings(data),
    }


def find_version_strings(data):
    """The image's own name/version lines, as (offset, text) pairs."""
    found = []
    for key in VERSION_KEYS:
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


def flag_text(flags):
    text = ""
    if flags & 4:
        text += "R"
    if flags & 2:
        text += "W"
    if flags & 1:
        text += "X"
    return text or "-"


def show(info):
    print("ELF32 %s %s %s entry=%#x segments=%d sections=%d"
          % (info["endian"], info["machine_name"], info["type_name"],
             info["entry"], len(info["segments"]), len(info["sections"])))
    for seg in info["segments"]:
        print("segment %d %s off=%#x vaddr=%#x paddr=%#x filesz=%#x "
              "memsz=%#x flags=%s align=%#x"
              % (seg["index"], seg["type_name"], seg["offset"],
                 seg["vaddr"], seg["paddr"], seg["filesz"], seg["memsz"],
                 flag_text(seg["flags"]), seg["align"]))
    for sec in info["sections"]:
        print("section %d %s type=%d addr=%#x off=%#x size=%#x"
              % (sec["index"], sec["name"], sec["type"], sec["addr"],
                 sec["offset"], sec["size"]))
    for at, text in info["version_strings"]:
        print("string %#x %s" % (at, text))


def extract(data, info, outdir):
    """Write each non-empty LOAD segment's file bytes to outdir."""
    os.makedirs(outdir, exist_ok=True)
    written = []
    for seg in info["segments"]:
        if seg["type"] != 1 or seg["filesz"] == 0:
            continue
        name = "seg%02d-%#010x.bin" % (seg["index"], seg["paddr"])
        path = os.path.join(outdir, name)
        with open(path, "wb") as handle:
            handle.write(data[seg["offset"]:seg["offset"] +
                                seg["filesz"]])
        written.append(path)
    return written


USAGE = "usage: fwparse.py FILE [--extract DIR]"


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
        print("wifi-fw: FAIL: %s" % error, file=sys.stderr)
        return 1
    try:
        info = parse(data)
    except FwError as error:
        print("wifi-fw: FAIL: %s: %s" % (files[0], error), file=sys.stderr)
        return 1
    show(info)
    if extract_dir is not None:
        for path in extract(data, info, extract_dir):
            print("extracted %s" % path)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
