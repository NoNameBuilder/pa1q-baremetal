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


def build(with_static_if=False, kind=2):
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
        symbols.append((2, '_view_%d' % index, DATA_VA + index * 64))
    for index in range(KALLOC_VAR):
        symbols.append((2, '_var_%d' % index, DATA_VA + 0x80 + index * 80))
    if with_static_if:
        symbols.append((1, '_static_if_tests_setup', TEXT_VA + 4))

    text_cmds = [
        segment('__TEXT', TEXT_VA, 0x4000, 0, data_off, [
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
    header = struct.pack('<7I', 0xfeedfacf, 0x0100000c, 0, kind, 3, len(cmds), 0x200001)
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

        collection, _ = build(kind=12)
        collection_path = os.path.join(tmp, 'collection')
        open(collection_path, 'wb').write(collection)
        result = run(collection_path)
        expect(result.returncode != 0 and 'kernel collection' in result.stderr,
               'prepare must refuse a kernel collection', result)

        member, _ = build()
        member = bytearray(member)
        struct.pack_into('<I', member, 24, 0x200001 | 0x80000000)
        member_path = os.path.join(tmp, 'member.macho')
        open(member_path, 'wb').write(member)
        result = run(member_path)
        expect(result.returncode != 0 and 'kernelcache member' in result.stderr,
               'prepare must refuse a kernelcache member', result)

        # A view whose flags were not parsed (the fallback changed shape).
        broken = bytearray(image)
        struct.pack_into('<I', broken, 0x400 + TEXT_SIZE + 32 + 40, KT_DATA_ONLY)
        broken_path = os.path.join(tmp, 'broken.macho')
        open(broken_path, 'wb').write(broken)
        result = run(broken_path)
        expect(result.returncode != 0 and 'not a parsed kalloc_type_view' in result.stderr,
               'prepare must refuse an unparsed view', result)

        # A truncated image: the symtab walk runs past the buffer and the
        # struct.error is reported as a malformed Mach-O, not a traceback.
        truncated_path = os.path.join(tmp, 'truncated.macho')
        open(truncated_path, 'wb').write(image[:0x1000])
        result = run(truncated_path)
        expect(result.returncode != 0 and 'truncated or malformed' in result.stderr,
               'prepare must refuse a truncated image', result)

        # A zero-length load command never advances the parser walk.
        zerolen = bytearray(image)
        struct.pack_into('<I', zerolen, 36, 0)
        zerolen_path = os.path.join(tmp, 'zerolen.macho')
        open(zerolen_path, 'wb').write(zerolen)
        result = run(zerolen_path)
        expect(result.returncode != 0 and 'truncated or malformed' in result.stderr
               and 'Traceback' not in result.stderr,
               'prepare must refuse a zero-length load command cleanly', result)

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

    print('prepare-test: pass: 3 views, seal, idempotence, --output and eight refusals')
    return 0


if __name__ == '__main__':
    sys.exit(main())
