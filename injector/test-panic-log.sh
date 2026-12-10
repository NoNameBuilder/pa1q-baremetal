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

# The decoder owns the size; reading it here keeps the fixture from agreeing
# with a stale copy after XNU's struct changes.
header=$(sed -n 's/^header=//p' "$here/panic-log.sh")
case $header in
''|*[!0-9]*) echo "panic-log-test: cannot read the header size" >&2; exit 1 ;;
esac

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
}

text='panic(cpu 0 caller 0xfffffff007a94a78): Assertion failed: foo.c:12'

make_region "$work/plain.bin" "$header" "$text"
got=$("$here"/panic-log.sh "$work/plain.bin")
echo "$got" | grep -qF "$text" ||
    { echo "panic-log: FAIL: the log did not print" >&2; exit 1; }
echo "$got" | grep -qF "version 5, flags 0x00000000" ||
    { echo "panic-log: FAIL: the header fields did not print" >&2; exit 1; }

# The log after the header, where a real one sits: debug_log_init() starts it at
# gPanicBase + sizeof(header), which is the same 169.
make_region "$work/gap.bin" $((header + 64)) "$text"
got=$("$here"/panic-log.sh "$work/gap.bin")
echo "$got" | grep -qF "$text" ||
    { echo "panic-log: FAIL: an offset log did not print" >&2; exit 1; }

# Linux pstore init on the next boot zaps the ramoops pmsg zone header
# (sig "DBGC", start=0, size=0): the first 12 bytes lose the XNU magic and
# version, the log fields and text must still print.
make_region "$work/zapped.bin" "$header" "$text"
printf '\104\102\107\103\0\0\0\0\0\0\0\0' |
    dd of="$work/zapped.bin" bs=1 conv=notrunc 2>/dev/null
got=$("$here"/panic-log.sh "$work/zapped.bin")
echo "$got" | grep -qF "$text" ||
    { echo "panic-log: FAIL: a pstore-zapped log did not print" >&2; exit 1; }

# A refusal must carry the documented exit code AND leave stdout empty:
# callers redirect stdout to the evidence file, so header lines printed
# before validation would read as this run's fields.
expect_refusal() {
    _rc=0
    _out=$("$here"/panic-log.sh "$1" 2>"$work/refuse.err") || _rc=$?
    if [ "$_rc" != "$2" ]; then
        echo "panic-log: FAIL: $3 gave rc=$_rc, want $2" >&2
        sed -n '1,5p' "$work/refuse.err" >&2
        exit 1
    fi
    if [ -n "$_out" ]; then
        echo "panic-log: FAIL: $3 printed to stdout on refusal: $_out" >&2
        exit 1
    fi
    echo "panic-log: pass: $3 refused rc=$2 with empty stdout"
}

# A zeroed region is what a jump that never panicked leaves behind.
head -c 4096 /dev/zero >"$work/empty.bin"
expect_refusal "$work/empty.bin" 1 "a zeroed region"

# A header whose log runs past the dump is a short read, not text.
make_region "$work/cut.bin" "$header" "$text"
truncate -s $((header + 10)) "$work/cut.bin"
expect_refusal "$work/cut.bin" 1 "a truncated log"

# An offset inside the header points at header bytes, not the log. The
# length is patched to reach the panic text appended after the header, so
# the text and fit gates pass and only the log_offset < header gate refuses.
make_region "$work/inside.bin" 20 'panic('
le32 $((header - 20 + 6)) |
    dd of="$work/inside.bin" bs=1 seek=24 conv=notrunc 2>/dev/null
expect_refusal "$work/inside.bin" 1 "a log inside the header"

# A valid header whose text is not a panic is not proof of a takeover.
make_region "$work/quiet.bin" "$header" 'all good here'
expect_refusal "$work/quiet.bin" 1 "non-panic text"

# Too small to hold a header at all.
head -c 40 /dev/zero >"$work/tiny.bin"
expect_refusal "$work/tiny.bin" 2 "a sub-header dump"

# Unreadable input is a read failure by name, not a bogus size report.
# (Root reads mode-000 files anyway, so only a non-root run can prove it.)
if [ "$(id -u)" != 0 ]; then
    head -c 4096 /dev/zero >"$work/unread.bin"
    chmod 000 "$work/unread.bin"
    _rc=0
    _out=$("$here"/panic-log.sh "$work/unread.bin" 2>"$work/unread.err") || _rc=$?
    chmod 644 "$work/unread.bin"
    if [ "$_rc" != 2 ] || [ -n "$_out" ] || ! grep -qF "cannot read" "$work/unread.err"; then
        echo "panic-log: FAIL: an unreadable dump gave rc=$_rc out='$_out'" >&2
        sed -n '1,5p' "$work/unread.err" >&2
        exit 1
    fi
    echo "panic-log: pass: an unreadable dump is refused by name rc=2"
fi

rm -rf "$work"
mkdir -p "$work"

# The decoder owns the size; reading it here keeps the fixture from agreeing
# with a stale copy after XNU's struct changes.
header=$(sed -n 's/^header=//p' "$here/panic-log.sh")
case $header in
''|*[!0-9]*) echo "panic-log-test: cannot read the header size" >&2; exit 1 ;;
esac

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
}

text='panic(cpu 0 caller 0xfffffff007a94a78): Assertion failed: foo.c:12'

make_region "$work/plain.bin" "$header" "$text"
got=$("$here"/panic-log.sh "$work/plain.bin")
echo "$got" | grep -qF "$text" ||
    { echo "panic-log: FAIL: the log did not print" >&2; exit 1; }
echo "$got" | grep -qF "version 5, flags 0x00000000" ||
    { echo "panic-log: FAIL: the header fields did not print" >&2; exit 1; }

# The log after the header, where a real one sits: debug_log_init() starts it at
# gPanicBase + sizeof(header), which is the same 169.
make_region "$work/gap.bin" $((header + 64)) "$text"
got=$("$here"/panic-log.sh "$work/gap.bin")
echo "$got" | grep -qF "$text" ||
    { echo "panic-log: FAIL: an offset log did not print" >&2; exit 1; }

# Linux pstore init on the next boot zaps the ramoops pmsg zone header
# (sig "DBGC", start=0, size=0): the first 12 bytes lose the XNU magic and
# version, the log fields and text must still print.
make_region "$work/zapped.bin" "$header" "$text"
printf '\104\102\107\103\0\0\0\0\0\0\0\0' |
    dd of="$work/zapped.bin" bs=1 conv=notrunc 2>/dev/null
got=$("$here"/panic-log.sh "$work/zapped.bin")
echo "$got" | grep -qF "$text" ||
    { echo "panic-log: FAIL: a pstore-zapped log did not print" >&2; exit 1; }

# A zeroed region is what a jump that never panicked leaves behind.
head -c 4096 /dev/zero >"$work/empty.bin"
"$here"/panic-log.sh "$work/empty.bin" >/dev/null 2>&1 &&
    { echo "panic-log: FAIL: a zeroed region was accepted" >&2; exit 1; }

# A header whose log runs past the dump is a short read, not text.
make_region "$work/cut.bin" "$header" "$text"
truncate -s $((header + 10)) "$work/cut.bin"
"$here"/panic-log.sh "$work/cut.bin" >/dev/null 2>&1 &&
    { echo "panic-log: FAIL: a truncated log was accepted" >&2; exit 1; }

# An offset inside the header points at header bytes, not the log. The
# length is patched to reach the panic text appended after the header, so
# the text and fit gates pass and only the log_offset < header gate refuses.
make_region "$work/inside.bin" 20 'panic('
le32 $((header - 20 + 6)) |
    dd of="$work/inside.bin" bs=1 seek=24 conv=notrunc 2>/dev/null
"$here"/panic-log.sh "$work/inside.bin" >/dev/null 2>&1 &&
    { echo "panic-log: FAIL: a log inside the header was accepted" >&2; exit 1; }

# A valid header whose text is not a panic is not proof of a takeover.
make_region "$work/quiet.bin" "$header" 'all good here'
"$here"/panic-log.sh "$work/quiet.bin" >/dev/null 2>&1 &&
    { echo "panic-log: FAIL: non-panic text was accepted" >&2; exit 1; }

# Too small to hold a header at all.
head -c 40 /dev/zero >"$work/tiny.bin"
"$here"/panic-log.sh "$work/tiny.bin" >/dev/null 2>&1 &&
    { echo "panic-log: FAIL: a 40-byte dump was accepted" >&2; exit 1; }

rm -rf "$work"
echo "panic-log: pass"
