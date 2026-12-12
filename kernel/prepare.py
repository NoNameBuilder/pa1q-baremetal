#!/usr/bin/env python3
"""Make a linked pa1q kernel image bootable: two image-level fixes.

    kernel/prepare.py KERNEL [--output PATH] [--check]

The pa1q build is native-only (--skip-prelink), so two things that a prelinked
kernelcache gets from Apple's own build are missing or wrong in the artifact.
Both are fixed here, on the linked Mach-O, without touching a source tree:

1. kalloc type views.  The portable builtins fallback
   (patches/xnu/zzzzzzzzz-portable-kalloc-type-builtins.patch) cannot read the
   type signatures, so it marks every view KT_DATA_ONLY with an empty
   kt_signature.  kalloc_type_view_copy() then sends all of them to the data
   heap, kt_count ends at 0, and kalloc_init() hits
   "kalloc.c:1318 Assertion failed: c_idx == p_idx".  Clearing KT_DATA_ONLY
   keeps the views on the normal type heap: one zone per size class instead of
   one per type (type isolation is lost because the signatures are, too), but
   every allocation is still the right size and in a type zone.  That is the
   closest behaviour to a kernel without typed-allocation metadata, and it is
   what the QEMU harness boots.

2. The source corecrypto POST seal.  With CONFIG_XNU_CRYPTO_BOOTSTRAP=source
   the kernel runs the real FIPS POST at EARLY_BOOT, and fipspost_post_integrity
   compares an HMAC-SHA256 of __TEXT,__text (one-byte zero key) with the
   32-byte field in __TEXT,__fips_hmacs.  scripts/seal-source-crypto-kernel.py
   fills that field for the build tree's mach.*.unstripped, but the emitted
   kernel.macho is copied from mach.*.unstripped.noctf, which is made before
   the seal runs, so the artifact still carries the random placeholder and
   panics "FIPS Kernel POST Failed (-74)".  This recomputes the field over the
   final text, exactly as the runtime does.

Order does not matter (the flag bytes are in __DATA_CONST, the seal covers
__TEXT), but both must happen after the last change to the image.  Run this on
the artifact that pa1qgo is given, and rerun it after every rebuild.

--check reports what would change and verifies an existing seal without
writing anything.
"""
import argparse
import hashlib
import hmac
import json
import struct
import sys

KT_DATA_ONLY = 0x0008
KT_CHANGED = 0x0020
KT_CHANGED2 = 0x0040

# struct kalloc_type_view / struct kalloc_type_var_view: the flag word sits at
# these offsets, and these are the sizes the compiler emits them at.
KALLOC_SECTIONS = (
    ('__DATA_CONST', '__kalloc_type', 64, 40),
    ('__DATA_CONST', '__kalloc_var', 80, 72),
)

MH_MAGIC_64 = 0xFEEDFACF
MH_EXECUTE = 2
MH_DYLIB_IN_CACHE = 0x80000000
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2


class MachO:
    def __init__(self, data, path):
        self.data = data
        self.path = path
        magic, _, _, kind, ncmds, sizeofcmds, flags = struct.unpack_from('<7I', data, 0)
        if magic != MH_MAGIC_64:
            raise SystemExit(f'{path}: not a 64-bit Mach-O')
        if kind == 12:
            raise SystemExit(f'{path}: a kernel collection, not a bare MH_EXECUTE; '
                             'seal it with scripts/seal-source-crypto-kernel.py')
        if kind != MH_EXECUTE:
            raise SystemExit(f'{path}: not a 64-bit MH_EXECUTE Mach-O')
        if flags & MH_DYLIB_IN_CACHE:
            raise SystemExit(f'{path}: a kernelcache member, not a bare MH_EXECUTE; '
                             'seal it with scripts/seal-source-crypto-kernel.py')
        self.ncmds = ncmds
        self.sections = {}       # (segment, section) -> (addr, size, file offset,
                                 #                    section type, segment vmaddr,
                                 #                    segment file offset)
        self.symtab = None
        self.symbols = {}
        offset = 32
        cmds_end = 32 + sizeofcmds
        self.cmds_end = cmds_end
        for _ in range(ncmds):
            if offset + 8 > len(data):
                raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                 f'(load command at {offset} runs past the file)')
            cmd, length = struct.unpack_from('<II', data, offset)
            # A zero (or undersized) length never advances the walk: with a
            # large claimed ncmds the parser would spin on one command.
            if length < 8 or offset + length > len(data) or offset + length > cmds_end:
                raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                 f'(load command at {offset} has length {length}, '
                                 f'past sizeofcmds {sizeofcmds})')
            if cmd == LC_SEGMENT_64:
                if length < 72:
                    raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                     f'(LC_SEGMENT_64 at {offset} is shorter than its header)')
                segment = cstr(data, offset + 8, 16)
                seg_vmaddr, seg_vmsize, seg_fileoff, seg_filesize = struct.unpack_from(
                    '<4Q', data, offset + 24)
                nsects = struct.unpack_from('<I', data, offset + 64)[0]
                if 72 + nsects * 80 > length:
                    raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                     f'(LC_SEGMENT_64 at {offset} claims {nsects} sections '
                                     f'in {length} bytes)')
                for index in range(nsects):
                    base = offset + 72 + index * 80
                    name = cstr(data, base, 16)
                    addr, size, fileoff = struct.unpack_from('<QQI', data, base + 32)
                    # A section outside its segment's ranges names bytes the
                    # loader never maps at its addr: acting on its fileoff
                    # (the seal field, a view flag word) would edit file
                    # bytes the running kernel does not see there. Refuse
                    # at claim time. Zerofill sections occupy no file bytes.
                    if size:
                        sectflags = struct.unpack_from('<I', data, base + 64)[0]
                        if (addr < seg_vmaddr or addr + size > seg_vmaddr + seg_vmsize or
                                (sectflags & 0xff) not in (0x1, 0xc, 0x12) and
                                (fileoff < seg_fileoff or
                                 fileoff + size > seg_fileoff + seg_filesize)):
                            raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                             f'(section {segment},{name} lies outside its segment)')
                    secttype = struct.unpack_from('<I', data, base + 64)[0] & 0xff
                    # A repeated (segment, name) key would silently keep the
                    # last section's extent; text() etc. must not guess.
                    if (segment, name) in self.sections:
                        raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                         f'(duplicate section {segment},{name})')
                    self.sections[(segment, name)] = (addr, size, fileoff, secttype,
                                                     seg_vmaddr, seg_fileoff, seg_filesize)
            elif cmd == LC_SYMTAB:
                if length < 24:
                    raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                     f'(LC_SYMTAB at {offset} is shorter than its fields)')
                if self.symtab is not None:
                    raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                     f'(duplicate LC_SYMTAB)')
                self.symtab = struct.unpack_from('<4I', data, offset + 8)
            offset += length
        if offset != cmds_end:
            raise SystemExit(f'{path}: truncated or malformed Mach-O '
                             f'(load commands end at {offset}, sizeofcmds says {cmds_end})')
        if self.symtab:
            symoff, nsyms, stroff, strsize = self.symtab
            if symoff + nsyms * 16 > len(data) or stroff + strsize > len(data):
                raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                 f'(symbol table runs past the file)')
            for index in range(nsyms):
                strx, kind, _, _, value = struct.unpack_from('<IBBHQ', data, symoff + index * 16)
                if strx >= strsize:
                    raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                     f'(symbol {index} name offset {strx} is past the '
                                     f'{strsize}-byte string table)')
                # A name with no NUL inside the declared string table is
                # malformed, not truncated-and-guessed: reading to the
                # bound would invent a name the linker never emitted (and
                # a cut bootstrap name would silently take the
                # no-bootstrap path, leaving the placeholder seal).
                name_end = data.find(b'\0', stroff + strx, stroff + strsize)
                if name_end < 0:
                    raise SystemExit(f'{path}: truncated or malformed Mach-O '
                                     f'(symbol {index} name is not NUL-terminated '
                                     f'inside the string table)')
                name = data[stroff + strx:name_end].decode('latin1')
                self.symbols.setdefault(name, set()).add((value, kind))

    def _check_acted(self, segment, name, addr, size, fileoff, seg_vmaddr, seg_fileoff,
                     seg_filesize):
        # A crafted fileoff past EOF would slice short in fix_seal and, worse,
        # bytearray slice assignment there would extend the file instead of
        # overwriting. Name it malformed here, where offsets are claimed.
        if fileoff + size > len(self.data):
            raise SystemExit(f'{self.path}: truncated or malformed Mach-O '
                             f'({segment},{name} runs past the file)')
        if not size:
            return
        # The header and load commands are acted-on bytes only in the sense
        # that overwriting them destroys the image being edited.
        if fileoff < self.cmds_end:
            raise SystemExit(f'{self.path}: truncated or malformed Mach-O '
                             f'({segment},{name} overlaps the Mach-O header)')
        # The loaders map segments: file byte X is seen at
        # seg_vmaddr + (X - seg_fileoff). A section whose addr and fileoff
        # disagree about that offset names different bytes at its VA than
        # the ones this tool hashes or edits -- refuse all acted-on types,
        # zerofill included (a zerofill field's digest would land at the
        # wrong VA).
        if addr - seg_vmaddr != fileoff - seg_fileoff:
            raise SystemExit(f'{self.path}: truncated or malformed Mach-O '
                             f'({segment},{name} is incongruent with its segment: '
                             f'addr/file offsets disagree)')
        # Congruence alone is not enough: a zerofill-typed section in the
        # segment's zero-fill tail (addr offset >= seg_filesize) is
        # congruent and inside the file, but the loader maps zeros there,
        # not the following file bytes this tool would hash or edit.
        # Acted-on bytes must be segment file bytes, whatever their type.
        if fileoff < seg_fileoff or fileoff + size > seg_fileoff + seg_filesize:
            raise SystemExit(f'{self.path}: truncated or malformed Mach-O '
                             f'({segment},{name} lies outside its segment file range)')

    def section(self, segment, name):
        try:
            addr, size, fileoff, _, seg_vmaddr, seg_fileoff, seg_filesize = self.sections[(segment, name)]
        except KeyError:
            raise SystemExit(f'{self.path}: no {segment},{name} section')
        self._check_acted(segment, name, addr, size, fileoff, seg_vmaddr, seg_fileoff,
                          seg_filesize)
        return addr, size, fileoff

    def has_symbol(self, name):
        return any(kind & 0x0e == 0x0e for _, kind in self.symbols.get(name, ()))

    def text(self):
        """The first __text in __TEXT or __TEXT_EXEC, as fipspost_get_hmac picks it."""
        for (segment, name), (addr, size, fileoff, _, seg_vmaddr, seg_fileoff, seg_filesize) in self.sections.items():
            if name == '__text' and segment in ('__TEXT', '__TEXT_EXEC'):
                self._check_acted(segment, name, addr, size, fileoff, seg_vmaddr, seg_fileoff,
                                  seg_filesize)
                return addr, size, fileoff
        raise SystemExit(f'{self.path}: no __TEXT,__text')


def cstr(data, offset, limit):
    end = data.find(b'\0', offset, offset + limit)
    if end < 0:
        end = offset + limit
    return data[offset:end].decode('latin1')


def view_count(macho, addr, size):
    # Distinct addresses, not symbol entries: aliases naming one view twice
    # would inflate the count and halve the inferred stride onto mid-view
    # offsets. (The real kernel carries ~2 symbols per view at distinct
    # addresses, which the >= base-stride guard already absorbs.)
    values = {value for vals in macho.symbols.values() for value, kind in vals
              if kind & 0x0e and addr <= value < addr + size}
    return len(values)


def fix_kalloc(macho, data, check):
    """Clear KT_DATA_ONLY in every parsed view. Returns (views, changed)."""
    total = changed = 0
    ranges = []
    for segment, name, stride, flag_off in KALLOC_SECTIONS:
        addr, size, fileoff = macho.section(segment, name)
        for other_name, other_lo, other_hi, other_vlo, other_vhi in ranges:
            if size and fileoff < other_hi and other_lo < fileoff + size:
                raise SystemExit(f'{name} overlaps {other_name}')
            if size and addr < other_vhi and other_vlo < addr + size:
                raise SystemExit(f'{name} overlaps {other_name} by address')
        if size:
            ranges.append((name, fileoff, fileoff + size, addr, addr + size))
        # The view count comes from the symbols the compiler emitted next to
        # the views, so a struct change is noticed instead of mis-strided.
        count = view_count(macho, addr, size)
        base_stride = stride
        if count and size % count == 0 and size // count >= stride:
            stride = size // count
        if size % stride:
            raise SystemExit(f'{name}: {size:#x} bytes is not a whole number of {stride}-byte views')
        views = size // stride
        # Symbols on only every other view double the inferred stride,
        # and the per-view flag check below still passes at the even
        # views it visits -- the odd ones keep KT_DATA_ONLY unseen.
        # A view-shaped flag word between visited views means the
        # inference landed on every other real view; refuse instead.
        # (No stride guard needed: at the base stride every scanned pos
        # is a visited view and the scan continues past all of them.)
        # A skipped word with exactly one CHANGED bit is a corrupted
        # view flag word: kalloc_type_validate_flags panics unless
        # both are set (kalloc.c:736-739), so accepting it would exit
        # 0 leaving a panicking view. A both-clear word carries no
        # view-shaped evidence -- it is the interior word of a visited
        # larger-stride view, which the kernel never reads as flags --
        # so it stays accepted, as before. A skipped word still
        # carrying KT_DATA_ONLY, with both CHANGED bits or neither,
        # is a missed view this run would leave on the data heap (or
        # panicking): refuse it too. Only a both-bits word already
        # cleared of KT_DATA_ONLY is the already-prepared shape:
        # nothing to clear, so accepting it keeps a rerun idempotent.
        for pos in range(base_stride, size, base_stride):
            if pos % stride == 0 or pos + flag_off + 4 > size:
                continue
            flags = struct.unpack_from('<I', data, fileoff + pos + flag_off)[0]
            if flags & (KT_CHANGED | KT_CHANGED2) in (KT_CHANGED, KT_CHANGED2):
                raise SystemExit(f'{name}: stride {stride:#x} from {count} symbols skips '
                                 f'a view at +{pos:#x} with flags {flags:#x} lacking both '
                                 'KT_CHANGED|KT_CHANGED2; symbol coverage is incomplete')
            if flags & KT_DATA_ONLY:
                raise SystemExit(f'{name}: stride {stride:#x} from {count} symbols skips '
                                 f'a view at +{pos:#x}; symbol coverage is incomplete')
        for index in range(views):
            off = fileoff + index * stride + flag_off
            flags = struct.unpack_from('<I', data, off)[0]
            if flags & (KT_CHANGED | KT_CHANGED2) != (KT_CHANGED | KT_CHANGED2):
                raise SystemExit(f'{name}[{index}]: flags {flags:#x} are not a parsed kalloc_type_view; '
                                 'the portable builtins fallback changed shape')
            if flags & KT_DATA_ONLY:
                if not check:
                    struct.pack_into('<I', data, off, flags & ~KT_DATA_ONLY)
                changed += 1
        total += views
    return total, changed


def check_kalloc_overlaps(macho):
    """Refuse kalloc sections aliasing the hashed text or the seal field.

    Runs in fix_seal on both paths: fix_kalloc has already cleared flag
    words by the time fix_seal is called, so a no-bootstrap kernel whose
    __kalloc_type file interval aliases __text must refuse here rather
    than exit 0 with the text bytes edited.
    """
    addr, size, fileoff = macho.text()
    hmac_addr, hmac_size, hmac_off = macho.section('__TEXT', '__fips_hmacs')
    # The overlap intervals below hardcode the 32-byte field extent, so a
    # field of any other size must refuse here, on the no-bootstrap path
    # too, not only where the seal is written.
    if hmac_size != 32:
        raise SystemExit(f'__fips_hmacs is {hmac_size} bytes, expected 32')
    for seg_name, sect_name, _, _ in KALLOC_SECTIONS:
        k_addr, k_size, k_off = macho.section(seg_name, sect_name)
        if size and k_size and k_off < fileoff + size and fileoff < k_off + k_size:
            raise SystemExit(f'{sect_name} overlaps the hashed text')
        if k_size and k_off < hmac_off + 32 and hmac_off < k_off + k_size:
            raise SystemExit(f'{sect_name} overlaps __fips_hmacs')
        if size and k_size and k_addr < addr + size and addr < k_addr + k_size:
            raise SystemExit(f'{sect_name} overlaps the hashed text by address')
        if k_size and k_addr < hmac_addr + 32 and hmac_addr < k_addr + k_size:
            raise SystemExit(f'{sect_name} overlaps __fips_hmacs by address')
    return addr, size, fileoff, hmac_addr, hmac_size, hmac_off

def fix_seal(macho, data, check):
    """Fill __TEXT,__fips_hmacs with HMAC-SHA256(key=00, __TEXT,__text)."""
    if not macho.has_symbol('_source_corecrypto14_bootstrap'):
        # A present-but-empty/absent symtab cannot distinguish "not a source
        # corecrypto kernel" from "stripped": guessing leaves the placeholder
        # HMAC in place on an image that needed the seal. A populated symtab
        # without the symbol is a kernel that genuinely has no bootstrap.
        if not macho.symtab or macho.symtab[1] == 0:
            raise SystemExit(f'{macho.path}: no symbol table; cannot tell whether the POST '
                             'seal is needed (stripped image?)')
        check_kalloc_overlaps(macho)
        return None
    if macho.has_symbol('_static_if_tests_setup'):
        raise SystemExit(f'{macho.path}: the static_if test initializer is present; its boot-time '
                         'text patches change the sealed bytes. Use scripts/seal-source-crypto-kernel.py, '
                         'which models those sites, instead of this tool')
    addr, size, fileoff, hmac_addr, hmac_size, hmac_off = check_kalloc_overlaps(macho)
    if hmac_size != 32:
        raise SystemExit(f'__fips_hmacs is {hmac_size} bytes, expected 32')
    # Interval overlap, not just the field start: a field beginning 16 bytes
    # before the text still overwrites the first 16 hashed bytes with digest
    # computed over the pre-write text.
    if size and hmac_off < fileoff + size and fileoff < hmac_off + 32:
        raise SystemExit('__fips_hmacs overlaps the hashed text')
    if size and hmac_addr < addr + size and addr < hmac_addr + 32:
        raise SystemExit('__fips_hmacs overlaps the hashed text by address')
    digest = hmac.digest(b'\0', data[fileoff:fileoff + size], 'sha256')
    stored = bytes(data[hmac_off:hmac_off + 32])
    if not check:
        data[hmac_off:hmac_off + 32] = digest
    return {
        'code_file_offset': hex(fileoff),
        'code_bytes': size,
        'hmac_file_offset': hex(hmac_off),
        'hmac_sha256': digest.hex(),
        'stored_sha256': stored.hex(),
        # A writing run leaves the digest in place, so it matches after.
        'matched': stored == digest or not check,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kernel')
    parser.add_argument('--output', help='write here instead of in place')
    parser.add_argument('--check', action='store_true',
                        help='report and verify, do not write')
    args = parser.parse_args()

    try:
        with open(args.kernel, 'rb') as stream:
            raw = bytearray(stream.read())
    except OSError as exc:
        raise SystemExit(f'{args.kernel}: cannot read kernel image ({exc})')
    try:
        macho = MachO(raw, args.kernel)
        views, changed = fix_kalloc(macho, raw, args.check)
        seal = fix_seal(macho, raw, args.check)
    except struct.error as exc:
        raise SystemExit(f'{args.kernel}: truncated or malformed Mach-O ({exc})')

    report = {
        'kernel_sha256': hashlib.sha256(raw).hexdigest(),
        'kalloc_views': views,
        'kalloc_data_only_cleared': changed,
        'fips_seal': seal,
    }
    if not args.check:
        path = args.output or args.kernel
        try:
            with open(path, 'wb') as stream:
                stream.write(raw)
        except OSError as exc:
            raise SystemExit(f'{path}: cannot write kernel image ({exc})')
        try:
            with open(path + '.prepare.json', 'w') as stream:
                json.dump(report, stream, indent=2)
                if stream.write('\n') != 1:
                    raise OSError('short write')
        except OSError as exc:
            # The kernel image is already written and correct; no caller
            # reads the sidecar, so a report failure warns instead of
            # failing a good image under callers' set -e.
            print(f'prepare: cannot write report {path}.prepare.json ({exc}); '
                  'kernel image written', file=sys.stderr)
        if path != args.kernel:
            print(f'prepare: wrote {path} ({len(raw)} bytes, sha256 {report["kernel_sha256"]})')
    print(f'prepare: {views} kalloc views, {changed} still KT_DATA_ONLY')
    if seal is None:
        print('prepare: no source corecrypto bootstrap; POST seal not needed')
    else:
        print(f'prepare: POST HMAC {"matches" if seal["matched"] else "did not match"} '
              f'({seal["hmac_sha256"]})')
    if args.check and (changed or (seal is not None and not seal['matched'])):
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
