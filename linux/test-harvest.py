#!/usr/bin/env python3
"""Fixtures + accept/refuse lattice for linux/harvest.py and bootimg.py.

    linux/test-harvest.py

Synthetic FDTs and boot images are built here; the real firmware DTB
and Samsung boot.img are parsed read-only when present (skipped, not
failed, when absent). Node census of the real DTB is cross-checked
against a dtc decompile of the same file.
"""
import json
import os
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
HARVEST = os.path.join(HERE, "harvest.py")
BOOTIMG = os.path.join(HERE, "bootimg.py")
FAILURES = []


def check(ok, label, detail=""):
    print(("pass" if ok else "FAIL") + f": {label}" + (f" ({detail})" if detail and not ok else ""))
    if not ok:
        FAILURES.append(label)


def run(script, args):
    return subprocess.run([sys.executable, script] + args,
                          capture_output=True, text=True)


def cells(*values):
    return struct.pack(f">{len(values)}I", *values)


def build_fdt(root):
    strings = bytearray()
    offsets = {}

    def note(prop_name):
        if prop_name not in offsets:
            offsets[prop_name] = len(strings)
            strings.extend(prop_name.encode() + b"\0")

    def emit(node, out):
        note_name = node["name"]
        out.extend(struct.pack(">I", 1))
        raw = note_name.encode() + b"\0"
        out.extend(raw)
        out.extend(b"\0" * ((4 - len(raw) % 4) % 4))
        for key, value in node.get("props", {}).items():
            note(key)
            out.extend(struct.pack(">III", 3, len(value), offsets[key]))
            out.extend(value)
            out.extend(b"\0" * ((4 - len(value) % 4) % 4))
        for child in node.get("children", []):
            emit(child, out)
        out.extend(struct.pack(">I", 2))

    body = bytearray()
    emit(root, body)
    body.extend(struct.pack(">I", 9))
    memrsv = b"\0" * 16
    off_struct = 40 + len(memrsv)
    off_strings = off_struct + len(body)
    total = off_strings + len(strings)
    header = struct.pack(">10I", 0xD00DFEED, total, off_struct, off_strings,
                         40, 17, 16, 0, len(strings), len(body))
    return header + memrsv + bytes(body) + bytes(strings)


def synthetic_tree():
    return {
        "name": "",
        "props": {
            "compatible": b"synthetic,board\0",
            "model": b"Synthetic Board\0",
            "#address-cells": cells(2),
            "#size-cells": cells(2),
        },
        "children": [
            {"name": "memory", "props": {
                "device_type": b"memory\0",
                "reg": cells(0, 0x1000, 0, 0x100)}},
            {"name": "chosen", "props": {
                "bootargs": b"console=ttyS0\0",
                "linux,initrd-start": cells(0, 0x2000),
                "linux,initrd-end": cells(0, 0x3000)}},
            {"name": "reserved-memory", "props": {
                "#address-cells": cells(2), "#size-cells": cells(2), "ranges": b""},
             "children": [
                {"name": "res@8000", "props": {
                    "no-map": b"", "reg": cells(0, 0x8000, 0, 0x100)}}]},
            {"name": "cpus", "props": {
                "#address-cells": cells(1), "#size-cells": cells(0)},
             "children": [
                {"name": "cpu@0", "props": {
                    "reg": cells(0), "compatible": b"arm,cortex-a76\0",
                    "enable-method": b"psci\0"}},
                {"name": "cpu@1", "props": {
                    "reg": cells(1), "compatible": b"arm,cortex-a76\0",
                    "enable-method": b"psci\0"}}]},
            {"name": "psci", "props": {
                "compatible": b"arm,psci-1.0\0", "method": b"smc\0"}},
            {"name": "timer", "props": {
                "compatible": b"arm,armv8-timer\0",
                "interrupts": cells(1, 14, 4)}},
            {"name": "soc", "props": {
                "#address-cells": cells(1), "#size-cells": cells(1)},
             "children": [
                {"name": "interrupt-controller@1000", "props": {
                    "compatible": b"arm,gic-v3\0",
                    "reg": cells(0x1000, 0x1000),
                    "interrupts": cells(1, 9, 4)}},
                {"name": "ufshc@2000", "props": {
                    "compatible": b"qcom,ufshc\0",
                    "reg": cells(0x2000, 0x100),
                    "status": b"okay\0"}}]},
        ],
    }


def main():
    tmp = tempfile.mkdtemp(prefix="harvest-test-")

    def w(name, data):
        path = os.path.join(tmp, name)
        with open(path, "wb") as handle:
            handle.write(data)
        return path

    good = build_fdt(synthetic_tree())
    dtb = w("synthetic.dtb", good)
    r = run(HARVEST, [dtb])
    info = json.loads(r.stdout) if r.returncode == 0 else {}
    check(r.returncode == 0, "synthetic FDT harvests", r.stderr.strip())
    check(info.get("root", {}).get("compatible") == ["synthetic,board"],
          "root compatible read")
    check(info.get("memory", {}).get("reg") == [{"address": 0x1000, "size": 0x100}],
          "memory reg decoded")
    check(info.get("memory", {}).get("zeroed") is False, "non-zero memory not flagged")
    check(len(info.get("cpus", [])) == 2 and info["cpus"][1]["reg"][0]["address"] == 1,
          "cpus inventoried")
    check(info.get("psci", {}).get("method") == "smc", "psci method read")
    check(info.get("chosen", {}).get("initrd_start_present") is True,
          "chosen initrd presence read")
    check(info.get("reserved_memory", [{}])[0].get("no_map") is True,
          "reserved-memory no-map read")
    check(any(e.get("compatible") == ["qcom,ufshc"]
              for e in info.get("census", {}).get("ufs", [])),
          "census finds ufs subtree")
    check(info.get("node_count") == 13, "synthetic node census is 13",
          str(info.get("node_count")))

    def patched(name, mutate):
        data = bytearray(good)
        mutate(data)
        return w(name, bytes(data))

    refuse = [
        ("truncated header", w("short.dtb", good[:24]), "truncated FDT header"),
        ("bad magic", patched("magic.dtb", lambda d: d.__setitem__(slice(0, 4), b"\0" * 4)),
         "bad FDT magic"),
        ("totalsize lies", patched("lie.dtb", lambda d: struct.pack_into(">I", d, 4, len(good) + 4096)),
         "lies past the file"),
        ("struct offset out", patched("off.dtb", lambda d: struct.pack_into(">I", d, 8, 0xFFFFFFF0)),
         "structure block outside"),
        ("strings offset out", patched("soff.dtb", lambda d: struct.pack_into(">I", d, 12, 0xFFFFFFF0)),
         "strings block outside"),
        ("truncated tokens", patched("tok.dtb", lambda d: struct.pack_into(">I", d, 36, 8)),
         "truncated structure block"),
        ("unknown token", patched("unk.dtb", lambda d: struct.pack_into(">I", d, 56, 99)),
         "unknown FDT token"),
    ]
    for label, path, token in refuse:
        r = run(HARVEST, [path])
        check(r.returncode != 0 and token in r.stderr, f"refuses: {label}", r.stderr.strip())

    # Boot image fixtures (v2 layout, after make_bootimg_min.py).
    page = 4096
    osver = (15 << 25) | (26 << 4) | 6

    def bootimg_bytes(kernel_size=5000, page_size=4096, magic=b"ANDROID!"):
        hdr = struct.pack("<8sIIIIIIII", magic, kernel_size, 0x8000,
                          3000, 0x1000000, 0, 0, 0x100, page_size)
        hdr += struct.pack("<II", 2, osver) + b"\0" * 16
        hdr += b"console=tty0\0".ljust(512, b"\0") + b"\0" * 32 + b"\0" * 1024
        hdr += struct.pack("<I", 0) + struct.pack("<Q", 0)
        hdr += struct.pack("<I", 1660) + struct.pack("<I", 400) + struct.pack("<Q", 0x1F00000)
        assert len(hdr) == 1660
        blob = hdr.ljust(page, b"\0") + b"K" * kernel_size + b"R" * 3000 + b"D" * 400
        return blob.ljust(page * 6, b"\0")

    boot = w("synthetic-boot.img", bootimg_bytes())
    r = run(BOOTIMG, [boot])
    binfo = json.loads(r.stdout) if r.returncode == 0 else {}
    check(r.returncode == 0, "synthetic v2 boot.img parses", r.stderr.strip())
    check(binfo.get("format") == "v2" and binfo.get("page_size") == 4096,
          "v2 fields read")
    check(binfo.get("os_version", {}).get("version") == "15.0.0"
          and binfo.get("os_version", {}).get("patch_level") == "2026-06",
          "os_version decoded")
    sects = {s["name"]: s for s in binfo.get("sections", [])}
    check(sects.get("kernel", {}).get("offset") == 4096
          and sects.get("ramdisk", {}).get("offset") == 4096 + 8192
          and sects.get("dtb", {}).get("size") == 400,
          "section offsets page-aligned in order", str(sects))
    r = run(HARVEST, [dtb, "--bootimg", boot])
    joined = json.loads(r.stdout) if r.returncode == 0 else {}
    check(r.returncode == 0 and joined.get("bootimg", {}).get("format") == "v2",
          "harvest joins bootimg inventory", r.stderr.strip())

    for label, path, token in [
        ("bad boot magic", w("bad-boot.img", bootimg_bytes(magic=b"NOTBOOT!")), "bad boot image magic"),
        ("zero page size", w("ps0-boot.img", bootimg_bytes(page_size=0)), "page_size 0"),
        ("kernel past EOF", w("big-boot.img", bootimg_bytes(kernel_size=10 ** 7)), "past end of file"),
        ("truncated boot header", w("short-boot.img", b"ANDROID!" + b"\0" * 20), "truncated boot image header"),
    ]:
        r = run(BOOTIMG, [path])
        check(r.returncode != 0 and token in r.stderr, f"refuses: {label}", r.stderr.strip())

    # Real firmware DTB + dtc cross-check.
    real = "/home/signalss/root-my-galaxy-s931b/scratch_czf1/dtb_main.dtb"
    if os.path.exists(real):
        r = run(HARVEST, [real])
        info = json.loads(r.stdout) if r.returncode == 0 else {}
        check(r.returncode == 0, "real dtb_main.dtb harvests", r.stderr.strip()[:200])
        check(info.get("root", {}).get("compatible") == ["qcom,kera"], "real root compatible")
        check("Kera" in (info.get("root", {}).get("model") or ""), "real root model")
        mem = info.get("memory") or {}
        check(mem.get("zeroed") is True
              and mem.get("reg") == [{"address": 0, "size": 0}],
              "zeroed /memory reported faithful, flag pinned", str(mem))
        check(len(info.get("cpus", [])) == 8, "real CPU count is 8",
              str(len(info.get("cpus", []))))
        check(info.get("psci", {}).get("method") == "smc"
              and info.get("psci", {}).get("compatible") == ["arm,psci-1.0"],
              "real psci read")
        check(any("arm,armv8-timer" in t["compatible"] for t in info.get("timer", [])),
              "real timer found")
        gic = [g for g in info.get("gic", []) if "arm,gic-v3" in g["compatible"]]
        check(bool(gic) and gic[0]["reg"] and gic[0]["reg"][0]["address"] == 0x17100000,
              "real GICv3 found with reg")
        chosen = info.get("chosen") or {}
        check("log_buf_len=512K" in (chosen.get("bootargs") or "")
              and chosen.get("initrd_start_present") is False,
              "real chosen read, no initrd props")
        check(len(info.get("reserved_memory", [])) >= 20
              and any(x["no_map"] for x in info["reserved_memory"]),
              "real reserved-memory inventoried")
        for cat in ("display", "pcie", "ufs", "regulator", "clock"):
            check(cat in info.get("census", {}), f"census category present: {cat}")

        dts_path = os.path.join(tmp, "real.dts")
        with open(dts_path, "w") as handle:
            proc = subprocess.run(["dtc", "-I", "dtb", "-O", "dts", real],
                                   stdout=handle, stderr=subprocess.PIPE, text=True)
        check(proc.returncode == 0, "dtc decompiles real DTB", proc.stderr[:200])
        text = open(dts_path).read() if proc.returncode == 0 else ""
        dtc_nodes = sum(1 for line in text.splitlines() if line.rstrip().endswith("{"))
        check(info.get("node_count") == dtc_nodes,
              "node census matches dtc",
              f"harvest={info.get('node_count')} dtc={dtc_nodes}")
    else:
        print("skip: no real dtb_main.dtb found on disk")

    # Real Samsung boot.img: vendor header, parser must refuse by name.
    samsung = "/home/signalss/root-my-galaxy-s931b/scratch_czf1/boot.img"
    if os.path.exists(samsung):
        r = run(BOOTIMG, [samsung])
        check(r.returncode != 0 and "refusal" in r.stderr,
              "real Samsung boot.img refused by name (vendor header)",
              r.stderr.strip()[:160])
    else:
        print("skip: no real boot.img found on disk")

    print(f"harvest-test: {'FAIL ' + str(len(FAILURES)) if FAILURES else 'pass'}")
    return 1 if FAILURES else 0


if __name__ == "__main__":
    sys.exit(main())
