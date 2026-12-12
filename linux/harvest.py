#!/usr/bin/env python3
"""DTB inventory extractor: flattened FDT in, JSON stock values out.

    linux/harvest.py DTB [--bootimg BOOTIMG]

Read-only harvest of one device tree blob: root compatible/model,
memory ranges (faithful, zeroed ranges reported as zeroed), reserved
memory, CPUs, PSCI, timer and GIC nodes, /chosen, plus a census of
display/pcie/ufs/regulator/clock subtrees. This is a harvester, not a
boot path: values are reported as stored, never rewritten. Malformed
trees refuse by name with rc 1, in linux/pack.py style. Validation
idioms (magic, totalsize bounds) follow linux/pack.py check_dtb.
"""
import argparse
import json
import struct
import sys

FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9

CENSUS = {
    "display": ("display", "mdss", "dsi", "qcom,mdp", "fb"),
    "pcie": ("pcie", "pci"),
    "ufs": ("ufshc", "ufs"),
    "regulator": ("regulator",),
    "clock": ("clock-controller", "gcc", "camcc", "dispcc", "gpucc",
              "qcom,rpmh-cc", "clock@"),
}


class Refusal(Exception):
    pass


def cells(data):
    if len(data) % 4:
        raise Refusal(f"cell property length {len(data)} is not a multiple of 4")
    return list(struct.unpack(f">{len(data) // 4}I", data))


def strings_of(data):
    return [part.decode("utf-8", "replace") for part in data.split(b"\0") if part]


def to_ints(cell_list):
    return cell_list


class Node:
    __slots__ = ("name", "props", "children", "path")

    def __init__(self, name, path):
        self.name = name
        self.path = path
        self.props = {}
        self.children = []

    def prop_strings(self, key):
        raw = self.props.get(key)
        return strings_of(raw) if raw is not None else []

    def prop_cells(self, key):
        raw = self.props.get(key)
        return cells(raw) if raw is not None and len(raw) % 4 == 0 else None


def parse_fdt(data, name):
    if len(data) < 40:
        raise Refusal(f"{name}: truncated FDT header ({len(data)} of 40 bytes)")
    (magic, totalsize, off_struct, off_strings, _off_rsv, version,
     _last_comp, _boot_cpu, size_strings, size_struct) = struct.unpack_from(
        ">10I", data, 0)
    if magic != FDT_MAGIC:
        raise Refusal(f"{name}: bad FDT magic 0x{magic:08x}, want 0xd00dfeed")
    if totalsize < 40:
        raise Refusal(f"{name}: FDT totalsize {totalsize} is smaller than the header")
    if totalsize > len(data):
        raise Refusal(f"{name}: FDT totalsize {totalsize} lies past the file ({len(data)} bytes)")
    if off_struct > totalsize or size_struct > totalsize - off_struct:
        raise Refusal(f"{name}: FDT structure block outside totalsize")
    if off_strings > totalsize or size_strings > totalsize - off_strings:
        raise Refusal(f"{name}: FDT strings block outside totalsize")
    strings = data[off_strings:off_strings + size_strings]
    block = data[off_struct:off_struct + size_struct]
    if size_struct % 4:
        raise Refusal(f"{name}: FDT structure block size {size_struct} is not 4-aligned")

    def padded(value):
        return (value + 3) & ~3

    def string_at(offset):
        if offset >= len(strings):
            raise Refusal(f"{name}: property name offset {offset} outside the strings block")
        end = strings.find(b"\0", offset)
        if end < 0:
            raise Refusal(f"{name}: unterminated property name at strings offset {offset}")
        return strings[offset:end].decode("utf-8", "replace")

    root = None
    stack = []
    counts = {"nodes": 0, "props": 0}
    at = 0

    def take(count, what):
        nonlocal at
        if at + count > len(block):
            raise Refusal(f"{name}: truncated structure block at {what} (offset {at})")
        chunk = block[at:at + count]
        at += count
        return chunk

    def take_u32(what):
        return struct.unpack(">I", take(4, what))[0]

    while True:
        if at + 4 > len(block):
            raise Refusal(f"{name}: truncated structure block, no END token")
        token = take_u32("token")
        if token == FDT_BEGIN_NODE:
            end = block.find(b"\0", at)
            if end < 0:
                raise Refusal(f"{name}: unterminated node name at offset {at}")
            node_name = block[at:end].decode("utf-8", "replace")
            at += padded(end - at + 1)
            if at > len(block):
                raise Refusal(f"{name}: truncated structure block at node name")
            if stack:
                path = stack[-1].path.rstrip("/") + "/" + node_name if node_name else stack[-1].path
            else:
                path = "/"
                if root is not None:
                    raise Refusal(f"{name}: second root node")
            node = Node(node_name, path)
            if stack:
                stack[-1].children.append(node)
            else:
                root = node
            stack.append(node)
            counts["nodes"] += 1
        elif token == FDT_END_NODE:
            if not stack:
                raise Refusal(f"{name}: END_NODE without a matching BEGIN_NODE")
            stack.pop()
        elif token == FDT_PROP:
            if not stack:
                raise Refusal(f"{name}: PROP outside any node")
            prop_len = take_u32("prop length")
            name_off = take_u32("prop name offset")
            value = take(prop_len, "prop value")
            at += padded(prop_len) - prop_len
            if at > len(block):
                raise Refusal(f"{name}: truncated structure block at prop padding")
            stack[-1].props[string_at(name_off)] = bytes(value)
            counts["props"] += 1
        elif token == FDT_NOP:
            continue
        elif token == FDT_END:
            break
        else:
            raise Refusal(f"{name}: unknown FDT token {token} at offset {at - 4}")
    if stack:
        raise Refusal(f"{name}: unbalanced BEGIN_NODE, {len(stack)} node(s) left open at END")
    if root is None:
        raise Refusal(f"{name}: no root node in structure block")
    return root, counts, {"totalsize": totalsize, "version": version}


def walk(node):
    yield node
    for child in node.children:
        yield from walk(child)


def find_child(node, name):
    for child in node.children:
        if child.name == name or child.name.split("@")[0] == name:
            return child
    return None


def cell_counts(node, inherited):
    addr = inherited[0]
    size = inherited[1]
    raw = node.prop_cells("#address-cells")
    if raw:
        addr = raw[0]
    raw = node.prop_cells("#size-cells")
    if raw:
        size = raw[0]
    return addr, size


def decode_ranges(node, parent_counts):
    """Decode a reg property with the parent's cell counts."""
    raw = node.props.get("reg")
    if raw is None:
        return None
    values = cells(raw)
    addr_cells, size_cells = parent_counts
    step = addr_cells + size_cells
    if step == 0:
        raise Refusal(f"{node.path}: reg with zero address+size cells")
    if len(values) % step:
        raise Refusal(f"{node.path}: reg length {len(values)} cells is not a "
                      f"multiple of address+size cells ({step})")
    out = []
    for i in range(0, len(values), step):
        address = 0
        for cell in values[i:i + addr_cells]:
            address = (address << 32) | cell
        size = 0
        for cell in values[i + addr_cells:i + step]:
            size = (size << 32) | cell
        out.append({"address": address, "size": size if size_cells else None})
    return out


def census_entry(node, parent_counts):
    entry = {"path": node.path,
             "compatible": node.prop_strings("compatible"),
             "status": (node.prop_strings("status") or [None])[0]}
    entry["reg"] = decode_ranges(node, parent_counts)
    raw = node.props.get("ranges")
    entry["ranges_cells"] = cells(raw) if raw is not None else None
    return entry


def inventory(data, name):
    root, counts, header = parse_fdt(data, name)
    result = {
        "source": name,
        "file_size": len(data),
        "totalsize": header["totalsize"],
        "fdt_version": header["version"],
        "node_count": counts["nodes"],
        "prop_count": counts["props"],
        "root": {"compatible": root.prop_strings("compatible"),
                 "model": (root.prop_strings("model") or [None])[0]},
        "memory": None,
        "reserved_memory": [],
        "cpus": [],
        "psci": None,
        "timer": [],
        "gic": [],
        "chosen": None,
        "census": {},
    }
    root_counts = cell_counts(root, (2, 1))

    memory = find_child(root, "memory")
    if memory is not None:
        ranges = decode_ranges(memory, root_counts) or []
        zeroed = bool(ranges) and all(r["address"] == 0 and r["size"] == 0 for r in ranges)
        result["memory"] = {"reg": ranges, "zeroed": zeroed}

    reserved = find_child(root, "reserved-memory")
    if reserved is not None:
        rcounts = cell_counts(reserved, root_counts)
        for child in reserved.children:
            result["reserved_memory"].append({
                "name": child.name,
                "path": child.path,
                "reg": decode_ranges(child, rcounts),
                "no_map": "no-map" in child.props,
                "compatible": child.prop_strings("compatible"),
            })

    cpus_node = find_child(root, "cpus")
    if cpus_node is not None:
        ccounts = cell_counts(cpus_node, root_counts)
        for cpu in cpus_node.children:
            base = cpu.name.split("@")[0]
            if base != "cpu":
                continue
            result["cpus"].append({
                "path": cpu.path,
                "name": cpu.name,
                "reg": decode_ranges(cpu, ccounts),
                "compatible": cpu.prop_strings("compatible"),
                "enable_method": (cpu.prop_strings("enable-method") or [None])[0],
                "status": (cpu.prop_strings("status") or [None])[0],
            })

    counts_by_path = {}

    def record(node, parent_counts):
        counts_by_path[node.path] = parent_counts
        mine = cell_counts(node, parent_counts)
        for child in node.children:
            record(child, mine)

    record(root, (2, 1))

    for node in walk(root):
        compat = node.prop_strings("compatible")
        joined = " ".join(compat).lower()
        parent_counts = counts_by_path.get(node.path, (2, 1))
        # Parent counts for this node's own reg come from its parent;
        # record() stored the inherited counts passed down, which is
        # exactly the parent's effective counts for the root caller.
        if "arm,psci" in joined and result["psci"] is None:
            result["psci"] = {"path": node.path, "compatible": compat,
                              "method": (node.prop_strings("method") or [None])[0]}
        if "timer" in joined:
            result["timer"].append({
                "path": node.path, "compatible": compat,
                "interrupts_cells": node.prop_cells("interrupts"),
                "reg": decode_ranges(node, parent_counts)})
        if "gic" in joined:
            result["gic"].append({
                "path": node.path, "compatible": compat,
                "reg": decode_ranges(node, parent_counts),
                "interrupts_cells": node.prop_cells("interrupts")})

    chosen = find_child(root, "chosen")
    if chosen is not None:
        result["chosen"] = {
            "bootargs": (chosen.prop_strings("bootargs") or [None])[0],
            "stdout_path": (chosen.prop_strings("stdout-path") or [None])[0],
            "initrd_start_present": "linux,initrd-start" in chosen.props,
            "initrd_end_present": "linux,initrd-end" in chosen.props,
            "initrd_start_cells": chosen.prop_cells("linux,initrd-start"),
            "initrd_end_cells": chosen.prop_cells("linux,initrd-end"),
            "random_seed_present": "random-seed" in chosen.props,
        }

    for category, keywords in CENSUS.items():
        entries = []
        for node in walk(root):
            haystack = (node.path + " " + " ".join(node.prop_strings("compatible"))).lower()
            if any(word in haystack for word in keywords):
                entries.append(census_entry(node, counts_by_path.get(node.path, (2, 1))))
        result["census"][category] = entries
    return result


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("dtb")
    parser.add_argument("--bootimg", help="join a parsed Android boot image header")
    args = parser.parse_args(argv)
    try:
        with open(args.dtb, "rb") as handle:
            data = handle.read()
    except OSError as exc:
        print(f"linux/harvest: refusal: dtb {args.dtb}: {exc.strerror or exc}",
              file=sys.stderr)
        return 1
    try:
        info = inventory(data, args.dtb)
        if args.bootimg:
            sys.path.insert(0, __file__.rsplit("/", 1)[0])
            import bootimg
            with open(args.bootimg, "rb") as handle:
                info["bootimg"] = bootimg.parse_bootimg(handle.read(), args.bootimg)
    except Refusal as exc:
        print(f"linux/harvest: refusal: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:  # bootimg module shares the Refusal shape only by name
        print(f"linux/harvest: refusal: {exc}", file=sys.stderr)
        return 1
    print(json.dumps(info, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
