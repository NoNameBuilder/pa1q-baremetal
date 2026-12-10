#!/usr/bin/env python3
"""Unit test for kernel/prepare.py, on a synthetic arm64 MH_EXECUTE.

It builds the smallest image that has the two sections the tool touches plus
the symbols it keys on, then checks:
  - a fresh image is refused by --check (views are KT_DATA_ONLY, seal is wrong),
  - prepare.py fixes both and --check then passes,
  - the seal it writes is HMAC-SHA256(0x00, __TEXT,__text),
  - a second run changes nothing (idempotent),
  - the static_if initializer, a kernelcache member and a truncated image
    are refused.
"""
import hashlib
import hmac
import importlib.util
import json
import os
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, 'prepare.py')

TEXT_VA = 0xfffffff007004000
TEXT_SIZE = 0x2000
HMAC_VA = 0xfffffff007006000
DATA_VA = 0xfffffff007008000
KALLOC_FIXED = 2          # views
KALLOC_VAR = 1
KT_CHANGED = 0x20
KT_CHANGED2 = 0x40
KT_DATA_ONLY = 0x08

SECT_ATTR = 0x80000400   # regular, pure instructions is 0x80000400; data: 0


def section(name, segment, addr, size, offset, flags=0):
    return struct.pack('<16s16sQQIIIIIIII', name.encode(), segment.encode(), addr, size,
                       offset, 4, 0, 0, flags, 0, 0, 0)


def segment(name, vmaddr, vmsize, fileoff, filesize, sections, maxprot=7, initprot=7):
    body = b''.join(sections)
    return struct.pack('<II16s4Q4I', 0x19, 72 + len(body), name.encode(), vmaddr, vmsize,
                       fileoff, filesize, maxprot, initprot, len(sections), 0) + body


def build(with_static_if=False, kind=2, drop_view=False, dup_symtab=False):
    """A Mach-O with __TEXT (__text, __fips_hmacs) and __DATA_CONST (views)."""
    text = bytes((index * 7 + 3) & 0xff for index in range(TEXT_SIZE))
    hmac_field = bytes(32)                       # the placeholder
    fixed = bytearray(KALLOC_FIXED * 64)
    var = bytearray(KALLOC_VAR * 80)
    flags = KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY
    for index in range(KALLOC_FIXED):
        struct.pack_into('<I', fixed, index * 64 + 40, flags)
    for index in range(KALLOC_VAR):
        struct.pack_into('<I', var, index * 80 + 72, flags)

    text_off = 0x400                              # after the load commands
    hmac_off = text_off + TEXT_SIZE
    data_off = (hmac_off + 32 + 0xf) & ~0xf
    var_off = data_off + len(fixed)

    symbols = [(1, '_source_corecrypto14_bootstrap', TEXT_VA)]
    for index in range(KALLOC_FIXED):
        if drop_view and index == 1:
            continue
        symbols.append((2, '_view_%d' % index, DATA_VA + index * 64))
    for index in range(KALLOC_VAR):
        symbols.append((2, '_var_%d' % index, DATA_VA + 0x80 + index * 80))
    if with_static_if:
        symbols.append((1, '_static_if_tests_setup', TEXT_VA + 4))

    text_cmds = [
        segment('__TEXT', TEXT_VA - 0x400, 0x4400, 0, data_off, [
            section('__text', '__TEXT', TEXT_VA, TEXT_SIZE, text_off, SECT_ATTR),
            section('__fips_hmacs', '__TEXT', HMAC_VA, 32, hmac_off),
        ], maxprot=5, initprot=5),
        segment('__DATA_CONST', DATA_VA, 0x1000, data_off, len(fixed) + len(var), [
            section('__kalloc_type', '__DATA_CONST', DATA_VA, len(fixed), data_off),
            section('__kalloc_var', '__DATA_CONST', DATA_VA + 0x80, len(var), var_off),
        ]),
    ]

    # LC_SYMTAB: names go into a string table after the data.
    strtab = b'\0'
    entries = []
    for sect, name, value in symbols:
        strx = len(strtab)
        strtab += name.encode() + b'\0'
        entries.append(struct.pack('<IBBHQ', strx, 0x0e | (1 if sect == 1 else 0), sect, 0, value))
    symoff = var_off + len(var)
    symtab_size = 16 * len(entries)
    stroff = symoff + symtab_size
    symtab = struct.pack('<IIII', symoff, len(entries), stroff, len(strtab))

    cmds = b''.join(text_cmds) + struct.pack('<II', 0x2, 24) + symtab
    if dup_symtab:
        cmds += struct.pack('<II', 0x2, 24) + symtab
    header = struct.pack('<7I', 0xfeedfacf, 0x0100000c, 0, kind,
                         4 if dup_symtab else 3, len(cmds), 0x200001)
    header += b'\0' * 4
    image = bytearray(header + cmds)
    image += b'\0' * (text_off - len(image))
    image[text_off:text_off + TEXT_SIZE] = text
    image[hmac_off:hmac_off + 32] = hmac_field
    image[data_off:data_off + len(fixed)] = fixed
    image[var_off:var_off + len(var)] = var
    image += b'\0' * (symoff - len(image))
    image += b''.join(entries) + strtab
    return bytes(image), text


def run(*args):
    return subprocess.run([sys.executable, TOOL, *args],
                          capture_output=True, text=True)


def expect(condition, message, result=None):
    if not condition:
        print('prepare-test: FAIL: ' + message, file=sys.stderr)
        if result is not None:
            sys.stderr.write(result.stdout + result.stderr)
        sys.exit(1)


def expect_unchanged(path, data, result, label):
    """A refused in-place run must leave the image byte-identical: the tool
    writes only at the very end, so any edit visible here means a partial
    fix leaked into a refused image."""
    expect(open(path, 'rb').read() == bytes(data),
           label + ' must be left unchanged', result)


def expect_refusal(tmp, name, data, needle):
    """Write data, run in place, expect rc!=0 with `needle` on stderr, no
    traceback, and the file byte-identical afterwards."""
    path = os.path.join(tmp, name)
    open(path, 'wb').write(data)
    result = run(path)
    expect(result.returncode != 0 and needle in result.stderr
           and 'Traceback' not in result.stderr,
           f'prepare must refuse {name} ({needle!r})', result)
    expect_unchanged(path, data, result, name)
    return path


def main():
    with tempfile.TemporaryDirectory() as tmp:
        image, text = build()
        path = os.path.join(tmp, 'kernel.macho')
        open(path, 'wb').write(image)

        result = run(path, '--check')
        expect(result.returncode == 1, 'a fresh image must be reported as unprepared', result)
        expect('3 kalloc views, 3 still KT_DATA_ONLY' in result.stdout,
               'the synthetic image has three data-only views', result)
        expect('did not match' in result.stdout, 'the placeholder seal must not match', result)
        # --check verifies without writing: the file must be byte-identical.
        expect(open(path, 'rb').read() == image,
               '--check must not modify the image', result)

        result = run(path)
        expect(result.returncode == 0, 'prepare must accept the synthetic image', result)
        fixed = open(path, 'rb').read()

        result = run(path, '--check')
        expect(result.returncode == 0, '--check must pass after prepare', result)
        expect('3 kalloc views, 0 still KT_DATA_ONLY' in result.stdout,
               'prepare must clear every KT_DATA_ONLY', result)

        # The seal, computed independently.
        want = hmac.digest(b'\0', text, 'sha256')
        hmac_off = 0x400 + TEXT_SIZE
        expect(fixed[hmac_off:hmac_off + 32] == want,
               'prepare must write HMAC-SHA256(0x00, __TEXT,__text)', result)

        # Exact post-fix flag words: clearing KT_DATA_ONLY (0x08) from
        # 0x60|0x08 leaves 0x60, and nothing else may change. The first
        # view also carries an unrelated bit (0x02) in its own fixture
        # below: only a mask-clear of exactly KT_DATA_ONLY preserves it.
        data_off = (hmac_off + 32 + 0xf) & ~0xf
        for off, label in ((data_off + 40, 'kalloc_type view 0'),
                           (data_off + 64 + 40, 'kalloc_type view 1'),
                           (data_off + 80 + 72, 'kalloc_var view 0')):
            # var section starts after the 0x80-byte fixed section
            if 'var' in label:
                off = data_off + 0x80 + 72
            got_flags = struct.unpack_from('<I', fixed, off)[0]
            expect(got_flags == KT_CHANGED | KT_CHANGED2,
                   f'{label} flags must be exactly KT_CHANGED|KT_CHANGED2, got {got_flags:#x}',
                   result)

        # The in-place run also wrote its sidecar next to the image: pin its
        # fields, not just its existence.
        sidecar = json.load(open(path + '.prepare.json'))
        expect(sidecar['kernel_sha256'] == hashlib.sha256(fixed).hexdigest(),
               'sidecar must name the prepared image sha256', result)
        expect(sidecar['kalloc_views'] == 3 and sidecar['kalloc_data_only_cleared'] == 3,
               'sidecar must report 3 views, 3 cleared', result)
        seal_report = sidecar['fips_seal']
        expect(seal_report['code_file_offset'] == '0x400'
               and seal_report['code_bytes'] == TEXT_SIZE
               and seal_report['hmac_file_offset'] == hex(hmac_off)
               and seal_report['hmac_sha256'] == want.hex()
               and seal_report['stored_sha256'] == '00' * 32
               and seal_report['matched'] is True,
               'sidecar seal fields must describe the written seal', result)

        # An unrelated bit in a view's flags survives the clear.
        extra = bytearray(image)
        struct.pack_into('<I', extra, data_off + 40,
                         KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY | 0x2)
        extra_path = os.path.join(tmp, 'extrabit.macho')
        open(extra_path, 'wb').write(extra)
        result = run(extra_path)
        expect(result.returncode == 0, 'prepare must accept an extra flag bit', result)
        got_flags = struct.unpack_from('<I', open(extra_path, 'rb').read(), data_off + 40)[0]
        expect(got_flags == (KT_CHANGED | KT_CHANGED2 | 0x2),
               f'only KT_DATA_ONLY may be cleared, got {got_flags:#x}', result)

        # Seal-only --check: views already fixed, seal zeroed. The check
        # must fail on the seal alone, not only on changed views.
        sealbad = bytearray(fixed)
        sealbad[hmac_off:hmac_off + 32] = bytes(32)
        sealbad_path = os.path.join(tmp, 'sealbad.macho')
        open(sealbad_path, 'wb').write(sealbad)
        result = run(sealbad_path, '--check')
        expect(result.returncode == 1, 'a bad seal alone must fail --check', result)
        expect('0 still KT_DATA_ONLY' in result.stdout
               and 'did not match' in result.stdout,
               'seal-only --check must report fixed views and a bad seal', result)
        expect(open(sealbad_path, 'rb').read() == bytes(sealbad),
               '--check must not repair the seal it reports', result)

        # Idempotent: a second run writes the same bytes.
        result = run(path)
        expect(result.returncode == 0, 'a second prepare must succeed', result)
        expect(open(path, 'rb').read() == fixed, 'prepare must be idempotent', result)

        # Refusals.
        static_if, _ = build(with_static_if=True)
        static_path = os.path.join(tmp, 'static-if.macho')
        open(static_path, 'wb').write(static_if)
        result = run(static_path)
        expect(result.returncode != 0 and 'static_if' in result.stderr,
               'prepare must refuse an image with static_if text patches', result)
        expect_unchanged(static_path, static_if, result, 'static-if image')

        collection, _ = build(kind=12)
        collection_path = os.path.join(tmp, 'collection')
        open(collection_path, 'wb').write(collection)
        result = run(collection_path)
        expect(result.returncode != 0 and 'kernel collection' in result.stderr,
               'prepare must refuse a kernel collection', result)
        expect_unchanged(collection_path, collection, result, 'kernel collection')

        member, _ = build()
        member = bytearray(member)
        struct.pack_into('<I', member, 24, 0x200001 | 0x80000000)
        member_path = os.path.join(tmp, 'member.macho')
        open(member_path, 'wb').write(member)
        result = run(member_path)
        expect(result.returncode != 0 and 'kernelcache member' in result.stderr,
               'prepare must refuse a kernelcache member', result)
        expect_unchanged(member_path, member, result, 'kernelcache member')

        # A view whose flags were not parsed (the fallback changed shape).
        broken = bytearray(image)
        struct.pack_into('<I', broken, 0x400 + TEXT_SIZE + 32 + 40, KT_DATA_ONLY)
        broken_path = os.path.join(tmp, 'broken.macho')
        open(broken_path, 'wb').write(broken)
        result = run(broken_path)
        expect(result.returncode != 0 and 'not a parsed kalloc_type_view' in result.stderr,
               'prepare must refuse an unparsed view', result)
        expect_unchanged(broken_path, broken, result, 'broken-view image')

        # A truncated image: the symtab walk runs past the buffer and the
        # struct.error is reported as a malformed Mach-O, not a traceback.
        truncated_path = os.path.join(tmp, 'truncated.macho')
        open(truncated_path, 'wb').write(image[:0x1000])
        result = run(truncated_path)
        # The symtab bounds check names this refusal; asserting only the
        # shared prefix would pass with that check deleted and a later
        # struct.error caught instead.
        expect(result.returncode != 0
               and 'symbol table runs past the file' in result.stderr
               and 'Traceback' not in result.stderr,
               'prepare must refuse a truncated image at the symtab bounds', result)
        expect_unchanged(truncated_path, image[:0x1000], result, 'truncated image')

        # A zero-length load command never advances the parser walk.
        zerolen = bytearray(image)
        struct.pack_into('<I', zerolen, 36, 0)
        zerolen_path = os.path.join(tmp, 'zerolen.macho')
        open(zerolen_path, 'wb').write(zerolen)
        result = run(zerolen_path)
        expect(result.returncode != 0 and 'has length 0, past sizeofcmds' in result.stderr
               and 'Traceback' not in result.stderr,
               'prepare must refuse a zero-length load command cleanly', result)
        expect_unchanged(zerolen_path, zerolen, result, 'zero-length-command image')

        # --output prepares the copy and leaves the input byte-identical;
        # the sidecar report lands next to the output, not the input.
        src_path = os.path.join(tmp, 'source.macho')
        out_path = os.path.join(tmp, 'prepared.macho')
        open(src_path, 'wb').write(image)
        result = run(src_path, '--output', out_path)
        expect(result.returncode == 0, '--output prepare must succeed', result)
        expect(open(src_path, 'rb').read() == image,
               '--output must leave the input unchanged', result)
        expect(open(out_path, 'rb').read() == fixed,
               '--output must write the prepared bytes', result)
        expect(os.path.exists(out_path + '.prepare.json'),
               '--output must write the sidecar report', result)
        expect(not os.path.exists(src_path + '.prepare.json'),
               '--output must not write a sidecar next to the input', result)
        out_sidecar = json.load(open(out_path + '.prepare.json'))
        expect(out_sidecar['kernel_sha256'] == hashlib.sha256(fixed).hexdigest()
               and out_sidecar['kalloc_views'] == 3
               and out_sidecar['kalloc_data_only_cleared'] == 3
               and out_sidecar['fips_seal']['matched'] is True
               and out_sidecar['fips_seal']['hmac_sha256'] == want.hex(),
               '--output sidecar must describe the prepared bytes and seal', result)

        # A missing input is refused by name, not as a traceback.
        result = run(os.path.join(tmp, 'absent.macho'))
        expect(result.returncode != 0 and 'cannot read kernel image' in result.stderr
               and 'Traceback' not in result.stderr,
               'prepare must refuse a missing image cleanly', result)

        # An unwritable output is the same class: named, no traceback.
        result = run(src_path, '--output', os.path.join(tmp, 'no_dir', 'out.macho'))
        expect(result.returncode != 0 and 'cannot write kernel image' in result.stderr
               and 'Traceback' not in result.stderr,
               'prepare must refuse an unwritable output cleanly', result)

        # Only one of two views carries a symbol: the inferred stride would
        # double and skip the second view. Refuse on the skipped view shape.
        sparse, _ = build(drop_view=True)
        sparse_path = os.path.join(tmp, 'sparse.macho')
        open(sparse_path, 'wb').write(sparse)
        result = run(sparse_path)
        expect(result.returncode != 0 and 'symbol coverage is incomplete' in result.stderr,
               'prepare must refuse a stride inferred from sparse symbols', result)
        expect_unchanged(sparse_path, sparse, result, 'sparse-symbol image')

        # LC_SEGMENT_64 claiming two sections in a header-only command: the
        # old walk read phantom sections out of the next command's bytes.
        shortcmd = bytearray(image)
        struct.pack_into('<I', shortcmd, 36, 72)
        shortcmd_path = os.path.join(tmp, 'shortcmd.macho')
        open(shortcmd_path, 'wb').write(shortcmd)
        result = run(shortcmd_path)
        expect(result.returncode != 0
               and 'claims 2 sections in 72 bytes' in result.stderr,
               'prepare must refuse a segment command too short for its sections', result)
        expect_unchanged(shortcmd_path, shortcmd, result, 'short-segment image')

        # A second __text in __TEXT: the dict key must not quietly keep the
        # last extent.
        dup = bytearray(image)
        at = dup.find(b'__fips_hmacs\0\0\0\0')
        expect(at > 0, 'fixture carries the __fips_hmacs section name', result)
        dup[at:at + 16] = b'__text' + b'\0' * 10
        dup_path = os.path.join(tmp, 'dup.macho')
        open(dup_path, 'wb').write(dup)
        result = run(dup_path)
        expect(result.returncode != 0 and 'duplicate section' in result.stderr,
               'prepare must refuse a duplicate section', result)
        expect_unchanged(dup_path, dup, result, 'duplicate-section image')

        # String table shrunk under the symbols: names past its end are
        # malformed, not whatever bytes follow the table in the file. The
        # LC_SYMTAB fields sit at 496+8 (two 232-byte segments after the
        # 32-byte header); strsize is the fourth field.
        badstr = bytearray(image)
        struct.pack_into('<I', badstr, 496 + 8 + 12, 1)
        badstr_path = os.path.join(tmp, 'badstr.macho')
        open(badstr_path, 'wb').write(badstr)
        result = run(badstr_path)
        expect(result.returncode != 0 and 'string table' in result.stderr,
               'prepare must refuse symbol names past the string table', result)
        expect_unchanged(badstr_path, badstr, result, 'bad-string-table image')

        # No symbols at all: a stripped image cannot prove the seal is not
        # needed, so it must not exit 0 past the placeholder HMAC.
        nosym = bytearray(image)
        struct.pack_into('<I', nosym, 496 + 8 + 4, 0)
        nosym_path = os.path.join(tmp, 'nosym.macho')
        open(nosym_path, 'wb').write(nosym)
        result = run(nosym_path)
        expect(result.returncode != 0 and 'no symbol table' in result.stderr,
               'prepare must refuse a stripped image', result)
        expect_unchanged(nosym_path, nosym, result, 'stripped image')

        # __fips_hmacs starting 16 bytes before __text overlaps the hashed
        # range even though its start is outside it. Addr moves with the
        # fileoff so the refusal is the overlap, not congruence.
        overlap = bytearray(image)
        struct.pack_into('<Q', overlap, 216, TEXT_VA - 16)
        struct.pack_into('<I', overlap, 232, 0x400 - 16)
        overlap_path = os.path.join(tmp, 'overlap.macho')
        open(overlap_path, 'wb').write(overlap)
        result = run(overlap_path)
        expect(result.returncode != 0 and 'overlaps the hashed text' in result.stderr
               and bytes(overlap) == open(overlap_path, 'rb').read(),
               'prepare must refuse a partially overlapping HMAC field', result)

        # __fips_hmacs fileoff inside the file but outside __TEXT's file
        # range: the digest would land on bytes the VA never maps.
        outside = bytearray(image)
        struct.pack_into('<I', outside, 232, 0x2500)
        outside_path = os.path.join(tmp, 'outside.macho')
        open(outside_path, 'wb').write(outside)
        result = run(outside_path)
        expect(result.returncode != 0 and 'outside its segment' in result.stderr
               and bytes(outside) == open(outside_path, 'rb').read(),
               'prepare must refuse a section outside its segment', result)

        # __kalloc_var claiming the __kalloc_type bytes: clearing/checking
        # the same flag words twice must not pass as two sections. The var
        # addr moves with its fileoff so the refusal is the range overlap,
        # not the congruence check in section().
        data_off = (0x400 + TEXT_SIZE + 32 + 0xf) & ~0xf
        koverlap = bytearray(image)
        struct.pack_into('<I', koverlap, 464, data_off)
        struct.pack_into('<Q', koverlap, 448, DATA_VA)
        koverlap_path = os.path.join(tmp, 'koverlap.macho')
        open(koverlap_path, 'wb').write(koverlap)
        result = run(koverlap_path)
        expect(result.returncode != 0 and 'overlaps __kalloc_type' in result.stderr
               and bytes(koverlap) == open(koverlap_path, 'rb').read(),
               'prepare must refuse overlapping kalloc sections', result)

        # sizeofcmds shrunk to 0: commands past the declared area are not
        # genuine, however well-formed they look.
        badsize = bytearray(image)
        struct.pack_into('<I', badsize, 20, 0)
        badsize_path = os.path.join(tmp, 'badsize.macho')
        open(badsize_path, 'wb').write(badsize)
        result = run(badsize_path)
        expect(result.returncode != 0 and 'past sizeofcmds 0' in result.stderr,
               'prepare must refuse commands past sizeofcmds', result)
        expect_unchanged(badsize_path, badsize, result, 'bad-sizeofcmds image')

        # sizeofcmds shrunk to exclude only the last command: the per-command
        # bound (not the final end check) is what refuses it, and the text
        # must say so. The three commands occupy 488 bytes after the header.
        badsize2 = bytearray(image)
        struct.pack_into('<I', badsize2, 20, 488 - 24)
        expect_refusal(tmp, 'badsize2.macho', badsize2, 'past sizeofcmds 464')

        # A second LC_SYMTAB must not silently replace the first table.
        dupsym, _ = build(dup_symtab=True)
        dupsym_path = os.path.join(tmp, 'dupsym.macho')
        open(dupsym_path, 'wb').write(dupsym)
        result = run(dupsym_path)
        expect(result.returncode != 0 and 'duplicate LC_SYMTAB' in result.stderr,
               'prepare must refuse a duplicate LC_SYMTAB', result)
        expect_unchanged(dupsym_path, dupsym, result, 'duplicate-symtab image')

        # Header-kind refusals, each with its own message. Field offsets in
        # this fixture: magic 0, filetype 12, first cmdlen 36, __text addr
        # 136, __fips_hmacs size 224 / fileoff 232 / flags 248, second
        # segment fileoff 304 / filesize 312, __kalloc_type name 336 /
        # fileoff 384, LC_SYMTAB cmdlen 500.
        badmagic = bytearray(image)
        struct.pack_into('<I', badmagic, 0, 0x01234567)
        expect_refusal(tmp, 'badmagic.macho', badmagic, 'not a 64-bit Mach-O')

        badkind = bytearray(image)
        struct.pack_into('<I', badkind, 12, 6)   # MH_DYLIB, not kind 12 or 2
        expect_refusal(tmp, 'badkind.macho', badkind, 'not a 64-bit MH_EXECUTE Mach-O')

        seglen = bytearray(image)
        struct.pack_into('<I', seglen, 36, 71)
        expect_refusal(tmp, 'seglen.macho', seglen, 'is shorter than its header')

        symlen = bytearray(image)
        struct.pack_into('<I', symlen, 500, 16)
        expect_refusal(tmp, 'symlen.macho', symlen, 'is shorter than its fields')

        # __text VA below its segment: the VM-range half of the containment
        # check (the file-range half is the outside fixture above).
        badva = bytearray(image)
        struct.pack_into('<Q', badva, 136, TEXT_VA - 0x1000)
        expect_refusal(tmp, 'badva.macho', badva, 'lies outside its segment')

        # __text claiming bytes past EOF with segment ranges enlarged to
        # admit it: only the section() EOF check can refuse this.
        past_eof = bytearray(image)
        struct.pack_into('<Q', past_eof, 64, 0x1000000)    # __TEXT vmsize
        struct.pack_into('<Q', past_eof, 80, 0x1000000)    # __TEXT filesize
        struct.pack_into('<Q', past_eof, 144, 0x100000)    # __text size
        expect_refusal(tmp, 'past-eof.macho', past_eof, 'runs past the file')

        # __fips_hmacs must be exactly the 32-byte digest field.
        fips16 = bytearray(image)
        struct.pack_into('<Q', fips16, 224, 16)
        expect_refusal(tmp, 'fips16.macho', fips16, '__fips_hmacs is 16 bytes, expected 32')

        # Sections the tool keys on, renamed away.
        notext = bytearray(image)
        notext[104:120] = b'__texx' + b'\0' * 10
        expect_refusal(tmp, 'notext.macho', notext, 'no __TEXT,__text')

        nokalloc = bytearray(image)
        nokalloc[336:352] = b'__kalloc_tyz' + b'\0' * 4
        expect_refusal(tmp, 'nokalloc.macho', nokalloc,
                       'no __DATA_CONST,__kalloc_type section')

        # A kalloc section moved onto the hashed text / the seal field
        # (segment file range widened so the parse containment admits it;
        # only fix_seal's overlap checks can refuse). The flag words at the
        # moved location are made view-shaped so fix_kalloc (which runs
        # first) accepts the section and the refusal comes from fix_seal.
        viewflags = KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY
        kov_text = bytearray(image)
        struct.pack_into('<Q', kov_text, 288, DATA_VA)
        struct.pack_into('<Q', kov_text, 296, 0x3000)
        struct.pack_into('<Q', kov_text, 304, 0)
        struct.pack_into('<Q', kov_text, 312, 0x3000)
        struct.pack_into('<I', kov_text, 384, 0x1000)
        struct.pack_into('<Q', kov_text, 368, DATA_VA + 0x1000)
        struct.pack_into('<Q', kov_text, 448, DATA_VA + (data_off + 0x80))
        struct.pack_into('<I', kov_text, 0x1000 + 40, viewflags)
        struct.pack_into('<I', kov_text, 0x1000 + 64 + 40, viewflags)
        expect_refusal(tmp, 'kov-text.macho', kov_text,
                       '__kalloc_type overlaps the hashed text')

        kov_hmac = bytearray(image)
        struct.pack_into('<Q', kov_hmac, 288, DATA_VA)
        struct.pack_into('<Q', kov_hmac, 296, 0x3000)
        struct.pack_into('<Q', kov_hmac, 304, 0)
        struct.pack_into('<Q', kov_hmac, 312, 0x3000)
        struct.pack_into('<I', kov_hmac, 384, 0x400 + TEXT_SIZE)
        struct.pack_into('<Q', kov_hmac, 368, DATA_VA + 0x400 + TEXT_SIZE)
        struct.pack_into('<Q', kov_hmac, 448, DATA_VA + (data_off + 0x80))
        struct.pack_into('<I', kov_hmac, 0x400 + TEXT_SIZE + 40, viewflags)
        struct.pack_into('<I', kov_hmac, 0x400 + TEXT_SIZE + 64 + 40, viewflags)
        expect_refusal(tmp, 'kov-hmac.macho', kov_hmac,
                       '__kalloc_type overlaps __fips_hmacs')

        # _view_1 moved exactly onto the __kalloc_type end: it must not
        # count as a view symbol (addr <= value < addr+size), so the
        # inferred stride doubles and the skipped-view scan refuses.
        # Entry 2's value field, located via the string table anchor.
        boundary = bytearray(image)
        symoff = boundary.find(b'\0_source_corecrypto14_bootstrap') - 4 * 16
        struct.pack_into('<Q', boundary, symoff + 2 * 16 + 8, DATA_VA + 0x80)
        expect_refusal(tmp, 'boundary.macho', boundary, 'symbol coverage is incomplete')

        # A zerofill-typed __fips_hmacs (S_ZEROFILL type 0x1) at its normal
        # congruent fileoff is accepted: the loaders map segment file
        # bytes, so the digest lands at the field VA regardless of type.
        # The old fixture moved the fileoff outside the segment and was
        # accepted; that digest landed at the wrong VA. Congruence, not
        # type, is now the gate (next fixture).
        zerofill = bytearray(image)
        struct.pack_into('<I', zerofill, 248, 0x1)
        zf_path = os.path.join(tmp, 'zerofill.macho')
        open(zf_path, 'wb').write(zerofill)
        result = run(zf_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'a zerofill-typed seal field at its congruent offset must be accepted', result)

        # The same zerofill field with its fileoff moved past the segment:
        # incongruent, so the digest would land at the wrong VA. Refuse.
        zinconc = bytearray(image)
        struct.pack_into('<I', zinconc, 248, 0x1)
        struct.pack_into('<I', zinconc, 232, 0x2500)
        expect_refusal(tmp, 'z-incongruent.macho', zinconc, 'incongruent')

        # A congruent zerofill seal field in the segment's zero-fill tail
        # (segment filesize shrunk to the field's fileoff): the loader
        # maps zeros at that VA, but the tool would hash/edit the file
        # bytes there. File range, not congruence, refuses this one.
        ztail = bytearray(image)
        struct.pack_into('<I', ztail, 248, 0x1)
        struct.pack_into('<Q', ztail, 80, hmac_off)
        expect_refusal(tmp, 'z-tail.macho', ztail,
                       'outside its segment file range')

        # A regular seal field inside its segment but off its VA offset:
        # incongruent (fileoff 0x2410 vs addr offset 0x2400).
        incongruent = bytearray(image)
        struct.pack_into('<I', incongruent, 232, 0x2410)
        expect_refusal(tmp, 'incongruent.macho', incongruent, 'incongruent')

        # A congruent seal field relocated onto the Mach-O header: the
        # digest would overwrite the magic and load commands.
        headerov = bytearray(image)
        struct.pack_into('<Q', headerov, 216, TEXT_VA - 0x400)
        struct.pack_into('<I', headerov, 232, 0)
        expect_refusal(tmp, 'headerov.macho', headerov, 'overlaps the Mach-O header')

        # Kalloc sections congruent but VA-aliased onto the hashed text
        # (segment vmaddr moved with them; file ranges stay disjoint):
        # only the by-address overlap check in fix_seal can refuse this.
        vaalias = bytearray(image)
        struct.pack_into('<Q', vaalias, 288, TEXT_VA + 0x400)
        struct.pack_into('<Q', vaalias, 368, TEXT_VA + 0x400)
        struct.pack_into('<Q', vaalias, 448, TEXT_VA + 0x480)
        expect_refusal(tmp, 'vaalias.macho', vaalias,
                       '__kalloc_type overlaps the hashed text by address')

        # Populated symtab without the bootstrap symbol: no seal is needed
        # and none is written (the placeholder field stays zero).
        noboot = bytearray(image)
        at = noboot.find(b'_source_corecrypto14_bootstrap')
        expect(at > 0, 'fixture carries the bootstrap symbol name', result)
        noboot[at + len(b'_source_corecrypto14_bootstrap') - 1] = ord('x')
        noboot_path = os.path.join(tmp, 'noboot.macho')
        open(noboot_path, 'wb').write(noboot)
        result = run(noboot_path)
        expect(result.returncode == 0
               and 'no source corecrypto bootstrap; POST seal not needed' in result.stdout,
               'a populated symtab without bootstrap must skip the seal', result)
        expect(open(noboot_path, 'rb').read()[hmac_off:hmac_off + 32] == bytes(32),
               'no seal may be written without the bootstrap symbol', result)

        # No-bootstrap does not skip the kalloc overlap checks: fix_kalloc
        # has already cleared flag words, so a __kalloc_type aliasing the
        # hashed text must refuse here too, not exit 0 edited. Same
        # congruent alias as kov-text, bootstrap name mutated away.
        nobootkov = bytearray(image)
        struct.pack_into('<Q', nobootkov, 288, DATA_VA)
        struct.pack_into('<Q', nobootkov, 296, 0x3000)
        struct.pack_into('<Q', nobootkov, 304, 0)
        struct.pack_into('<Q', nobootkov, 312, 0x3000)
        struct.pack_into('<I', nobootkov, 384, 0x1000)
        struct.pack_into('<Q', nobootkov, 368, DATA_VA + 0x1000)
        struct.pack_into('<Q', nobootkov, 448, DATA_VA + (data_off + 0x80))
        struct.pack_into('<I', nobootkov, 0x1000 + 40, viewflags)
        struct.pack_into('<I', nobootkov, 0x1000 + 64 + 40, viewflags)
        at = nobootkov.find(b'_source_corecrypto14_bootstrap')
        nobootkov[at + len(b'_source_corecrypto14_bootstrap') - 1] = ord('x')
        expect_refusal(tmp, 'noboot-kov.macho', nobootkov,
                       '__kalloc_type overlaps the hashed text')

        # An undefined bootstrap symbol does not count: has_symbol
        # requires N_SECT, so an N_UNDF entry (kind 0x01) is not evidence
        # the bootstrap code is in this image. Entry 0 kind byte at +4.
        localboot = bytearray(image)
        localboot[symoff + 4] = 0x01
        lb_path = os.path.join(tmp, 'localboot.macho')
        open(lb_path, 'wb').write(localboot)
        result = run(lb_path)
        expect(result.returncode == 0
               and 'POST seal not needed' in result.stdout,
               'an undefined bootstrap symbol must not trigger the seal', result)
        expect(open(lb_path, 'rb').read()[hmac_off:hmac_off + 32] == bytes(32),
               'an undefined bootstrap symbol must not be sealed', result)

        # __text carried by a __TEXT_EXEC segment is the text fipspost
        # hashes; renaming its segment field must still seal.
        texexec = bytearray(image)
        texexec[120:136] = b'__TEXT_EXEC' + b'\0' * 5
        te_path = os.path.join(tmp, 'texexec.macho')
        open(te_path, 'wb').write(texexec)
        result = run(te_path)
        expect(result.returncode == 0, 'prepare must accept __TEXT_EXEC __text', result)
        expect(open(te_path, 'rb').read()[hmac_off:hmac_off + 32] == want,
               '__TEXT_EXEC text must be sealed with the same digest', result)

        # An unwritable sidecar path is refused by name after the image
        # write, not as a traceback.
        blocked_out = os.path.join(tmp, 'blocked.macho')
        os.mkdir(blocked_out + '.prepare.json')
        result = run(src_path, '--output', blocked_out)
        expect(result.returncode != 0 and 'cannot write report' in result.stderr
               and 'Traceback' not in result.stderr,
               'an unwritable sidecar must be refused by name', result)

        # Stride scan near the section end: a view-shaped word just past
        # the section (at +168 of a 160-byte section) is not a skipped
        # view and must not refuse a well-formed image. Driven in-process
        # against a fake MachO, since the fixture's own sections sit back
        # to back in the file and cannot grow the first one.
        spec = importlib.util.spec_from_file_location('prepare', TOOL)
        prepare = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(prepare)

        class FakeMachO:
            def __init__(self):
                self.symbols = {
                    '_v0': {(0x1000, 2)}, '_v1': {(0x1040, 2)},
                }
                self.extents = {
                    ('__DATA_CONST', '__kalloc_type'): (0x1000, 160, 0),
                    ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
                }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake_data = bytearray(2000)
        viewflags = KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY
        struct.pack_into('<I', fake_data, 40, viewflags)
        struct.pack_into('<I', fake_data, 120, viewflags)
        # Past the 160-byte section, with an unrelated bit set: the scan
        # guard must skip it without reading it as a skipped view or
        # clearing it as a visited one.
        struct.pack_into('<I', fake_data, 168, KT_CHANGED | KT_CHANGED2 | 0x100)
        struct.pack_into('<I', fake_data, 1000 + 72, viewflags)
        views, changed = prepare.fix_kalloc(FakeMachO(), fake_data, False)
        expect(views == 3, 'stride scan must stay inside the section', result)
        expect(changed == 3, 'exactly the three DATA_ONLY words are cleared', result)
        for off in (40, 120, 1000 + 72):
            got_flags = struct.unpack_from('<I', fake_data, off)[0]
            expect(got_flags == KT_CHANGED | KT_CHANGED2,
                   f'cleared word at {off} must be exactly the CHANGED bits', result)
        expect(struct.unpack_from('<I', fake_data, 168)[0]
               == KT_CHANGED | KT_CHANGED2 | 0x100,
               'the word past the section must be untouched', result)

        # A section whose size is no whole number of views is refused:
        # 100 bytes, 3 symbols (the count does not divide the size, so the
        # base stride stands) and 100 % 64 != 0.
        class FakeMachO3:
            symbols = {'_a': {(0x1000, 2)}, '_b': {(0x1040, 2)}, '_c': {(0x1080, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 100, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        raised = ''
        try:
            prepare.fix_kalloc(FakeMachO3(), bytearray(2000), False)
        except SystemExit as exc:
            raised = str(exc)
        expect('not a whole number of 64-byte views' in raised,
               'a non-multiple section size must be refused', result)

        # Alias symbols naming each view twice (same value, two names) must
        # count once: with 128-byte views the doubled count would infer a
        # 64-byte stride and visit mid-view words; the deduped count infers
        # the true 128 and clears only the real flag words.
        class FakeMachO4:
            symbols = {'_a': {(0x1000, 2)}, '_a2': {(0x1000, 2)},
                       '_b': {(0x1080, 2)}, '_b2': {(0x1080, 2)},
                       '_v0': {(0x2000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 256, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake4 = bytearray(2000)
        struct.pack_into('<I', fake4, 40, viewflags)
        struct.pack_into('<I', fake4, 128 + 40, viewflags)
        struct.pack_into('<I', fake4, 1000 + 72, viewflags)
        views, changed = prepare.fix_kalloc(FakeMachO4(), fake4, False)
        expect(views == 3 and changed == 3,
               'aliased view symbols must not halve the inferred stride', result)
        for off in (40, 128 + 40, 1000 + 72):
            got_flags = struct.unpack_from('<I', fake4, off)[0]
            expect(got_flags == KT_CHANGED | KT_CHANGED2,
                   f'cleared word at {off} must be exactly the CHANGED bits', result)

    print('prepare-test: pass: 3 views, seal, idempotence, --output, sidecar and refusal fixtures')
    return 0


if __name__ == '__main__':
    sys.exit(main())
