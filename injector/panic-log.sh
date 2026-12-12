#!/bin/sh
# Print the panic text out of a dump of the embedded panic region.
#
#   ./panic-log.sh PANIC.bin
#
# The region starts with XNU's packed `struct embedded_panic_header`
# (osfmk/kern/debug.h), so the log is not necessarily at a fixed offset: the
# header says where it starts and how long it is, and strings(1) on the whole
# dump cannot tell "no panic was recorded" from "the log is somewhere else".
# This reads the fields and prints the log.
#
# Exit status: 0 a valid panic log was printed (a crc warning may precede
# it), 1 the dump holds no valid panic text (bad magic, an empty or
# unfitting log, NUL bytes in the log, or text that does not look like a
# panic), 2 usage, a missing or unreadable dump, a dump shorter than the
# header, or a header read failure.
set -eu

# sizeof(struct embedded_panic_header) as this tree compiles it: packed, with a
# 64-bit flags word, so the log offset is at 20 rather than 16.
header=169

usage() {
    echo "usage: $0 PANIC.bin" >&2
    exit 2
}

[ $# -eq 1 ] || usage
file=$1
[ -f "$file" ] || { echo "panic-log: no such file: $file" >&2; exit 2; }
[ -r "$file" ] || { echo "panic-log: cannot read $file" >&2; exit 2; }
size=$(wc -c <"$file" | tr -d ' ')
case "$size" in
''|*[!0-9]*) echo "panic-log: cannot read $file" >&2; exit 2 ;;
esac
[ "$size" -ge "$header" ] ||
    { echo "panic-log: $file is $size bytes, shorter than the header" >&2; exit 2; }

# od reads the host's little-endian order, which is the guest's.
u32() {
    od -An -tu4 -j "$1" -N4 "$file" | tr -d ' '
}

# od failing here leaves an empty field and printf would render '' as
# 00000000, misreporting a read failure as a wrong magic: validate the raw
# read first, same as the header fields below.
magic_raw=$(u32 0)
case "$magic_raw" in
''|*[!0-9]*) echo "panic-log: cannot read header fields of $file" >&2; exit 2 ;;
esac
magic=$(printf '%08x' "$magic_raw")
# 43474244 is "DBGC": Linux pstore init overwrites the first 12 bytes of the
# ramoops pmsg zone with its persistent_ram_buffer header (sig/start/size)
# when it zaps the zone on reboot, which replaces this magic and the version
# field. The fields below that (from flags at 12 on) survive, and the
# offset/length fit and panic-text checks below still gate the output, so a
# zapped header is recoverable rather than a lost log.
if [ "$magic" != "46554e4b" ] && [ "$magic" != "43474244" ]; then
    echo "panic-log: no embedded panic (magic 0x$magic, want 0x46554e4b FUNK or 0x43474244 DBGC)" >&2
    exit 1
fi

# eph_crc at offset 4 sits inside the 12 bytes the pstore zap overwrites,
# so only a FUNK header reads it; a DBGC header's offset 4 is the zap's
# start field, not a crc, and is skipped entirely.
eph_crc=0
if [ "$magic" = "46554e4b" ]; then
    eph_crc=$(u32 4)
fi

version=$(u32 8)
flags=$(u32 12)          # the low half of the 64-bit flags word
log_offset=$(u32 20)
log_len=$(u32 24)
shot_offset=$(u32 28)
shot_len=$(u32 32)
other_offset=$(u32 36)
other_len=$(u32 40)

# od failing mid-read leaves empty fields (tr masks its status): refuse by
# name instead of letting the tests below misfire on empty numbers.
for _field in "$eph_crc" "$version" "$flags" "$log_offset" "$log_len" \
              "$shot_offset" "$shot_len" "$other_offset" "$other_len"; do
    case "$_field" in
    ''|*[!0-9]*) echo "panic-log: cannot read header fields of $file" >&2; exit 2 ;;
    esac
done

if [ "$log_len" -eq 0 ]; then
    echo "panic-log: the header has no panic text" >&2
    exit 1
fi
# The log lives below the header, inside the dump, and the text has to look
# like a panic: a valid magic with a bogus offset used to print header bytes as
# if they were the panic.
if [ "$log_offset" -lt "$header" ] ||
   [ $((log_offset + log_len)) -gt "$size" ]; then
    echo "panic-log: the log $log_offset+$log_len does not fit the dump" >&2
    exit 1
fi

# Genuine XNU panic text is ASCII: refuse a slice holding NUL bytes before
# the text gate, by comparing the slice's NUL-stripped byte count to the
# header length. The bare dd probe first keeps a failing dd the silent rc1
# exit under set -e that it was (a pipeline alone would mask the failure
# and misread an empty count as an all-NUL slice).
dd if="$file" bs=1 skip="$log_offset" count="$log_len" >/dev/null 2>/dev/null
stripped_len=$(dd if="$file" bs=1 skip="$log_offset" count="$log_len" 2>/dev/null |
    tr -d '\000' | wc -c | tr -d ' ')
if [ "$stripped_len" != "$log_len" ]; then
    echo "panic-log: the header's text contains NUL bytes" >&2
    exit 1
fi

text=$(dd if="$file" bs=1 skip="$log_offset" count="$log_len" 2>/dev/null)
case "$text" in
*panic*|*Panic*|*PANIC*) ;;
*)
    echo "panic-log: the header's text does not look like a panic" >&2
    exit 1 ;;
esac
# XNU's PE_update_panic_crc covers bytes [8,gPanicSize): check the stored
# eph_crc against the crc32 of bytes [8,size). A mismatch, or python3 being
# unavailable to check at all, warns on stdout (run.sh heads panic.txt and
# never panic.err) and the log still prints with rc 0. DBGC skips this
# entirely: the zap overwrote the stored crc field.
if [ "$magic" = "46554e4b" ]; then
    computed_crc=
    if command -v python3 >/dev/null 2>&1; then
        computed_crc=$(python3 -c 'import sys, zlib; print(zlib.crc32(open(sys.argv[1], "rb").read()[8:]))' "$file" 2>/dev/null) || computed_crc=
    fi
    case "$computed_crc" in
    ''|*[!0-9]*)
        echo "panic-log: warning: crc check unavailable; printing the log anyway" ;;
    *)
        if [ "$computed_crc" -ne "$eph_crc" ]; then
            printf 'panic-log: warning: crc mismatch (stored 0x%08x, computed 0x%08x over bytes 8..%s); printing the log anyway\n' "$eph_crc" "$computed_crc" "$size"
        fi ;;
    esac
fi
# Header lines print only now: a refusal above must leave stdout empty so a
# redirected evidence file never carries bogus fields from a rejected dump.
if [ "$magic" = "43474244" ]; then
    echo "panic-log: version field overwritten by the pstore zap (DBGC; offset 8 holds its size), flags 0x$(printf '%08x' "$flags")"
else
    echo "panic-log: version $version, flags 0x$(printf '%08x' "$flags")"
fi
echo "panic-log: log $log_offset+$log_len, stackshot $shot_offset+$shot_len, other $other_offset+$other_len"
printf '%s\n' "$text"
