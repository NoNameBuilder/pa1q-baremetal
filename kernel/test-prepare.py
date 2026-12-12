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
import builtins
import contextlib
import hashlib
import hmac
import io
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


def build(with_static_if=False, kind=2, drop_view=False, dup_symtab=False, text_exec=False,
          bootstrap_last=False, drop_bootstrap=False, strtab_first=False, strsize_cut=0):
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

    symbols = [] if drop_bootstrap else [(1, '_source_corecrypto14_bootstrap', TEXT_VA)]
    for index in range(KALLOC_FIXED):
        if drop_view and index == 1:
            continue
        symbols.append((2, '_view_%d' % index, DATA_VA + index * 64))
    for index in range(KALLOC_VAR):
        symbols.append((2, '_var_%d' % index, DATA_VA + 0x80 + index * 80))
    if with_static_if:
        symbols.append((1, '_static_if_tests_setup', TEXT_VA + 4))
    if bootstrap_last and not drop_bootstrap:
        symbols.append(symbols.pop(0))

    if text_exec:
        # __text in its own __TEXT_EXEC segment (as the real kernel carries
        # it), __fips_hmacs alone in __TEXT: the parser keys sections by
        # their LC_SEGMENT_64 name, so renaming a section's segname field
        # (the old fixture) proved nothing about __TEXT_EXEC handling.
        text_cmds = [
            segment('__TEXT', TEXT_VA - 0x400, 0x4400, 0, data_off, [
                section('__fips_hmacs', '__TEXT', HMAC_VA, 32, hmac_off),
            ], maxprot=5, initprot=5),
            segment('__TEXT_EXEC', TEXT_VA, TEXT_SIZE, text_off, TEXT_SIZE, [
                section('__text', '__TEXT_EXEC', TEXT_VA, TEXT_SIZE, text_off, SECT_ATTR),
            ], maxprot=5, initprot=5),
            segment('__DATA_CONST', DATA_VA, 0x1000, data_off, len(fixed) + len(var), [
                section('__kalloc_type', '__DATA_CONST', DATA_VA, len(fixed), data_off),
                section('__kalloc_var', '__DATA_CONST', DATA_VA + 0x80, len(var), var_off),
            ]),
        ]
    else:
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
    if strtab_first:
        stroff = symoff
        entry_off = stroff + len(strtab)
    else:
        stroff = symoff + symtab_size
        entry_off = symoff
    symtab = struct.pack('<IIII', entry_off, len(entries), stroff,
                         len(strtab) - strsize_cut)

    cmds = b''.join(text_cmds) + struct.pack('<II', 0x2, 24) + symtab
    if dup_symtab:
        cmds += struct.pack('<II', 0x2, 24) + symtab
    header = struct.pack('<7I', 0xfeedfacf, 0x0100000c, 0, kind,
                         (5 if text_exec else 4) if dup_symtab else (4 if text_exec else 3),
                         len(cmds), 0x200001)
    header += b'\0' * 4
    image = bytearray(header + cmds)
    image += b'\0' * (text_off - len(image))
    image[text_off:text_off + TEXT_SIZE] = text
    image[hmac_off:hmac_off + 32] = hmac_field
    image[data_off:data_off + len(fixed)] = fixed
    image[var_off:var_off + len(var)] = var
    image += b'\0' * (symoff - len(image))
    image += (strtab + b''.join(entries)) if strtab_first else (b''.join(entries) + strtab)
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

        # Round-29: --check --output still writes nothing: no output
        # image, no sidecar, and the input byte-identical, even
        # though the check fails on the unprepared image.
        checked_out = os.path.join(tmp, 'checked-out.macho')
        result = run(path, '--check', '--output', checked_out)
        expect(result.returncode == 1
               and not os.path.exists(checked_out)
               and not os.path.exists(checked_out + '.prepare.json')
               and open(path, 'rb').read() == image
               and 'did not match' in result.stdout
               and 'wrote' not in result.stdout,
               '--check --output must write nothing', result)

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
        # Round-47: sidecar seal key order is offset then bytes.
        expect('    "code_file_offset": "0x400",\n    "code_bytes": %d,\n' % TEXT_SIZE
               in open(path + '.prepare.json').read(),
               'sidecar seal key order must be code_file_offset then code_bytes',
               result)
        # Round-49: the rest of the seal dict keeps its key order.
        expect('    "hmac_file_offset": "%s",\n    "hmac_sha256": "%s",\n'
               '    "stored_sha256": "%s",\n    "matched": true\n'
               % (hex(hmac_off), want.hex(), '00' * 32)
               in open(path + '.prepare.json').read(),
               'sidecar seal key order must be hmac_file_offset, '
               'hmac_sha256, stored_sha256, matched', result)
        # Round-46: sidecar key order is views then cleared.
        expect('  "kalloc_views": 3,\n  "kalloc_data_only_cleared": 3,\n'
               in open(path + '.prepare.json').read(),
               'sidecar key order must be views then cleared', result)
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

        # Changed-only --check: one KT_DATA_ONLY re-set on the fixed image
        # (seal still matches, it hashes __text only). The check must fail
        # on the changed count alone.
        changedonly = bytearray(fixed)
        struct.pack_into('<I', changedonly, data_off + 40,
                         KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY)
        co_path = os.path.join(tmp, 'changedonly.macho')
        open(co_path, 'wb').write(changedonly)
        result = run(co_path, '--check')
        expect(result.returncode == 1
               and '1 still KT_DATA_ONLY' in result.stdout
               and 'matches' in result.stdout,
               'a changed-only --check must fail on the view count', result)

        # Idempotent: a second run writes the same bytes, warns about
        # nothing, and rewrites the sidecar with the stored digest.
        result = run(path)
        expect(result.returncode == 0, 'a second prepare must succeed', result)
        expect(open(path, 'rb').read() == fixed, 'prepare must be idempotent', result)
        expect(result.stderr == '', 'an idempotent rerun must be silent', result)
        expect(open(path + '.prepare.json').read().count('"kernel_sha256"') == 1,
               'the sidecar must be rewritten, not appended to', result)
        expect(json.load(open(path + '.prepare.json'))['fips_seal']['stored_sha256'] == want.hex(),
               'an idempotent rerun must rewrite the sidecar', result)

        # Refusals.
        static_if, _ = build(with_static_if=True)
        expect_refusal(tmp, 'static-if.macho', static_if, 'static_if')

        # The static_if refusal keys on the symbol kind (N_SECT), not
        # bare name presence: the same name at kind 0x01 (no section)
        # must not refuse, and the seal must be written normally.
        static_if_kind = bytearray(static_if)
        at = 32
        while struct.unpack_from('<I', static_if_kind, at)[0] != 0x2:
            at += struct.unpack_from('<I', static_if_kind, at + 4)[0]
        symoff_k, nsyms_k, stroff_k, _sz_k = struct.unpack_from('<IIII', static_if_kind, at + 8)
        name_at = bytes(static_if_kind).find(b'_static_if_tests_setup\0')
        want_strx = name_at - stroff_k
        for entry_i in range(nsyms_k):
            if struct.unpack_from('<I', static_if_kind, symoff_k + entry_i * 16)[0] == want_strx:
                static_if_kind[symoff_k + entry_i * 16 + 4] = 0x01
                break
        kind_path = os.path.join(tmp, 'static-if-kind.macho')
        open(kind_path, 'wb').write(bytes(static_if_kind))
        result = run(kind_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'a kind-0x01 static_if name must not trigger the refusal', result)

        collection, _ = build(kind=12)
        expect_refusal(tmp, 'collection', collection, 'kernel collection')
        # Round-31: the refusal tail names the sealing script exactly.
        coll_path = os.path.join(tmp, 'collection2.macho')
        open(coll_path, 'wb').write(collection)
        result = run(coll_path)
        expect(result.returncode != 0
               and result.stderr ==
               f"{coll_path}: a kernel collection, not a bare MH_EXECUTE; "
               'seal it with scripts/seal-source-crypto-kernel.py\n',
               'the collection refusal must name the sealing script', result)
        # Round-35: kind 12 still reads as a collection when the
        # caching flag bit is set, and the file stays untouched.
        collnum = bytearray(collection)
        struct.pack_into('<I', collnum, 24, 0x200001 | 0x80000000)
        collnum_path = os.path.join(tmp, 'collmember.macho')
        open(collnum_path, 'wb').write(bytes(collnum))
        result = run(collnum_path)
        expect(result.returncode != 0
               and result.stderr ==
               f"{collnum_path}: a kernel collection, not a bare MH_EXECUTE; "
               'seal it with scripts/seal-source-crypto-kernel.py\n'
               and open(collnum_path, 'rb').read() == bytes(collnum),
               'kind 12 with DYLIB_IN_CACHE must refuse as a collection', result)

        member, _ = build()
        member = bytearray(member)
        struct.pack_into('<I', member, 24, 0x200001 | 0x80000000)
        expect_refusal(tmp, 'member.macho', member, 'kernelcache member')

        # A view whose flags were not parsed (the fallback changed shape).
        broken = bytearray(image)
        struct.pack_into('<I', broken, 0x400 + TEXT_SIZE + 32 + 40, KT_DATA_ONLY)
        expect_refusal(tmp, 'broken.macho', broken,
                       '__kalloc_type[0]: flags 0x8 are not a parsed kalloc_type_view')

        # One CHANGED bit alone is not a parsed view either: the gate is
        # both bits, so loosening it to any-one-bit accepts this fixture.
        onebit = bytearray(image)
        struct.pack_into('<I', onebit, data_off + 40, KT_CHANGED | KT_DATA_ONLY)
        expect_refusal(tmp, 'onebit.macho', onebit, 'not a parsed kalloc_type_view')
        onebit2 = bytearray(image)
        struct.pack_into('<I', onebit2, data_off + 40, KT_CHANGED2 | KT_DATA_ONLY)
        expect_refusal(tmp, 'onebit2.macho', onebit2, 'not a parsed kalloc_type_view')

        # A truncated image: the symtab walk runs past the buffer and the
        # struct.error is reported as a malformed Mach-O, not a traceback.
        # The symtab bounds check names this refusal; asserting only the
        # shared prefix would pass with that check deleted and a later
        # struct.error caught instead.
        expect_refusal(tmp, 'truncated.macho', image[:0x1000],
                       'symbol table runs past the file')

        # Each symtab bound alone: strsize enlarged past EOF (symoff and
        # nsyms still in range), and nsyms enlarged past EOF (strsize
        # still in range). Deleting either disjunct accepts its fixture.
        bigstr = bytearray(image)
        struct.pack_into('<I', bigstr, 496 + 8 + 12, 0x100000)
        expect_refusal(tmp, 'bigstr.macho', bigstr, 'symbol table runs past the file')
        bignsyms = bytearray(image)
        struct.pack_into('<I', bignsyms, 496 + 8 + 4, 0x100000)
        expect_refusal(tmp, 'bignsyms.macho', bignsyms, 'symbol table runs past the file')

        # A zero-length load command never advances the parser walk.
        zerolen = bytearray(image)
        struct.pack_into('<I', zerolen, 36, 0)
        expect_refusal(tmp, 'zerolen.macho', zerolen,
                       'has length 0, past sizeofcmds')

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
        # The input opens read-only ("rb", not "r+b"): a write-protected
        # source still prepares via --output, byte-identical.
        ro_path = os.path.join(tmp, 'ro-source.macho')
        ro_out = os.path.join(tmp, 'ro-prepared.macho')
        open(ro_path, 'wb').write(image)
        os.chmod(ro_path, 0o444)
        result = run(ro_path, '--output', ro_out)
        expect(result.returncode == 0, 'a read-only source must prepare', result)
        expect(open(ro_path, 'rb').read() == image,
               'a read-only source must stay unchanged', result)
        expect(open(ro_out, 'rb').read() == fixed,
               '--output from a read-only source must write the prepared bytes', result)
        os.chmod(ro_path, 0o644)
        out_sidecar = json.load(open(out_path + '.prepare.json'))
        expect(out_sidecar['kernel_sha256'] == hashlib.sha256(fixed).hexdigest()
               and out_sidecar['kalloc_views'] == 3
               and out_sidecar['kalloc_data_only_cleared'] == 3
               and out_sidecar['fips_seal']['matched'] is True
               and out_sidecar['fips_seal']['hmac_sha256'] == want.hex(),
               '--output sidecar must describe the prepared bytes and seal', result)
        # The sidecar bytes are part of the report format: indent-2 JSON
        # with exactly one trailing newline.
        sidecar_text = open(out_path + '.prepare.json').read()
        expect(sidecar_text.endswith('}\n') and '\n  "' in sidecar_text,
               'the sidecar must be indent-2 JSON ending in a newline', result)

        # A missing input is refused by name, not as a traceback.
        absent = os.path.join(tmp, 'absent.macho')
        result = run(absent)
        expect(result.returncode != 0
               and result.stderr.startswith(f'{absent}: cannot read kernel image (')
               and 'Traceback' not in result.stderr,
               'prepare must refuse a missing image cleanly', result)
        expect(result.stderr == f"{absent}: cannot read kernel image ([Errno 2] No such file or directory: '{absent}')\n",
               'a missing image must name the OS error', result)

        # An unwritable output is the same class: named, no traceback.
        no_out = os.path.join(tmp, 'no_dir', 'out.macho')
        result = run(src_path, '--output', no_out)
        expect(result.returncode != 0
               and result.stderr.startswith(f'{no_out}: cannot write kernel image (')
               and 'Traceback' not in result.stderr,
               'prepare must refuse an unwritable output cleanly', result)
        expect(result.stderr == f"{no_out}: cannot write kernel image ([Errno 2] No such file or directory: '{no_out}')\n",
               'an unwritable output must name the OS error', result)

        # A directory is not a readable image nor a writable output:
        # both refuse by name, never as a traceback.
        result = run(tmp)
        expect(result.returncode != 0 and 'cannot read kernel image' in result.stderr
               and 'Traceback' not in result.stderr,
               'prepare must refuse a directory image cleanly', result)
        result = run(src_path, '--output', tmp)
        expect(result.returncode != 0 and 'cannot write kernel image' in result.stderr
               and 'Traceback' not in result.stderr,
               'prepare must refuse a directory output cleanly', result)

        # --output '' falls back to in-place (the `or` in main), exactly
        # like no --output at all; and --output naming the input itself
        # writes in place without the 'wrote' line (path == kernel).
        empty_out = os.path.join(tmp, 'empty-out.macho')
        open(empty_out, 'wb').write(image)
        result = run(empty_out, '--output', '')
        expect(result.returncode == 0 and open(empty_out, 'rb').read() == fixed,
               "--output '' must prepare in place", result)
        same_out = os.path.join(tmp, 'same-out.macho')
        open(same_out, 'wb').write(image)
        result = run(same_out, '--output', same_out)
        expect(result.returncode == 0 and 'wrote' not in result.stdout
               and open(same_out, 'rb').read() == fixed,
               '--output naming the input must write quietly in place', result)

        # A segment flags word (segflags=4, as the real kernel's
        # __PRELINK_TEXT carries) is not part of nsects: the segment
        # still parses by its sections and seals.
        segflags_img = bytearray(image)
        struct.pack_into('<I', segflags_img, 32 + 68, 4)
        segflags_path = os.path.join(tmp, 'segflags.macho')
        open(segflags_path, 'wb').write(segflags_img)
        result = run(segflags_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'a segment with nonzero segflags must seal', result)
        expect(result.stderr == '',
               'a successful run writes nothing to stderr', result)

        # A view flag word with the top bit set round-trips unsigned:
        # clearing KT_DATA_ONLY keeps bit 31 (a signed read would go
        # negative and fail the '<I' pack as a traceback).
        hi_img = bytearray(image)
        hi_data_off = (0x400 + TEXT_SIZE + 32 + 15) & ~15
        hi_var_off = hi_data_off + KALLOC_FIXED * 64
        for flag_off in (hi_data_off + 40, hi_data_off + 64 + 40, hi_var_off + 72):
            word = struct.unpack_from('<I', hi_img, flag_off)[0] | 0x80000000
            struct.pack_into('<I', hi_img, flag_off, word)
        hi_path = os.path.join(tmp, 'hi-flag.macho')
        open(hi_path, 'wb').write(hi_img)
        result = run(hi_path)
        hi_done = open(hi_path, 'rb').read()
        expect(result.returncode == 0 and all(
            struct.unpack_from('<I', hi_done, off)[0] ==
            (0x80000000 | KT_CHANGED | KT_CHANGED2)
            for off in (hi_data_off + 40, hi_data_off + 64 + 40, hi_var_off + 72)),
            'a high-bit view flag word must round-trip with DATA_ONLY cleared',
            result)

        # Round-3 (inverted): a bootstrap name cut mid-name by the
        # declared string-table size is malformed, not truncated-and-
        # guessed. Reading to the bound invented a truncated name and
        # the image silently took the no-bootstrap path, leaving the
        # placeholder seal on a kernel that carries the bootstrap.
        # The sealed kernel has no unterminated names (census), so
        # refusing cannot affect it.
        cut_img, _ = build(bootstrap_last=True, strsize_cut=5)
        expect_refusal(tmp, 'strcut.macho', cut_img, 'not NUL-terminated')

        # Symbol entries ending exactly at EOF parse (the strtab sits
        # before them): only a run strictly past the file refuses.
        eof_img, _ = build(strtab_first=True)
        eof_path = os.path.join(tmp, 'entries-eof.macho')
        open(eof_path, 'wb').write(eof_img)
        result = run(eof_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'entries ending exactly at EOF must parse and seal', result)

        # A zero symbol count does not skip the table bounds check: an
        # out-of-file strtab still refuses as a malformed table, not as
        # a stripped image.
        nsyms_img = bytearray(image)
        at = 32
        while struct.unpack_from('<I', nsyms_img, at)[0] != 0x2:
            at += struct.unpack_from('<I', nsyms_img, at + 4)[0]
        struct.pack_into('<I', nsyms_img, at + 8 + 4, 0)
        struct.pack_into('<I', nsyms_img, at + 8 + 8, 0x7fffff00)
        expect_refusal(tmp, 'nsyms0.macho', bytes(nsyms_img),
                       'symbol table runs past the file')

        # No bootstrap symbol takes the no-seal path even when the
        # static_if initializer is present: the static_if refusal is
        # behind the bootstrap guard, not beside it.
        noboot_static, _ = build(with_static_if=True, drop_bootstrap=True)
        noboot_path = os.path.join(tmp, 'noboot-static.macho')
        open(noboot_path, 'wb').write(noboot_static)
        result = run(noboot_path)
        expect(result.returncode == 0 and 'POST seal not needed' in result.stdout,
               'a no-bootstrap image with static_if must pass unsealed', result)

        # Name reads keep all 16 bytes: a 16-char segment and section
        # name appear whole in the duplicate-section refusal.
        long_img = bytearray(bytes(image)
                             .replace(b'__DATA_CONST\0\0\0\0', b'__DATA_CONST_123')
                             .replace(b'__kalloc_type\0\0\0', b'__kalloc_type_12')
                             .replace(b'__kalloc_var\0\0\0\0', b'__kalloc_type_12'))
        expect_refusal(tmp, 'longnames.macho', bytes(long_img),
                       'duplicate section __DATA_CONST_123,__kalloc_type_12')

        # Round-24: a 16-char name reads exactly 16 bytes, not 17 into
        # vmaddr: with vmaddr low byte 0x01 the refusal still names
        # the bare 16-char segment, carries no stray \x01.
        long17 = bytearray(image)
        long17[272:288] = b'__DATA_CONST_123'
        long17[336:352] = b'__kalloc_type_12'
        long17[416:432] = b'__kalloc_type_12'
        struct.pack_into('<Q', long17, 288, DATA_VA + 1)
        struct.pack_into('<Q', long17, 368, DATA_VA + 1)
        expect_refusal(tmp, 'longseg17.macho', bytes(long17),
                       'duplicate section __DATA_CONST_123,__kalloc_type_12')
        # Round-25: the section-name read is also exactly 16 bytes:
        # the refusal's closing paren proves no 17th byte (the
        # segname's first char) rides along.
        expect_refusal(tmp, 'longsect17.macho', bytes(long17),
                       'duplicate section __DATA_CONST_123,__kalloc_type_12)')

        # Only one of two views carries a symbol: the inferred stride would
        # double and skip the second view. Refuse on the skipped view shape.
        sparse, _ = build(drop_view=True)
        expect_refusal(tmp, 'sparse.macho', sparse,
                       'symbol coverage is incomplete')

        # A single-bit skipped view must refuse: the kernel iterates
        # every base-stride view and panics unless BOTH CHANGED bits
        # are set (kalloc.c:736-739 kalloc_type_validate_flags), so
        # accepting 0x28 here would exit 0 leaving a panicking view.
        # expect_refusal also pins the image byte-identical afterwards.
        sparse1 = bytearray(sparse)
        struct.pack_into('<I', sparse1, data_off + 64 + 40,
                         KT_CHANGED | KT_DATA_ONLY)
        expect_refusal(tmp, 'sparse1.macho', sparse1,
                       'lacking both KT_CHANGED|KT_CHANGED2')
        sparse1b = bytearray(sparse)
        struct.pack_into('<I', sparse1b, data_off + 64 + 40,
                         KT_CHANGED2 | KT_DATA_ONLY)
        expect_refusal(tmp, 'sparse1b.macho', sparse1b,
                       'lacking both KT_CHANGED|KT_CHANGED2')
        # Both-clear at a skipped view stays accepted: it carries no
        # view-shaped evidence, so it is read as the interior word of
        # a visited larger-stride view (the kernel reads flags only
        # at its own stride), not as a missed view. The real kernel
        # has no skipped positions at all (inferred stride == base
        # stride in both sections), so this cannot mask a real view.
        sparse0 = bytearray(sparse)
        struct.pack_into('<I', sparse0, data_off + 64 + 40, 0)
        s0_path = os.path.join(tmp, 'sparse0.macho')
        open(s0_path, 'wb').write(sparse0)
        result = run(s0_path)
        expect(result.returncode == 0,
               'a both-clear skipped word must stay accepted', result)
        expect(struct.unpack_from('<I', open(s0_path, 'rb').read(),
                                  data_off + 64 + 40)[0] == 0,
               'the both-clear skipped word must be left untouched', result)

        # A both-bits skipped view already cleared of KT_DATA_ONLY is
        # the already-prepared shape: nothing to clear, so accept it
        # (idempotence) and leave the word untouched. The still-
        # DATA_ONLY both-bits shape above (sparse.macho) still refuses.
        sparse_done = bytearray(sparse)
        struct.pack_into('<I', sparse_done, data_off + 64 + 40,
                         KT_CHANGED | KT_CHANGED2)
        sd_path = os.path.join(tmp, 'sparse-done.macho')
        open(sd_path, 'wb').write(sparse_done)
        result = run(sd_path)
        expect(result.returncode == 0,
               'an already-prepared both-bits skipped view must accept', result)
        expect(struct.unpack_from('<I', open(sd_path, 'rb').read(),
                                  data_off + 64 + 40)[0]
               == KT_CHANGED | KT_CHANGED2,
               'the already-prepared skipped word must be left untouched', result)

        # A DATA_ONLY-only skipped word (neither CHANGED bit) must
        # refuse too: accepting it exited 0 leaving the missed view
        # on the data heap. expect_refusal pins the image unchanged.
        sparse_data = bytearray(sparse)
        struct.pack_into('<I', sparse_data, data_off + 64 + 40,
                         KT_DATA_ONLY)
        expect_refusal(tmp, 'sparse-data.macho', sparse_data,
                       'symbol coverage is incomplete')

        # KT bit lattice (round 3). XNU's flag enum (kalloc.h:293-308,
        # xnu-12377) names 0x1 KT_DEFAULT, 0x2 KT_PRIV_ACCT, 0x4
        # KT_SHARED_ACCT, 0x8 KT_DATA_ONLY, 0x10 KT_VM, 0x20 KT_CHANGED,
        # 0x40 KT_CHANGED2, 0x80 KT_PTR_ARRAY, 0x2000 KT_NOEARLY, 0x4000
        # KT_SLID, 0x8000 KT_PROCESSED and the 0xffff0000 KT_HASH mask;
        # 0x100/0x200/0x400/0x800/0x1000 are unnamed in this header.
        # prepare's contract is exact: a visited view must carry both
        # CHANGED bits (kalloc.c:736-739, kalloc_type_validate_flags)
        # and only KT_DATA_ONLY is cleared from it (the bit
        # kalloc_type_is_data, kalloc.c:763-767, keys on); every other
        # bit, named or not, passes through byte-identical. The sealed
        # census carries bits 0x1/0x2/0x4/0x20/0x40/0x2000 only.
        for bit in (0x1, 0x2, 0x4, 0x10, 0x80, 0x100, 0x200, 0x400,
                    0x800, 0x1000, 0x2000, 0x4000, 0x8000,
                    0x10000, 0x80000000, 0xffff0000):
            latt = bytearray(image)
            word = KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY | bit
            struct.pack_into('<I', latt, data_off + 40, word)
            latt_path = os.path.join(tmp, 'kt-%x.macho' % bit)
            open(latt_path, 'wb').write(latt)
            result = run(latt_path)
            got = struct.unpack_from('<I', open(latt_path, 'rb').read(),
                                     data_off + 40)[0]
            expect(result.returncode == 0
                   and got == word & ~KT_DATA_ONLY,
                   'visited view bit %#x must survive the clear' % bit,
                   result)

        # An all-ones visited word clears KT_DATA_ONLY and nothing else.
        allones = bytearray(image)
        struct.pack_into('<I', allones, data_off + 40, 0xffffffff)
        ao_path = os.path.join(tmp, 'kt-allones.macho')
        open(ao_path, 'wb').write(allones)
        result = run(ao_path)
        expect(result.returncode == 0
               and struct.unpack_from('<I', open(ao_path, 'rb').read(),
                                      data_off + 40)[0] == 0xfffffff7,
               'an all-ones visited word must clear only KT_DATA_ONLY',
               result)

        # Visited views without both CHANGED bits refuse, extra bits
        # or not: exactly one bit (with or without KT_DATA_ONLY) and
        # neither bit.
        for word in (KT_CHANGED | KT_DATA_ONLY | 0x800,
                     KT_CHANGED2 | 0x1000,
                     KT_DATA_ONLY | 0x800,
                     0x2000):
            bad = bytearray(image)
            struct.pack_into('<I', bad, data_off + 40, word)
            expect_refusal(tmp, 'kt-bad-%x.macho' % word, bad,
                           'are not a parsed kalloc_type_view')

        # Skipped-word lattice on the sparse fixture (drop_view): the
        # round-2 KT_DATA_ONLY guard and the single-CHANGED refusal
        # apply with extra bits set exactly as without, and accepted
        # skipped words stay byte-identical.
        for bit in (0x1, 0x800, 0x1000, 0x8000, 0xffff0000):
            done = bytearray(sparse)
            struct.pack_into('<I', done, data_off + 64 + 40,
                             KT_CHANGED | KT_CHANGED2 | bit)
            done_path = os.path.join(tmp, 'kt-skip-done-%x.macho' % bit)
            open(done_path, 'wb').write(done)
            result = run(done_path)
            expect(result.returncode == 0
                   and struct.unpack_from(
                       '<I', open(done_path, 'rb').read(),
                       data_off + 64 + 40)[0]
                   == KT_CHANGED | KT_CHANGED2 | bit,
                   'skipped prepared word with bit %#x must pass untouched'
                   % bit, result)
            for word in (KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY | bit,
                         KT_DATA_ONLY | bit):
                bad = bytearray(sparse)
                struct.pack_into('<I', bad, data_off + 64 + 40, word)
                expect_refusal(tmp, 'kt-skip-data-%x-%x.macho' % (word, bit),
                               bad, 'symbol coverage is incomplete')
            for word in (KT_CHANGED | bit, KT_CHANGED2 | KT_DATA_ONLY | bit):
                bad = bytearray(sparse)
                struct.pack_into('<I', bad, data_off + 64 + 40, word)
                expect_refusal(tmp, 'kt-skip-one-%x-%x.macho' % (word, bit),
                               bad, 'lacking both KT_CHANGED|KT_CHANGED2')
            # An interior-shaped word (neither CHANGED bit, no
            # KT_DATA_ONLY) stays accepted and untouched: the known
            # tradeoff pinned at sparse0 above, with bits set.
            interior = bytearray(sparse)
            struct.pack_into('<I', interior, data_off + 64 + 40, bit)
            int_path = os.path.join(tmp, 'kt-skip-int-%x.macho' % bit)
            open(int_path, 'wb').write(interior)
            result = run(int_path)
            expect(result.returncode == 0
                   and struct.unpack_from(
                       '<I', open(int_path, 'rb').read(),
                       data_off + 64 + 40)[0] == bit,
                   'interior skipped word with bit %#x must pass untouched'
                   % bit, result)

        # Duplicate symbol names bind by distinct value (round 3): the
        # sealed kernel carries most names twice (stab + symbol), so
        # renaming _view_1 onto _view_0 must still count two views and
        # clear both flag words, not halve the stride.
        dupname = bytearray(image)
        at = bytes(dupname).find(b'_view_1\0')
        expect(at > 0, 'fixture carries the _view_1 name', result)
        dupname[at + 6] = ord('0')
        dn_path = os.path.join(tmp, 'dupname.macho')
        open(dn_path, 'wb').write(dupname)
        result = run(dn_path)
        fixed_dn = open(dn_path, 'rb').read()
        expect(result.returncode == 0
               and struct.unpack_from('<I', fixed_dn, data_off + 40)[0]
               == KT_CHANGED | KT_CHANGED2
               and struct.unpack_from('<I', fixed_dn,
                                      data_off + 64 + 40)[0]
               == KT_CHANGED | KT_CHANGED2,
               'a duplicated view symbol name must still bind both views',
               result)

        # Same single-bit skipped refusal in the var section, whose
        # scan uses the 80-byte base stride / flag offset 72. Grow
        # __kalloc_var to two views (size field at 456, segment
        # filesize at 312) by inserting a symbol-less second view
        # before the symtab, whose offsets move by the same 80.
        var_sparse = bytearray(image)
        var_second = bytearray(80)
        struct.pack_into('<I', var_second, 72, KT_CHANGED | KT_DATA_ONLY)
        var_off0 = data_off + KALLOC_FIXED * 64
        var_sparse[var_off0 + 80:var_off0 + 80] = var_second
        struct.pack_into('<Q', var_sparse, 456,
                         struct.unpack_from('<Q', var_sparse, 456)[0] + 80)
        struct.pack_into('<Q', var_sparse, 312,
                         struct.unpack_from('<Q', var_sparse, 312)[0] + 80)
        at = 32
        while struct.unpack_from('<I', var_sparse, at)[0] != 0x2:
            at += struct.unpack_from('<I', var_sparse, at + 4)[0]
        symoff_v, _ns_v, stroff_v, _sz_v = struct.unpack_from(
            '<IIII', var_sparse, at + 8)
        struct.pack_into('<I', var_sparse, at + 8, symoff_v + 80)
        struct.pack_into('<I', var_sparse, at + 8 + 8, stroff_v + 80)
        expect_refusal(tmp, 'sparse-var.macho', var_sparse,
                       '__kalloc_var: stride 0xa0 from 1 symbols skips '
                       'a view at +0x50 with flags 0x28 lacking both')

        # LC_SEGMENT_64 claiming two sections in a header-only command: the
        # old walk read phantom sections out of the next command's bytes.
        shortcmd = bytearray(image)
        struct.pack_into('<I', shortcmd, 36, 72)
        expect_refusal(tmp, 'shortcmd.macho', shortcmd,
                       'claims 2 sections in 72 bytes')

        # A second __text in __TEXT: the dict key must not quietly keep the
        # last extent.
        dup = bytearray(image)
        at = dup.find(b'__fips_hmacs\0\0\0\0')
        expect(at > 0, 'fixture carries the __fips_hmacs section name', result)
        dup[at:at + 16] = b'__text' + b'\0' * 10
        expect_refusal(tmp, 'dup.macho', dup, 'duplicate section')

        # Sections key by their LC_SEGMENT_64 name, not by the section's
        # own segname field: corrupting __kalloc_type's segname field
        # (at 336+16) must not hide the section from the tool.
        segname = bytearray(image)
        segname[352:368] = b'__XXXX' + b'\0' * 10
        sg_path = os.path.join(tmp, 'segname.macho')
        open(sg_path, 'wb').write(segname)
        result = run(sg_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'a corrupt section segname field must not hide the section', result)
        expect(open(sg_path, 'rb').read()[hmac_off:hmac_off + 32] == want,
               'the segname-corrupt image must still be sealed', result)

        # String table shrunk under the symbols: names past its end are
        # malformed, not whatever bytes follow the table in the file. The
        # LC_SYMTAB fields sit at 496+8 (two 232-byte segments after the
        # 32-byte header); strsize is the fourth field.
        badstr = bytearray(image)
        struct.pack_into('<I', badstr, 496 + 8 + 12, 1)
        expect_refusal(tmp, 'badstr.macho', badstr, 'string table')

        # No symbols at all: a stripped image cannot prove the seal is not
        # needed, so it must not exit 0 past the placeholder HMAC.
        nosym = bytearray(image)
        struct.pack_into('<I', nosym, 496 + 8 + 4, 0)
        expect_refusal(tmp, 'nosym.macho', nosym, 'no symbol table')

        # The other disjunct: no LC_SYMTAB at all (ncmds/sizeofcmds shrunk
        # to exclude it). A populated-table check alone cannot refuse this.
        nocmd = bytearray(image)
        struct.pack_into('<I', nocmd, 16, 2)          # ncmds
        struct.pack_into('<I', nocmd, 20, 488 - 24)   # sizeofcmds
        expect_refusal(tmp, 'nocmd.macho', nocmd, 'no symbol table')

        # __fips_hmacs starting 16 bytes before __text overlaps the hashed
        # range even though its start is outside it. Addr moves with the
        # fileoff so the refusal is the overlap, not congruence.
        overlap = bytearray(image)
        struct.pack_into('<Q', overlap, 216, TEXT_VA - 16)
        struct.pack_into('<I', overlap, 232, 0x400 - 16)
        expect_refusal(tmp, 'overlap.macho', overlap, 'overlaps the hashed text\n')

        # __fips_hmacs fileoff inside the file but outside __TEXT's file
        # range: the digest would land on bytes the VA never maps.
        outside = bytearray(image)
        struct.pack_into('<I', outside, 232, 0x2500)
        expect_refusal(tmp, 'outside.macho', outside, 'outside its segment')

        # __kalloc_var claiming the __kalloc_type bytes: clearing/checking
        # the same flag words twice must not pass as two sections. The var
        # addr moves with its fileoff so the refusal is the range overlap,
        # not the congruence check in section().
        data_off = (0x400 + TEXT_SIZE + 32 + 0xf) & ~0xf
        koverlap = bytearray(image)
        struct.pack_into('<I', koverlap, 464, data_off)
        struct.pack_into('<Q', koverlap, 448, DATA_VA)
        expect_refusal(tmp, 'koverlap.macho', koverlap, 'overlaps __kalloc_type\n')

        # Parse containment, VM-hi side alone: __TEXT vmsize shrunk to end
        # exactly at __fips_hmacs' VA, so the field's 32 bytes lie past the
        # segment end while every file range still fits. The parse needle
        # (not the acted-on one) names the refusal.
        vmhi = bytearray(image)
        struct.pack_into('<Q', vmhi, 64, 0x2400)
        expect_refusal(tmp, 'vmhi.macho', vmhi,
                       'section __TEXT,__fips_hmacs lies outside its segment)')

        # Round-25: one byte past the shrunk vmsize still refuses at
        # parse (the +1 tolerance mutant would seal this image).
        vmhi1 = bytearray(image)
        struct.pack_into('<Q', vmhi1, 64, 0x241f)
        expect_refusal(tmp, 'vmhi1.macho', vmhi1,
                       '(section __TEXT,__fips_hmacs lies outside its segment)')

        # Parse containment, file-lo side alone: __kalloc_var's fileoff
        # 16 bytes below its segment's fileoff (its file end still fits).
        # Without the file-lo disjunct the refusal is the later congruence
        # check under a different message.
        filelo = bytearray(image)
        struct.pack_into('<I', filelo, 464, data_off - 16)
        expect_refusal(tmp, 'filelo.macho', filelo,
                       'section __DATA_CONST,__kalloc_var lies outside its segment)')

        # Round-26: the parse tolerances are exact, not off by one.
        # A seal field one byte past the segment file end, a __text
        # one byte below the segment VM base, and a kalloc_var one
        # byte below its segment file base all refuse at parse.
        filehi1 = bytearray(image)
        struct.pack_into('<Q', filehi1, 224, 33)
        expect_refusal(tmp, 'filehi1.macho', filehi1,
                       '(section __TEXT,__fips_hmacs lies outside its segment)')
        vmlo1 = bytearray(image)
        struct.pack_into('<Q', vmlo1, 136, TEXT_VA - 0x401)
        expect_refusal(tmp, 'vmlo1.macho', vmlo1,
                       '(section __TEXT,__text lies outside its segment)')
        filelo1 = bytearray(image)
        struct.pack_into('<I', filelo1, 464, data_off - 1)
        expect_refusal(tmp, 'filelo1.macho', filelo1,
                       '(section __DATA_CONST,__kalloc_var lies outside its segment)')

        # A 10-byte file never reaches the header unpack: struct.error must
        # surface as a clean malformed-Mach-O refusal, not a traceback.
        expect_refusal(tmp, 'tiny.macho', b'x' * 10, 'truncated or malformed Mach-O')

        # The struct.error refusal names the image path: a 10-byte slice
        # of the real image refuses under its own path, not a bare
        # malformed-Mach-O line.
        tiny_path = os.path.join(tmp, 'tinyhdr.macho')
        open(tiny_path, 'wb').write(bytes(image[:10]))
        result = run(tiny_path)
        expect(result.returncode != 0 and result.stderr.startswith(
            tiny_path + ': truncated or malformed Mach-O')
            and 'Traceback' not in result.stderr,
            'a struct.error refusal must name the image path', result)

        # sizeofcmds shrunk to 0: commands past the declared area are not
        # genuine, however well-formed they look.
        badsize = bytearray(image)
        struct.pack_into('<I', badsize, 20, 0)
        expect_refusal(tmp, 'badsize.macho', badsize, 'past sizeofcmds 0')

        # sizeofcmds shrunk to exclude only the last command: the per-command
        # bound (not the final end check) is what refuses it, and the text
        # must say so. The three commands occupy 488 bytes after the header.
        badsize2 = bytearray(image)
        struct.pack_into('<I', badsize2, 20, 488 - 24)
        expect_refusal(tmp, 'badsize2.macho', badsize2, 'past sizeofcmds 464')

        # sizeofcmds enlarged by 8: every command passes its own bound,
        # so only the final end-of-commands check can refuse.
        bigsize = bytearray(image)
        struct.pack_into('<I', bigsize, 20, 488 + 8)
        expect_refusal(tmp, 'bigsize.macho', bigsize,
                       'load commands end at 520, sizeofcmds says 528')

        # Truncated inside the first load command: the header is whole and
        # even the cmd word is present, but cmd+length (8 bytes) runs past
        # EOF. Deleting the offset+8 guard turns this into a struct.error
        # refusal with a different message.
        expect_refusal(tmp, 'cutcmd.macho', image[:36],
                       'load command at 32 runs past the file')

        # A command length past EOF while sizeofcmds is enlarged to admit
        # it: the file ends at 512, inside the third command (at 496,
        # length 24). Only the offset+length>len disjunct can refuse by
        # this name; without it the walk ends and the final end check
        # refuses under a different message.
        pastcmd = bytearray(image[:512])
        struct.pack_into('<I', pastcmd, 20, 0x1000)
        expect_refusal(tmp, 'pastcmd.macho', pastcmd,
                       'load command at 496 has length 24, past sizeofcmds 4096')

        # A second LC_SYMTAB must not silently replace the first table.
        dupsym, _ = build(dup_symtab=True)
        expect_refusal(tmp, 'dupsym.macho', dupsym, 'duplicate LC_SYMTAB')

        # Header-kind refusals, each with its own message. Field offsets in
        # this fixture: magic 0, filetype 12, first cmdlen 36, __text addr
        # 136, __fips_hmacs size 224 / fileoff 232 / flags 248, second
        # segment fileoff 304 / filesize 312, __kalloc_type name 336 /
        # fileoff 384, LC_SYMTAB cmdlen 500.
        badmagic = bytearray(image)
        struct.pack_into('<I', badmagic, 0, 0x01234567)
        expect_refusal(tmp, 'badmagic.macho', badmagic, 'not a 64-bit Mach-O')

        # Round-34: bad magic wins over the collection kind word.
        badmagic12 = bytearray(image)
        struct.pack_into('<I', badmagic12, 0, 0x01234567)
        struct.pack_into('<I', badmagic12, 12, 12)
        expect_refusal(tmp, 'badmagic12.macho', badmagic12, ': not a 64-bit Mach-O')

        # Round-17: the byte-swapped magic (MH_CIGAM_64) is not
        # accepted; the tool parses little-endian only.
        cigam = bytearray(image)
        struct.pack_into('<I', cigam, 0, 0xcffaedfe)
        expect_refusal(tmp, 'cigam.macho', cigam, 'not a 64-bit Mach-O')

        badkind = bytearray(image)
        struct.pack_into('<I', badkind, 12, 6)   # MH_DYLIB, not kind 12 or 2
        expect_refusal(tmp, 'badkind.macho', badkind, 'not a 64-bit MH_EXECUTE Mach-O')

        # Round-37: the generic kind refusal wins over the
        # kernelcache-member refusal: kind 6 with DYLIB_IN_CACHE
        # still reads as not MH_EXECUTE.
        img6, _ = build(kind=6)
        img6 = bytearray(img6)
        struct.pack_into('<I', img6, 24, 0x200001 | 0x80000000)
        expect_refusal(tmp, 'kind6member.macho', img6,
                       ': not a 64-bit MH_EXECUTE Mach-O')

        # Round-37: a short second LC_SYMTAB refuses by length
        # before the duplicate check.
        dupsym, _ = build(dup_symtab=True)
        dupsym = bytearray(dupsym)
        struct.pack_into('<I', dupsym, 524, 16)
        expect_refusal(tmp, 'dupsymlen.macho', dupsym,
                       '(LC_SYMTAB at 520 is shorter than its fields)')

        # Round-39: header fields are full u32s (mach_header_64 in
        # XNU loader.h): a high bit must not fold back into a valid
        # small value.
        imgN = bytearray(image)
        struct.pack_into('<I', imgN, 16, 0x10003)   # ncmds
        expect_refusal(tmp, 'ncmdsbig.macho', imgN,
                       '(load command at 520 has length 0, past sizeofcmds 488)')

        imgS = bytearray(image)
        struct.pack_into('<I', imgS, 20, 0x10000 + 488)   # sizeofcmds
        expect_refusal(tmp, 'sizeofbig.macho', imgS,
                       '(load commands end at 520, sizeofcmds says 66056)')

        imgK = bytearray(image)
        struct.pack_into('<I', imgK, 12, 0x20002)   # filetype
        expect_refusal(tmp, 'kindbig.macho', imgK,
                       ': not a 64-bit MH_EXECUTE Mach-O')

        # Round-39: section size is a full u64 (section_64.size).
        imgZ = bytearray(image)
        struct.pack_into('<Q', imgZ, 144, 0x100002000)   # __text size
        expect_refusal(tmp, 'textbig.macho', imgZ,
                       '(section __TEXT,__text lies outside its segment)')

        # Round-46: symtab fields are full u32s (XNU symtab_command).
        imgSH = bytearray(image)
        struct.pack_into('<I', imgSH, 504, 0x80000000)
        expect_refusal(tmp, 'symhi46.macho', bytes(imgSH),
                       '(symbol table runs past the file)')

        # Round-46: cmdsize is a full u32 (load_command.cmdsize).
        imgCL = bytearray(0x200)
        struct.pack_into('<7I', imgCL, 0, 0xfeedfacf, 0, 0, 2, 1, 8, 0)
        struct.pack_into('<II', imgCL, 32, 0x99, 0x80000008)
        expect_refusal(tmp, 'cmdlenhi46.macho', bytes(imgCL),
                       '(load command at 32 has length 2147483656, past sizeofcmds 8)')

        # Round-46: symbol name offsets are full u32s (nlist_64.n_strx).
        strsize46 = struct.unpack_from('<I', image, 516)[0]
        imgSX = bytearray(image)
        struct.pack_into('<I', imgSX, struct.unpack_from('<I', image, 504)[0],
                         0x80000005)
        expect_refusal(tmp, 'strxhi46.macho', bytes(imgSX),
                       f'(symbol 0 name offset 2147483653 is past the {strsize46}-byte string table)')

        # Round-46: containment refuses before duplicate-section.
        imgDC = bytearray(image)
        imgDC[184:200] = b'__text' + b'\0' * 10
        struct.pack_into('<Q', imgDC, 216, TEXT_VA - 0x400 - 0x100)
        expect_refusal(tmp, 'dupcont46.macho', bytes(imgDC),
                       '(section __TEXT,__text lies outside its segment)')

        # Round-46: S_THREAD_LOCAL_VARIABLES (0x13) is not zerofill:
        # it occupies file bytes, so an out-of-segment address refuses.
        img13 = bytearray(image)
        struct.pack_into('<I', img13, 248, 0x13)
        struct.pack_into('<Q', img13, 216, TEXT_VA - 0x400 + 0x2500)
        struct.pack_into('<I', img13, 232, 0x2500)
        expect_refusal(tmp, 'tlv46.macho', bytes(img13),
                       '(section __TEXT,__fips_hmacs lies outside its segment)')

        # Round-40: nsects and cmdsize are full u32s (XNU loader.h
        # segment_command_64.nsects, load_command.cmdsize).
        imgNsec = bytearray(0x200)
        struct.pack_into('<7I', imgNsec, 0, 0xfeedfacf, 0, 0, 2, 1, 72, 0)
        struct.pack_into('<II', imgNsec, 32, 0x19, 72)   # LC_SEGMENT_64
        struct.pack_into('<I', imgNsec, 96, 0x80000001)
        expect_refusal(tmp, 'nsecshi.macho', bytes(imgNsec),
                       '(LC_SEGMENT_64 at 32 claims 2147483649 sections in 72 bytes)')

        imgL = bytearray(32 + 0x10008)
        struct.pack_into('<7I', imgL, 0, 0xfeedfacf, 0, 0, 2, 1, 0x10008, 0)
        struct.pack_into('<II', imgL, 32, 0x99, 0x10008)
        expect_refusal(tmp, 'cmdlenbig.macho', bytes(imgL),
                       ': no __DATA_CONST,__kalloc_type section')

        seglen = bytearray(image)
        struct.pack_into('<I', seglen, 36, 71)
        expect_refusal(tmp, 'seglen.macho', seglen,
                       '(LC_SEGMENT_64 at 32 is shorter than its header)')

        symlen = bytearray(image)
        struct.pack_into('<I', symlen, 500, 16)
        # Round-31: the refusal names the command's own offset.
        expect_refusal(tmp, 'symlen.macho', symlen,
                       '(LC_SYMTAB at 496 is shorter than its fields)')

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

        # Oversized too: the gate is equality with 32, not a minimum. The
        # segment filesize grows with the section so the acted-on range
        # stays inside its segment (else that gate refuses first).
        fips48 = bytearray(image)
        struct.pack_into('<Q', fips48, 224, 48)
        struct.pack_into('<Q', fips48, 80, data_off + 16)
        expect_refusal(tmp, 'fips48.macho', fips48, '__fips_hmacs is 48 bytes, expected 32')

        # Sections the tool keys on, renamed away.
        notext = bytearray(image)
        notext[104:120] = b'__texx' + b'\0' * 10
        expect_refusal(tmp, 'notext.macho', notext, 'no __TEXT,__text')

        # Round-25: with both __text and __fips_hmacs renamed away,
        # the missing-text refusal fires before the missing-seal one.
        notextnofips = bytearray(image)
        notextnofips[104:120] = b'__texx' + b'\0' * 10
        at = notextnofips.find(b'__fips_hmacs\0\0\0\0')
        expect(at > 0, 'fixture carries the __fips_hmacs section name', result)
        notextnofips[at:at + 16] = b'__fipx_hmacs' + b'\0' * 4
        expect_refusal(tmp, 'notextnofips.macho', notextnofips, ': no __TEXT,__text')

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
                       '__kalloc_type overlaps the hashed text\n')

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

        # Round-24: with both faults present the static_if refusal
        # fires before the kalloc-overlap refusal (message order).
        static_kov, _ = build(with_static_if=True)
        static_kov = bytearray(static_kov)
        struct.pack_into('<Q', static_kov, 288, DATA_VA)
        struct.pack_into('<Q', static_kov, 296, 0x3000)
        struct.pack_into('<Q', static_kov, 304, 0)
        struct.pack_into('<Q', static_kov, 312, 0x3000)
        struct.pack_into('<I', static_kov, 384, 0x400 + TEXT_SIZE)
        struct.pack_into('<Q', static_kov, 368, DATA_VA + 0x400 + TEXT_SIZE)
        struct.pack_into('<Q', static_kov, 448, DATA_VA + (data_off + 0x80))
        struct.pack_into('<I', static_kov, 0x400 + TEXT_SIZE + 40, viewflags)
        struct.pack_into('<I', static_kov, 0x400 + TEXT_SIZE + 64 + 40, viewflags)
        expect_refusal(tmp, 'static-kov.macho', bytes(static_kov),
                       'the static_if test initializer is present')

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
        expect_refusal(tmp, 'z-incongruent.macho', zinconc,
                       'addr/file offsets disagree')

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
        # incongruent (fileoff 0x2410 vs addr offset 0x2400). The segment
        # filesize is widened first: at the fixture's 0x2420 the parse-time
        # containment refuses before congruence is ever reached, and the
        # old needle 'incongruent' still passed because it matched the
        # fixture's own filename in the error path. Needle on the
        # congruence message itself instead.
        incongruent = bytearray(image)
        struct.pack_into('<Q', incongruent, 80, 0x3000)
        struct.pack_into('<I', incongruent, 232, 0x2410)
        expect_refusal(tmp, 'incongruent.macho', incongruent,
                       '(__TEXT,__fips_hmacs is incongruent with its segment: '
                       'addr/file offsets disagree)')

        # Round-26: off by exactly one byte is still incongruent.
        congr1 = bytearray(image)
        struct.pack_into('<Q', congr1, 80, 0x3000)
        struct.pack_into('<I', congr1, 232, hmac_off + 1)
        expect_refusal(tmp, 'congr1.macho', congr1,
                       '(__TEXT,__fips_hmacs is incongruent with its segment: '
                       'addr/file offsets disagree)')

        # A congruent seal field relocated onto the Mach-O header: the
        # digest would overwrite the magic and load commands.
        headerov = bytearray(image)
        struct.pack_into('<Q', headerov, 216, TEXT_VA - 0x400)
        struct.pack_into('<I', headerov, 232, 0)
        expect_refusal(tmp, 'headerov.macho', headerov, 'overlaps the Mach-O header')

        # A congruent seal field at fileoff 100, inside the load-command
        # area but past the 32-byte header: the header-overlap bound is
        # cmds_end, not the header size.
        headerov2 = bytearray(image)
        struct.pack_into('<Q', headerov2, 216, TEXT_VA - 0x400 + 100)
        struct.pack_into('<I', headerov2, 232, 100)
        expect_refusal(tmp, 'headerov2.macho', headerov2,
                       'overlaps the Mach-O header')

        # Round-13: a congruent seal field starting one byte before
        # cmds_end still overlaps the Mach-O header (the threshold is
        # cmds_end itself, not cmds_end minus a command).
        secbase = bytes(image).find(b'__fips_hmacs')
        img519 = bytearray(image)
        struct.pack_into('<Q', img519, secbase + 32, (TEXT_VA - 0x400) + 519)
        struct.pack_into('<Q', img519, secbase + 48, 519)
        expect_refusal(tmp, 'hdr519.macho', img519,
                       '(__TEXT,__fips_hmacs overlaps the Mach-O header)')

        # Kalloc sections congruent but VA-aliased onto the hashed text
        # (segment vmaddr moved with them; file ranges stay disjoint):
        # only the by-address overlap check in fix_seal can refuse this.
        vaalias = bytearray(image)
        struct.pack_into('<Q', vaalias, 288, TEXT_VA + 0x400)
        struct.pack_into('<Q', vaalias, 368, TEXT_VA + 0x400)
        struct.pack_into('<Q', vaalias, 448, TEXT_VA + 0x480)
        expect_refusal(tmp, 'vaalias.macho', vaalias,
                       '__kalloc_type overlaps the hashed text by address')

        # Same alias shape onto the seal field's VA instead of the text:
        # file ranges stay disjoint, so only the kalloc-VA-vs-__fips_hmacs
        # address check can refuse. The moved VA starts exactly at the
        # text end (HMAC_VA), so the by-address text check passes.
        vahmac = bytearray(image)
        struct.pack_into('<Q', vahmac, 288, HMAC_VA)
        struct.pack_into('<Q', vahmac, 368, HMAC_VA)
        struct.pack_into('<Q', vahmac, 448, HMAC_VA + 0x80)
        expect_refusal(tmp, 'vahmac.macho', vahmac,
                       '__kalloc_type overlaps __fips_hmacs by address')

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
        expect(json.load(open(noboot_path + '.prepare.json'))['fips_seal'] is None,
               'the no-bootstrap sidecar must record fips_seal None', result)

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
                       '__kalloc_type overlaps the hashed text\n')

        # The 32-byte field size is validated on the no-bootstrap path
        # too: check_kalloc_overlaps hardcodes 32-byte overlap intervals,
        # so a 48-byte field (segment filesize grown to contain it) must
        # refuse there, not exit 0 unsealed.
        noboot48 = bytearray(noboot)
        struct.pack_into('<Q', noboot48, 224, 48)
        struct.pack_into('<Q', noboot48, 80, data_off + 16)
        expect_refusal(tmp, 'noboot48.macho', noboot48,
                       '__fips_hmacs is 48 bytes, expected 32')
        noboot16 = bytearray(noboot)
        struct.pack_into('<Q', noboot16, 224, 16)
        expect_refusal(tmp, 'noboot16.macho', noboot16,
                       '__fips_hmacs is 16 bytes, expected 32')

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

        # A second, later N_UNDF entry under the bootstrap name must not
        # shadow the real N_SECT entry: symbols accumulate per name, so
        # the seal still runs. (An overwriting dict keeps only the undef
        # entry and skips the seal.)
        dupboot = bytearray(image)
        symoff0, nsyms0, stroff0, _strsz0 = struct.unpack_from('<4I', image, 504)
        dupboot[symoff0 + nsyms0 * 16:symoff0 + nsyms0 * 16] = \
            struct.pack('<IBBHQ', 1, 0x01, 0, 0, TEXT_VA)
        struct.pack_into('<I', dupboot, 508, nsyms0 + 1)
        struct.pack_into('<I', dupboot, 512, stroff0 + 16)
        db2_path = os.path.join(tmp, 'dupboot.macho')
        open(db2_path, 'wb').write(dupboot)
        result = run(db2_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'a later N_UNDF namesake must not shadow the bootstrap', result)
        expect(open(db2_path, 'rb').read()[hmac_off:hmac_off + 32] == want,
               'the duplicate-name image must still be sealed', result)

        # Round-37: the reverse order too — a leading N_UNDF namesake
        # prepended before the real entry must not shadow it (a
        # keep-first accumulation would lose the seal).
        dupboot2 = bytearray(image)
        symoff0, nsyms0, stroff0, _strsz0 = struct.unpack_from('<4I', image, 504)
        dupboot2[symoff0:symoff0] = struct.pack('<IBBHQ', 1, 0x01, 0, 0, TEXT_VA)
        struct.pack_into('<I', dupboot2, 508, nsyms0 + 1)
        struct.pack_into('<I', dupboot2, 512, stroff0 + 16)
        db3_path = os.path.join(tmp, 'dupboot2.macho')
        open(db3_path, 'wb').write(dupboot2)
        result = run(db3_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'a leading N_UNDF namesake must not shadow the bootstrap', result)
        expect(open(db3_path, 'rb').read()[hmac_off:hmac_off + 32] == want,
               'the leading-duplicate image must still be sealed', result)

        # has_symbol masks the n_type type bits (kind & 0x0e == 0x0e, N_SECT):
        # kind 0x03 (N_ABS|N_EXT) is not a section symbol, so no seal; kind
        # 0x0e (N_SECT without N_EXT) is one, so the seal is written. The
        # extremes (0x0f with, 0x01 without) alone cannot pin the mask.
        absboot = bytearray(image)
        absboot[symoff + 4] = 0x03
        ab_path = os.path.join(tmp, 'absboot.macho')
        open(ab_path, 'wb').write(absboot)
        result = run(ab_path)
        expect(result.returncode == 0 and 'POST seal not needed' in result.stdout,
               'an N_ABS bootstrap symbol must not trigger the seal', result)
        expect(open(ab_path, 'rb').read()[hmac_off:hmac_off + 32] == bytes(32),
               'an N_ABS bootstrap symbol must not be sealed', result)

        # Kind 0x10 masks to 0 under & 0x0e: not an N_SECT symbol either,
        # so no seal (a kind>=0x0e gate would seal on this byte).
        hastype = bytearray(image)
        hastype[symoff + 4] = 0x10
        ht_path = os.path.join(tmp, 'hastype.macho')
        open(ht_path, 'wb').write(hastype)
        result = run(ht_path)
        expect(result.returncode == 0 and 'POST seal not needed' in result.stdout,
               'a kind-0x10 bootstrap symbol must not trigger the seal', result)
        expect(open(ht_path, 'rb').read()[hmac_off:hmac_off + 32] == bytes(32),
               'a kind-0x10 bootstrap symbol must not be sealed', result)

        sectboot = bytearray(image)
        sectboot[symoff + 4] = 0x0e
        sb_path = os.path.join(tmp, 'sectboot.macho')
        open(sb_path, 'wb').write(sectboot)
        result = run(sb_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'an N_SECT bootstrap symbol without N_EXT must still seal', result)
        expect(open(sb_path, 'rb').read()[hmac_off:hmac_off + 32] == want,
               'an N_SECT bootstrap symbol must be sealed', result)

        # __text carried by a __TEXT_EXEC segment is the text fipspost
        # hashes, and must still seal. The parser keys by the LC_SEGMENT_64
        # name, so the fixture builds a real __TEXT_EXEC segment.
        texexec, _ = build(text_exec=True)
        te_path = os.path.join(tmp, 'texexec.macho')
        open(te_path, 'wb').write(texexec)
        result = run(te_path)
        expect(result.returncode == 0, 'prepare must accept __TEXT_EXEC __text', result)
        expect(open(te_path, 'rb').read()[hmac_off:hmac_off + 32] == want,
               '__TEXT_EXEC text must be sealed with the same digest', result)

        # Seal-field overlap, file interval only: on the two-segment build
        # the __TEXT segment vmaddr moves with the field, so its VA misses
        # the hashed text while its fileoff sits inside the text file
        # range. The exact-line needle (trailing newline) distinguishes
        # the file message from the by-address one. Layout of this build:
        # first segment cmd at 32 (vmaddr +24, fileoff +40 from 32), its
        # single section at 104 (addr +32, fileoff +48).
        tefile = bytearray(texexec)
        struct.pack_into('<Q', tefile, 56, TEXT_VA + 0x2000)
        struct.pack_into('<Q', tefile, 136, TEXT_VA + 0x3000)
        struct.pack_into('<I', tefile, 152, 0x1000)
        expect_refusal(tmp, 'te-fileov.macho', tefile,
                       '__fips_hmacs overlaps the hashed text\n')

        # Seal-field overlap, address interval only: the field's VA sits
        # inside the hashed text while its fileoff (segment fileoff moved
        # to 0x3000, field congruent at 0x3500) is past the text file.
        teaddr = bytearray(texexec)
        struct.pack_into('<Q', teaddr, 72, 0x3000)
        struct.pack_into('<Q', teaddr, 80, 0x600)
        struct.pack_into('<Q', teaddr, 136, TEXT_VA + 0x100)
        struct.pack_into('<I', teaddr, 152, 0x3500)
        if len(teaddr) < 0x3520:
            teaddr += bytes(0x3520 - len(teaddr))
        expect_refusal(tmp, 'te-addrov.macho', teaddr,
                       '__fips_hmacs overlaps the hashed text by address')

        # An unwritable sidecar warns and succeeds: the kernel image is
        # already written correctly, no caller reads the sidecar, and a
        # refusal here would fail a good image under callers' set -e.
        blocked_out = os.path.join(tmp, 'blocked.macho')
        os.mkdir(blocked_out + '.prepare.json')
        result = run(src_path, '--output', blocked_out)
        expect(result.returncode == 0
               and f'cannot write report {blocked_out}.prepare.json (' in result.stderr
               and 'Traceback' not in result.stderr,
               'an unwritable sidecar must warn, not refuse the image', result)
        expect(open(blocked_out, 'rb').read() == fixed,
               'the image must be written correctly despite the sidecar failure', result)
        # Round-13: the warning names the OS error exactly.
        expect(result.stderr ==
               f"prepare: cannot write report {blocked_out}.prepare.json "
               f"([Errno 21] Is a directory: '{blocked_out}.prepare.json'); "
               'kernel image written\n',
               'sidecar warning must name the OS error', result)

        # Stride scan near the section end: a view-shaped word just past
        # the section (at +168 of a 160-byte section) is not a skipped
        # view and must not refuse a well-formed image. Driven in-process
        # against a fake MachO, since the fixture's own sections sit back
        # to back in the file and cannot grow the first one.
        spec = importlib.util.spec_from_file_location('prepare', TOOL)
        prepare = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(prepare)

        # Round-30: a sidecar stream that accepts the JSON but
        # short-writes the trailing newline warns by name and
        # still succeeds. A regular file cannot be forced into
        # returning 0 from write(), so drive main() in-process
        # with a patched open.
        class ShortWrite:
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

            def write(self, text):
                return 0 if text == '\n' else len(text)

        real_open = builtins.open

        def fake_open(path, mode='r', *a, **kw):
            if str(path).endswith('.prepare.json') and 'w' in mode:
                return ShortWrite()
            return real_open(path, mode, *a, **kw)

        short_out = os.path.join(tmp, 'shortwrite.macho')
        saved_argv = sys.argv
        err = io.StringIO()
        try:
            builtins.open = fake_open
            sys.argv = ['prepare.py', src_path, '--output', short_out]
            with contextlib.redirect_stderr(err):
                short_rc = prepare.main()
        finally:
            builtins.open = real_open
            sys.argv = saved_argv
        expect(short_rc == 0
               and err.getvalue() ==
               f"prepare: cannot write report {short_out}.prepare.json "
               f"(short write); kernel image written\n"
               and open(short_out, 'rb').read() == fixed,
               'a short sidecar write must warn by name and succeed', result)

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

        # Round-13: the var stride scan guard uses the var section's
        # own flag offset (72), so a view-shaped word straddling the
        # var end (+152, i.e. visited-view offset +80) is skipped, not
        # read as a skipped view.
        class FakeGuard:
            symbols = {'_v0': {(0x1000, 2)}, '_v1': {(0x1040, 2)},
                       '_var0': {(0x2000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 128, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 152, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake_guard = bytearray(2000)
        for off in (40, 104, 1000 + 72, 1000 + 152):
            struct.pack_into('<I', fake_guard, off, viewflags)
        raised = ''
        try:
            views, changed = prepare.fix_kalloc(FakeGuard(), fake_guard, False)
        except SystemExit as exc:
            raised = str(exc)
            views, changed = -1, -1
        expect(raised == '' and views == 3 and changed == 3
               and struct.unpack_from('<I', fake_guard, 1152)[0] == viewflags,
               'var scan guard must skip a flag word straddling the var end', result)
        struct.pack_into('<I', fake_data, 1000 + 72, viewflags)
        # Round-44: wrapped like FakeMachO4 below — this fixture
        # also adopts a stride (160 bytes, 2 symbols), so a
        # base-stride mutant must die by named FAIL here first.
        raised = ''
        try:
            views, changed = prepare.fix_kalloc(FakeMachO(), fake_data, False)
        except SystemExit as exc:
            raised = str(exc)
            views, changed = -1, -1
        expect(raised == '' and views == 3, 'stride scan must stay inside the section', result)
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
        expect('__kalloc_type: 0x64 bytes is not a whole number of 64-byte views' in raised,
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
        # Round-44: wrapped so a stride mutant dies by this named
        # FAIL, not a bare SystemExit traceback.
        raised44 = ''
        try:
            views44, changed44 = prepare.fix_kalloc(FakeMachO4(), fake4, False)
        except SystemExit as exc:
            raised44 = str(exc)
            views44, changed44 = -1, -1
        expect(raised44 == '' and views44 == 3 and changed44 == 3,
               'aliased view symbols must not halve the inferred stride', result)
        for off in (40, 128 + 40, 1000 + 72):
            got_flags = struct.unpack_from('<I', fake4, off)[0]
            expect(got_flags == KT_CHANGED | KT_CHANGED2,
                   f'cleared word at {off} must be exactly the CHANGED bits', result)

        # Kalloc-vs-kalloc overlap, one interval kind at a time. The image
        # fixture moves var's fileoff and addr together, so deleting either
        # interval check still refuses it. In-process extents keep the
        # other interval disjoint (parse-level congruence is not under
        # test here; fix_kalloc's own ranges check is).
        def overlap_probe(var_extent):
            class FakeOverlap:
                symbols = {'_v0': {(0x1000, 2)}, '_v1': {(0x1040, 2)}}
                extents = {
                    ('__DATA_CONST', '__kalloc_type'): (0x1000, 128, 0),
                    ('__DATA_CONST', '__kalloc_var'): var_extent,
                }

                def section(self, segment, name):
                    return self.extents[(segment, name)]

            probe_data = bytearray(2000)
            struct.pack_into('<I', probe_data, 40, viewflags)
            struct.pack_into('<I', probe_data, 64 + 40, viewflags)
            raised = ''
            try:
                prepare.fix_kalloc(FakeOverlap(), probe_data, False)
            except SystemExit as exc:
                raised = str(exc)
            return raised

        # File interval only: var VA 0x2000 is disjoint from type VA, but
        # its file range [64,144) overlaps type's [0,128).
        raised = overlap_probe((0x2000, 80, 64))
        expect(raised == '__kalloc_var overlaps __kalloc_type',
               'a file-only kalloc overlap must refuse by the file check', result)
        # Address interval only: var file range is disjoint, its VA
        # [0x1040,0x1090) overlaps type's [0x1000,0x1080).
        raised = overlap_probe((0x1040, 80, 1000))
        expect(raised == '__kalloc_var overlaps __kalloc_type by address',
               'an address-only kalloc overlap must refuse by the address check', result)

        # Inferred stride below the base stride must not be adopted:
        # 4 symbols in a 128-byte type section give quotient 32 < 64, so
        # the base stride stands (2 views) and the mid-view word at +72
        # is never visited. Deleting the >= guard adopts stride 32 and
        # clears it as a fourth view.
        class FakeMachO5:
            symbols = {'_a': {(0x1000, 2)}, '_b': {(0x1020, 2)},
                       '_c': {(0x1040, 2)}, '_d': {(0x1060, 2)},
                       '_v0': {(0x2000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 128, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake5 = bytearray(2000)
        for off in (40, 72, 104, 136, 1000 + 72):
            struct.pack_into('<I', fake5, off, viewflags)
        views, changed = prepare.fix_kalloc(FakeMachO5(), fake5, False)
        expect(views == 3 and changed == 3,
               'a below-base inferred stride must not be adopted', result)
        expect(struct.unpack_from('<I', fake5, 72)[0] == viewflags,
               'the mid-view word must stay unvisited under the base stride', result)
        expect(struct.unpack_from('<I', fake5, 40)[0] == KT_CHANGED | KT_CHANGED2,
               'real views must still be cleared under the base stride', result)

        # Scan-guard boundary: a 236-byte section with one symbol adopts
        # stride 236; the scan position at +192 has its flag word ending
        # exactly at the section end (+232+4 == 236), so the guard must
        # still read it and refuse (>= would skip it as out of section).
        class FakeEdge236:
            symbols = {'_v0': {(0x1000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 236, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake236 = bytearray(2000)
        struct.pack_into('<I', fake236, 40, viewflags)
        struct.pack_into('<I', fake236, 232, viewflags)
        struct.pack_into('<I', fake236, 1000 + 72, viewflags)
        raised = ''
        try:
            prepare.fix_kalloc(FakeEdge236(), fake236, False)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '__kalloc_type: stride 0xec from 1 symbols skips '
               'a view at +0xc0; symbol coverage is incomplete',
               'a view-shaped word ending at the section end must refuse', result)

        # Round-12: the skipped-view scan reads at each section's own
        # flag_off (72 for __kalloc_var, not __kalloc_type's 40): one
        # var symbol infers stride 160 over the 160-byte section, and
        # the view-shaped word at +80+72 must refuse. Hardcoding 40 in
        # the scan would read the zero word at +80+40 and sail through.
        class FakeVarScan:
            symbols = {'_v0': {(0x2000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 128, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 160, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fakevar = bytearray(2000)
        struct.pack_into('<I', fakevar, 40, viewflags)
        struct.pack_into('<I', fakevar, 64 + 40, viewflags)
        struct.pack_into('<I', fakevar, 1000 + 72, viewflags)
        struct.pack_into('<I', fakevar, 1000 + 152, viewflags)
        raised = ''
        try:
            prepare.fix_kalloc(FakeVarScan(), fakevar, False)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '__kalloc_var: stride 0xa0 from 1 symbols skips '
               'a view at +0x50; symbol coverage is incomplete',
               'the var scan must read at the var flag offset (72)', result)

        # view_count counts only symbol kinds with a section index
        # (kind & 0xe): kind 0 carries no section and must not inflate the
        # count, which would halve the inferred stride.
        class FakeKind:
            symbols = {'_a': {(0x1000, 2)}, '_b': {(0x1040, 0)},
                       '_c': {(0x1080, 0x0e)}}

        expect(prepare.view_count(FakeKind(), 0x1000, 0x100) == 2,
               'kind-0 symbols must not count as views', result)

        # view_count dedups by address alone: the same address under two
        # kinds (0x02 and 0x0e) is still one view, not two.
        class FakeKind2:
            symbols = {'_a': {(0x1000, 2)}, '_a2': {(0x1000, 0x0e)},
                       '_b': {(0x1040, 2)}}

        expect(prepare.view_count(FakeKind2(), 0x1000, 0x80) == 2,
               'view_count must dedup by address, not by (address, kind)', result)

        # Round-16: view_count counts any nonzero N_TYPE, so a kind
        # 0x0c (N_PBUD) symbol is a view even though it is not N_SECT.
        class FakeKind3:
            symbols = {'_a': {(0x1000, 0x0c)}}

        expect(prepare.view_count(FakeKind3(), 0x1000, 0x100) == 1,
               'view_count must count a kind-0x0c (N_PBUD) symbol', result)

        # Round-12: has_symbol keys on the kind alone, not the value:
        # an N_SECT bootstrap entry at value 0 still counts (the kind
        # byte is the evidence; the synthetic fixtures run at 0).
        boot0 = object.__new__(prepare.MachO)
        boot0.symbols = {'_source_corecrypto14_bootstrap': {(0, 0x0e)}}
        expect(prepare.MachO.has_symbol(
            boot0, '_source_corecrypto14_bootstrap') is True,
            'an N_SECT symbol at value 0 must count', result)

        # Round-13: the kind mask is 0x0e (the N_TYPE bits), so an
        # N_SECT|N_PEXT entry (0x1e) counts too.
        boot1e = object.__new__(prepare.MachO)
        boot1e.symbols = {'_source_corecrypto14_bootstrap': {(0x2000, 0x1e)}}
        expect(prepare.MachO.has_symbol(
            boot1e, '_source_corecrypto14_bootstrap') is True,
            'a kind-0x1e (N_SECT|N_PEXT) symbol must count', result)

        # Round-15: kind 0x0c (N_PBUD) is not N_SECT under the 0x0e
        # mask, so it must not count as the bootstrap symbol.
        boot0c = object.__new__(prepare.MachO)
        boot0c.symbols = {'_source_corecrypto14_bootstrap': {(0x2000, 0x0c)}}
        expect(prepare.MachO.has_symbol(
            boot0c, '_source_corecrypto14_bootstrap') is False,
            'a kind-0x0c (N_PBUD) symbol must not count', result)

        # Round-16: kind 0x0a (N_INDR) and 0x0b (N_INDR|N_EXT) are not
        # N_SECT under the 0x0e mask either.
        boot0a = object.__new__(prepare.MachO)
        boot0a.symbols = {'_source_corecrypto14_bootstrap': {(0x2000, 0x0a)}}
        expect(prepare.MachO.has_symbol(
            boot0a, '_source_corecrypto14_bootstrap') is False,
            'a kind-0x0a (N_INDR) symbol must not count', result)
        boot0b = object.__new__(prepare.MachO)
        boot0b.symbols = {'_source_corecrypto14_bootstrap': {(0x2000, 0x0b)}}
        expect(prepare.MachO.has_symbol(
            boot0b, '_source_corecrypto14_bootstrap') is False,
            'a kind-0x0b (N_INDR|N_EXT) symbol must not count', result)

        # Round-26: kind 0x06 (the low two type bits without N_SECT's
        # 0x08) is not N_SECT under the 0x0e mask either.
        boot06 = object.__new__(prepare.MachO)
        boot06.symbols = {'_source_corecrypto14_bootstrap': {(0x2000, 0x06)}}
        expect(prepare.MachO.has_symbol(
            boot06, '_source_corecrypto14_bootstrap') is False,
            'a kind-0x06 symbol must not count', result)

        # text() returns the first-listed __text across __TEXT and
        # __TEXT_EXEC (dict insertion order is parse order): reversing
        # the listing reverses the pick, so iteration order is pinned.
        thumb = object.__new__(prepare.MachO)
        thumb.path = 'both.macho'
        thumb.data = bytes(0x3000)
        thumb.cmds_end = 520
        exec_first = {
            ('__TEXT_EXEC', '__text'): (0x1000, 0x100, 0x400, 0, 0x1000, 0x400, 0x1000),
            ('__TEXT', '__text'): (0x2000, 0x2000, 0x800, 0, 0x2000, 0x800, 0x2000),
        }
        thumb.sections = exec_first
        expect(prepare.MachO.text(thumb) == (0x1000, 0x100, 0x400),
               'the first-listed __text (EXEC) must be the hashed text', result)
        thumb.sections = dict(reversed(list(exec_first.items())))
        expect(prepare.MachO.text(thumb) == (0x2000, 0x2000, 0x800),
               'the first-listed __text (TEXT) must be the hashed text', result)

        # Round-16: text() matches the section name exactly, so a
        # __texts section listed first is skipped, and a lone __texts
        # refuses as no __TEXT,__text.
        thumb.sections = {
            ('__TEXT', '__texts'): (0x1000, 0x100, 0x400, 0, 0x1000, 0x400, 0x1000),
            ('__TEXT', '__text'): (0x2000, 0x2000, 0x800, 0, 0x2000, 0x800, 0x2000),
        }
        expect(prepare.MachO.text(thumb) == (0x2000, 0x2000, 0x800),
               'a __texts section must not be picked as the hashed text', result)
        thumb.sections = {
            ('__TEXT', '__texts'): (0x1000, 0x100, 0x400, 0, 0x1000, 0x400, 0x1000),
        }
        raised = ''
        try:
            prepare.MachO.text(thumb)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'both.macho: no __TEXT,__text',
               'a lone __texts section must refuse as no __TEXT,__text', result)

        # Round-17: text() matches the segment name exactly too, so
        # a __TEXT_FOO __text listed first is skipped.
        thumb.sections = {
            ('__TEXT_FOO', '__text'): (0x1000, 0x100, 0x400, 0, 0x1000, 0x400, 0x1000),
            ('__TEXT', '__text'): (0x2000, 0x2000, 0x800, 0, 0x2000, 0x800, 0x2000),
        }
        expect(prepare.MachO.text(thumb) == (0x2000, 0x2000, 0x800),
               'a __TEXT_FOO __text must not be picked as the hashed text', result)
        thumb.sections = {
            ('__TEXT_FOO', '__text'): (0x1000, 0x100, 0x400, 0, 0x1000, 0x400, 0x1000),
        }
        raised = ''
        try:
            prepare.MachO.text(thumb)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'both.macho: no __TEXT,__text',
               'a lone __TEXT_FOO __text must refuse as no __TEXT,__text', result)

        # Round-28: a __text in the segment zero-fill tail (congruent,
        # inside the file, but past the segment file range) refuses
        # from text() exactly like the seal field does: the loader
        # maps zeros there, not the file bytes that would be hashed.
        thumb.sections = {
            ('__TEXT', '__text'): (0x1400, 0x100, 0x800, 0x1, 0x1000, 0x400, 0x400),
        }
        raised = ''
        try:
            prepare.MachO.text(thumb)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'both.macho: truncated or malformed Mach-O '
               '(__TEXT,__text lies outside its segment file range)',
               'a __text in the zero-fill tail must refuse', result)

        # Round-29: the acted-on file-lo bound is exact too: a
        # congruent section one byte below the segment file base
        # refuses (the loader maps the previous segment's bytes
        # at that VA, not this file's).
        thumb.sections = {
            ('__TEXT', '__fips_hmacs'): (0x1fff, 0x20, 0x7ff, 0, 0x2000, 0x800, 0x1000),
        }
        raised = ''
        try:
            prepare.MachO.section(thumb, '__TEXT', '__fips_hmacs')
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'both.macho: truncated or malformed Mach-O '
               '(__TEXT,__fips_hmacs lies outside its segment file range)',
               'a section one byte below the segment file base must refuse', result)

        # Round-29: section fileoff is a full u32 (section_64.offset
        # in XNU loader.h): a zero-size section's 0x12345 offset must
        # parse whole, not as its low 16 bits.
        minimal = bytearray(0x200)
        struct.pack_into('<7I', minimal, 0, prepare.MH_MAGIC_64, 0, 0, 2, 1, 152, 0)
        struct.pack_into('<II', minimal, 32, prepare.LC_SEGMENT_64, 152)
        minimal[40:48] = b'__TEXT\0\0\0\0\0\0\0\0\0\0'
        struct.pack_into('<4Q', minimal, 56, 0x1000, 0x2000, 0, 0x2000)
        struct.pack_into('<I', minimal, 96, 1)
        minimal[104:120] = b'__text\0\0\0\0\0\0\0\0\0\0'
        minimal[120:136] = b'__TEXT\0\0\0\0\0\0\0\0\0\0'
        struct.pack_into('<QQI', minimal, 136, 0x1000, 0, 0x12345)
        # Round-37: section flags are type in the low byte only
        # (section_64.flags in XNU loader.h; the high 24 bits are
        # attributes): 0x10101 must parse as type 1.
        struct.pack_into('<I', minimal, 168, 0x10101)
        parsed = prepare.MachO(bytes(minimal), 'minimal.macho')
        expect(parsed.sections[('__TEXT', '__text')][2] == 0x12345,
               'a section fileoff must parse as a full u32', result)
        expect(parsed.sections[('__TEXT', '__text')][3] == 1,
               'section type must parse as the low flag byte only', result)

        # Round-57: section_64.size is u64 (XNU loader.h): a size of
        # 2^63 must refuse as outside its segment, not parse signed.
        bigsz = bytearray(0x200)
        struct.pack_into('<7I', bigsz, 0, prepare.MH_MAGIC_64, 0, 0, 2, 1, 152, 0)
        struct.pack_into('<II', bigsz, 32, prepare.LC_SEGMENT_64, 152)
        bigsz[40:48] = b'__TEXT\0\0\0\0\0\0\0\0\0\0'
        struct.pack_into('<4Q', bigsz, 56, 0x1000, 0x2000, 0, 0x2000)
        struct.pack_into('<I', bigsz, 96, 1)
        bigsz[104:120] = b'__text\0\0\0\0\0\0\0\0\0\0'
        bigsz[120:136] = b'__TEXT\0\0\0\0\0\0\0\0\0\0'
        struct.pack_into('<QQI', bigsz, 136, 0x1000, 0x8000000000000000, 0x200)
        raised = ''
        try:
            prepare.MachO(bytes(bigsz), 'bigsize57.macho')
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'bigsize57.macho: truncated or malformed Mach-O '
               '(section __TEXT,__text lies outside its segment)',
               'a section size of 2^63 must refuse as outside its segment', result)

        # Round-59: a padded LC_SEGMENT_64 (cmdsize 160 = 72+80+8)
        # parses by its fields; the gate is at-least, not exact.
        _padsect = struct.pack('<16s16sQQIIIIIIII', b'__text',
                               b'__TEXT', 0x1000, 0x100, 0x200, 4, 0, 0,
                               0x80000400, 0, 0, 0)
        _padseg = struct.pack('<II16s4Q4I', prepare.LC_SEGMENT_64, 160,
                              b'__TEXT', 0x1000, 0x1000, 0, 0x1000, 7, 7,
                              1, 0) + _padsect + b'\0' * 8
        _padimg = bytearray(0x400)
        struct.pack_into('<7I', _padimg, 0, prepare.MH_MAGIC_64,
                         0x0100000c, 0, 2, 1, len(_padseg), 0)
        _padimg[32:32 + len(_padseg)] = _padseg
        _padparsed = None
        _raised59 = ''
        try:
            _padparsed = prepare.MachO(bytes(_padimg), 'padseg.macho')
        except SystemExit as exc:
            _raised59 = str(exc)
        expect(_raised59 == ''
               and list(_padparsed.sections) == [('__TEXT', '__text')]
               and _padparsed.sections[('__TEXT', '__text')]
               == (0x1000, 0x100, 0x200, 0, 0x1000, 0, 0x1000)
               and _padparsed.cmds_end == 192,
               'a padded LC_SEGMENT_64 (length 160) must parse by its '
               'fields', result)

        # Round-38: the duplicate guard fires for zero-size sections
        # too (the claim check is skipped for size 0, the key check
        # is not).
        dupcmd = segment('__TEXT', 0x1000, 0x2000, 0, 0x2000, [
            section('__text', '__TEXT', 0x1000, 0, 0x200),
            section('__text', '__TEXT', 0x1000, 0, 0x300)])
        dupimg = bytearray(0x400)
        struct.pack_into('<7I', dupimg, 0, 0xfeedfacf, 0, 0, 2, 1, len(dupcmd), 0)
        dupimg[32:32 + len(dupcmd)] = dupcmd
        raised = ''
        try:
            prepare.MachO(bytes(dupimg), 'dupzero.macho')
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'dupzero.macho: truncated or malformed Mach-O '
               '(duplicate section __TEXT,__text)',
               'duplicate zero-size sections must refuse', result)

        # Round-38: a padded LC_SYMTAB (cmdlen 32 > fields 24) parses
        # by its fields; the length gate is at-least, not exact.
        symcmds = segment('__TEXT', 0x1000, 0x2000, 0, 0x2000, []) \
            + struct.pack('<II4I8x', 2, 32, 0, 0, 0, 0)
        symimg = bytearray(0x200)
        struct.pack_into('<7I', symimg, 0, 0xfeedfacf, 0, 0, 2, 2, len(symcmds), 0)
        symimg[32:32 + len(symcmds)] = symcmds
        parsed = None
        raised = ''
        try:
            parsed = prepare.MachO(bytes(symimg), 'sympad.macho')
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '' and parsed.symtab == (0, 0, 0, 0),
               'a padded LC_SYMTAB (length 32) must parse by its fields', result)

        # Round-41: an unaligned LC_SYMTAB length (25) is tolerated,
        # mirroring the XNU kernel loader's prevalidation (only
        # <8/overflow/past-sizeofcmds refuse), not dyld strictness.
        sym25 = segment('__TEXT', 0x1000, 0x2000, 0, 0x2000, []) \
            + struct.pack('<II4I', 2, 25, 0, 0, 0, 0) + b'\0'
        sym25img = bytearray(0x200)
        struct.pack_into('<7I', sym25img, 0, 0xfeedfacf, 0, 0, 2, 2, len(sym25), 0)
        sym25img[32:32 + len(sym25)] = sym25
        parsed25 = None
        raised = ''
        try:
            parsed25 = prepare.MachO(bytes(sym25img), 'sym25.macho')
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '' and parsed25.symtab == (0, 0, 0, 0),
               'an unaligned LC_SYMTAB (length 25) must parse like the kernel loader', result)

        # Round-42: symbol kinds store whole (N_TYPE|N_EXT, XNU
        # nlist.h — consumers mask themselves), and ncmds stores
        # as parsed.
        bootimg42, _ = build()
        bootparsed42 = prepare.MachO(bootimg42, 'bootkind42.macho')
        expect(any(kind == 0x0f for _, kind in
                   bootparsed42.symbols['_source_corecrypto14_bootstrap']),
               'the bootstrap symbol kind must parse whole (N_SECT|N_EXT)', result)
        expect(bootparsed42.ncmds == 3,
               'ncmds must be stored as parsed', result)

        # Round-43: the HMAC key is one zero byte (RFC 2104 pads
        # short keys with zeros, so b'' would digest identically;
        # pin the source form the seal round-trips were built on).
        with open(prepare.__file__, 'rb') as src43:
            srclines43 = src43.read().splitlines()
        expect(b"    digest = hmac.digest(b'\\0', data[fileoff:fileoff + size], 'sha256')"
               in srclines43,
               'the seal HMAC key must be one zero byte', result)

        # Round-46: secttype reads the flags low byte exactly, and
        # the stored symbol kind keeps the whole u8 (N_PEXT too).
        minimal_st = bytearray(minimal)
        struct.pack_into('<I', minimal_st, 168, 0x12345602)
        parsed_st = prepare.MachO(bytes(minimal_st), 'secttype46.macho')
        expect(parsed_st.sections[('__TEXT', '__text')][3] == 2,
               'secttype must read the flags low byte', result)

        # Round-47: secttype keeps the full SECTION_TYPE low byte
        # (XNU loader.h SECTION_TYPE is 0xff, not just low bits).
        minimal47 = bytearray(minimal)
        struct.pack_into('<I', minimal47, 168, 0xe2)
        parsed47 = prepare.MachO(bytes(minimal47), 'secttype47.macho')
        expect(parsed47.sections[('__TEXT', '__text')][3] == 0xe2,
               'secttype must keep the full SECTION_TYPE low byte', result)

        # Round-47: view_count masks kind with the full N_TYPE
        # field (nlist.h N_TYPE is 0x0e).
        class FakeViewCount47:
            symbols = {'a': {(0x1000, 0x08)}}

        expect(prepare.view_count(FakeViewCount47(), 0x1000, 0x100) == 1,
               'view_count must count a kind carrying only N_TYPE bit 0x08',
               result)

        # Round-47: a symbol at the last byte of a kalloc section
        # counts as a view of that section.
        class FakeLast47:
            symbols = {'_a': {(0x1000, 2)}, '_b': {(0x107f, 2)},
                       '_v0': {(0x2000, 2)}}
            extents = {('__DATA_CONST', '__kalloc_type'): (0x1000, 128, 0),
                       ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000)}

            def section(self, segment, name):
                return self.extents[(segment, name)]

        data47 = bytearray(2000)
        for off47 in (40, 104, 1072):
            struct.pack_into('<I', data47, off47, 0x68)
        raised47 = ''
        try:
            views47, changed47 = prepare.fix_kalloc(FakeLast47(), data47, False)
        except SystemExit as exc:
            raised47, views47, changed47 = str(exc), -1, -1
        expect(raised47 == '' and (views47, changed47) == (3, 3),
               'a symbol at the last byte of a kalloc section must count '
               'as its view', result)

        symoff46, nsyms46 = struct.unpack_from('<II', bootimg42, 504)
        stroff46 = struct.unpack_from('<I', bootimg42, 512)[0]
        imgkind46 = bytearray(bootimg42)
        for idx46 in range(nsyms46):
            strx46 = struct.unpack_from('<I', bootimg42, symoff46 + idx46 * 16)[0]
            if prepare.cstr(bootimg42, stroff46 + strx46, 1024) == \
                    '_source_corecrypto14_bootstrap':
                imgkind46[symoff46 + idx46 * 16 + 4] = 0x1e
        kindparsed46 = prepare.MachO(bytes(imgkind46), 'kind1e46.macho')
        expect(any(kind == 0x1e for _, kind in
                   kindparsed46.symbols['_source_corecrypto14_bootstrap']),
               'a patched N_PEXT bootstrap kind must store whole', result)

        # Round-40: section fileoff is a full unsigned u32
        # (section_64.offset in XNU loader.h).
        minimal_hi = bytearray(minimal)
        struct.pack_into('<I', minimal_hi, 152, 0x80000123)
        parsed_hi = prepare.MachO(bytes(minimal_hi), 'minimalhi.macho')
        expect(parsed_hi.sections[('__TEXT', '__text')][2] == 0x80000123,
               'section fileoff must parse as a full unsigned u32', result)

        # Round-30: nsects is a full u32 too (segment_command_64 in
        # XNU loader.h): 0x10001 sections in a 72-byte command must
        # refuse whole, not as its low 16 bits.
        nsec = bytearray(0x200)
        struct.pack_into('<7I', nsec, 0, prepare.MH_MAGIC_64, 0, 0, 2, 1, 72, 0)
        struct.pack_into('<II', nsec, 32, prepare.LC_SEGMENT_64, 72)
        struct.pack_into('<I', nsec, 96, 0x10001)
        raised = ''
        try:
            prepare.MachO(bytes(nsec), 'nsec.macho')
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'nsec.macho: truncated or malformed Mach-O '
               '(LC_SEGMENT_64 at 32 claims 65537 sections in 72 bytes)',
               'nsects must parse as a full u32', result)

        # cstr stops at its limit even when no NUL falls inside it: a
        # name unterminated at the string-table end must not absorb the
        # bytes that follow the table.
        expect(prepare.cstr(b'_var_0ZZ\0more', 0, 6) == '_var_0',
               'cstr must stop at its limit, not at the next NUL', result)

        # cstr decodes latin1, not utf-8: section and symbol names are
        # arbitrary bytes, and a utf-8 decode would traceback on a
        # non-UTF8 name instead of naming it.
        expect(prepare.cstr(b'\xff\xfe\0x', 0, 2) == '\xff\xfe',
               'cstr must decode latin1 for non-UTF8 names', result)

        # text() allowlist: a __DATA __text listed first is not the
        # hashed text; only __TEXT/__TEXT_EXEC qualify, so the pick
        # must skip it without consulting its extent.
        thumb.sections = {
            ('__DATA', '__text'): (0x9000, 0x100, 0x900, 0, 0x9000, 0x900, 0x1000),
            ('__TEXT', '__text'): (0x2000, 0x2000, 0x800, 0, 0x2000, 0x800, 0x2000),
        }
        expect(prepare.MachO.text(thumb) == (0x2000, 0x2000, 0x800),
               'a __DATA __text must not be picked as the hashed text', result)

        # A zero-size __text is still the hashed text extent: text()
        # must return it, not skip to "no __TEXT,__text".
        thumb.sections = {
            ('__TEXT', '__text'): (0x1000, 0, 0x400, 0, 0x1000, 0x400, 0x1000),
        }
        raised = ''
        try:
            got_text = prepare.MachO.text(thumb)
        except SystemExit as exc:
            raised = str(exc)
            got_text = None
        expect(got_text == (0x1000, 0, 0x400),
               'a zero-size __text must be returned, not skipped: ' + raised, result)

        # section() refuses a congruent extent below its segment's file
        # range (the file-lo disjunct), even though no byte runs past
        # the file or the high end.
        thumb.data = bytes(0x1000)
        thumb.sections = {
            ('__TEXT', '__fips_hmacs'): (0x1f00, 0x20, 0x700, 0, 0x2000, 0x800, 0x1000),
        }
        raised = ''
        try:
            prepare.MachO.section(thumb, '__TEXT', '__fips_hmacs')
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'both.macho: truncated or malformed Mach-O '
               '(__TEXT,__fips_hmacs lies outside its segment file range)',
               'section() must refuse an extent below the segment file range', result)

        # has_symbol scans every entry for the name: a kind-0x01 entry
        # listed alongside a kind-0x0e one still counts as present.
        thumb.symbols = {'_source_corecrypto14_bootstrap': {(0x3000, 0x01), (0x2000, 0x0e)}}
        expect(prepare.MachO.has_symbol(thumb, '_source_corecrypto14_bootstrap') is True,
               'has_symbol must scan all entries, not only the first', result)

        # check_kalloc_overlaps covers BOTH kalloc sections: fixtures
        # until now only ever moved __kalloc_type, so truncating the
        # loop to its first section (__kalloc_var unchecked) passed.
        # One var offender per interval kind, exact messages.
        class FakeKov:
            def __init__(self, var_ext, hmac_ext=(0x3000, 32, 0x800), seal=False):
                self.symbols = {}
                self._var = var_ext
                self._ext = {
                    ('__TEXT', '__fips_hmacs'): hmac_ext,
                    ('__DATA_CONST', '__kalloc_type'): (0x5000, 128, 0x900),
                    ('__DATA_CONST', '__kalloc_var'): var_ext,
                }
                self._seal = seal

            def text(self):
                return (0x1000, 0x100, 0x400)

            def section(self, segment, name):
                return self._ext[(segment, name)]

            def has_symbol(self, name):
                return self._seal and name == '_source_corecrypto14_bootstrap'

        def kov_raised(fake):
            try:
                prepare.check_kalloc_overlaps(fake)
            except SystemExit as exc:
                return str(exc)
            return ''

        expect(kov_raised(FakeKov((0x6000, 80, 0x480)))
               == '__kalloc_var overlaps the hashed text',
               'a var file-overlap with the text must refuse', result)
        # Round-34: a zero-size kalloc section overlaps nothing,
        # even sitting inside the text file range.
        expect(kov_raised(FakeKov((0x6000, 0, 0x480))) == '',
               'a zero-size var inside the text file range must not refuse', result)
        # Round-35: zero-size points inside the other three
        # intervals, and an empty text segment, refuse nothing.
        expect(kov_raised(FakeKov((0x6000, 0, 0x810))) == '',
               'a zero-size kalloc point inside the seal-field file range must not refuse', result)
        expect(kov_raised(FakeKov((0x1050, 0, 0xa00))) == '',
               'a zero-size kalloc address point inside the hashed-text address range must not refuse', result)
        expect(kov_raised(FakeKov((0x3010, 0, 0xa00))) == '',
               'a zero-size kalloc address point inside the seal-field address range must not refuse', result)

        class FakeKovEmptyText(FakeKov):
            def text(self):
                return (0x1000, 0, 0x400)

        # Round-58: a one-byte hashed text still occupies its byte.
        class FakeKovOneText(FakeKov):
            def text(self):
                return (0x1000, 1, 0x400)

        expect(kov_raised(FakeKovEmptyText((0x6000, 80, 0x3f0))) == '',
               'an empty text segment overlaps no kalloc section', result)
        # Round-36: the address axis of the empty-text guard.
        expect(kov_raised(FakeKovEmptyText((0xfc0, 80, 0xa00))) == '',
               'an empty text address range overlaps no kalloc section', result)
        # Round-41: an empty text segment must not suppress the
        # seal-field overlap checks on either axis.
        expect(kov_raised(FakeKovEmptyText((0x6000, 80, 0x7f0)))
               == '__kalloc_var overlaps __fips_hmacs',
               'an empty text must not suppress the seal-field file overlap', result)
        expect(kov_raised(FakeKovEmptyText((0x3000, 80, 0xa00)))
               == '__kalloc_var overlaps __fips_hmacs by address',
               'an empty text must not suppress the seal-field address overlap', result)
        # Round-43: a var overlapping the text on BOTH axes names
        # the file axis first (file checks precede address checks).
        expect(kov_raised(FakeKov((0x1050, 80, 0x450)))
               == '__kalloc_var overlaps the hashed text',
               'a both-axis text overlap must name the file axis first', result)
        # Round-48: a var overlapping the seal field on BOTH axes
        # names the file axis first, like the text case above.
        expect(kov_raised(FakeKov((0x3008, 80, 0x808)))
               == '__kalloc_var overlaps __fips_hmacs',
               'a both-axis seal-field overlap must name the file axis first',
               result)
        # Round-49: a var overlapping text and seal by file names
        # the text first.
        expect(kov_raised(FakeKov((0x6000, 0x440, 0x3f0)))
               == '__kalloc_var overlaps the hashed text',
               'a var overlapping text and seal field by file must name '
               'the text first', result)
        expect(kov_raised(FakeKov((0x6000, 0x80, 0x390)))
               == '__kalloc_var overlaps the hashed text',
               'a var starting before the text but ending inside it must refuse', result)
        expect(kov_raised(FakeKov((0x6000, 80, 0x7f0)))
               == '__kalloc_var overlaps __fips_hmacs',
               'a var file-overlap with the seal field must refuse', result)
        expect(kov_raised(FakeKov((0x1080, 80, 0xa00)))
               == '__kalloc_var overlaps the hashed text by address',
               'a var address-overlap with the text must refuse', result)
        expect(kov_raised(FakeKov((0x3000, 80, 0xa00)))
               == '__kalloc_var overlaps __fips_hmacs by address',
               'a var address-overlap with the seal field must refuse', result)
        # Round-52: check order inside check_kalloc_overlaps is
        # text-file, seal-file, text-address, seal-address, and the
        # hmac size check precedes the loop entirely.
        expect(kov_raised(FakeKov((0x1080, 0x40, 0x810)))
               == '__kalloc_var overlaps __fips_hmacs',
               'seal-file overlap must name before text-address overlap',
               result)
        expect(kov_raised(FakeKov((0x1080, 0x1fc0, 0xa00)))
               == '__kalloc_var overlaps the hashed text by address',
               'text-address overlap must name before seal-address overlap',
               result)
        expect(kov_raised(FakeKov((0x6000, 80, 0x480),
                                  hmac_ext=(0x3000, 48, 0x800)))
               == '__fips_hmacs is 48 bytes, expected 32',
               'hmac size check must refuse before kalloc overlaps', result)
        # Round-56: one-byte overlaps at the far edges of the text
        # intervals still refuse (strict-inclusion probes).
        expect(kov_raised(FakeKov((0x10ff, 80, 0xa00)))
               == '__kalloc_var overlaps the hashed text by address',
               'a var starting on the last hashed text byte by address '
               'must refuse', result)
        expect(kov_raised(FakeKov((0x6000, 0x41, 0x3c0)))
               == '__kalloc_var overlaps the hashed text',
               'a var ending one byte inside the hashed text file range '
               'must refuse', result)
        # Round-57: a one-byte var still occupies its byte on the
        # text-file and seal-address axes.
        expect(kov_raised(FakeKov((0x6000, 1, 0x480)))
               == '__kalloc_var overlaps the hashed text',
               'a one-byte var inside the hashed text file range must '
               'refuse', result)
        expect(kov_raised(FakeKov((0x3010, 1, 0xa00)))
               == '__kalloc_var overlaps __fips_hmacs by address',
               'a one-byte var inside the seal-field address range must '
               'refuse', result)
        # Round-58: one-byte text and one-byte var on the remaining
        # kov axes (text size guards and k_size guards).
        expect(kov_raised(FakeKovOneText((0x6000, 80, 0x3f0)))
               == '__kalloc_var overlaps the hashed text',
               'a var covering the sole hashed text byte by file must '
               'refuse', result)
        expect(kov_raised(FakeKovOneText((0xfc0, 80, 0xa00)))
               == '__kalloc_var overlaps the hashed text by address',
               'a var covering the sole hashed text byte by address must '
               'refuse', result)
        expect(kov_raised(FakeKov((0x6000, 1, 0x810)))
               == '__kalloc_var overlaps __fips_hmacs',
               'a one-byte var inside the seal-field file range must '
               'refuse', result)
        expect(kov_raised(FakeKov((0x1050, 1, 0xa00)))
               == '__kalloc_var overlaps the hashed text by address',
               'a one-byte var inside the hashed-text address range must '
               'refuse', result)
        # Round-64: one-byte-inside probes on the remaining kov
        # clause ends (text-file start, seal-file end, text-addr end).
        expect(kov_raised(FakeKov((0x6000, 80, 0x4ff)))
               == '__kalloc_var overlaps the hashed text',
               'a var starting on the last hashed text byte by file must '
               'refuse', result)
        expect(kov_raised(FakeKov((0x6000, 80, 0x7b1)))
               == '__kalloc_var overlaps __fips_hmacs',
               'a var ending one byte inside the seal-field file range must '
               'refuse', result)
        expect(kov_raised(FakeKov((0xfb1, 80, 0xa00)))
               == '__kalloc_var overlaps the hashed text by address',
               'a var ending one byte inside the hashed text address range '
               'must refuse', result)

        # Exact adjacency is legal in every interval check: an end
        # equal to the other start does not overlap. A <= on the
        # second clause of any check falsely refuses these layouts.
        expect(kov_raised(FakeKov((0x6000, 0x40, 0x3c0))) == '',
               'var file end == text file start must not refuse', result)
        expect(kov_raised(FakeKov((0x6000, 0x40, 0x7c0))) == '',
               'var file end == seal-field file start must not refuse', result)
        expect(kov_raised(FakeKov((0xfc0, 0x40, 0xa00))) == '',
               'var address end == text address must not refuse', result)
        expect(kov_raised(FakeKov((0x2fc0, 0x40, 0xa00))) == '',
               'var address end == seal-field address must not refuse', result)
        # The first clause of the seal-field address check is strict
        # too: a kalloc section starting exactly at hmac_addr+32 does
        # not overlap the field.
        expect(kov_raised(FakeKov((0x3020, 0x40, 0xa00))) == '',
               'var address == seal-field address end must not refuse', result)

        # Round-6 pins: a leading NUL is the empty string; a var file
        # starting one byte before the seal-field end refuses; exact
        # file adjacency of the two kalloc sections is legal while a
        # one-byte address overlap refuses; a 40-byte image fails on
        # the first command length (not the header read) and a
        # 520-byte image fails at the symbol table (not the command
        # walk); a 7-byte load command refuses (the loader's floor).
        expect(prepare.cstr(b'\0abc', 0, 4) == '',
               'a string starting with NUL is the empty string', result)
        expect(kov_raised(FakeKov((0x6000, 0x40, 0x81f)))
               == '__kalloc_var overlaps __fips_hmacs',
               'a var starting one byte before the seal-field end must refuse', result)

        class FakeRanges:
            symbols = {}

            def __init__(self, var_ext):
                self.extents = {
                    ('__DATA_CONST', '__kalloc_type'): (0x5000, 128, 0x900),
                    ('__DATA_CONST', '__kalloc_var'): var_ext,
                }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        def ranges_raised(var_ext):
            data = bytearray(0x3000)
            word = KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY
            struct.pack_into('<I', data, 0x900 + 40, word)
            struct.pack_into('<I', data, 0x900 + 64 + 40, word)
            struct.pack_into('<I', data, var_ext[2] + 72, word)
            try:
                prepare.fix_kalloc(FakeRanges(var_ext), data, False)
            except SystemExit as exc:
                return str(exc)
            return ''

        expect(ranges_raised((0x6000, 80, 0x8b0)) == '',
               'a var file end at the type file start must not refuse', result)
        # Round-33: one byte further overlaps by file range.
        expect(ranges_raised((0x6000, 80, 0x8b1))
               == '__kalloc_var overlaps __kalloc_type',
               'a var ending one byte inside the type file range must overlap-refuse', result)
        # Round-34: a zero-size var inside the type file range
        # overlaps nothing.
        expect(ranges_raised((0x6000, 0, 0x940)) == '',
               'a zero-size var inside the type file range must not refuse', result)
        # Round-35: a zero-size var address point inside the type
        # address range refuses nothing either.
        expect(ranges_raised((0x5010, 0, 0xa00)) == '',
               'a zero-size var address point inside the type address range must not refuse', result)
        # Round-64: a var ending one byte inside the type address
        # range overlaps by address.
        expect(ranges_raised((0x4fb1, 80, 0xa00))
               == '__kalloc_var overlaps __kalloc_type by address',
               'a var ending one byte inside the type address range must overlap-refuse', result)

        # Round-58: clearing KT_DATA_ONLY (0x08) preserves the
        # KT_DEFAULT bit (0x01) in the same flag word.
        kt_data = bytearray(0x3000)
        kt_word = KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY | 0x01
        struct.pack_into('<I', kt_data, 0x900 + 40, kt_word)
        struct.pack_into('<I', kt_data, 0x900 + 64 + 40, kt_word)
        struct.pack_into('<I', kt_data, 0xa00 + 72, kt_word)
        kt_views, kt_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt_data, False)
        expect(kt_views == 3 and kt_changed == 3
               and struct.unpack_from('<I', kt_data, 0x900 + 40)[0] == 0x61,
               'clearing KT_DATA_ONLY must preserve KT_DEFAULT bit0', result)

        # Round-60: clearing KT_DATA_ONLY (0x08) preserves the
        # KT_SHARED_ACCT bit (0x04, XNU kalloc.h), and a word
        # without KT_DATA_ONLY is not counted as cleared.
        kt60_data = bytearray(0x3000)
        struct.pack_into('<I', kt60_data, 0x900 + 40,
                         KT_CHANGED | KT_CHANGED2 | 0x04)
        struct.pack_into('<I', kt60_data, 0x900 + 64 + 40,
                         KT_CHANGED | KT_CHANGED2 | 0x04)
        struct.pack_into('<I', kt60_data, 0xa00 + 72,
                         KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY)
        kt60_views, kt60_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt60_data, False)
        expect(kt60_views == 3 and kt60_changed == 1
               and struct.unpack_from('<I', kt60_data, 0x900 + 40)[0] == 0x64,
               'clearing KT_DATA_ONLY must preserve KT_SHARED_ACCT bit2 '
               'and not count a word lacking KT_DATA_ONLY', result)

        # Round-62: a KT_DEFAULT-only flag word (0x61) is a parsed
        # view but carries no KT_DATA_ONLY to clear or count.
        kt62_data = bytearray(0x3000)
        for off62 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt62_data, off62, 0x61)
        kt62_views, kt62_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt62_data, False)
        expect(kt62_views == 3 and kt62_changed == 0
               and struct.unpack_from('<I', kt62_data, 0x900 + 40)[0] == 0x61,
               'a KT_DEFAULT-only view must not count as KT_DATA_ONLY '
               'cleared', result)

        # Round-63: KT_VM (0x10, XNU kalloc.h) is not KT_DATA_ONLY:
        # a 0x70 word counts/clears nothing; a 0x78 word clears only
        # 0x08, preserving KT_VM.
        kt63_data = bytearray(0x3000)
        for off63 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt63_data, off63, 0x70)
        kt63_views, kt63_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt63_data, False)
        expect(kt63_views == 3 and kt63_changed == 0
               and struct.unpack_from('<I', kt63_data, 0x900 + 40)[0] == 0x70,
               'a KT_VM-only view must not count as KT_DATA_ONLY '
               'cleared', result)
        kt63b_data = bytearray(0x3000)
        for off63 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt63b_data, off63, 0x78)
        kt63_views, kt63_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt63b_data, False)
        expect(kt63_views == 3 and kt63_changed == 3
               and struct.unpack_from('<I', kt63b_data, 0x900 + 40)[0] == 0x70,
               'clearing KT_DATA_ONLY must preserve KT_VM bit4', result)

        # Round-64: KT_PTR_ARRAY (0x80, XNU kalloc.h) is not
        # KT_DATA_ONLY: a 0xe8 word clears only 0x08, preserving
        # 0x80; a 0xe0 word counts/clears nothing.
        kt64_data = bytearray(0x3000)
        for off64 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt64_data, off64, 0xe8)
        kt64_views, kt64_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt64_data, False)
        expect(kt64_views == 3 and kt64_changed == 3
               and struct.unpack_from('<I', kt64_data, 0x900 + 40)[0] == 0xe0,
               'clearing KT_DATA_ONLY must preserve KT_PTR_ARRAY bit7', result)
        kt64b_data = bytearray(0x3000)
        for off64 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt64b_data, off64, 0xe0)
        kt64_views, kt64_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt64b_data, False)
        expect(kt64_views == 3 and kt64_changed == 0
               and struct.unpack_from('<I', kt64b_data, 0x900 + 40)[0] == 0xe0,
               'a KT_PTR_ARRAY-only view must not count as KT_DATA_ONLY '
               'cleared', result)

        # Round-65: KT_NOEARLY (0x2000, XNU kalloc.h) is not
        # KT_DATA_ONLY: a 0x2068 word clears only 0x08.
        kt65_data = bytearray(0x3000)
        for off65 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt65_data, off65, 0x2068)
        kt65_views, kt65_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt65_data, False)
        expect(kt65_views == 3 and kt65_changed == 3
               and struct.unpack_from('<I', kt65_data, 0x900 + 40)[0] == 0x2060,
               'clearing KT_DATA_ONLY must preserve KT_NOEARLY bit13', result)

        # Round-66: KT_SLID (0x4000, XNU kalloc.h) is not
        # KT_DATA_ONLY: a 0x4068 word clears only 0x08; a
        # 0x4060 word clears nothing.
        kt66_data = bytearray(0x3000)
        for off66 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt66_data, off66, 0x4068)
        kt66_views, kt66_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt66_data, False)
        expect(kt66_views == 3 and kt66_changed == 3
               and struct.unpack_from('<I', kt66_data, 0x900 + 40)[0] == 0x4060,
               'clearing KT_DATA_ONLY must preserve KT_SLID bit14', result)
        kt66b_data = bytearray(0x3000)
        for off66 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt66b_data, off66, 0x4060)
        kt66_views, kt66_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt66b_data, False)
        expect(kt66_views == 3 and kt66_changed == 0
               and struct.unpack_from('<I', kt66b_data, 0x900 + 40)[0] == 0x4060,
               'a KT_SLID-only view must not count as KT_DATA_ONLY cleared', result)

        # Round-66: KT_PROCESSED (0x8000, XNU kalloc.h) is not
        # KT_DATA_ONLY: a 0x8068 word clears only 0x08.
        kt66c_data = bytearray(0x3000)
        for off66 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt66c_data, off66, 0x8068)
        kt66_views, kt66_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt66c_data, False)
        expect(kt66_views == 3 and kt66_changed == 3
               and struct.unpack_from('<I', kt66c_data, 0x900 + 40)[0] == 0x8060,
               'clearing KT_DATA_ONLY must preserve KT_PROCESSED bit15', result)
        kt66d_data = bytearray(0x3000)
        for off66 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', kt66d_data, off66, 0x8060)
        kt66_views, kt66_changed = prepare.fix_kalloc(
            FakeRanges((0x6000, 80, 0xa00)), kt66d_data, False)
        expect(kt66_views == 3 and kt66_changed == 0
               and struct.unpack_from('<I', kt66d_data, 0x900 + 40)[0] == 0x8060,
               'a KT_PROCESSED-only view must not count as KT_DATA_ONLY '
               'cleared', result)

        # Round-67: section type 0x81 keeps its high bit: only
        # 0x01 is zerofill; 0x81 must not borrow the exemption.
        img67 = bytearray(image)
        struct.pack_into('<I', img67, 248, 0x81)
        struct.pack_into('<I', img67, 232, 0x2500)
        raised67 = ''
        try:
            prepare.MachO(bytes(img67), 'mask81.macho')
        except SystemExit as exc:
            raised67 = str(exc)
        expect(raised67 ==
               'mask81.macho: truncated or malformed Mach-O '
               '(section __TEXT,__fips_hmacs lies outside its segment)',
               'section type 0x81 must not borrow the zerofill exemption', result)

        # Round-67: no XNU kalloc flag at 0x100: a 0x168 word
        # clears only 0x08, leaving 0x160.
        class FakeKT100:
            symbols = {}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x5000, 128, 0x900),
                ('__DATA_CONST', '__kalloc_var'): (0x6000, 80, 0xa00),
            }
            def section(self, segment, name):
                return self.extents[(segment, name)]
        data67 = bytearray(0x3000)
        for off67 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', data67, off67, 0x168)
        raised67 = ''
        try:
            views67, changed67 = prepare.fix_kalloc(FakeKT100(), data67, False)
        except SystemExit as exc:
            raised67 = str(exc); views67 = changed67 = -1
        expect(raised67 == '' and views67 == 3 and changed67 == 3
               and struct.unpack_from('<I', data67, 0x900 + 40)[0] == 0x160
               and struct.unpack_from('<I', data67, 0x900 + 104)[0] == 0x160
               and struct.unpack_from('<I', data67, 0xa00 + 72)[0] == 0x160,
               'only KT_DATA_ONLY bit 0x08 may clear; bit 0x100 must survive', result)

        # Round-69: no XNU kalloc flag at 0x200 (kalloc.h runs
        # KT_PTR_ARRAY 0x80 then KT_NOEARLY 0x2000): a 0x268
        # word clears only 0x08, leaving 0x260.
        class FakeKT200:
            symbols = {}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x5000, 128, 0x900),
                ('__DATA_CONST', '__kalloc_var'): (0x6000, 80, 0xa00),
            }
            def section(self, segment, name):
                return self.extents[(segment, name)]
        data69 = bytearray(0x3000)
        for off69 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', data69, off69, 0x268)
        raised69 = ''
        try:
            views69, changed69 = prepare.fix_kalloc(FakeKT200(), data69, False)
        except SystemExit as exc:
            raised69 = str(exc); views69 = changed69 = -1
        expect(raised69 == '' and views69 == 3 and changed69 == 3
               and struct.unpack_from('<I', data69, 0x900 + 40)[0] == 0x260
               and struct.unpack_from('<I', data69, 0x900 + 104)[0] == 0x260
               and struct.unpack_from('<I', data69, 0xa00 + 72)[0] == 0x260,
               'only KT_DATA_ONLY bit 0x08 may clear; bit 0x200 must survive', result)

        # Round-70: no XNU kalloc flag at 0x400 (kalloc.h runs
        # KT_PTR_ARRAY 0x80 then KT_NOEARLY 0x2000): a 0x468
        # word clears only 0x08, leaving 0x460.
        class FakeKT400:
            symbols = {}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x5000, 128, 0x900),
                ('__DATA_CONST', '__kalloc_var'): (0x6000, 80, 0xa00),
            }
            def section(self, segment, name):
                return self.extents[(segment, name)]
        data70 = bytearray(0x3000)
        for off70 in (0x900 + 40, 0x900 + 64 + 40, 0xa00 + 72):
            struct.pack_into('<I', data70, off70, 0x468)
        raised70 = ''
        try:
            views70, changed70 = prepare.fix_kalloc(FakeKT400(), data70, False)
        except SystemExit as exc:
            raised70 = str(exc); views70 = changed70 = -1
        expect(raised70 == '' and views70 == 3 and changed70 == 3
               and struct.unpack_from('<I', data70, 0x900 + 40)[0] == 0x460
               and struct.unpack_from('<I', data70, 0x900 + 104)[0] == 0x460
               and struct.unpack_from('<I', data70, 0xa00 + 72)[0] == 0x460,
               'only KT_DATA_ONLY bit 0x08 may clear; bit 0x400 must survive', result)

        # Round-65: two still-data-only views with a matched seal
        # fail --check (the changed count is not a boolean).
        img65, _ = build()
        p65 = os.path.join(tmp, 'twochanged65.macho')
        open(p65, 'wb').write(img65)
        result = run(p65)
        expect(result.returncode == 0, 'first run must seal and clear', result)
        d65 = bytearray(open(p65, 'rb').read())
        do65 = (0x400 + TEXT_SIZE + 32 + 0xf) & ~0xf
        for off65 in (do65 + 40, do65 + 64 + 40):
            struct.pack_into('<I', d65, off65, 0x68)
        open(p65, 'wb').write(bytes(d65))
        result = run(p65, '--check')
        expect(result.returncode == 1 and '2 still KT_DATA_ONLY' in result.stdout
               and 'POST HMAC matches' in result.stdout,
               'two still-data-only views with matched seal must fail --check', result)

        # Round-62: a load command ending one byte past the file
        # (or past sizeofcmds) refuses by name, not by unpack crash.
        img62a = bytearray(image[:519])
        struct.pack_into('<I', img62a, 20, 0x1000)
        expect_refusal(tmp, 'cmdlen519.macho', bytes(img62a),
                       '(load command at 496 has length 24, past sizeofcmds 4096)')
        img62b = bytearray(image)
        struct.pack_into('<I', img62b, 20, 487)
        expect_refusal(tmp, 'cmdsend519.macho', bytes(img62b),
                       '(load command at 496 has length 24, past sizeofcmds 487)')

        # Round-35: a zero-size __kalloc_type point inside the var
        # file range is not recorded, so the var overlaps nothing.
        class FakeRanges0:
            symbols = {}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x5000, 0, 0x940),
                ('__DATA_CONST', '__kalloc_var'): (0x6000, 80, 0x900),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        data0 = bytearray(0x3000)
        struct.pack_into('<I', data0, 0x900 + 72,
                         KT_CHANGED | KT_CHANGED2 | KT_DATA_ONLY)
        views0 = changed0 = -1
        raised0 = ''
        try:
            views0, changed0 = prepare.fix_kalloc(FakeRanges0(), data0, False)
        except SystemExit as exc:
            raised0 = str(exc)
        expect(raised0 == '' and views0 == 1 and changed0 == 1,
               'a zero-size __kalloc_type point inside the var file range must not overlap-record', result)
        expect(ranges_raised((0x507f, 80, 0xa00))
               == '__kalloc_var overlaps __kalloc_type by address',
               'a var starting one byte before the type address end must refuse', result)
        # Round-57: a one-byte var still occupies its byte on both
        # type axes (the mutant form is size > 1, not size == 0).
        expect(ranges_raised((0x6000, 1, 0x940))
               == '__kalloc_var overlaps __kalloc_type',
               'a one-byte var inside the type file range must refuse', result)
        expect(ranges_raised((0x5010, 1, 0xa00))
               == '__kalloc_var overlaps __kalloc_type by address',
               'a one-byte var inside the type address range must refuse', result)

        expect_refusal(tmp, 'trunc40.macho', image[:40],
                       'has length 232, past sizeofcmds 488')
        expect_refusal(tmp, 'trunc520.macho', image[:520],
                       'symbol table runs past the file')
        short_cmd = bytearray(image)
        struct.pack_into('<I', short_cmd, 36, 7)
        expect_refusal(tmp, 'shortcmd.macho', bytes(short_cmd),
                       'has length 7, past sizeofcmds 488')

        # The seal field itself may end exactly where the text begins,
        # by file offset or by address: fix_seal's adjacency checks
        # (second clause each) must let both layouts seal.
        seal1 = prepare.fix_seal(FakeKov((0x6000, 80, 0xa00),
                                         hmac_ext=(0x3000, 32, 0x3e0), seal=True),
                                 bytearray(0x2000), False)
        expect(seal1 is not None and seal1['matched'],
               'seal field ending at the text file start must seal', result)
        seal2 = prepare.fix_seal(FakeKov((0x6000, 80, 0xa00),
                                         hmac_ext=(0xfe0, 32, 0x800), seal=True),
                                 bytearray(0x2000), False)
        expect(seal2 is not None and seal2['matched'],
               'seal field ending at the text address must seal', result)

        # The stride inference only adopts size//count when count divides
        # size: 191 bytes with 2 symbols must keep the 64-byte base stride
        # (and refuse by size, naming 64), not adopt a 95-byte stride.
        class FakeOdd:
            symbols = {'_a': {(0x1000, 2)}, '_b': {(0x1040, 2)},
                       '_v0': {(0x2000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 191, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        raised = ''
        try:
            prepare.fix_kalloc(FakeOdd(), bytearray(2000), False)
        except SystemExit as exc:
            raised = str(exc)
        expect('not a whole number of 64-byte views' in raised,
               'a non-dividing symbol count must keep the base stride', result)

        # A thread-local zerofill section (type 0x12) may sit outside its
        # segment's file range at parse time, but the acted-on check still
        # refuses it by that name when the tool goes to edit it. Deleting
        # 0x12 from the parse exemption refuses earlier, under the parse
        # message instead. Field offsets: __fips_hmacs addr 216, flags 248.
        zf = bytearray(image)
        struct.pack_into('<I', zf, 248, 0x12)
        struct.pack_into('<Q', zf, 216, TEXT_VA - 0x400 + 0x2500)
        struct.pack_into('<I', zf, 232, 0x2500)
        expect_refusal(tmp, 'zerofill12.macho', zf,
                       'lies outside its segment file range')

        # Round-18: S_GB_ZEROFILL (0xc) is zerofill too (XNU
        # loader.h; LLVM isVirtualSection), so the parse exemption
        # covers it exactly like 0x1/0x12: refusal stays at the
        # acted-on file-range check, not the parse message.
        gbz = bytearray(image)
        struct.pack_into('<I', gbz, 248, 0xc)
        struct.pack_into('<Q', gbz, 216, TEXT_VA - 0x400 + 0x2500)
        struct.pack_into('<I', gbz, 232, 0x2500)
        expect_refusal(tmp, 'gbzerofill.macho', gbz,
                       'lies outside its segment file range')

        # The section-type mask decides the parse exemption: attributes
        # above byte 0 (0x80000001) must not change its zerofill type,
        # so this refuses as acted-on outside the segment file range,
        # not at parse time under the segment message.
        zfm = bytearray(image)
        struct.pack_into('<I', zfm, 248, 0x80000001)
        struct.pack_into('<Q', zfm, 216, TEXT_VA - 0x400 + 0x2500)
        struct.pack_into('<I', zfm, 232, 0x2500)
        expect_refusal(tmp, 'zerofillmask.macho', zfm,
                       'lies outside its segment file range')

        # Bits 8 and 16 set (0x10101): the parse mask is one byte, so
        # the type is still 1 and the exemption stands -- refusal stays
        # at the acted-on file-range check, not the parse message. A
        # 16-bit mask would read 0x0101 and refuse at parse instead.
        zfm2 = bytearray(image)
        struct.pack_into('<I', zfm2, 248, 0x10101)
        struct.pack_into('<Q', zfm2, 216, TEXT_VA - 0x400 + 0x2500)
        struct.pack_into('<I', zfm2, 232, 0x2500)
        expect_refusal(tmp, 'zerofillmask2.macho', zfm2,
                       'lies outside its segment file range')

        # Round-25: type 0x21 (bits 0 and 5) is not zerofill under the
        # one-byte mask, so the same moved section refuses at parse
        # under the segment message, not the acted-on file-range one.
        zfm3 = bytearray(image)
        struct.pack_into('<I', zfm3, 248, 0x21)
        struct.pack_into('<Q', zfm3, 216, TEXT_VA - 0x400 + 0x2500)
        struct.pack_into('<I', zfm3, 232, 0x2500)
        expect_refusal(tmp, 'secttype21.macho', zfm3,
                       '(section __TEXT,__fips_hmacs lies outside its segment)')

        # Round-57: type 0x11 (S_THREAD_LOCAL_REGULAR) holds file
        # bytes, so it is not zerofill-exempt at parse: shrinking the
        # segment filesize to the hmac offset refuses at parse under
        # the segment message, not the acted-on file-range one.
        tlv11 = bytearray(image)
        struct.pack_into('<I', tlv11, 248, 0x11)
        struct.pack_into('<Q', tlv11, 80, hmac_off)
        expect_refusal(tmp, 'tlv11.macho', tlv11,
                       '(section __TEXT,__fips_hmacs lies outside its segment)')

        # An 8-byte unknown load command is the smallest legal length:
        # length < 8 refuses undersized, and == 8 must still walk.
        len8 = bytearray(image)
        struct.pack_into('<I', len8, 16, 4)                 # ncmds
        struct.pack_into('<I', len8, 20, 488 + 8)           # sizeofcmds
        struct.pack_into('<II', len8, 520, 0x99, 8)         # unknown cmd
        p8 = os.path.join(tmp, 'len8.macho')
        open(p8, 'wb').write(len8)
        result = run(p8)
        expect(result.returncode == 0, 'an 8-byte unknown command must be accepted', result)

        # A zero-size section occupies nothing: fileoff 0 and an addr in
        # its segment must not trip either containment check. __kalloc_var
        # size at 456, fileoff at 464.
        zero = bytearray(image)
        struct.pack_into('<Q', zero, 456, 0)
        struct.pack_into('<I', zero, 464, 0)
        zp = os.path.join(tmp, 'zerosize.macho')
        open(zp, 'wb').write(zero)
        result = run(zp)
        expect(result.returncode == 0
               and '2 kalloc views' in result.stdout,
               'a zero-size section must be accepted and contribute no views', result)

        # ...unless its fileoff is past EOF: the EOF check precedes the
        # zero-size return, so a zero-size section claiming fileoff
        # 0x9999 still refuses by name.
        zeroeof = bytearray(image)
        struct.pack_into('<Q', zeroeof, 456, 0)
        struct.pack_into('<I', zeroeof, 464, 0x9999)
        expect_refusal(tmp, 'zeroeof.macho', zeroeof,
                       '__kalloc_var runs past the file')

        # An acted-on field starting exactly at cmds_end (520) is past the
        # header, not overlapping it: shrink __text to 16 bytes there.
        # __text addr 136, size 144, fileoff 152.
        edge = bytearray(image)
        struct.pack_into('<Q', edge, 136, TEXT_VA - 0x400 + 520)
        struct.pack_into('<Q', edge, 144, 16)
        struct.pack_into('<I', edge, 152, 520)
        ep = os.path.join(tmp, 'edge.macho')
        open(ep, 'wb').write(edge)
        result = run(ep)
        expect(result.returncode == 0,
               'a field at exactly cmds_end must not refuse as header overlap', result)

        # Symbol name offset exactly at the string-table end refuses:
        # strx >= strsize, not >. LC_SYMTAB fields at 504..516.
        symoff, _nsyms, _stroff, strsize = struct.unpack_from('<4I', image, 504)
        badx = bytearray(image)
        struct.pack_into('<I', badx, symoff, strsize)
        expect_refusal(tmp, 'strxend.macho', badx, 'is past the')

        # Round-18: the refusal names both numbers in order (name
        # offset first, table size second), pinned with distinct
        # values so a swap cannot pass.
        badmsg = bytearray(image)
        struct.pack_into('<I', badmsg, symoff, strsize + 5)
        expect_refusal(tmp, 'strxmsg.macho', badmsg,
                       f'(symbol 0 name offset {strsize + 5} is past the '
                       f'{strsize}-byte string table)')

        # Round-19: the refusal names the actual symbol index, so
        # corrupting symbol 1 (second 16-byte nlist entry) says 1.
        badmsg1 = bytearray(image)
        struct.pack_into('<I', badmsg1, symoff + 16, strsize + 5)
        expect_refusal(tmp, 'strxmsg1.macho', badmsg1,
                       f'(symbol 1 name offset {strsize + 5} is past the '
                       f'{strsize}-byte string table)')

        # Symbol table ending exactly at EOF is accepted (bound is >),
        # pinned on its own truncated-to-fit copy.
        exact = image[:symoff + _nsyms * 16 + strsize]
        xp = os.path.join(tmp, 'exact.macho')
        open(xp, 'wb').write(exact)
        result = run(xp)
        expect(result.returncode == 0,
               'a symbol table ending exactly at EOF must be accepted', result)

        # An in-place run prints no `wrote` line: that line names only a
        # separate --output path.
        ip = os.path.join(tmp, 'inplace.macho')
        open(ip, 'wb').write(image)
        result = run(ip)
        expect(result.returncode == 0 and 'wrote' not in result.stdout,
               'an in-place run must not print a wrote line', result)

        # --check on the prepared no-bootstrap image passes: the seal
        # slot is None there, and the rc computation must not index it.
        result = run(noboot_path, '--check')
        expect(result.returncode == 0,
               '--check after a no-bootstrap prepare must pass', result)

        # A refused --output run writes nothing: pre-existing output
        # and sidecar sentinels stay byte-identical, an absent output
        # is not created, and the input is unchanged.
        bad_path = os.path.join(tmp, 'badout.macho')
        open(bad_path, 'wb').write(image[:200])
        out_path = os.path.join(tmp, 'sentinel.macho')
        open(out_path, 'wb').write(b'SENTINEL-OUT')
        open(out_path + '.prepare.json', 'wb').write(b'SENTINEL-SIDE')
        result = run(bad_path, '--output', out_path)
        expect(result.returncode != 0 and 'Traceback' not in result.stderr,
               'a truncated image must refuse with --output', result)
        expect(open(out_path, 'rb').read() == b'SENTINEL-OUT',
               'a refused --output run must not touch the output', result)
        expect(open(out_path + '.prepare.json', 'rb').read() == b'SENTINEL-SIDE',
               'a refused --output run must not touch the sidecar', result)
        expect(open(bad_path, 'rb').read() == image[:200],
               'a refused --output run must not touch the input', result)
        absent_path = os.path.join(tmp, 'absent.macho')
        result = run(bad_path, '--output', absent_path)
        expect(result.returncode != 0 and not os.path.exists(absent_path),
               'a refused --output run must not create the output', result)

        # Round-5 pins: each crafted shape below is the only input
        # that reaches one bound, so weakening that bound changes
        # the refusal (or accepts) by name.
        symtab_at = 32
        while struct.unpack_from('<I', image, symtab_at)[0] != 0x2:
            symtab_at += struct.unpack_from('<I', image, symtab_at + 4)[0]
        symoff, _nsyms, _stroff, strsize = struct.unpack_from(
            '<4I', image, symtab_at + 8)

        # LC_SEGMENT_64 claiming 2 sections in a 231-byte command:
        # 72 + 2*80 > 231 refuses here, before any section is read.
        img231 = bytearray(image)
        struct.pack_into('<I', img231, 36, 231)
        struct.pack_into('<I', img231, 20, 487)
        expect_refusal(tmp, 'seg231.macho', bytes(img231),
                       'claims 2 sections in 231 bytes')

        # LC_SYMTAB one byte short of its four fields.
        img23 = bytearray(image)
        struct.pack_into('<I', img23, symtab_at + 4, 23)
        expect_refusal(tmp, 'symtab23.macho', bytes(img23),
                       'is shorter than its fields')

        # Eight symbols fit the file only at 15 bytes each: the
        # appended byte makes symoff + 8*16 exactly one past EOF.
        img8 = bytearray(image)
        struct.pack_into('<I', img8, symtab_at + 8 + 4, 8)
        img8 += b'\0'
        expect_refusal(tmp, 'nsyms8.macho', bytes(img8),
                       'symbol table runs past the file')

        # A strx at the last declared strtab byte (its NUL) names
        # the empty string and still seals; only strx past it refuses.
        imglast = bytearray(image)
        struct.pack_into('<I', imglast, symoff + 32, strsize - 1)
        last_path = os.path.join(tmp, 'strxlast.macho')
        open(last_path, 'wb').write(bytes(imglast))
        result = run(last_path)
        expect(result.returncode == 0 and 'POST HMAC matches' in result.stdout,
               'a name offset at the last strtab byte must still seal', result)
        expect(open(last_path, 'rb').read()[hmac_off:hmac_off + 32] == want,
               'the last-byte name offset must leave the seal written', result)

        # Round-3 (inverted with the mid-name cut above): declared
        # strsize one short of the bootstrap NUL leaves the name
        # unterminated inside the declared table, so it refuses on
        # the same terms instead of sealing on a bounded guess.
        cut1_img, _ = build(bootstrap_last=True, strsize_cut=1)
        expect_refusal(tmp, 'strcut1.macho', cut1_img, 'not NUL-terminated')

        # view_count bounds, driven on a fake symbol table: kind is
        # masked with 0x0e (a 0x0e section symbol is not a view), the
        # address range is [addr, addr+size) on both ends.
        class FakeSymbols:
            def __init__(self, symbols):
                self.symbols = symbols

        expect(prepare.view_count(FakeSymbols(
            {'a': {(0x1000, 2)}, 'b': {(0x1040, 1)}, 'c': {(0x1080, 0xe)}}),
            0x1000, 0x100) == 2,
            'view_count must mask kind with 0x0e, not 0x0f')
        expect(prepare.view_count(FakeSymbols(
            {'a': {(0x1000, 2)}, 'b': {(0x10ff, 2)}}), 0x1000, 0x100) == 2,
            'view_count must include the last byte of the section')
        expect(prepare.view_count(FakeSymbols(
            {'a': {(0xfff, 2)}, 'b': {(0x1000, 2)}}), 0x1000, 0x100) == 1,
            'view_count must exclude the byte before the section')

        # Stride-scan end guard: with one symbol the inferred stride
        # is the whole 170-byte section, so the scan reaches +128,
        # whose flag word at +168 straddles the section end. The
        # guard must skip it without reading it as a skipped view.
        class FakeMachO5:
            symbols = {'_v0': {(0x1000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 170, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake5 = bytearray(2000)
        struct.pack_into('<I', fake5, 40, viewflags)
        struct.pack_into('<I', fake5, 168, viewflags)
        struct.pack_into('<I', fake5, 1000 + 72, viewflags)
        views, changed, raised = -1, -1, ''
        try:
            views, changed = prepare.fix_kalloc(FakeMachO5(), fake5, False)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '' and views == 2 and changed == 2
               and struct.unpack_from('<I', fake5, 168)[0] == viewflags,
               'the stride scan must not read a flag word straddling the section end')

        # Skipped-view shape: a word with only KT_CHANGED2 between
        # visited views now refuses lacking both bits (it would
        # panic in kalloc_type_validate_flags if left behind).
        class FakeMachO6:
            symbols = {'_v0': {(0x1000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 128, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake6 = bytearray(2000)
        struct.pack_into('<I', fake6, 40, viewflags)
        half_flags = KT_CHANGED2 | KT_DATA_ONLY
        struct.pack_into('<I', fake6, 104, half_flags)
        struct.pack_into('<I', fake6, 1000 + 72, viewflags)
        views, changed, raised = -1, -1, ''
        try:
            views, changed = prepare.fix_kalloc(FakeMachO6(), fake6, False)
        except SystemExit as exc:
            raised = str(exc)
        expect('lacking both KT_CHANGED|KT_CHANGED2' in raised
               and 'symbol coverage is incomplete' in raised
               and views == -1 and changed == -1
               and struct.unpack_from('<I', fake6, 104)[0] == half_flags,
               'a skipped word with only KT_CHANGED2 must refuse lacking both CHANGED bits')

        # A renamed kalloc section refuses under the image path, so
        # the diagnostic names the file the operator handed over.
        img367 = bytearray(image)
        at367 = bytes(img367).find(b'__kalloc_type')
        img367[at367:at367 + 13] = b'__kalloc_typX'
        path367 = os.path.join(tmp, 'renamed.macho')
        open(path367, 'wb').write(bytes(img367))
        result = run(path367)
        expect(result.returncode != 0 and result.stderr.startswith(
            path367 + ': no __DATA_CONST,__kalloc_type section'),
            'a renamed kalloc section must refuse under the image path', result)

        # Sidecar views/cleared are independent counts: with view 0
        # already clear, views stay 3 while cleared drops to 2. The
        # same run pins the sidecar's indent-2 head, the wrote
        # line's exact byte count, and the POST line's HMAC hex.
        img375 = bytearray(image)
        struct.pack_into('<I', img375, data_off + 40, KT_CHANGED | KT_CHANGED2)
        path375 = os.path.join(tmp, 'preclear.macho')
        out375 = os.path.join(tmp, 'preclear-out.macho')
        open(path375, 'wb').write(bytes(img375))
        result = run(path375, '--output', out375)
        expect(result.returncode == 0, 'the preclear fixture must prepare', result)
        side375 = json.load(open(out375 + '.prepare.json'))
        expect(side375['kalloc_views'] == 3
               and side375['kalloc_data_only_cleared'] == 2,
               'sidecar must report 3 views and 2 cleared', result)
        expect(open(out375 + '.prepare.json').read().startswith(
            '{\n  "kernel_sha256"'),
            'the sidecar must be indent-2 JSON headed by kernel_sha256', result)
        expect(f'({len(image)} bytes, sha256 '
               f'{hashlib.sha256(open(out375, "rb").read()).hexdigest()})' in result.stdout,
               'the wrote line must name the exact byte count and digest', result)
        expect(want.hex() in result.stdout,
               'the POST line must name the computed HMAC, not the stored one',
               result)

        # Round-9 pins: each pin sits on a bound the earlier rounds
        # left one step loose, so weakening exactly that bound
        # changes the outcome by name.
        expect(f'prepare: wrote {out375} (' in result.stdout,
               'the wrote line must name the output path', result)

        symoff9, _nsyms9, _stroff9, _strsize9 = struct.unpack_from(
            '<4I', image, 504)

        # Declared strsize of 1: symbol 0's name offset (1) is already
        # past the table, and the refusal names both numbers.
        img14 = bytearray(image)
        struct.pack_into('<I', img14, 504 + 12, 1)
        expect_refusal(tmp, 'strsize1.macho', img14,
                       '(symbol 0 name offset 1 is past the 1-byte string table)')

        # Round-3 (inverted): a bootstrap name filling its declared
        # strsize exactly (no NUL inside the declared bytes) refuses
        # on the same unterminated terms as the strsize cuts above.
        # The old read-whole fallback guessed that the remainder was
        # the name, which is exactly the silent-binding guess round 3
        # closes; the sealed kernel terminates every name (census).
        img15 = bytearray(image)
        img15[_stroff9 + 31:_stroff9 + 31] = b'XY'
        struct.pack_into('<I', img15, 504 + 12, 31)
        for index15 in range(1, _nsyms9):
            struct.pack_into('<I', img15, symoff9 + index15 * 16, 1)
        expect_refusal(tmp, 'strlim.macho', bytes(img15),
                       'not NUL-terminated')

        # The seal field relocated onto the header at fileoff 0x100:
        # parse containment admits it (inside the segment), so only
        # the acted-on header bound can refuse it.
        secbase9 = bytes(image).find(b'__fips_hmacs')
        expect(secbase9 > 0, 'fixture carries the seal section record', result)
        img17 = bytearray(image)
        struct.pack_into('<I', img17, secbase9 + 48, 0x100)
        expect_refusal(tmp, 'hmacheader.macho', img17,
                       '(__TEXT,__fips_hmacs overlaps the Mach-O header)')

        # A zerofill seal field whose segment file range ends at its
        # fileoff, and one ending one byte short of its last byte:
        # both refuse as acted-on bytes outside the segment file
        # range, named exactly.
        for tag9, filesize9 in (('zfrange.macho', hmac_off),
                                ('zfrange31.macho', hmac_off + 31)):
            imgzf9 = bytearray(image)
            struct.pack_into('<I', imgzf9, secbase9 + 64, 0x1)
            struct.pack_into('<Q', imgzf9, 80, filesize9)
            expect_refusal(tmp, tag9, imgzf9,
                           '(__TEXT,__fips_hmacs lies outside its segment file range)')

        # Renaming __text refuses under the exact no-text name.
        img23 = bytearray(image)
        img23[104:120] = b'__texx' + b'\0' * 10
        expect_refusal(tmp, 'notext9.macho', img23, ': no __TEXT,__text')

        # A symbol kind carrying only bit 0x10 is outside the 0x0e
        # view mask and must not count.
        expect(prepare.view_count(FakeSymbols(
            {'a': {(0x1000, 0x10)}}), 0x1000, 0x100) == 0,
            'view_count must ignore a kind with only bit 0x10 set', result)

        # Straddle guard at a 171-byte section: the scan position at
        # +128 has its flag word at +168, ending one byte past the
        # section (128+40+4 > 171), so it must be skipped unread.
        class FakeMachO9:
            symbols = {'_v0': {(0x1000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 171, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake9 = bytearray(2000)
        struct.pack_into('<I', fake9, 40, viewflags)
        struct.pack_into('<I', fake9, 168, viewflags)
        struct.pack_into('<I', fake9, 1000 + 72, viewflags)
        views, changed, raised = -1, -1, ''
        try:
            views, changed = prepare.fix_kalloc(FakeMachO9(), fake9, False)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '' and views == 2 and changed == 2
               and struct.unpack_from('<I', fake9, 168)[0] == viewflags,
               'the stride scan must skip a flag word straddling a 171-byte section',
               result)

        # Half-open address ranges: a var ending exactly where the
        # type begins (0x4fb0+80 == 0x5000) does not overlap it.
        class FakeMachO31:
            symbols = {'_v0': {(0x5000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x5000, 128, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x4fb0, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fake31 = bytearray(2000)
        struct.pack_into('<I', fake31, 40, viewflags)
        struct.pack_into('<I', fake31, 1000 + 72, viewflags)
        views, changed, raised = -1, -1, ''
        try:
            views, changed = prepare.fix_kalloc(FakeMachO31(), fake31, False)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '' and views == 2 and changed == 2,
               'a var ending exactly at the type start must not overlap by address',
               result)

        # A var starting one byte before the seal field's address
        # end overlaps it by address.
        expect(kov_raised(FakeKov((0x301f, 80, 0x3000)))
               == '__kalloc_var overlaps __fips_hmacs by address',
               'a var starting inside the seal field by address must refuse', result)

        # The seal field overlapping the hashed text by one byte, by
        # file offset and by address: fix_seal's own interval checks
        # refuse both, after the kalloc overlap pass admits them.
        class FakeSeal9:
            def __init__(self, hmac_ext):
                self.path = 'fake9.macho'
                self.symtab = (0, 1, 0, 0)
                self.symbols = {'_source_corecrypto14_bootstrap': {(0x1000, 0x0e)}}
                self._ext = {
                    ('__TEXT', '__fips_hmacs'): hmac_ext,
                    ('__DATA_CONST', '__kalloc_type'): (0x5000, 128, 0x2000),
                    ('__DATA_CONST', '__kalloc_var'): (0x6000, 80, 0x3000),
                }

            def has_symbol(self, name):
                return any(kind & 0x0e == 0x0e
                           for _, kind in self.symbols.get(name, ()))

            def text(self):
                return (0x1000, 0x100, 0x400)

            def section(self, segment, name):
                return self._ext[(segment, name)]

        def seal9_raised(hmac_ext):
            try:
                prepare.fix_seal(FakeSeal9(hmac_ext), bytearray(0x5000), False)
            except SystemExit as exc:
                return str(exc)
            return ''

        expect(seal9_raised((0x9000, 32, 0x3e1))
               == '__fips_hmacs overlaps the hashed text',
               'a seal field overlapping the text by one file byte must refuse', result)
        expect(seal9_raised((0xfe1, 32, 0x600))
               == '__fips_hmacs overlaps the hashed text by address',
               'a seal field overlapping the text by one address byte must refuse',
               result)
        # Round-34: the seal field starting on the last hashed
        # byte, by file offset and by address, refuses too.
        expect(seal9_raised((0x9000, 32, 0x4ff))
               == '__fips_hmacs overlaps the hashed text',
               'a seal field starting on the last hashed file byte must refuse', result)
        expect(seal9_raised((0x10ff, 32, 0x600))
               == '__fips_hmacs overlaps the hashed text by address',
               'a seal field starting on the last hashed address byte must refuse', result)
        # Round-35: an empty text segment overlaps no seal field,
        # even with the field point inside its file range.
        class FakeSeal9Empty(FakeSeal9):
            def text(self):
                return (0x1000, 0, 0x400)

        raised9 = ''
        try:
            prepare.fix_seal(FakeSeal9Empty((0x9000, 32, 0x3f8)),
                             bytearray(0x5000), False)
        except SystemExit as exc:
            raised9 = str(exc)
        expect(raised9 == '',
               'an empty text segment overlaps no seal field', result)
        # Round-36: the address axis of the seal empty-text guard,
        # and a one-symbol symtab without bootstrap sealing nothing.
        seal9_empty = prepare.fix_seal(FakeSeal9Empty((0xff0, 32, 0x600)),
                                       bytearray(0x5000), False)
        expect(seal9_empty['code_bytes'] == 0
               and seal9_empty['hmac_sha256'] ==
               hmac.digest(b'\0', b'', 'sha256').hex(),
               'an empty text address range overlaps no seal field', result)

        # Round-57: a one-byte text still occupies its byte on both
        # axes (size > 1 mutant must not slip the seal field past).
        class FakeSeal9One(FakeSeal9):
            def text(self):
                return (0x1000, 1, 0x400)

        def seal9_one_raised(hmac_ext):
            try:
                prepare.fix_seal(FakeSeal9One(hmac_ext), bytearray(0x5000), False)
            except SystemExit as exc:
                return str(exc)
            return ''

        expect(seal9_one_raised((0x9000, 32, 0x400))
               == '__fips_hmacs overlaps the hashed text',
               'a seal field on the sole hashed file byte must refuse', result)
        expect(seal9_one_raised((0x1000, 32, 0x600))
               == '__fips_hmacs overlaps the hashed text by address',
               'a seal field on the sole hashed address byte must refuse', result)

        class FakeNoBoot1(FakeSeal9):
            def __init__(self):
                super().__init__((0x9000, 32, 0x600))
                self.symbols = {}

        seal1 = 'unset'
        raised1 = ''
        try:
            seal1 = prepare.fix_seal(FakeNoBoot1(), bytearray(0x5000), False)
        except SystemExit as exc:
            raised1 = str(exc)
        expect(raised1 == '' and seal1 is None,
               'a one-symbol symtab without bootstrap seals nothing', result)

        # A 10-byte file fails on the 28-byte header read, named with
        # the exact struct.error text.
        expect_refusal(tmp, 'tiny10.macho', bytes(10),
                       '(unpack_from requires a buffer of at least 28 bytes for '
                       'unpacking 28 bytes at offset 0 (actual buffer size is 10))')

        # An in-place run prints the POST line with the computed HMAC.
        path43 = os.path.join(tmp, 'inplace9.macho')
        open(path43, 'wb').write(image)
        result = run(path43)
        expect(result.returncode == 0
               and f'prepare: POST HMAC matches ({want.hex()})' in result.stdout,
               'an in-place run must print the POST line with the computed HMAC',
               result)

        # A view flag word carrying only KT_DATA_ONLY is not a parsed
        # view: both CHANGED bits are required, named by index.
        img48 = bytearray(image)
        struct.pack_into('<I', img48, data_off + 40, KT_DATA_ONLY)
        expect_refusal(tmp, 'flags8.macho', img48,
                       '__kalloc_type[0]: flags 0x8 are not a parsed kalloc_type_view; '
                       'the portable builtins fallback changed shape')

        # The static_if initializer refuses with the pointer to the
        # dedicated sealing tool.
        img49, _text49 = build(with_static_if=True)
        expect_refusal(tmp, 'staticif.macho', img49,
                       'Use scripts/seal-source-crypto-kernel.py, which models those sites, '
                       'instead of this tool')

        # A declared-empty symbol table cannot prove the seal is
        # unneeded: refuse under the stripped-image name.
        img50 = bytearray(image)
        struct.pack_into('<I', img50, 504 + 4, 0)
        expect_refusal(tmp, 'nsyms0.macho', img50,
                       'no symbol table; cannot tell whether the POST seal is needed '
                       '(stripped image?)')

        # Round-10 pins: bounds one step loose in the audits, each
        # pinned at its exact edge by name.
        imgK13, _t = build(kind=13)
        expect_refusal(tmp, 'kind13.macho', imgK13,
                       ': not a 64-bit MH_EXECUTE Mach-O')

        expect_refusal(tmp, 'cmd39.macho', image[:39],
                       '(load command at 32 runs past the file)')

        imgE2 = bytearray(image)
        struct.pack_into('<Q', imgE2, secbase9 + 32, (TEXT_VA - 0x400) + 0x2500)
        struct.pack_into('<I', imgE2, secbase9 + 48, 0x2500)
        struct.pack_into('<I', imgE2, secbase9 + 64, 2)
        expect_refusal(tmp, 'exempt2.macho', imgE2,
                       '(section __TEXT,__fips_hmacs lies outside its segment)')

        sf1, _t = build(strtab_first=True)
        expect_refusal(tmp, 'symoffeof.macho', sf1[:-1],
                       '(symbol table runs past the file)')
        expect_refusal(tmp, 'stroff.macho', image[:-1],
                       '(symbol table runs past the file)')

        thumb = object.__new__(prepare.MachO)
        thumb.path = 'thumb.macho'
        thumb.data = bytes(100)
        thumb.cmds_end = 0
        thumb.sections = {('__TEXT', '__fips_hmacs'):
                          (0x1000 + 50, 10, 91, 0, 0x1000, 41, 1000)}
        raised = ''
        try:
            thumb.section('__TEXT', '__fips_hmacs')
        except SystemExit as exc:
            raised = str(exc)
        expect('(__TEXT,__fips_hmacs runs past the file)' in raised,
               'a section ending one byte past the file must refuse by name', result)

        thumb2 = object.__new__(prepare.MachO)
        thumb2.path = 'thumb2.macho'
        thumb2.data = bytes(600)
        thumb2.cmds_end = 520
        thumb2.sections = {('__TEXT', '__fips_hmacs'):
                           (0x1000 + 519, 32, 519, 0, 0x1000, 0, 10000)}
        raised = ''
        try:
            thumb2.section('__TEXT', '__fips_hmacs')
        except SystemExit as exc:
            raised = str(exc)
        expect('(__TEXT,__fips_hmacs overlaps the Mach-O header)' in raised,
               'a section starting one byte before cmds_end must refuse as header overlap',
               result)

        # Round-58: a one-byte acted-on section overlapping the
        # header still refuses (the size guard is size == 0).
        thumb1 = object.__new__(prepare.MachO)
        thumb1.path = 'thumb1.macho'
        thumb1.data = bytes(600)
        thumb1.cmds_end = 520
        thumb1.sections = {('__TEXT', '__fips_hmacs'):
                           (0x1000 + 519, 1, 519, 0, 0x1000, 0, 10000)}
        raised = ''
        try:
            thumb1.section('__TEXT', '__fips_hmacs')
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == 'thumb1.macho: truncated or malformed Mach-O '
               '(__TEXT,__fips_hmacs overlaps the Mach-O header)',
               'a one-byte acted-on section overlapping the header must refuse',
               result)

        imgCG = bytearray(image)
        struct.pack_into('<I', imgCG, secbase9 + 48, 0x23f0)
        struct.pack_into('<Q', imgCG, 80, 0x3000)
        expect_refusal(tmp, 'congr.macho', imgCG,
                       '(__TEXT,__fips_hmacs is incongruent with its segment: '
                       'addr/file offsets disagree)')

        class FakeRanges10:
            symbols = {'_v0': {(0x5000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x5000, 128, 0x900),
                ('__DATA_CONST', '__kalloc_var'): (0x6000, 80, 0x97f),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fakeR10 = bytearray(0xA00)
        struct.pack_into('<I', fakeR10, 0x900 + 40, viewflags)
        struct.pack_into('<I', fakeR10, 0x97f + 72, viewflags)
        raised = ''
        try:
            prepare.fix_kalloc(FakeRanges10(), fakeR10, True)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '__kalloc_var overlaps __kalloc_type',
               'a var starting one byte inside the type file range must overlap-refuse',
               result)

        class FakeSize10:
            symbols = {'_a': {(0x1000, 2)}, '_b': {(0x1040, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 129, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        raised = ''
        try:
            prepare.fix_kalloc(FakeSize10(), bytearray(2000), True)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '__kalloc_type: 0x81 bytes is not a whole number of '
               '64-byte views',
               'a 129-byte section must refuse as not a whole number of views', result)

        class FakeSkip10:
            symbols = {'_v0': {(0x1000, 2)}}
            extents = {
                ('__DATA_CONST', '__kalloc_type'): (0x1000, 128, 0),
                ('__DATA_CONST', '__kalloc_var'): (0x2000, 80, 1000),
            }

            def section(self, segment, name):
                return self.extents[(segment, name)]

        fakeS10 = bytearray(2000)
        struct.pack_into('<I', fakeS10, 40, viewflags)
        struct.pack_into('<I', fakeS10, 104, KT_CHANGED | KT_CHANGED2)
        struct.pack_into('<I', fakeS10, 1000 + 72, viewflags)
        raised = ''
        views, changed = -1, -1
        try:
            views, changed = prepare.fix_kalloc(FakeSkip10(), fakeS10, False)
        except SystemExit as exc:
            raised = str(exc)
        expect(raised == '' and views == 2 and changed == 2
               and struct.unpack_from('<I', fakeS10, 104)[0]
               == KT_CHANGED | KT_CHANGED2,
               'an already-prepared both-CHANGED word at a skipped view must accept', result)

        cw_data = bytearray(2000)
        struct.pack_into('<I', cw_data, 40, viewflags)
        struct.pack_into('<I', cw_data, 120, viewflags)
        struct.pack_into('<I', cw_data, 1000 + 72, viewflags)
        cw_before = bytes(cw_data)
        views, changed = prepare.fix_kalloc(FakeMachO(), cw_data, True)
        expect(views == 3 and changed == 3 and bytes(cw_data) == cw_before,
               'a --check kalloc pass must count without writing a byte', result)

        seal_data = bytearray(0x5000)
        seal_dict = prepare.fix_seal(FakeSeal9((0x9000, 32, 0x600)), seal_data, True)
        expect(seal_dict['matched'] is False and bytes(seal_data) == bytes(0x5000),
               'a --check seal pass must verify without writing a byte', result)

        imgP1 = bytearray(image)
        struct.pack_into('<Q', imgP1, 136, (TEXT_VA - 0x400) - 0x1000)
        struct.pack_into('<Q', imgP1, 144, 1)
        expect_refusal(tmp, 'size1.macho', imgP1,
                       '(section __TEXT,__text lies outside its segment)')

        pathSW = os.path.join(tmp, 'sidewarn.macho')
        open(pathSW, 'wb').write(image)
        os.mkdir(pathSW + '.prepare.json')
        result = run(pathSW)
        expect(result.returncode == 0
               and result.stderr.endswith('; kernel image written\n')
               and 'POST HMAC matches' in result.stdout,
               'a blocked sidecar must warn with the image-written suffix and pass',
               result)

        result = run('--help')
        expect(result.returncode == 0
               and 'marks every view KT_DATA_ONLY with an empty\n'
                   '   kt_signature' in result.stdout,
               '--help must keep the raw docstring line break (no formatter wrap)',
               result)
        expect(result.returncode == 0
               and 'write here instead of in place' in result.stdout,
               '--help must keep the --output help text', result)
        # Round-31: the --check help text survives too (argparse may
        # wrap it, so compare whitespace-normalized).
        expect(result.returncode == 0
               and 'report and verify, do not write' in ' '.join(result.stdout.split()),
               '--help must keep the --check help text', result)

        imgO10, _t = build(with_static_if=True)
        imgO10 = bytearray(imgO10)
        struct.pack_into('<I', imgO10, data_off + 40, KT_DATA_ONLY)
        pathO10 = os.path.join(tmp, 'order10.macho')
        open(pathO10, 'wb').write(bytes(imgO10))
        result = run(pathO10)
        expect(result.returncode != 0
               and '__kalloc_type[0]: flags 0x8 are not a parsed kalloc_type_view'
               in result.stderr
               and 'static_if' not in result.stderr,
               'the kalloc flags refusal must precede the static_if refusal', result)

        # The flags refusal names the offending view index: view 0
        # parsed, view 1 flags-only-DATA_ONLY must refuse as [1].
        imgV1, _t = build()
        imgV1 = bytearray(imgV1)
        struct.pack_into('<I', imgV1, data_off + 64 + 40, KT_DATA_ONLY)
        expect_refusal(tmp, 'view1.macho', imgV1,
                       '__kalloc_type[1]: flags 0x8 are not a parsed kalloc_type_view')

    print('prepare-test: pass: 3 views, seal, idempotence, --output, sidecar and refusal fixtures')
    return 0


if __name__ == '__main__':
    sys.exit(main())
