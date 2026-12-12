#!/bin/sh
# Host test of injector/panic-log.sh with fabricated panic regions: the header
# offset is honoured, a zeroed region reads as "no panic", a truncated log is
# rejected, and a log that is not at the header's end still prints.
#
#   ./test-panic-log.sh
#
# OUT names the build directory (default out/).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
mkdir -p "$out"
work=$out/panic-log-test
rm -rf "$work"
mkdir -p "$work"

# sizeof(struct embedded_panic_header) for this tree, pinned literally: the
# fixture must not agree with a wrong value read back out of the script, so
# the script's own value is asserted against the pin instead.
header=169
script_header=$(sed -n 's/^header=//p' "$here/panic-log.sh")
if [ "$script_header" != "$header" ]; then
    echo "panic-log: FAIL: panic-log.sh uses header=$script_header, want the pinned $header" >&2
    exit 1
fi
# run.sh execs the script by path, so the shebang is the interpreter
# contract: a bash shebang would hide the POSIX-only paths this test
# cannot reach when the host sh is bash.
script_shebang=$(sed -n '1p' "$here/panic-log.sh")
if [ "$script_shebang" != '#!/bin/sh' ]; then
    echo "panic-log: FAIL: panic-log.sh shebang is '$script_shebang', want '#!/bin/sh'" >&2
    exit 1
fi

# Octal escapes are the portable way to write arbitrary bytes from printf.
le32() {
    printf "\\$(printf %03o $(($1 & 255)))\\$(printf %03o $((($1 >> 8) & 255)))\\$(printf %03o $((($1 >> 16) & 255)))\\$(printf %03o $((($1 >> 24) & 255)))"
}

# make_region FILE LOG_OFFSET TEXT
make_region() {
    file=$1
    offset=$2
    text=$3
    {
        le32 $((0x46554e4b))            # magic
        le32 0                          # crc
        le32 5                          # version
        le32 0                          # flags, low half
        le32 0                          # flags, high half
        le32 "$offset"                  # log offset
        le32 "${#text}"                 # log length
        le32 0                          # stackshot offset
        le32 0                          # stackshot length
        le32 0                          # other log offset
        le32 0                          # other log length
    } >"$file"
    truncate -s "$header" "$file"
    if [ "$offset" -gt "$header" ]; then
        dd if=/dev/zero bs=1 count=$((offset - header)) 2>/dev/null >>"$file"
    fi
    printf '%s' "$text" >>"$file"
    # Store the real eph_crc over bytes [8:] so a clean fixture stays
    # warning-free; store_crc is defined below with patch32.
    store_crc "$file"
}

# patch32 FILE BYTE_OFFSET VALUE (little-endian, in place)
patch32() {
    le32 "$3" | dd of="$1" bs=1 seek="$2" conv=notrunc 2>/dev/null
}

# crc32_from8 FILE: zlib crc32 of bytes [8:], the range PE_update_panic_crc
# covers. store_crc writes it at offset 4 (outside the range, so storing
# never invalidates it); post-make_region patch32 edits to bytes [8:] must
# be followed by store_crc, or the fixture rightly earns a crc warning.
crc32_from8() {
    python3 -c 'import sys, zlib; print(zlib.crc32(open(sys.argv[1], "rb").read()[8:]))' "$1"
}

store_crc() {
    patch32 "$1" 4 "$(crc32_from8 "$1")"
}

text='panic(cpu 0 caller 0xfffffff007a94a78): Assertion failed: foo.c:12'

make_region "$work/plain.bin" "$header" "$text"
# Stdout is compared exactly: a mutant printing the text before the header
# lines, duplicating a line, or dropping the trailing newline survives any
# substring grep.
printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$header" "${#text}" "$text" >"$work/plain.expected"
"$here"/panic-log.sh "$work/plain.bin" >"$work/plain.out" 2>"$work/plain.err" ||
    { echo "panic-log: FAIL: a plain dump was refused" >&2; exit 1; }
cmp -s "$work/plain.expected" "$work/plain.out" ||
    { echo "panic-log: FAIL: plain stdout is not the exact 3-line output:" >&2; cat "$work/plain.out" >&2; exit 1; }
# Success stderr stays empty: the dd slice stats are silenced inside the
# script, so a dropped 2>/dev/null leaks them here.
[ ! -s "$work/plain.err" ] ||
    { echo "panic-log: FAIL: a plain dump printed to stderr:" >&2; cat "$work/plain.err" >&2; exit 1; }
echo "panic-log: pass: a plain dump leaves stderr empty"

# Round-4: double spaces inside the panic text survive byte-exact
# (no squeeze pass over the printed log).
( make_region "$work/dblspace.bin" "$header" 'panic:  a  b' )
printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\npanic:  a  b\n' \
    "$header" 12 >"$work/dblspace.expected"
"$here"/panic-log.sh "$work/dblspace.bin" >"$work/dblspace.out" 2>"$work/dblspace.err" ||
    { echo "panic-log: FAIL: a double-spaced dump was refused" >&2; exit 1; }
cmp -s "$work/dblspace.expected" "$work/dblspace.out" ||
    { echo "panic-log: FAIL: double-spaced stdout is not byte-exact:" >&2; cat "$work/dblspace.out" >&2; exit 1; }
[ ! -s "$work/dblspace.err" ] ||
    { echo "panic-log: FAIL: a double-spaced dump printed to stderr" >&2; exit 1; }
echo "panic-log: pass: double spaces in the text are byte-exact"

# Bytes after the log slice are not part of the log: a dd without count
# would print the sentinel (and every substring check would still pass).
# The appended bytes are inside the crc range [8:], so the stored crc now
# mismatches: expect the warning on stdout (rc stays 0) ahead of the exact
# plain output, with no sentinel text in it.
stored_crc=$(crc32_from8 "$work/plain.bin")
printf 'SENTINELTAIL' >>"$work/plain.bin"
computed_crc=$(crc32_from8 "$work/plain.bin")
printf 'panic-log: warning: crc mismatch (stored 0x%08x, computed 0x%08x over bytes 8..%s); printing the log anyway\n' \
    "$stored_crc" "$computed_crc" "$((header + ${#text} + 12))" >"$work/plain2.expected"
cat "$work/plain.expected" >>"$work/plain2.expected"
"$here"/panic-log.sh "$work/plain.bin" >"$work/plain2.out" 2>"$work/plain2.err" ||
    { echo "panic-log: FAIL: a dump with trailing bytes was refused (want rc0 with a crc warning)" >&2; exit 1; }
cmp -s "$work/plain2.expected" "$work/plain2.out" ||
    { echo "panic-log: FAIL: trailing bytes leaked into the printed log or the crc mismatch warning was missing/wrong:" >&2; cat "$work/plain2.out" >&2; exit 1; }
[ ! -s "$work/plain2.err" ] ||
    { echo "panic-log: FAIL: the crc warning went to stderr, not stdout" >&2; cat "$work/plain2.err" >&2; exit 1; }
echo "panic-log: pass: trailing bytes earn a crc warning on stdout and never print"
make_region "$work/plain.bin" "$header" "$text"

# A stored crc that disagrees with the bytes warns on stdout, rc stays 0,
# stderr stays empty, and the log still prints byte-exact.
make_region "$work/crcbad.bin" "$header" "$text"
patch32 "$work/crcbad.bin" 4 0
computed_crc=$(crc32_from8 "$work/crcbad.bin")
printf 'panic-log: warning: crc mismatch (stored 0x00000000, computed 0x%08x over bytes 8..%s); printing the log anyway\n' \
    "$computed_crc" "$((header + ${#text}))" >"$work/crcbad.expected"
cat "$work/plain.expected" >>"$work/crcbad.expected"
"$here"/panic-log.sh "$work/crcbad.bin" >"$work/crcbad.out" 2>"$work/crcbad.err" ||
    { echo "panic-log: FAIL: a crc-mismatch dump was refused (want rc0 with a warning)" >&2; exit 1; }
cmp -s "$work/crcbad.expected" "$work/crcbad.out" ||
    { echo "panic-log: FAIL: crc mismatch warning is missing or wrong:" >&2; cat "$work/crcbad.out" >&2; exit 1; }
[ ! -s "$work/crcbad.err" ] ||
    { echo "panic-log: FAIL: a crc mismatch printed to stderr:" >&2; cat "$work/crcbad.err" >&2; exit 1; }
echo "panic-log: pass: a crc mismatch warns on stdout, rc0, log prints anyway"

# The log after the header, where a real one sits: debug_log_init() starts it at
# gPanicBase + sizeof(header), which is the same 169. The stdout is exact:
# the printed offset must be the header field, not the header size.
make_region "$work/gap.bin" $((header + 64)) "$text"
printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$((header + 64))" "${#text}" "$text" >"$work/gap.expected"
"$here"/panic-log.sh "$work/gap.bin" >"$work/gap.out" ||
    { echo "panic-log: FAIL: an offset log was refused" >&2; exit 1; }
cmp -s "$work/gap.expected" "$work/gap.out" ||
    { echo "panic-log: FAIL: offset-log stdout is not exact:" >&2; cat "$work/gap.out" >&2; exit 1; }
echo "panic-log: pass: an offset log prints its field offset exactly"

# Linux pstore init on the next boot zaps the ramoops pmsg zone header
# (sig "DBGC", start=0, size=0): the first 12 bytes lose the XNU magic and
# version, the log fields and text must still print.
make_region "$work/zapped.bin" "$header" "$text"
printf '\104\102\107\103\0\0\0\0\0\0\0\0' |
    dd of="$work/zapped.bin" bs=1 conv=notrunc 2>/dev/null
# The zap's size field at offset 8 is usually nonzero (the zone size), and
# flags keep their value: neither the size nor a flags change may refuse.
patch32 "$work/zapped.bin" 8 $((0x80000))
patch32 "$work/zapped.bin" 12 $((0xabc))
got=$("$here"/panic-log.sh "$work/zapped.bin")
echo "$got" | grep -qF "$text" ||
    { echo "panic-log: FAIL: a pstore-zapped log did not print" >&2; exit 1; }
echo "$got" | grep -qF "version field overwritten by the pstore zap" ||
    { echo "panic-log: FAIL: DBGC offset 8 (the pstore size) was mislabelled a version: $got" >&2; exit 1; }
echo "$got" | grep -qF "flags 0x00000abc" ||
    { echo "panic-log: FAIL: DBGC flags did not print: $got" >&2; exit 1; }
echo "$got" | grep -qF "panic-log: version 0" &&
    { echo "panic-log: FAIL: DBGC offset 8 printed as a version: $got" >&2; exit 1; }
# DBGC stdout exact: the suffix naming offset 8 as the pstore size, and
# no extra line in the branch.
printf 'panic-log: version field overwritten by the pstore zap (DBGC; offset 8 holds its size), flags 0x00000abc\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$header" "${#text}" "$text" >"$work/zapped.expected"
"$here"/panic-log.sh "$work/zapped.bin" >"$work/zapped.out" ||
    { echo "panic-log: FAIL: a pstore-zapped dump was refused on re-read" >&2; exit 1; }
cmp -s "$work/zapped.expected" "$work/zapped.out" ||
    { echo "panic-log: FAIL: DBGC stdout is not exact:" >&2; cat "$work/zapped.out" >&2; exit 1; }
if grep -qF 'panic-log: warning: crc' "$work/zapped.out"; then
    echo "panic-log: FAIL: a DBGC dump was crc-checked (the zap overwrote the crc field; it must be skipped):" >&2
    cat "$work/zapped.out" >&2
    exit 1
fi
echo "panic-log: pass: DBGC stdout is exact"

# Nonzero flags and stackshot/other ranges print at their own offsets:
# swapped or hardcoded fields would still pass the zero fixtures above.
make_region "$work/fields.bin" "$header" "$text"
patch32 "$work/fields.bin" 12 74565
# The flags high half (offset 16) must not leak into the printed low half.
patch32 "$work/fields.bin" 16 $((0xdead))
patch32 "$work/fields.bin" 28 1111
patch32 "$work/fields.bin" 32 2222
patch32 "$work/fields.bin" 36 3333
patch32 "$work/fields.bin" 40 4444
store_crc "$work/fields.bin"
printf 'panic-log: version 5, flags 0x00012345\npanic-log: log %s+%s, stackshot 1111+2222, other 3333+4444\n%s\n' \
    "$header" "${#text}" "$text" >"$work/fields.expected"
"$here"/panic-log.sh "$work/fields.bin" >"$work/fields.out" ||
    { echo "panic-log: FAIL: a fields dump was refused" >&2; exit 1; }
cmp -s "$work/fields.expected" "$work/fields.out" ||
    { echo "panic-log: FAIL: fields stdout is not exact:" >&2; cat "$work/fields.out" >&2; exit 1; }

# Version prints decimal: 10 must not render as hex "a".
make_region "$work/ver10.bin" "$header" "$text"
patch32 "$work/ver10.bin" 8 10
store_crc "$work/ver10.bin"
printf 'panic-log: version 10, flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$header" "${#text}" "$text" >"$work/ver10.expected"
"$here"/panic-log.sh "$work/ver10.bin" >"$work/ver10.out" ||
    { echo "panic-log: FAIL: a version-10 dump was refused" >&2; exit 1; }
cmp -s "$work/ver10.expected" "$work/ver10.out" ||
    { echo "panic-log: FAIL: version-10 stdout is not exact:" >&2; cat "$work/ver10.out" >&2; exit 1; }
echo "panic-log: pass: the version field prints decimal"

# Flags print lowercase hex in both branches: the FUNK branch with letter
# digits (0xabc), and the DBGC branch with a zero flags word (not a fixed
# literal carried over from the 0xabc zapped fixture above).
make_region "$work/flagsabc.bin" "$header" "$text"
patch32 "$work/flagsabc.bin" 12 $((0xabc))
store_crc "$work/flagsabc.bin"
printf 'panic-log: version 5, flags 0x00000abc\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$header" "${#text}" "$text" >"$work/flagsabc.expected"
"$here"/panic-log.sh "$work/flagsabc.bin" >"$work/flagsabc.out" ||
    { echo "panic-log: FAIL: a flags-0xabc dump was refused" >&2; exit 1; }
cmp -s "$work/flagsabc.expected" "$work/flagsabc.out" ||
    { echo "panic-log: FAIL: FUNK flags did not print lowercase:" >&2; cat "$work/flagsabc.out" >&2; exit 1; }
make_region "$work/zapped0.bin" "$header" "$text"
printf '\104\102\107\103\0\0\0\0\0\0\0\0' |
    dd of="$work/zapped0.bin" bs=1 conv=notrunc 2>/dev/null
printf 'panic-log: version field overwritten by the pstore zap (DBGC; offset 8 holds its size), flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$header" "${#text}" "$text" >"$work/zapped0.expected"
"$here"/panic-log.sh "$work/zapped0.bin" >"$work/zapped0.out" ||
    { echo "panic-log: FAIL: a flags-0 DBGC dump was refused" >&2; exit 1; }
cmp -s "$work/zapped0.expected" "$work/zapped0.out" ||
    { echo "panic-log: FAIL: DBGC flags-0 stdout is not exact:" >&2; cat "$work/zapped0.out" >&2; exit 1; }
echo "panic-log: pass: flags print lowercase hex, and DBGC prints its own zero flags"

# Text starting with -n prints verbatim: an echo-based print would eat
# the flag (and the newline).
dashtext='-n panic text here'
make_region "$work/dashtext.bin" "$header" "$dashtext"
printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$header" "${#dashtext}" "$dashtext" >"$work/dashtext.expected"
"$here"/panic-log.sh "$work/dashtext.bin" >"$work/dashtext.out" ||
    { echo "panic-log: FAIL: a -n-leading text dump was refused" >&2; exit 1; }
cmp -s "$work/dashtext.expected" "$work/dashtext.out" ||
    { echo "panic-log: FAIL: -n-leading text did not print verbatim:" >&2; cat "$work/dashtext.out" >&2; exit 1; }
echo "panic-log: pass: -n-leading panic text prints verbatim"

# The panic-text gate accepts the three cases XNU prints in.
for variant in 'Panic: something broke' 'PANIC: something broke'; do
    make_region "$work/case.bin" "$header" "$variant"
    got=$("$here"/panic-log.sh "$work/case.bin")
    echo "$got" | grep -qF "$variant" ||
        { echo "panic-log: FAIL: text '$variant' was not accepted" >&2; exit 1; }
done

# The panic word need not be at the slice start: boot noise precedes it in
# a real log. An anchored pattern would refuse this dump.
make_region "$work/noise.bin" "$header" "$(printf 'boot noise\npanic: after noise')"
got=$("$here"/panic-log.sh "$work/noise.bin")
echo "$got" | grep -qF "panic: after noise" ||
    { echo "panic-log: FAIL: text with the panic word after noise was refused" >&2; exit 1; }
# Round-4: the noise case is also byte-exact (newlines preserved, not
# deleted into token-merged text).
printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+29, stackshot 0+0, other 0+0\nboot noise\npanic: after noise\n' \
    "$header" >"$work/noise.expected"
"$here"/panic-log.sh "$work/noise.bin" >"$work/noise.out" 2>"$work/noise.err" ||
    { echo "panic-log: FAIL: the noise dump was refused" >&2; exit 1; }
cmp -s "$work/noise.expected" "$work/noise.out" ||
    { echo "panic-log: FAIL: noise stdout is not the exact 4-line output:" >&2; cat "$work/noise.out" >&2; exit 1; }
[ ! -s "$work/noise.err" ] ||
    { echo "panic-log: FAIL: the noise dump printed to stderr" >&2; exit 1; }
echo "panic-log: pass: boot noise before the panic word is byte-exact"

# The mirror: a panic word only AFTER the slice must not satisfy the text
# gate (a dd without count/skip limits reads the whole dump).
make_region "$work/afterslice.bin" "$header" 'all good here'
printf 'panic: after the slice' >>"$work/afterslice.bin"

# A refusal must carry the documented exit code AND leave stdout empty:
# callers redirect stdout to the evidence file, so header lines printed
# before validation would read as this run's fields. Redirect to a file
# and test its size: $(...) capture strips trailing newlines, so a refusal
# printing only "\n" would pass an emptiness test on the substitution.
expect_refusal() {
    _rc=0
    "$here"/panic-log.sh "$1" >"$work/refuse.out" 2>"$work/refuse.err" || _rc=$?
    if [ "$_rc" != "$2" ]; then
        echo "panic-log: FAIL: $3 gave rc=$_rc, want $2" >&2
        sed -n '1,5p' "$work/refuse.err" >&2
        exit 1
    fi
    if [ -s "$work/refuse.out" ]; then
        echo "panic-log: FAIL: $3 printed to stdout on refusal" >&2
        exit 1
    fi
    # The refusal must be by its own name: a replaced or swapped message
    # (or a different gate firing) passes rc+empty-stdout alone.
    if [ -n "${4:-}" ] && ! grep -qxF -- "$4" "$work/refuse.err"; then
        echo "panic-log: FAIL: $3 was not refused by name (want: $4)" >&2
        sed -n '1,5p' "$work/refuse.err" >&2
        exit 1
    fi
    echo "panic-log: pass: $3 refused rc=$2 with empty stdout"
}

# A zeroed region is what a jump that never panicked leaves behind.
head -c 4096 /dev/zero >"$work/empty.bin"
expect_refusal "$work/empty.bin" 1 "a zeroed region" \
    "panic-log: no embedded panic (magic 0x00000000, want 0x46554e4b FUNK or 0x43474244 DBGC)"

# Valid header and fitting panic text but a wrong magic: only the magic
# gate can refuse this (a zeroed region also fails the length gate).
make_region "$work/badmagic.bin" "$header" "$text"
patch32 "$work/badmagic.bin" 0 $((0xdeadbeef))
expect_refusal "$work/badmagic.bin" 1 "a wrong-magic region" \
    "panic-log: no embedded panic (magic 0xdeadbeef, want 0x46554e4b FUNK or 0x43474244 DBGC)"

# A header whose log runs past the dump is a short read, not text.
make_region "$work/cut.bin" "$header" "$text"
truncate -s $((header + 10)) "$work/cut.bin"
expect_refusal "$work/cut.bin" 1 "a truncated log" \
    "panic-log: the log $header+${#text} does not fit the dump"

# Overshoot by a single byte: loosening the fit bound by any slack accepts.
make_region "$work/cut1.bin" "$header" "$text"
truncate -s $((header + ${#text} - 1)) "$work/cut1.bin"
expect_refusal "$work/cut1.bin" 1 "a log one byte past the dump" \
    "panic-log: the log $header+${#text} does not fit the dump"

# An offset inside the header points at header bytes, not the log. The
# length is patched to reach the panic text appended after the header, so
# the text and fit gates pass and only the log_offset < header gate refuses.
make_region "$work/inside.bin" 20 'panic('
le32 $((header - 20 + 6)) |
    dd of="$work/inside.bin" bs=1 seek=24 conv=notrunc 2>/dev/null
expect_refusal "$work/inside.bin" 1 "a log inside the header" \
    "panic-log: the log 20+$((header - 20 + 6)) does not fit the dump"

# Offset 168: one byte inside the header, fit and text both pass.
make_region "$work/off168.bin" 168 "$text"
le32 $((header - 168 + ${#text})) |
    dd of="$work/off168.bin" bs=1 seek=24 conv=notrunc 2>/dev/null
expect_refusal "$work/off168.bin" 1 "a log at offset 168" \
    "panic-log: the log 168+$((header - 168 + ${#text})) does not fit the dump"

# A valid header whose text is not a panic is not proof of a takeover.
make_region "$work/quiet.bin" "$header" 'all good here'
expect_refusal "$work/quiet.bin" 1 "non-panic text" \
    "panic-log: the header's text does not look like a panic"

# A panic word only after the slice does not satisfy the text gate.
expect_refusal "$work/afterslice.bin" 1 "a panic word after the slice" \
    "panic-log: the header's text does not look like a panic"

# A valid header with a zero log length has no panic text to print.
make_region "$work/len0.bin" "$header" ''
expect_refusal "$work/len0.bin" 1 "a zero-length log" \
    "panic-log: the header has no panic text"

# Zero length AND a non-fitting offset: the length gate fires first, by
# its own name (a fit-first reorder refuses as a fit instead).
make_region "$work/len0fit.bin" 20 ''
expect_refusal "$work/len0fit.bin" 1 "a zero-length log at a bad offset" \
    "panic-log: the header has no panic text"

# The text gate needs the word panic in one of its three cases: a stray
# letter p, or mixed case, is not it.
make_region "$work/apple.bin" "$header" 'apple pie'
expect_refusal "$work/apple.bin" 1 "text with a stray p but no panic word" \
    "panic-log: the header's text does not look like a panic"
make_region "$work/mixed.bin" "$header" 'PaNiC: boom'
expect_refusal "$work/mixed.bin" 1 "mixed-case panic text" \
    "panic-log: the header's text does not look like a panic"
# The gate words are exact: pANIC is not one of the three cases XNU prints,
# and panini/anic/picnic fragments must not satisfy it either.
make_region "$work/paniccase.bin" "$header" 'pANIC: boom'
expect_refusal "$work/paniccase.bin" 1 "pANIC-case panic text" \
    "panic-log: the header's text does not look like a panic"
# Round-4: the other mixed-case crossings are not the three cases either.
make_region "$work/panicase2.bin" "$header" 'PaNic: boom'
expect_refusal "$work/panicase2.bin" 1 "PaNic-case panic text" \
    "panic-log: the header's text does not look like a panic"
make_region "$work/panicase3.bin" "$header" 'paniC: boom'
expect_refusal "$work/panicase3.bin" 1 "paniC-case panic text" \
    "panic-log: the header's text does not look like a panic"
make_region "$work/fragments.bin" "$header" 'panini anic company picnic'
expect_refusal "$work/fragments.bin" 1 "panic-word fragments" \
    "panic-log: the header's text does not look like a panic"

# A NUL inside the slice is not ASCII panic text: refused rc1 by name
# before the text gate. The slice holds "panic: a<NUL>b" -- the panic word
# is present, so without the NUL gate the text gate would pass it and only
# the NUL gate can refuse.
make_region "$work/nul.bin" "$header" 'panic: a'
printf '\000b' >>"$work/nul.bin"
patch32 "$work/nul.bin" 24 10
expect_refusal "$work/nul.bin" 1 "text containing a NUL byte" \
    "panic-log: the header's text contains NUL bytes"

# Too small to hold a header at all, and one byte under the boundary.
head -c 40 /dev/zero >"$work/tiny.bin"
expect_refusal "$work/tiny.bin" 2 "a sub-header dump" \
    "panic-log: $work/tiny.bin is 40 bytes, shorter than the header"
head -c 168 /dev/zero >"$work/under.bin"
expect_refusal "$work/under.bin" 2 "a 168-byte dump" \
    "panic-log: $work/under.bin is 168 bytes, shorter than the header"

# Missing file and usage are rc2 by name, with empty stdout.
expect_refusal "$work/nope.bin" 2 "a missing dump" \
    "panic-log: no such file: $work/nope.bin"

# A directory exists but is not a dump file.
expect_refusal "$work" 2 "a directory as the dump" \
    "panic-log: no such file: $work"
for usage_args in none two; do
    _rc=0
    if [ "$usage_args" = none ]; then
        "$here"/panic-log.sh >"$work/usage.out" 2>"$work/usage.err" || _rc=$?
    else
        "$here"/panic-log.sh a b >"$work/usage.out" 2>"$work/usage.err" || _rc=$?
    fi
    if [ "$_rc" != 2 ] || [ -s "$work/usage.out" ] ||
       [ "$(cat "$work/usage.err")" != "usage: $here/panic-log.sh PANIC.bin" ]; then
        echo "panic-log: FAIL: $usage_args-argument invocation gave rc=$_rc (want 2 with the exact usage line)" >&2
        cat "$work/usage.err" >&2
        exit 1
    fi
    echo "panic-log: pass: $usage_args-argument invocation refused rc=2 with usage"
done

# od/wc read failures refuse by name at rc2, never as a bogus field value:
# an always-failing od hits the magic guard, a fail-after-first od hits
# the header-field loop, a failing wc hits the size guard.
mkdir -p "$work/fakebin"
real_od=$(command -v od) || { echo "panic-log: FAIL: cannot resolve od" >&2; exit 1; }
real_wc=$(command -v wc) || { echo "panic-log: FAIL: cannot resolve wc" >&2; exit 1; }
cat >"$work/fakebin/od" <<EOF
#!/bin/sh
exit 1
EOF
chmod +x "$work/fakebin/od"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: cannot read header fields of $work/plain.bin" "$work/od.err"; then
    echo "panic-log: FAIL: a failing od gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: a failing od is refused by name rc=2"
cat >"$work/fakebin/od" <<EOF
#!/bin/sh
cfile=$work/od.count
n=0
[ -f "\$cfile" ] && n=\$(cat "\$cfile")
n=\$((n + 1))
printf '%s' "\$n" >"\$cfile"
[ "\$n" -le 1 ] || exit 1
exec "$real_od" "\$@"
EOF
chmod +x "$work/fakebin/od"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: cannot read header fields of $work/plain.bin" "$work/od.err"; then
    echo "panic-log: FAIL: a mid-header od failure gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: a mid-header od failure is refused by name rc=2"
# Wrong magic AND a failing later od: the magic gate fires first (rc1 by
# its own name) before the field loop is ever reached.
rm -f "$work/od.count"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/badmagic.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
if [ "$_rc" != 1 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: no embedded panic (magic 0xdeadbeef, want 0x46554e4b FUNK or 0x43474244 DBGC)" "$work/od.err"; then
    echo "panic-log: FAIL: wrong-magic with a failing field od gave rc=$_rc (want 1 magic refusal first)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: the magic gate fires before the header-field loop"
cat >"$work/fakebin/wc" <<EOF
#!/bin/sh
exit 1
EOF
chmod +x "$work/fakebin/wc"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/wc.out" 2>"$work/wc.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/wc.out" ] ||
   ! grep -qxF "panic-log: cannot read $work/plain.bin" "$work/wc.err"; then
    echo "panic-log: FAIL: a failing wc gave rc=$_rc (want 2 cannot-read)" >&2
    sed -n '1,5p' "$work/wc.err" >&2
    exit 1
fi
echo "panic-log: pass: a failing wc is refused by name rc=2"
# A wc that prints garbage (exit 0) is a read failure by name, not a size:
# the numeric guard on the size value is what refuses it.
cat >"$work/fakebin/wc" <<'EOF'
#!/bin/sh
printf 'abc\n'
EOF
chmod +x "$work/fakebin/wc"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/wc.out" 2>"$work/wc.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/wc.out" ] ||
   ! grep -qxF "panic-log: cannot read $work/plain.bin" "$work/wc.err"; then
    echo "panic-log: FAIL: a garbage-printing wc gave rc=$_rc (want 2 cannot-read)" >&2
    sed -n '1,5p' "$work/wc.err" >&2
    exit 1
fi
echo "panic-log: pass: a garbage-printing wc is refused by name rc=2"
rm -f "$work/fakebin/wc"
# An od that prints garbage at the magic read is a header-field failure,
# never a magic value: the raw-read guard is what refuses it.
cat >"$work/fakebin/od" <<'EOF'
#!/bin/sh
printf 'xyz\n'
EOF
chmod +x "$work/fakebin/od"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: cannot read header fields of $work/plain.bin" "$work/od.err"; then
    echo "panic-log: FAIL: a garbage-printing od gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: a garbage-printing od is refused by name rc=2"
# Garbage only after the magic read: the field-loop guard refuses it.
cat >"$work/fakebin/od" <<EOF
#!/bin/sh
cfile=$work/od.count
n=0
[ -f "\$cfile" ] && n=\$(cat "\$cfile")
n=\$((n + 1))
printf '%s' "\$n" >"\$cfile"
if [ "\$n" -le 1 ]; then exec "$real_od" "\$@"; fi
printf 'xyz\n'
EOF
chmod +x "$work/fakebin/od"
rm -f "$work/od.count"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: cannot read header fields of $work/plain.bin" "$work/od.err"; then
    echo "panic-log: FAIL: a garbage-printing later od gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: garbage after the magic read is refused by name rc=2"
# Every header field is a member of the guard loop: failing exactly one
# od call (call 1 is the magic, calls 2..10 the nine fields: crc, version,
# flags, log offset/length, stackshot offset/length, other offset/length)
# refuses.
for failcall in 2 3 4 5 6 7 8 9 10; do
    cat >"$work/fakebin/od" <<EOF
#!/bin/sh
cfile=$work/od.count
n=0
[ -f "\$cfile" ] && n=\$(cat "\$cfile")
n=\$((n + 1))
printf '%s' "\$n" >"\$cfile"
[ "\$n" -eq $failcall ] && exit 1
exec "$real_od" "\$@"
EOF
    chmod +x "$work/fakebin/od"
    rm -f "$work/od.count"
    _rc=0
    PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
    if [ "$_rc" != 2 ] || [ -s "$work/od.out" ] ||
       ! grep -qxF "panic-log: cannot read header fields of $work/plain.bin" "$work/od.err"; then
        echo "panic-log: FAIL: od failing at call $failcall gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
        sed -n '1,5p' "$work/od.err" >&2
        exit 1
    fi
done
echo "panic-log: pass: every header field sits in the read-failure guard"
rm -f "$work/fakebin/od"
# Round-3 pins: garbage ENDING in a digit must still refuse (a guard
# pattern missing its trailing * lets '12a3' through to an integer
# compare), a space-padded genuine wc size must still read (the
# size value is space-stripped), and a zero-padded zero length is
# still the no-panic-text refusal (numeric, not string, compare).
cat >"$work/fakebin/wc" <<'EOF'
#!/bin/sh
printf '12a3\n'
EOF
chmod +x "$work/fakebin/wc"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/wc.out" 2>"$work/wc.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/wc.out" ] ||
   ! grep -qxF "panic-log: cannot read $work/plain.bin" "$work/wc.err"; then
    echo "panic-log: FAIL: a trailing-digit garbage wc gave rc=$_rc (want 2 cannot-read)" >&2
    sed -n '1,5p' "$work/wc.err" >&2
    exit 1
fi
echo "panic-log: pass: trailing-digit garbage from wc is refused by name rc=2"
plain_size=$("$real_wc" -c <"$work/plain.bin" | tr -d ' ')
# Only the first wc call (the dump size) is padded: later calls (the
# NUL-gate stripped-slice count) must delegate to the real wc, or the
# padded total would be miscounted as the slice length.
cat >"$work/fakebin/wc" <<EOF
#!/bin/sh
cfile=$work/wc.count
n=0
[ -f "\$cfile" ] && n=\$(cat "\$cfile")
n=\$((n + 1))
printf '%s' "\$n" >"\$cfile"
if [ "\$n" -eq 1 ]; then printf '  $plain_size\n'; exit 0; fi
exec "$real_wc" "\$@"
EOF
chmod +x "$work/fakebin/wc"
rm -f "$work/wc.count"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/wc.out" 2>"$work/wc.err" || _rc=$?
if [ "$_rc" != 0 ] || ! cmp -s "$work/plain.expected" "$work/wc.out"; then
    echo "panic-log: FAIL: a padded genuine wc size gave rc=$_rc (want the plain dump)" >&2
    sed -n '1,5p' "$work/wc.err" >&2
    exit 1
fi
echo "panic-log: pass: a space-padded genuine wc size still reads"
rm -f "$work/fakebin/wc" "$work/wc.count"
cat >"$work/fakebin/od" <<'EOF'
#!/bin/sh
printf '12x3\n'
EOF
chmod +x "$work/fakebin/od"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: cannot read header fields of $work/plain.bin" "$work/od.err"; then
    echo "panic-log: FAIL: a trailing-digit garbage magic od gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: trailing-digit garbage at the magic read is refused rc=2"
cat >"$work/fakebin/od" <<EOF
#!/bin/sh
cfile=$work/od.count
n=0
[ -f "\$cfile" ] && n=\$(cat "\$cfile")
n=\$((n + 1))
printf '%s' "\$n" >"\$cfile"
if [ "\$n" -eq 8 ]; then printf '12x3\n'; exit 0; fi
exec "$real_od" "\$@"
EOF
chmod +x "$work/fakebin/od"
rm -f "$work/od.count"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: cannot read header fields of $work/plain.bin" "$work/od.err"; then
    echo "panic-log: FAIL: a trailing-digit garbage field od gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: trailing-digit garbage in a header field is refused rc=2"
cat >"$work/fakebin/od" <<EOF
#!/bin/sh
cfile=$work/od.count
n=0
[ -f "\$cfile" ] && n=\$(cat "\$cfile")
n=\$((n + 1))
printf '%s' "\$n" >"\$cfile"
if [ "\$n" -eq 6 ]; then printf '00\n'; exit 0; fi
exec "$real_od" "\$@"
EOF
chmod +x "$work/fakebin/od"
rm -f "$work/od.count"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
if [ "$_rc" != 1 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: the header has no panic text" "$work/od.err"; then
    echo "panic-log: FAIL: a 00 log length gave rc=$_rc (want 1 no-panic-text)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: a zero-padded zero log length takes the no-text refusal"
rm -f "$work/fakebin/od"
# python3 unavailable to compute the crc: warn on stdout that the check
# was skipped, rc stays 0, and the log still prints byte-exact.
printf '#!/bin/sh\nexit 1\n' >"$work/fakebin/python3"
chmod +x "$work/fakebin/python3"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/crcunavail.out" 2>"$work/crcunavail.err" || _rc=$?
rm -f "$work/fakebin/python3"
echo "panic-log: warning: crc check unavailable; printing the log anyway" >"$work/crcunavail.expected"
cat "$work/plain.expected" >>"$work/crcunavail.expected"
if [ "$_rc" != 0 ] || ! cmp -s "$work/crcunavail.expected" "$work/crcunavail.out" || [ -s "$work/crcunavail.err" ]; then
    echo "panic-log: FAIL: a dump with python3 unavailable gave rc=$_rc (want 0, crc-unavailable warning on stdout, log printed, stderr empty)" >&2
    cat "$work/crcunavail.out" >&2
    sed -n '1,5p' "$work/crcunavail.err" >&2
    exit 1
fi
echo "panic-log: pass: unavailable python3 warns crc-check-unavailable on stdout, rc0, log prints"
# A dump named like an od option refuses at the magic read by name:
# the file argument reaches od bare, so consumers pass a real path.
cp "$work/plain.bin" "$work/-panic.bin"
_rc=0
(cd "$work" && "$here"/panic-log.sh -panic.bin >"$work/dash.out" 2>"$work/dash.err") || _rc=$?
if [ "$_rc" != 2 ] || [ -s "$work/dash.out" ] ||
   ! grep -qF "panic-log: cannot read header fields of -panic.bin" "$work/dash.err"; then
    echo "panic-log: FAIL: a dash-named dump gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
    sed -n '1,5p' "$work/dash.err" >&2
    exit 1
fi
echo "panic-log: pass: a dash-named dump refuses at the magic read rc=2"
# A failing dd (the log slice) exits 1 silently under set -e: no partial
# header lines, no text-gate message on garbage.
printf '#!/bin/sh\nexit 1\n' >"$work/fakebin/dd"
chmod +x "$work/fakebin/dd"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/plain.bin" >"$work/dd.out" 2>"$work/dd.err" || _rc=$?
rm -f "$work/fakebin/dd"
if [ "$_rc" != 1 ] || [ -s "$work/dd.out" ] || [ -s "$work/dd.err" ]; then
    echo "panic-log: FAIL: a failing dd gave rc=$_rc (want 1 silent)" >&2
    sed -n '1,5p' "$work/dd.err" >&2
    exit 1
fi
echo "panic-log: pass: a failing dd exits 1 silently"

# Unreadable input is a read failure by name, not a bogus size report:
# stderr is exactly the single cannot-read line (a deleted -r gate falls
# through to wc and prints the same words plus a shell error line).
# Root reads mode-000 files anyway, so under root the case runs as nobody
# from a world-traversable staging dir.
check_unreadable() { # ERRFILE, DUMPFILE
    [ "$(wc -l <"$1" | tr -d ' ')" = 1 ] &&
        grep -qxF "panic-log: cannot read $2" "$1"
}
if [ "$(id -u)" != 0 ]; then
    head -c 4096 /dev/zero >"$work/unread.bin"
    chmod 000 "$work/unread.bin"
    _rc=0
    "$here"/panic-log.sh "$work/unread.bin" >"$work/unread.out" 2>"$work/unread.err" || _rc=$?
    chmod 644 "$work/unread.bin"
    if [ "$_rc" != 2 ] || [ -s "$work/unread.out" ] || ! check_unreadable "$work/unread.err" "$work/unread.bin"; then
        echo "panic-log: FAIL: an unreadable dump gave rc=$_rc" >&2
        sed -n '1,5p' "$work/unread.err" >&2
        exit 1
    fi
    echo "panic-log: pass: an unreadable dump is refused by name rc=2 (exact single line)"
else
    stage=$(mktemp -d /dev/shm/pa1q-unread.XXXXXX) || { echo "panic-log: FAIL: cannot stage the unreadable case" >&2; exit 1; }
    chmod 755 "$stage"
    cp "$here/panic-log.sh" "$stage/panic-log.sh"
    chmod 755 "$stage/panic-log.sh"
    head -c 4096 /dev/zero >"$stage/unread.bin"
    chmod 000 "$stage/unread.bin"
    _rc=0
    if command -v setpriv >/dev/null 2>&1; then
        setpriv --reuid=65534 --regid=65534 --clear-groups "$stage/panic-log.sh" "$stage/unread.bin" \
            >"$stage/unread.out" 2>"$stage/unread.err" || _rc=$?
    elif command -v su >/dev/null 2>&1; then
        su nobody -s /bin/sh -c "\"$stage/panic-log.sh\" \"$stage/unread.bin\"" \
            >"$stage/unread.out" 2>"$stage/unread.err" || _rc=$?
    else
        echo "panic-log: FAIL: root run has no setpriv/su to drop to nobody for the unreadable case" >&2
        exit 1
    fi
    chmod 755 "$stage/unread.bin" 2>/dev/null || true
    # The dump path in the refusal is the staged path itself.
    stage_ok=0
    [ "$_rc" = 2 ] && [ ! -s "$stage/unread.out" ] &&
        [ "$(wc -l <"$stage/unread.err" | tr -d ' ')" = 1 ] &&
        grep -qxF "panic-log: cannot read $stage/unread.bin" "$stage/unread.err" && stage_ok=1
    if [ "$stage_ok" != 1 ]; then
        echo "panic-log: FAIL: an unreadable dump as nobody gave rc=$_rc" >&2
        sed -n '1,5p' "$stage/unread.err" >&2
        rm -rf "$stage"
        exit 1
    fi
    rm -rf "$stage"
    echo "panic-log: pass: an unreadable dump is refused by name rc=2 as nobody (exact single line)"
fi

# A log ending in blank lines: the slice capture strips them (the printed
# length is still the header field's, trailing newlines included), and the
# print adds exactly one newline of its own.
make_region "$work/trail.bin" "$header" 'panic: trail'
printf '\n\n\n' >>"$work/trail.bin"
le32 $((12 + 3)) | dd of="$work/trail.bin" bs=1 seek=24 conv=notrunc 2>/dev/null
store_crc "$work/trail.bin"
printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+15, stackshot 0+0, other 0+0\npanic: trail\n' \
    "$header" >"$work/trail.expected"
"$here"/panic-log.sh "$work/trail.bin" >"$work/trail.out" ||
    { echo "panic-log: FAIL: a trailing-newline log was refused" >&2; exit 1; }
cmp -s "$work/trail.expected" "$work/trail.out" ||
    { echo "panic-log: FAIL: trailing-newline log stdout is not exact:" >&2; cat "$work/trail.out" >&2; exit 1; }
echo "panic-log: pass: trailing newlines are stripped from the text but counted in the length"

# A dump path with spaces survives every quoted use (-f/-r tests, od, dd).
mkdir -p "$work/dir with space"
cp "$work/plain.bin" "$work/dir with space/my dump.bin"
"$here"/panic-log.sh "$work/dir with space/my dump.bin" >"$work/space.out" ||
    { echo "panic-log: FAIL: a space-path dump was refused" >&2; exit 1; }
cmp -s "$work/plain.expected" "$work/space.out" ||
    { echo "panic-log: FAIL: space-path stdout is not exact" >&2; exit 1; }
echo "panic-log: pass: a dump path with spaces reads exactly"

# A readable but unwritable dump prints: the readability gate is -r, not
# -w. Under root both pass, so the case runs as nobody from a staged dir.
if [ "$(id -u)" != 0 ]; then
    cp "$work/plain.bin" "$work/read444.bin"
    chmod 444 "$work/read444.bin"
    "$here"/panic-log.sh "$work/read444.bin" >"$work/read444.out" ||
        { echo "panic-log: FAIL: a read-only dump was refused" >&2; exit 1; }
    cmp -s "$work/plain.expected" "$work/read444.out" ||
        { echo "panic-log: FAIL: read-only dump stdout is not exact" >&2; exit 1; }
    echo "panic-log: pass: a read-only dump prints (the gate is -r, not -w)"
else
    stage=$(mktemp -d /dev/shm/pa1q-read444.XXXXXX) || { echo "panic-log: FAIL: cannot stage the read-only case" >&2; exit 1; }
    chmod 755 "$stage"
    cp "$here/panic-log.sh" "$stage/panic-log.sh"
    cp "$work/plain.bin" "$stage/read444.bin"
    chmod 755 "$stage/panic-log.sh"
    chmod 444 "$stage/read444.bin"
    _rc=0
    if command -v setpriv >/dev/null 2>&1; then
        setpriv --reuid=65534 --regid=65534 --clear-groups "$stage/panic-log.sh" "$stage/read444.bin" \
            >"$stage/read444.out" 2>"$stage/read444.err" || _rc=$?
    elif command -v su >/dev/null 2>&1; then
        su nobody -s /bin/sh -c "\"$stage/panic-log.sh\" \"$stage/read444.bin\"" \
            >"$stage/read444.out" 2>"$stage/read444.err" || _rc=$?
    else
        echo "panic-log: FAIL: root run has no setpriv/su to drop to nobody for the read-only case" >&2
        rm -rf "$stage"
        exit 1
    fi
    if [ "$_rc" != 0 ] || ! cmp -s "$work/plain.expected" "$stage/read444.out"; then
        echo "panic-log: FAIL: a read-only dump as nobody gave rc=$_rc" >&2
        sed -n '1,5p' "$stage/read444.err" >&2
        rm -rf "$stage"
        exit 1
    fi
    rm -rf "$stage"
    echo "panic-log: pass: a read-only dump prints as nobody (the gate is -r, not -w)"
fi

# Log text prints verbatim: a backslash-bearing slice must not be
# escape-read (%b or a dash echo would fold \n/\t into control bytes)
# and a % bearing slice must not be format-read (printf -- "$text"
# would eat %s/%d and halve %%).
pctext='panic: 50% done at C:\path\file \n \t %s %d %% end'
make_region "$work/pct.bin" "$header" "$pctext"
printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$header" "${#pctext}" "$pctext" >"$work/pct.expected"
"$here"/panic-log.sh "$work/pct.bin" >"$work/pct.out" ||
    { echo "panic-log: FAIL: a backslash/percent log was refused" >&2; exit 1; }
cmp -s "$work/pct.expected" "$work/pct.out" ||
    { echo "panic-log: FAIL: backslash/percent text did not print verbatim:" >&2; cat "$work/pct.out" >&2; exit 1; }
echo "panic-log: pass: percent and backslash text prints byte-exact"

# The printed text is evidence, not a preview: a >4000-byte log prints
# whole (the consumer stores it as panic.txt; a display cap here would
# truncate the record itself).
longtext=$(printf 'panic: %s' "$(head -c 5001 /dev/zero | tr '\0' 'x')")
make_region "$work/long.bin" "$header" "$longtext"
printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
    "$header" "${#longtext}" "$longtext" >"$work/long.expected"
"$here"/panic-log.sh "$work/long.bin" >"$work/long.out" ||
    { echo "panic-log: FAIL: a long log was refused" >&2; exit 1; }
cmp -s "$work/long.expected" "$work/long.out" ||
    { echo "panic-log: FAIL: long log stdout is not exact (truncated?):" >&2; wc -c "$work/long.out" >&2; exit 1; }
echo "panic-log: pass: a long log prints whole"

# The DBGC branch does not exempt the version field from the read
# guard: an od failure on that field (call 2 here, because DBGC skips
# the crc read that takes call 2 on a FUNK header) refuses rc=2 even
# though the DBGC line never prints the version value.
make_region "$work/zapped2.bin" "$header" "$text"
printf '\104\102\107\103\0\0\0\0\0\0\0\0' |
    dd of="$work/zapped2.bin" bs=1 conv=notrunc 2>/dev/null
cat >"$work/fakebin/od" <<EOF
#!/bin/sh
cfile=$work/od.count
n=0
[ -f "\$cfile" ] && n=\$(cat "\$cfile")
n=\$((n + 1))
printf '%s' "\$n" >"\$cfile"
[ "\$n" -eq 2 ] && exit 1
exec "$real_od" "\$@"
EOF
chmod +x "$work/fakebin/od"
rm -f "$work/od.count"
_rc=0
PATH="$work/fakebin:$PATH" "$here"/panic-log.sh "$work/zapped2.bin" >"$work/od.out" 2>"$work/od.err" || _rc=$?
rm -f "$work/fakebin/od"
if [ "$_rc" != 2 ] || [ -s "$work/od.out" ] ||
   ! grep -qxF "panic-log: cannot read header fields of $work/zapped2.bin" "$work/od.err"; then
    echo "panic-log: FAIL: DBGC with od failing at call 2 gave rc=$_rc (want 2 cannot-read-header-fields)" >&2
    sed -n '1,5p' "$work/od.err" >&2
    exit 1
fi
echo "panic-log: pass: DBGC version field stays in the read guard"

# The panic-word gate is a plain substring: text ending exactly at
# "panic" (nothing after it) still passes (*panic*, not *panic?*).
for ptext in panic 'boom panic'; do
    make_region "$work/pgate.bin" "$header" "$ptext"
    printf 'panic-log: version 5, flags 0x00000000\npanic-log: log %s+%s, stackshot 0+0, other 0+0\n%s\n' \
        "$header" "${#ptext}" "$ptext" >"$work/pgate.expected"
    "$here"/panic-log.sh "$work/pgate.bin" >"$work/pgate.out" ||
        { echo "panic-log: FAIL: text ending at 'panic' was refused" >&2; exit 1; }
    cmp -s "$work/pgate.expected" "$work/pgate.out" ||
        { echo "panic-log: FAIL: text ending at 'panic' did not print exact:" >&2; cat "$work/pgate.out" >&2; exit 1; }
done
echo "panic-log: pass: panic-word gate accepts text ending at the word"

rm -rf "$work"
echo "panic-log: pass"
