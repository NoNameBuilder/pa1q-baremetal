#!/bin/sh
# Build the first-jump payload and check the Mach-O and its window layout.
#
#   ./test.sh
#
# Needs an aarch64 assembler/linker (CC defaults to clang) and a host C
# compiler (HOSTCC, defaults to cc). OUT (out/) names the build directory.
# Nothing here touches a phone, and nothing here boots QEMU.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${HOSTCC:-cc}

command -v "$cc" >/dev/null 2>&1 || { echo "payload: missing $cc" >&2; exit 1; }

mkdir -p "$out"
OUT="$out" "$here/build.sh" >"$out/build.log"
cat "$out/build.log"

flags="-std=c11 -O2 -Wall -Wextra -Werror -I$here -I$here/../adt -I$here/../window"
"$cc" $flags -o "$out/check" \
    "$here/check.c" "$here/../window/pa1q_window.c" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"
"$out/check" "$out/pa1q-test.macho" "$out/phone.bin"

# --- check-binary pins (round 4) -------------------------------------------
# The happy run above pins none of check's own words: a weakened CHECK, a
# moved channel or a changed rc would pass it silently. Each crafted input
# below isolates one clause and pins rc, the exact stdout line and an empty
# stderr (or the exact pass/usage line where the run succeeds).
patch8() { # $1 file $2 offset $3 byte
    _oct=$(printf '%03o' "$3")
    printf "\\$_oct" | dd of="$1" bs=1 seek="$2" count=1 conv=notrunc 2>/dev/null
}
patch32() { # $1 file $2 offset $3 value
    _i=0
    while [ "$_i" -lt 4 ]; do
        patch8 "$1" $((_i + $2)) $((($3 >> (8 * _i)) & 255))
        _i=$((_i + 1))
    done
}
patch64() { # $1 file $2 offset $3 value
    _i=0
    while [ "$_i" -lt 8 ]; do
        patch8 "$1" $((_i + $2)) $((($3 >> (8 * _i)) & 255))
        _i=$((_i + 1))
    done
}
check_fail() { # $1 label $2 macho $3 payload $4 exact FAIL line (no prefix)
    _rc=0
    "$out/check" "$2" "$3" >"$out/cf.log" 2>"$out/cf.err" || _rc=$?
    if [ "$_rc" != 1 ] || ! grep -qxF "FAIL: $4" "$out/cf.log" || [ -s "$out/cf.err" ]; then
        echo "payload: FAIL: $1 gave rc $_rc (want 1, FAIL: $4, stderr empty)" >&2
        sed -n '1,3p' "$out/cf.log" >&2
        sed -n '1,3p' "$out/cf.err" >&2
        exit 1
    fi
}
check_pass() { # $1 label $2 macho $3 payload $4 exact pass line
    _rc=0
    "$out/check" "$2" "$3" >"$out/cf.log" 2>"$out/cf.err" || _rc=$?
    if [ "$_rc" != 0 ] || [ "$(wc -l <"$out/cf.log")" != 1 ] || ! grep -qxF "$4" "$out/cf.log" || [ -s "$out/cf.err" ]; then
        echo "payload: FAIL: $1 gave rc $_rc (want 0, $4, stderr empty)" >&2
        sed -n '1,3p' "$out/cf.log" >&2
        sed -n '1,3p' "$out/cf.err" >&2
        exit 1
    fi
}
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 24 1
check_fail "header flags" "$out/patched.macho" "$out/phone.bin" \
    "the header flags word is zero"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 28 1
check_fail "header reserved" "$out/patched.macho" "$out/phone.bin" \
    "the header reserved word is zero"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 120 1
check_fail "register byte 120" "$out/patched.macho" "$out/phone.bin" \
    "the thread registers and CPSR are zero except pc"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 375 1
check_fail "register byte 375" "$out/patched.macho" "$out/phone.bin" \
    "the thread registers and CPSR are zero except pc"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 391 1
check_fail "CPSR byte 391" "$out/patched.macho" "$out/phone.bin" \
    "the thread registers and CPSR are zero except pc"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 384 1
check_fail "CPSR byte 384" "$out/patched.macho" "$out/phone.bin" \
    "the thread registers and CPSR are zero except pc"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 16383 1
check_fail "padding byte 16383" "$out/patched.macho" "$out/phone.bin" \
    "the header padding to the file offset is zero"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 392 1
check_fail "padding byte 392" "$out/patched.macho" "$out/phone.bin" \
    "the header padding to the file offset is zero"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 55 88
check_fail "segment name pad" "$out/patched.macho" "$out/phone.bin" \
    "the segment name is __TEXT zero padded"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 88 7
check_fail "maxprot" "$out/patched.macho" "$out/phone.bin" \
    "the segment maxprot is read+execute"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 100 1
check_fail "segment flags" "$out/patched.macho" "$out/phone.bin" \
    "the segment flags word is zero"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 92 7
check_fail "initprot" "$out/patched.macho" "$out/phone.bin" \
    "the segment is read+execute exactly"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch64 "$out/patched.macho" 56 4294971392
patch64 "$out/patched.macho" 376 4294971392
check_fail "link base" "$out/patched.macho" "$out/phone.bin" \
    "the segment is linked at 0x100000000"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch64 "$out/patched.macho" 376 4294967304
check_fail "entry offset" "$out/patched.macho" "$out/phone.bin" \
    "the entry is the segment's first byte"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch64 "$out/patched.macho" 64 8192
check_fail "span" "$out/patched.macho" "$out/phone.bin" \
    "the segment span is exactly the page-rounded payload"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch64 "$out/patched.macho" 72 12288
check_fail "file offset" "$out/patched.macho" "$out/phone.bin" \
    "the segment fields are read from the right offsets"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch64 "$out/patched.macho" 80 220
check_fail "file size" "$out/patched.macho" "$out/phone.bin" \
    "the segment fields are read from the right offsets"

cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 16 3
patch32 "$out/patched.macho" 20 432
patch32 "$out/patched.macho" 392 25
patch32 "$out/patched.macho" 396 72
patch64 "$out/patched.macho" 416 4296015872
patch64 "$out/patched.macho" 424 4096
patch64 "$out/patched.macho" 432 16384
patch32 "$out/patched.macho" 448 5
patch32 "$out/patched.macho" 452 5
check_fail "two segments" "$out/patched.macho" "$out/phone.bin" "one segment"

_ob=$(dd if="$out/phone.bin" bs=1 skip=227 count=1 2>/dev/null | od -An -tu1 | tr -d ' ')
cp "$out/phone.bin" "$out/flipped.bin"
patch8 "$out/flipped.bin" 227 $(((_ob + 1) % 256))
check_fail "last code byte" "$out/pa1q-test.macho" "$out/flipped.bin" \
    "the code is at the entry"

: >"$out/empty.macho"
check_fail "empty macho" "$out/empty.macho" "$out/phone.bin" "the Mach-O reads"

head -c 20 "$out/pa1q-test.macho" >"$out/trunc.macho"
check_fail "truncated macho" "$out/trunc.macho" "$out/phone.bin" "the Mach-O parses"

# Round-6: a 1-byte Mach-O reads (ftell 1 is not empty) and refuses at
# the parse, not the read.
head -c 1 "$out/pa1q-test.macho" >"$out/one.macho"
check_fail "one-byte macho" "$out/one.macho" "$out/phone.bin" "the Mach-O parses"

_rc=0
"$out/check" "$out/pa1q-test.macho" >"$out/cf.log" 2>"$out/cf.err" || _rc=$?
[ "$_rc" = 2 ] && [ ! -s "$out/cf.log" ] &&
    grep -qxF "usage: $out/check MACHO PAYLOAD.BIN" "$out/cf.err" || {
    echo "payload: FAIL: wrong-argc gave rc $_rc (want 2, usage on stderr only)" >&2
    exit 1
}

_rc=0
"$out/check" "$out/pa1q-test.macho" "$out/phone.bin" extra >"$out/cf.log" 2>"$out/cf.err" || _rc=$?
[ "$_rc" = 2 ] && [ ! -s "$out/cf.log" ] &&
    grep -qxF "usage: $out/check MACHO PAYLOAD.BIN" "$out/cf.err" || {
    echo "payload: FAIL: extra-argc gave rc $_rc (want 2, usage on stderr only)" >&2
    exit 1
}

check_pass "happy line" "$out/pa1q-test.macho" "$out/phone.bin" \
    "payload: pass (228 bytes, args at +16384)"

dd if=/dev/zero of="$out/p4096.bin" bs=4096 count=1 2>/dev/null
"$out/mkpayload" "$out/p4096.bin" "$out/p4096.macho" >"$out/cf.log" 2>&1 || {
    echo "payload: FAIL: mkpayload refused a 4096-byte payload" >&2; exit 1; }
check_pass "4096-byte payload" "$out/p4096.macho" "$out/p4096.bin" \
    "payload: pass (4096 bytes, args at +16384)"

# Round-11: one byte past a page -- align_up must still round up
# (alignment-2 in check.c would land the args inside the payload span).
dd if=/dev/zero of="$out/p4097.bin" bs=4097 count=1 2>/dev/null
"$out/mkpayload" "$out/p4097.bin" "$out/p4097.macho" >/dev/null 2>&1 || {
    echo "payload: FAIL: mkpayload refused a 4097-byte payload" >&2; exit 1; }
check_pass "4097-byte payload" "$out/p4097.macho" "$out/p4097.bin" \
    "payload: pass (4097 bytes, args at +16384)"

dd if=/dev/zero of="$out/p65536.bin" bs=65536 count=1 2>/dev/null
"$out/mkpayload" "$out/p65536.bin" "$out/p65536.macho" >"$out/cf.log" 2>&1 || {
    echo "payload: FAIL: mkpayload refused a 65536-byte payload" >&2; exit 1; }
check_pass "65536-byte payload" "$out/p65536.macho" "$out/p65536.bin" \
    "payload: pass (65536 bytes, args at +65536)"

# Round-6: a payload past 2^24 needs put32's top byte when the layout
# writes the args fields; a >>16 truncation there refuses the layout.
cp "$out/pa1q-test.macho" "$out/pbig.macho"
truncate -s 16777216 "$out/pbig.macho"
patch64 "$out/pbig.macho" 64 16760832
patch64 "$out/pbig.macho" 80 16760832
cp "$out/phone.bin" "$out/pbig.bin"
truncate -s 16760832 "$out/pbig.bin"
check_pass "16760832-byte payload" "$out/pbig.macho" "$out/pbig.bin" \
    "payload: pass (16760832 bytes, args at +16760832)"

cat >"$out/nullmalloc-check.c" <<'EOF'
#include <stddef.h>
#include <stdlib.h>
extern void *__libc_malloc(size_t);
void *malloc(size_t n)
{
    const char *at = getenv("PA1Q_FAIL_MALLOC_SIZE");
    if (at != NULL && n == (size_t)atoi(at)) return NULL;
    return __libc_malloc(n);
}
EOF
"$cc" -shared -fPIC -o "$out/nullmalloc-check.so" "$out/nullmalloc-check.c"
_msize=$(wc -c <"$out/pa1q-test.macho" | tr -d ' ')
_rc=0
PA1Q_FAIL_MALLOC_SIZE=$_msize LD_PRELOAD="$out/nullmalloc-check.so" \
    "$out/check" "$out/pa1q-test.macho" "$out/phone.bin" \
    >"$out/cf.log" 2>"$out/cf.err" || _rc=$?
[ "$_rc" = 1 ] && grep -qxF "FAIL: the Mach-O reads" "$out/cf.log" &&
    [ ! -s "$out/cf.err" ] || {
    echo "payload: FAIL: a failed Mach-O malloc gave rc $_rc (want 1, reads line)" >&2
    exit 1
}
# Round-6: the window allocation is the full default window
# (PA1Q_DEFAULT_WINDOW = 268435456): failing exactly that size refuses
# by name, so a halved allocation cannot pass unnoticed.
_rc=0
PA1Q_FAIL_MALLOC_SIZE=268435456 LD_PRELOAD="$out/nullmalloc-check.so" \
    "$out/check" "$out/pa1q-test.macho" "$out/phone.bin" \
    >"$out/cf.log" 2>"$out/cf.err" || _rc=$?
[ "$_rc" = 1 ] && grep -qxF "FAIL: a window" "$out/cf.log" &&
    [ ! -s "$out/cf.err" ] || {
    echo "payload: FAIL: a failed window malloc gave rc $_rc (want 1, window line)" >&2
    exit 1
}
echo "payload: pass: check binary pins (usage, channels, crafted inputs)"

# Round-5 source pins: check.c lines whose mutants are self-consistent
# on the happy fixture (the video array is both layout input and
# expectation; rev and version are both 2; a skipped last video word
# only shows on a tampered window). Only the exact line distinguishes
# them, so pin the line itself, as with boot.sh's env defaults. The
# mutated-copy expectations (misaligned 73, entry+code_size, initprot
# 1) likewise only fail against a window variant, so pin them here.
for _line in \
    '    uint64_t video[6] = {0x50000000ull, 0, 4320, 1080, 2400, 32};' \
    '        CHECK(rd16(args + 0x00) == 2 && rd16(args + 0x02) == 2,' \
    '        for (video_index = 0; video_index < 6; video_index++) {' \
    '        put32(copy + 20, 72 + 288 + 73);' \
    '        put64(copy + 104 + 272, kernel.base + code_size);' \
    '        put32(copy + 32 + 60, 1);' \
    '    return (uint16_t)(at[0] | ((uint16_t)at[1] << 8));' \
    '    static const uint8_t seed[64] = {0};' \
    '    static const uint64_t window_base = 0x40000000ull;' \
    '    params.memory_size = PA1Q_DEFAULT_WINDOW;' \
    '        CHECK(memcmp(args + 0x6c, "-v", 3) == 0, "boot_args commandLine is \"-v\"");' \
    '        CHECK(rd64(args + 0x470) == 0, "boot_args flags are zero");' \
    '            put32(copy + 16, 3);' \
    '    params.random_seed = seed;' \
    '    uint8_t adt[16384];' \
    '    CHECK(layout.phys_base == window_base, "the physical base is the window base");' \
    '    CHECK(layout.tree == layout.args + PA1Q_PAGE && layout.tree_size == adt_size,' \
    '        CHECK(rd64(args + 0x478) == PA1Q_DEFAULT_WINDOW,' \
    '        CHECK(pa1q_parse_kernel(image, 20, &mutated) == PA1Q_ERR_TRUNCATED,' \
    '        memset(copy + image_size, 0, 4096);' \
    '                     code + 8, code_size - 8) == 0,'
do
    grep -qxF -- "$_line" "$here/check.c" || {
        echo "payload: FAIL: check.c lost its exact line: $_line" >&2; exit 1; }
done
echo "payload: pass: check.c fixture and mutated-copy lines pinned"

# Round-5: a 1-byte fread is a short read, not success: read_all
# requires the full size, so the Mach-O reads refusal names it.
cat > "$out/onebyte.c" <<'EOF'
#include <stdio.h>
size_t fread(void *p, size_t s, size_t n, FILE *f)
{ (void)p; (void)s; (void)n; (void)f; return 1; }
EOF
"$cc" -shared -fPIC -o "$out/onebyte.so" "$out/onebyte.c"
_rc=0
LD_PRELOAD="$out/onebyte.so" \
    "$out/check" "$out/pa1q-test.macho" "$out/phone.bin" \
    >"$out/onebyte.log" 2>"$out/onebyte.err" || _rc=$?
[ "$_rc" = 1 ] && grep -qxF "FAIL: the Mach-O reads" "$out/onebyte.log" &&
    [ ! -s "$out/onebyte.err" ] || {
    echo "payload: FAIL: a 1-byte fread gave rc $_rc (want 1, reads line)" >&2
    sed -n '1,3p' "$out/onebyte.log" "$out/onebyte.err" >&2
    exit 1
}
echo "payload: pass: a short fread refuses as not-read"

# Round-5: read_all closes its file on success: under a
# 4-descriptor limit the second read still opens.
_rc=0
( ulimit -n 4; "$out/check" "$out/pa1q-test.macho" "$out/phone.bin" ) \
    >"$out/fd4check.log" 2>"$out/fd4check.err" || _rc=$?
[ "$_rc" = 0 ] && grep -qxF "payload: pass (228 bytes, args at +16384)" "$out/fd4check.log" &&
    [ ! -s "$out/fd4check.err" ] || {
    echo "payload: FAIL: a 4-descriptor check gave rc $_rc (want 0, pass line)" >&2
    sed -n '1,3p' "$out/fd4check.log" "$out/fd4check.err" >&2
    exit 1
}
echo "payload: pass: check closes each input before opening the next"

# mkpayload must refuse a short write by name, not report success with a
# truncated Mach-O (same /dev/full regression as adtgen and qemu-load).
# rc 1 pinned like the other generator tests: any-nonzero would also pass
# an fopen failure on an unwritable /dev/full, which never writes at all.
if [ ! -w /dev/full ]; then
    echo "payload: FAIL: /dev/full is not writable; the short-write case cannot run in this environment" >&2
    exit 1
fi
full_rc=0
"$out/mkpayload" "$out/phone.bin" /dev/full >"$out/full.log" 2>&1 || full_rc=$?
[ "$full_rc" = 1 ] || {
    echo "payload: FAIL: a write to /dev/full gave rc $full_rc, not 1" >&2
    exit 1
}
grep -qxF "/dev/full: cannot write" "$out/full.log" || {
    echo "payload: FAIL: mkpayload gave the wrong refusal for /dev/full" >&2
    exit 1
}
echo "payload: pass: mkpayload refuses /dev/full"

# mkpayload must refuse an empty payload and one past its size cap by name:
# either would otherwise be wrapped with a vmsize that does not hold it.
: > "$out/empty.bin"
empty_rc=0
"$out/mkpayload" "$out/empty.bin" "$out/empty.macho" >"$out/empty.log" 2>&1 || empty_rc=$?
[ "$empty_rc" = 1 ] || {
    echo "payload: FAIL: mkpayload accepted an empty payload (rc $empty_rc)" >&2
    exit 1
}
grep -qxF "$out/empty.bin: not a payload of 1..65536 bytes" "$out/empty.log" || {
    echo "payload: FAIL: mkpayload gave the wrong refusal for an empty payload" >&2
    exit 1
}
dd if=/dev/zero of="$out/big.bin" bs=65537 count=1 2>/dev/null
big_rc=0
"$out/mkpayload" "$out/big.bin" "$out/big.macho" >"$out/big.log" 2>&1 || big_rc=$?
[ "$big_rc" = 1 ] || {
    echo "payload: FAIL: mkpayload accepted an oversize payload (rc $big_rc)" >&2
    exit 1
}
grep -qxF "$out/big.bin: not a payload of 1..65536 bytes" "$out/big.log" || {
    echo "payload: FAIL: mkpayload gave the wrong refusal for an oversize payload" >&2
    exit 1
}
echo "payload: pass: mkpayload refuses empty and oversize payloads"

# --- build.sh and mkpayload refusal pins -----------------------------------
# Each fake below makes one named guard the only thing that can refuse, so
# deleting or weakening that guard turns a pinned rc1 into rc0 (or a
# different message), never into the same pass.

# The build's own stdout line, exact: the code and Mach-O byte counts.
grep -qxF "payload: 228 bytes of code, 16612 bytes Mach-O" "$out/build.log" || {
    echo "payload: FAIL: build.sh printed the wrong summary line" >&2; exit 1; }
# That summary is the ONLY stdout line: the tool loop must stay quiet
# (command -v output discarded), or stdout consumers see tool paths.
[ "$(wc -l <"$out/build.log" | tr -d ' ')" = 1 ] || {
    echo "payload: FAIL: build.sh stdout is not only its summary line" >&2; exit 1; }

# Intermediate dumps are build scratch, not outputs.
if [ -e "$out/phone.dump" ] || [ -e "$out/phone.hex" ]; then
    echo "payload: FAIL: phone.dump/phone.hex survived a successful build" >&2; exit 1
fi

# The assembled program, golden: any semantic edit to phone.S (a deleted
# guard, a changed colour, row count, EL/cmp constant, the final branch)
# changes these bytes. 228 bytes, sha256 of the image built above.
[ "$(wc -c <"$out/phone.bin" | tr -d ' ')" = 228 ] || {
    echo "payload: FAIL: phone.bin is not 228 bytes" >&2; exit 1; }
[ "$(sha256sum "$out/phone.bin" | cut -d' ' -f1)" = \
  "957191ff7f5efecaeb383a828c4fccbf80147bb6e0ac5a57c380065bafd4dd8c" ] || {
    echo "payload: FAIL: phone.bin bytes differ from the golden payload" >&2; exit 1; }

# The elf entry and the Mach-O pc are the same link address, on purpose:
# build.sh links at vmaddr and macho.c duplicates the constant, so only
# comparing the two products catches the copies drifting apart.
elf_entry=$(od -An -j 24 -N 8 -tx8 "$out/phone.elf" | tr -d ' \n')
macho_pc=$(od -An -j 376 -N 8 -tx8 "$out/pa1q-test.macho" | tr -d ' \n')
[ "$elf_entry" = "0000000100000000" ] || {
    echo "payload: FAIL: phone.elf entry is $elf_entry, want the 0x100000000 link address" >&2; exit 1; }
[ "$macho_pc" = "$elf_entry" ] || {
    echo "payload: FAIL: Mach-O pc $macho_pc does not match phone.elf entry $elf_entry" >&2; exit 1; }

fakebin="$out/fakebin"
mkdir -p "$fakebin"
real_od=$(command -v od); real_grep=$(command -v grep)

# A missing named tool refuses by name at rc1, not as a shell 127 later.
rc=0
CC="$fakebin/no-such-cc" OUT="$fakebin/out-cc" "$here/build.sh" >"$fakebin/cc.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -qxF "payload: missing $fakebin/no-such-cc" "$fakebin/cc.log" || {
    echo "payload: FAIL: a missing CC gave rc $rc or the wrong message" >&2; sed -n '1,3p' "$fakebin/cc.log" >&2; exit 1; }

# One fake objcopy per case: it writes a chosen payload to its last argument
# (the phone.bin path) and succeeds, so build.sh's own checks must refuse.
make_objcopy() {
    {
        echo '#!/bin/sh'
        echo 'for a in "$@"; do last=$a; done'
        printf "printf '%s' > \"\$last\"\n" "$2"
    } > "$1"
    chmod +x "$1"
}
objcopy_case() {
    # $1 name, $2 payload printf format, $3 want message
    make_objcopy "$fakebin/objcopy-$1" "$2"
    rm -rf "$fakebin/out-$1"
    rc=0
    OBJCOPY="$fakebin/objcopy-$1" OUT="$fakebin/out-$1" "$here/build.sh" \
        >"$fakebin/$1.log" 2>&1 || rc=$?
    if [ "$rc" != 1 ] || ! grep -qxF "$3" "$fakebin/$1.log" || [ -e "$fakebin/out-$1/pa1q-test.macho" ]; then
        echo "payload: FAIL: objcopy case $1 gave rc $rc, want rc1 '$3' and no macho" >&2
        sed -n '1,3p' "$fakebin/$1.log" >&2; exit 1
    fi
}
# Empty payload.
objcopy_case empty '' "payload: FAIL: the payload is empty"
# An unresolved branch word (0x14000000 little-endian).
objcopy_case branch '\000\000\000\024' "payload: FAIL: the payload has an unresolved branch"
# A literal of the link address + 0x40 (the .quad halt shape).
objcopy_case linkaddr '@\000\000\000\001\000\000\000' "payload: FAIL: the payload holds its link address"
# An unresolved bl (0x94000000 little-endian), not only b.
objcopy_case blbranch '\000\000\000\224' "payload: FAIL: the payload has an unresolved branch"
# The link address crosses the 16-byte dump line: flattening must join
# the lines before the literal check, or the pattern splits across it.
objcopy_case crossline '\000\000\000\000\000\000\000\000\000\000\000\000@\000\000\000\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000' "payload: FAIL: the payload holds its link address"
# A repeated dump line: od -v must print both copies for the join to
# see the literal spanning the boundary.
objcopy_case repeatline '\001\000\000\000\000\000\000\000\000\000\000\000@\000\000\000\001\000\000\000\000\000\000\000\000\000\000\000@\000\000\000' "payload: FAIL: the payload holds its link address"
# The link address mid-payload, not at the start: the check searches
# the whole flattened dump, unanchored.
objcopy_case midlink 'ABCDEFGH@\000\000\000\001\000\000\000' "payload: FAIL: the payload holds its link address"
# A nibble-shifted lookalike is NOT a link address: hex 1234500010000006
# ends in the suffix shape at offset 5, but no byte-aligned
# 00 01 00 00 00 subsequence exists, so the build must accept it
# (the suffix needs six hex chars = three whole low bytes).
make_objcopy "$fakebin/objcopy-nibble" '\022\064\120\000\020\000\000\006'
rm -rf "$fakebin/out-nibble"
rc=0
OBJCOPY="$fakebin/objcopy-nibble" OUT="$fakebin/out-nibble" "$here/build.sh" \
    >"$fakebin/nibble.log" 2>&1 || rc=$?
[ "$rc" = 0 ] && [ -s "$fakebin/out-nibble/pa1q-test.macho" ] || {
    echo "payload: FAIL: a nibble-shifted non-linkaddr payload was refused (rc $rc)" >&2
    sed -n '1,3p' "$fakebin/nibble.log" >&2; exit 1; }
echo "payload: pass: a nibble-shifted lookalike does not trip the linkaddr guard"
# The branch refusal writes nothing to stdout (grep -q): the match
# text stays in the dump file, stderr carries the refusal alone.
rm -rf "$fakebin/out-branchstdout"
rc=0
OBJCOPY="$fakebin/objcopy-branch" OUT="$fakebin/out-branchstdout" "$here/build.sh" \
    >"$fakebin/branch.stdout" 2>"$fakebin/branch.stderr" || rc=$?
[ "$rc" = 1 ] && [ ! -s "$fakebin/branch.stdout" ] &&
    grep -qxF "payload: FAIL: the payload has an unresolved branch" "$fakebin/branch.stderr" || {
    echo "payload: FAIL: branch refusal gave rc $rc or polluted stdout" >&2; exit 1; }
# The linkaddr refusal is quiet too: its grep must stay -q, or the
# matched hex line leaks to stdout (merged-stream cases cannot see it).
rm -rf "$fakebin/out-linkstdout"
rc=0
OBJCOPY="$fakebin/objcopy-linkaddr" OUT="$fakebin/out-linkstdout" "$here/build.sh" \
    >"$fakebin/link.stdout" 2>"$fakebin/link.stderr" || rc=$?
[ "$rc" = 1 ] && [ ! -s "$fakebin/link.stdout" ] &&
    grep -qxF "payload: FAIL: the payload holds its link address" "$fakebin/link.stderr" || {
    echo "payload: FAIL: linkaddr refusal gave rc $rc or polluted stdout" >&2; exit 1; }
# phone.hex is truncated each build: a refused first build leaves the
# linkaddr hex behind, and a clean rebuild in the same OUT must not
# read the stale hex back as its own payload.
rm -rf "$fakebin/out-twice"
rc=0
OBJCOPY="$fakebin/objcopy-linkaddr" OUT="$fakebin/out-twice" "$here/build.sh" \
    >"$fakebin/twice1.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && [ -e "$fakebin/out-twice/phone.hex" ] || {
    echo "payload: FAIL: the refused first build left no phone.hex (rc $rc)" >&2; exit 1; }
rc=0
OUT="$fakebin/out-twice" "$here/build.sh" >"$fakebin/twice2.log" 2>&1 || rc=$?
[ "$rc" = 0 ] && [ -s "$fakebin/out-twice/pa1q-test.macho" ] || {
    echo "payload: FAIL: the clean rebuild over a stale phone.hex gave rc $rc" >&2; exit 1; }
echo "payload: pass: linkaddr refusal is stdout-quiet and phone.hex truncates"

# Stateful PATH fakes for od/tr/grep, which build.sh calls by bare name.
# $1 dir, $2 tool, $3 fail-on-call (0 = always fail)
make_path_fake() {
    mkdir -p "$fakebin/$1"
    {
        echo '#!/bin/sh'
        echo "n=\$(cat \"$fakebin/$1.n\" 2>/dev/null || echo 0)"
        echo 'n=$((n + 1)); echo $n > "'"$fakebin/$1.n"'"'
        if [ "$3" = 0 ]; then
            echo "exit ${4:-1}"
        else
            echo "if [ \"\$n\" -lt $3 ]; then exec $(command -v "$2") \"\$@\"; fi"
            echo "exit ${4:-1}"
        fi
    } > "$fakebin/$1/$2"
    chmod +x "$fakebin/$1/$2"
}
path_case() {
    # $1 label, $2 tool dir, $3 want message
    rc=0
    PATH="$fakebin/$2:$PATH" OUT="$fakebin/out-$1" "$here/build.sh" \
        >"$fakebin/$1.log" 2>&1 || rc=$?
    if [ "$rc" != 1 ] || ! grep -qxF "$3" "$fakebin/$1.log"; then
        echo "payload: FAIL: path-fake case $1 gave rc $rc, want rc1 '$3'" >&2
        sed -n '1,3p' "$fakebin/$1.log" >&2; exit 1
    fi
}
make_path_fake od1 od 0
path_case od1 od1 "payload: FAIL: cannot dump the payload"
make_path_fake od2 od 2
path_case od2 od2 "payload: FAIL: cannot dump the payload"
make_path_fake tr1 tr 0
path_case tr1 tr1 "payload: FAIL: cannot flatten the payload dump"
make_path_fake grep1 grep 1 2
path_case grep1 grep1 "payload: FAIL: cannot check the payload (grep exit 2)"
make_path_fake grep2 grep 2 2
path_case grep2 grep2 "payload: FAIL: cannot check the payload (grep exit 2)"
# Exit 3 on the FIRST grep only, real grep after: the branch-check
# case's catch-all must refuse there. An always-exit-3 fake is masked
# by the identical second refusal at the linkaddr grep.
mkdir -p "$fakebin/grepfirst3"
rm -f "$fakebin/grepfirst3.n"
{
    echo '#!/bin/sh'
    echo "n=\$(cat \"$fakebin/grepfirst3.n\" 2>/dev/null || echo 0)"
    echo 'n=$((n + 1)); echo $n > "'"$fakebin/grepfirst3.n"'"'
    echo 'if [ "$n" = 1 ]; then exit 3; fi'
    echo "exec $real_grep \"\$@\""
} > "$fakebin/grepfirst3/grep"
chmod +x "$fakebin/grepfirst3/grep"
path_case grepfirst3 grepfirst3 "payload: FAIL: cannot check the payload (grep exit 3)"
echo "payload: pass: build.sh guards refuse by name under fake tools"

# Round-2 pins: the rest of the tool loop by name, exact tool argv via
# logging delegate fakes, and nested OUT creation.
missing_case() { # $1 var name, $2 missing value
    rm -rf "$fakebin/out-miss-$1"
    rc=0
    env "$1=$2" OUT="$fakebin/out-miss-$1" "$here/build.sh" \
        >"$fakebin/miss-$1.log" 2>&1 || rc=$?
    [ "$rc" = 1 ] && grep -qxF "payload: missing $2" "$fakebin/miss-$1.log" || {
        echo "payload: FAIL: missing $1 gave rc $rc or the wrong message" >&2
        sed -n '1,3p' "$fakebin/miss-$1.log" >&2; exit 1; }
    [ ! -e "$fakebin/out-miss-$1" ] || {
        echo "payload: FAIL: missing $1 still created the output directory" >&2; exit 1; }
}
missing_case LD "$fakebin/no-such-ld"
missing_case OBJCOPY "$fakebin/no-such-objcopy"
missing_case HOSTCC "$fakebin/no-such-hostcc"

farm=$fakebin/farm
make_farm() { # <excluded bare tool>
    rm -rf "$farm"
    mkdir -p "$farm"
    for t in dirname mkdir rm wc clang ld.lld llvm-objcopy cc od tr grep as ld; do
        [ "$t" = "$1" ] || ln -s "$(command -v "$t")" "$farm/$t"
    done
}
for tool in od tr grep; do
    make_farm "$tool"
    rm -rf "$fakebin/out-no-$tool"
    rc=0
    PATH="$farm" OUT="$fakebin/out-no-$tool" "$here/build.sh" \
        >"$fakebin/no-$tool.log" 2>&1 || rc=$?
    [ "$rc" = 1 ] && grep -qxF "payload: missing $tool" "$fakebin/no-$tool.log" || {
        echo "payload: FAIL: missing $tool gave rc $rc or the wrong message" >&2
        sed -n '1,3p' "$fakebin/no-$tool.log" >&2; exit 1; }
    [ ! -e "$fakebin/out-no-$tool" ] || {
        echo "payload: FAIL: missing $tool still created the output directory" >&2; exit 1; }
done
echo "payload: pass: every build.sh tool-loop entry refuses by name"

: > "$fakebin/argv.log"
cat > "$fakebin/logcc" <<EOF
#!/bin/sh
echo "cc \$@" >> "$fakebin/argv.log"
exec $(command -v clang) "\$@"
EOF
cat > "$fakebin/logld" <<EOF
#!/bin/sh
echo "ld \$@" >> "$fakebin/argv.log"
exec $(command -v ld.lld) "\$@"
EOF
cat > "$fakebin/logobjcopy" <<EOF
#!/bin/sh
echo "objcopy \$@" >> "$fakebin/argv.log"
exec $(command -v llvm-objcopy) "\$@"
EOF
cat > "$fakebin/loghostcc" <<EOF
#!/bin/sh
echo "hostcc \$@" >> "$fakebin/argv.log"
exec $(command -v cc) "\$@"
EOF
chmod +x "$fakebin/logcc" "$fakebin/logld" "$fakebin/logobjcopy" "$fakebin/loghostcc"
rc=0
CC="$fakebin/logcc" LD="$fakebin/logld" OBJCOPY="$fakebin/logobjcopy" \
    HOSTCC="$fakebin/loghostcc" OUT="$fakebin/deep/a/b" "$here/build.sh" \
    >"$fakebin/argv.log.out" 2>&1 || rc=$?
[ "$rc" = 0 ] || { echo "payload: FAIL: logging-fake build gave rc $rc" >&2;
    sed -n '1,5p' "$fakebin/argv.log.out" >&2; exit 1; }
[ -s "$fakebin/deep/a/b/pa1q-test.macho" ] || {
    echo "payload: FAIL: nested OUT build made no Mach-O" >&2; exit 1; }
grep -qF "cc --target=aarch64-linux-gnu -Wall -Wextra -Werror -c -nostdlib -ffreestanding -fno-pic -o $fakebin/deep/a/b/phone.o $here/phone.S" "$fakebin/argv.log" || {
    echo "payload: FAIL: assembler argv changed" >&2; cat "$fakebin/argv.log" >&2; exit 1; }
grep -qF "ld -Ttext=0x100000000 -o $fakebin/deep/a/b/phone.elf $fakebin/deep/a/b/phone.o" "$fakebin/argv.log" || {
    echo "payload: FAIL: linker argv changed" >&2; cat "$fakebin/argv.log" >&2; exit 1; }
grep -qF "objcopy -O binary $fakebin/deep/a/b/phone.elf $fakebin/deep/a/b/phone.bin" "$fakebin/argv.log" || {
    echo "payload: FAIL: objcopy argv changed" >&2; cat "$fakebin/argv.log" >&2; exit 1; }
grep -qF "hostcc -O2 -Wall -Wextra -Werror -o $fakebin/deep/a/b/mkpayload $here/macho.c" "$fakebin/argv.log" || {
    echo "payload: FAIL: host compiler argv changed" >&2; cat "$fakebin/argv.log" >&2; exit 1; }
echo "payload: pass: tool argv exact, nested OUT created"

# Round-3 pins: set -e, the default OUT, and the HOSTCC default.
# A failing assembler must stop the build even when OUT already holds
# a valid stale payload set: without -e the stale bytes embed silently.
staleout=$fakebin/out-stalee
mkdir -p "$staleout"
rm -f "$staleout/pa1q-test.macho"
cp "$out/phone.o" "$out/phone.elf" "$out/phone.bin" "$staleout/"
printf '#!/bin/sh\nexit 1\n' > "$fakebin/failcc"
chmod +x "$fakebin/failcc"
rc=0
CC="$fakebin/failcc" OUT="$staleout" "$here/build.sh" \
    >"$fakebin/stalee.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && [ ! -e "$staleout/pa1q-test.macho" ] &&
    ! grep -q "bytes of code" "$fakebin/stalee.log" || {
    echo "payload: FAIL: a failing assembler over a stale OUT gave rc $rc (want 1, no macho, no summary)" >&2
    sed -n '1,3p' "$fakebin/stalee.log" >&2; exit 1; }
echo "payload: pass: a failing assembler stops the build over a stale OUT"

# No OUT names the build's own out/ (the documented push path).
rm -f "$here/out/pa1q-test.macho"
rm -rf "$here/out2"
rc=0
env -u OUT "$here/build.sh" >"$fakebin/defaultout.log" 2>&1 || rc=$?
[ "$rc" = 0 ] && [ -s "$here/out/pa1q-test.macho" ] || {
    echo "payload: FAIL: a build without OUT gave rc $rc or made no out/pa1q-test.macho" >&2
    sed -n '1,3p' "$fakebin/defaultout.log" >&2; exit 1; }
echo "payload: pass: a build without OUT writes out/pa1q-test.macho"

# An explicitly empty OUT defaults the same way (`:-`, not `-`):
# `${OUT-...}` would mkdir '' and refuse.
rm -f "$here/out/pa1q-test.macho"
rc=0
OUT= "$here/build.sh" >"$fakebin/emptyout.log" 2>&1 || rc=$?
[ "$rc" = 0 ] && [ -s "$here/out/pa1q-test.macho" ] || {
    echo "payload: FAIL: a build with empty OUT gave rc $rc or made no out/pa1q-test.macho" >&2
    sed -n '1,3p' "$fakebin/emptyout.log" >&2; exit 1; }
echo "payload: pass: a build with empty OUT writes out/pa1q-test.macho"

# HOSTCC defaults to the host cc: with CC an absolute clang and no
# bare clang in PATH, the host compiler still resolves by its own name.
make_farm clang
clang_abs=$(command -v clang)
rc=0
PATH="$farm" CC="$clang_abs" OUT="$fakebin/out-hostcc" \
    "$here/build.sh" >"$fakebin/hostcc.log" 2>&1 || rc=$?
[ "$rc" = 0 ] && [ -s "$fakebin/out-hostcc/pa1q-test.macho" ] || {
    echo "payload: FAIL: the HOSTCC default with an absolute CC and no bare clang gave rc $rc" >&2
    sed -n '1,3p' "$fakebin/hostcc.log" >&2; exit 1; }
echo "payload: pass: HOSTCC defaults to cc beside an absolute-path CC"

# Empty tool vars default too (`:-`, not `-`): CC=, LD= and OBJCOPY=
# each fall back to their tool, or the tool check refuses the empty
# name as missing.
for _var in CC LD OBJCOPY; do
    rm -rf "$fakebin/out-empty-$_var"
    rc=0
    env "$_var=" OUT="$fakebin/out-empty-$_var" "$here/build.sh" \
        >"$fakebin/empty-$_var.log" 2>&1 || rc=$?
    [ "$rc" = 0 ] && [ -s "$fakebin/out-empty-$_var/pa1q-test.macho" ] || {
        echo "payload: FAIL: empty $_var gave rc $rc (want 0 and a Mach-O)" >&2
        sed -n '1,3p' "$fakebin/empty-$_var.log" >&2; exit 1; }
done
echo "payload: pass: empty CC, LD and OBJCOPY default to their tools"

# --- mkpayload pins ---------------------------------------------------------
mk="$out/mkpayload"

# Every diagnostic goes to stderr, stdout stays empty, and the usage
# line is exact (argv0 as invoked): a channel swap or a truncated
# usage text passes every merged-stream pin above.
channel_case() { # $1 label, $2 want rc, $3 want stderr line, rest: argv
    label=$1; want_rc=$2; want_err=$3; shift 3
    rc=0
    "$mk" "$@" >"$fakebin/$label.out" 2>"$fakebin/$label.err" || rc=$?
    [ "$rc" = "$want_rc" ] && [ ! -s "$fakebin/$label.out" ] &&
        grep -qxF "$want_err" "$fakebin/$label.err" || {
        echo "payload: FAIL: mkpayload channel case $label gave rc $rc (want $want_rc), stdout/stderr wrong" >&2
        sed -n '1,3p' "$fakebin/$label.err" >&2; exit 1; }
}
channel_case usage 2 "usage: $mk PAYLOAD.BIN OUT.MACHO"
channel_case missingerr 1 "$fakebin/absent.bin: not a payload of 1..65536 bytes" \
    "$fakebin/absent.bin" "$fakebin/x.macho"
channel_case noouterr 1 "$fakebin/no-dir/x.macho: cannot write" \
    "$out/phone.bin" "$fakebin/no-dir/x.macho"
echo "payload: pass: mkpayload diagnostics are exact on stderr, stdout empty"

# The output opens truncating ("wb"): a longer existing file at the
# same path is replaced whole, never appended to (build.sh reuses the
# path every build).
dd if=/dev/zero of="$fakebin/prefill.macho" bs=20000 count=1 2>/dev/null
"$mk" "$out/phone.bin" "$fakebin/prefill.macho" >/dev/null 2>&1 || {
    echo "payload: FAIL: mkpayload over a prefilled output refused" >&2; exit 1; }
[ "$(wc -c <"$fakebin/prefill.macho" | tr -d ' ')" = 16612 ] || {
    echo "payload: FAIL: mkpayload over a prefilled output gave size $(wc -c <"$fakebin/prefill.macho"), want 16612" >&2; exit 1; }
echo "payload: pass: mkpayload truncates a longer existing output"

# argc: no arguments and an extra argument both refuse at rc2 with usage.
rc=0; "$mk" >"$fakebin/argc.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && grep -q "usage:" "$fakebin/argc.log" || {
    echo "payload: FAIL: mkpayload with no arguments gave rc $rc, want 2" >&2; exit 1; }
rc=0; "$mk" "$out/phone.bin" "$fakebin/x.macho" extra >"$fakebin/argc3.log" 2>&1 || rc=$?
[ "$rc" = 2 ] && grep -q "usage:" "$fakebin/argc3.log" || {
    echo "payload: FAIL: mkpayload with an extra argument gave rc $rc, want 2" >&2; exit 1; }

# A missing input refuses at rc1 by name, not as a crash.
rc=0; "$mk" "$fakebin/absent.bin" "$fakebin/x.macho" >"$fakebin/missing.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -qxF "$fakebin/absent.bin: not a payload of 1..65536 bytes" "$fakebin/missing.log" || {
    echo "payload: FAIL: mkpayload on a missing input gave rc $rc or the wrong message" >&2; exit 1; }

# Exactly at the cap is accepted (the oversize pin above is one past it).
dd if=/dev/zero of="$fakebin/max.bin" bs=65536 count=1 2>/dev/null
"$mk" "$fakebin/max.bin" "$fakebin/max.macho" >/dev/null 2>&1 || {
    echo "payload: FAIL: mkpayload refused a payload of exactly 65536 bytes" >&2; exit 1; }
[ "$(wc -c <"$fakebin/max.macho" | tr -d ' ')" = 81920 ] || {
    echo "payload: FAIL: the 65536-byte Mach-O is the wrong size" >&2; exit 1; }

# The segment vmsize rounds the payload up to whole pages, exactly:
# one page per started page (LC_SEGMENT_64 vmsize at Mach-O offset 64).
# Lengths at and just past a page edge pin both rounding directions.
vmsize_case() { # $1 payload bytes, $2 want vmsize hex (od -tx8 form)
    dd if=/dev/zero of="$fakebin/v$1.bin" bs=$1 count=1 2>/dev/null
    "$mk" "$fakebin/v$1.bin" "$fakebin/v$1.macho" >/dev/null 2>&1 || {
        echo "payload: FAIL: mkpayload refused a $1-byte payload" >&2; exit 1; }
    vgot=$(od -An -j 64 -N 8 -tx8 "$fakebin/v$1.macho" | tr -d ' \n')
    [ "$vgot" = "$2" ] || {
        echo "payload: FAIL: a $1-byte payload got vmsize $vgot, want $2" >&2; exit 1; }
}
vmsize_case 1 0000000000001000
vmsize_case 4096 0000000000001000
vmsize_case 4097 0000000000002000
vmax=$(od -An -j 64 -N 8 -tx8 "$fakebin/max.macho" | tr -d ' \n')
[ "$vmax" = 0000000000010000 ] || {
    echo "payload: FAIL: a 65536-byte payload got vmsize $vmax, want 0x10000" >&2; exit 1; }
echo "payload: pass: segment vmsize rounds to whole pages exactly"

# An output in a missing directory refuses at rc1 by name, not as a crash.
rc=0; "$mk" "$out/phone.bin" "$fakebin/no-dir/x.macho" >"$fakebin/noout.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -qxF "$fakebin/no-dir/x.macho: cannot write" "$fakebin/noout.log" || {
    echo "payload: FAIL: mkpayload to a missing directory gave rc $rc or the wrong message" >&2; exit 1; }

# A directory as the output or as the input refuses at rc1 by name too
# (fopen of a directory fails for "wb" and reads nothing for "rb"), and
# check refuses a directory Mach-O or payload the same way.
mkdir -p "$fakebin/adir"
rc=0; "$mk" "$out/phone.bin" "$fakebin/adir" >"$fakebin/dirout.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -qxF "$fakebin/adir: cannot write" "$fakebin/dirout.log" || {
    echo "payload: FAIL: mkpayload to a directory gave rc $rc or the wrong message" >&2; exit 1; }
rc=0; "$mk" "$fakebin/adir" "$fakebin/adir.macho" >"$fakebin/dirin.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && [ ! -e "$fakebin/adir.macho" ] &&
    grep -qxF "$fakebin/adir: not a payload of 1..65536 bytes" "$fakebin/dirin.log" || {
    echo "payload: FAIL: mkpayload from a directory gave rc $rc or the wrong message" >&2; exit 1; }
rc=0; "$out/check" "$fakebin/adir" "$out/phone.bin" >"$fakebin/dircheck.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -qxF "FAIL: the Mach-O reads" "$fakebin/dircheck.log" || {
    echo "payload: FAIL: check on a directory Mach-O gave rc $rc or the wrong message" >&2; exit 1; }
echo "payload: pass: mkpayload and check refuse directory paths by name"

# Round-3 determinism: the same payload bytes in give the same Mach-O
# bytes out across runs, timezones and umasks (the header is a memset
# plus fixed fields, no clock, hash order or padding leak), and check
# accepts both. A random-content 65536-byte payload rides along.
head -c 65536 /dev/urandom > "$fakebin/rand.bin"
"$mk" "$fakebin/rand.bin" "$fakebin/rand1.macho"
( umask 077; TZ=Pacific/Kiritimati LANG=C "$mk" "$fakebin/rand.bin" "$fakebin/rand2.macho" )
cmp -s "$fakebin/rand1.macho" "$fakebin/rand2.macho" || {
    echo "payload: FAIL: mkpayload bytes differ across env/umask" >&2; exit 1; }
"$out/check" "$fakebin/rand1.macho" "$fakebin/rand.bin" >/dev/null || {
    echo "payload: FAIL: check rejects the random-payload Mach-O" >&2; exit 1; }
echo "payload: pass: mkpayload bytes are deterministic across env and umask"

# Short read: fread returns nothing for a file fseek/ftell sized fine
# (a sysfs-style short read). The read check must refuse, and no Mach-O
# may appear: the output is opened only after the payload reads whole.
cat > "$fakebin/short.c" <<'EOF'
#include <stdio.h>
size_t fread(void *p, size_t s, size_t n, FILE *f)
{ (void)p; (void)s; (void)n; (void)f; return 0; }
EOF
"$cc" -shared -fPIC -o "$fakebin/short.so" "$fakebin/short.c"
rc=0; LD_PRELOAD="$fakebin/short.so" "$mk" "$out/phone.bin" "$fakebin/short.macho" \
    >"$fakebin/short.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && [ ! -e "$fakebin/short.macho" ] && grep -q "not a payload" "$fakebin/short.log" || {
    echo "payload: FAIL: a short payload read gave rc $rc (want 1, no macho)" >&2; exit 1; }

# Write-side faults, one per stdio call mkpayload makes: the header fwrite,
# the payload fwrite, and fclose. Each must turn into rc1 `cannot write`;
# the header fault additionally leaves a zero-length output.
cat > "$fakebin/fault.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
static size_t (*real_write)(const void *, size_t, size_t, FILE *);
static int (*real_close)(FILE *);
static int calls;
size_t fwrite(const void *p, size_t s, size_t n, FILE *f)
{
    const char *at = getenv("PA1Q_FAIL_FWRITE_AT");
    if (real_write == NULL) real_write = dlsym(RTLD_NEXT, "fwrite");
    calls++;
    if (at != NULL && calls == atoi(at)) return 0;
    return real_write(p, s, n, f);
}
int fclose(FILE *f)
{
    const char *at = getenv("PA1Q_FAIL_FCLOSE");
    if (real_close == NULL) real_close = dlsym(RTLD_NEXT, "fclose");
    if (at != NULL && at[0] == '1') return EOF;
    return real_close(f);
}
EOF
"$cc" -shared -fPIC -o "$fakebin/fault.so" "$fakebin/fault.c" -ldl
fault_case() {
    # $1 label, $2 env assignment, $3 want output size or -1 for any
    rc=0
    env "$2" LD_PRELOAD="$fakebin/fault.so" "$mk" "$out/phone.bin" "$fakebin/$1.macho" \
        >"$fakebin/$1.log" 2>&1 || rc=$?
    size=$(wc -c <"$fakebin/$1.macho" 2>/dev/null | tr -d ' ' || echo missing)
    if [ "$rc" != 1 ] || ! grep -qxF "$fakebin/$1.macho: cannot write" "$fakebin/$1.log" ||
       { [ "$3" != -1 ] && [ "$size" != "$3" ]; }; then
        echo "payload: FAIL: fault case $1 gave rc $rc size $size, want rc1 cannot-write" >&2
        exit 1
    fi
}
fault_case fw1 PA1Q_FAIL_FWRITE_AT=1 0
fault_case fw2 PA1Q_FAIL_FWRITE_AT=2 16384
fault_case fc PA1Q_FAIL_FCLOSE=1 -1
echo "payload: pass: mkpayload pins argc, boundaries, short reads and write faults"

# Partial writes (return 1, neither 0 nor the full count) must refuse
# too: checking `!= 0` instead of `== length` would report success
# with a headerless or payload-less Mach-O the window parser refuses.
cat > "$fakebin/part.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
static size_t (*real_write)(const void *, size_t, size_t, FILE *);
static int calls;
size_t fwrite(const void *p, size_t s, size_t n, FILE *f)
{
    const char *at = getenv("PA1Q_PARTIAL_FWRITE_AT");
    if (real_write == NULL) real_write = dlsym(RTLD_NEXT, "fwrite");
    calls++;
    if (at != NULL && calls == atoi(at)) return 1;
    return real_write(p, s, n, f);
}
EOF
"$cc" -shared -fPIC -o "$fakebin/part.so" "$fakebin/part.c" -ldl
partial_case() { # $1 label, $2 call number
    rc=0
    env "PA1Q_PARTIAL_FWRITE_AT=$2" LD_PRELOAD="$fakebin/part.so" \
        "$mk" "$out/phone.bin" "$fakebin/$1.macho" \
        >"$fakebin/$1.log" 2>&1 || rc=$?
    [ "$rc" = 1 ] && grep -qxF "$fakebin/$1.macho: cannot write" "$fakebin/$1.log" || {
        echo "payload: FAIL: a partial fwrite at call $2 gave rc $rc (want 1, cannot write)" >&2
        exit 1; }
}
partial_case part1 1
partial_case part2 2
echo "payload: pass: mkpayload refuses partial writes at both fwrites"

# A failed payload malloc refuses as not-a-payload, never crashes:
# fread must not run on the NULL allocation.
cat > "$fakebin/nullmalloc.c" <<'EOF'
#include <stddef.h>
#include <stdlib.h>
extern void *__libc_malloc(size_t);
void *malloc(size_t n)
{
    const char *at = getenv("PA1Q_FAIL_MALLOC_SIZE");
    if (at != NULL && n == (size_t)atoi(at)) return NULL;
    return __libc_malloc(n);
}
EOF
"$cc" -shared -fPIC -o "$fakebin/nullmalloc.so" "$fakebin/nullmalloc.c"
psize=$(wc -c <"$out/phone.bin" | tr -d ' ')
rc=0
PA1Q_FAIL_MALLOC_SIZE=$psize LD_PRELOAD="$fakebin/nullmalloc.so" \
    "$mk" "$out/phone.bin" "$fakebin/nullmalloc.macho" \
    >"$fakebin/nullmalloc.log" 2>&1 || rc=$?
[ "$rc" = 1 ] && [ ! -e "$fakebin/nullmalloc.macho" ] &&
    grep -qxF "$out/phone.bin: not a payload of 1..65536 bytes" "$fakebin/nullmalloc.log" || {
    echo "payload: FAIL: a failed payload malloc gave rc $rc (want 1, no macho, not-a-payload)" >&2
    sed -n '1,3p' "$fakebin/nullmalloc.log" >&2; exit 1; }
echo "payload: pass: mkpayload refuses a failed payload malloc by name"

# Round-6: the payload opens read-only ("rb", not "rb+"): a
# write-protected payload still wraps, byte-identical.
rm -f "$fakebin/ro.bin"
cp "$out/phone.bin" "$fakebin/ro.bin"
chmod 0444 "$fakebin/ro.bin"
rc=0; "$mk" "$fakebin/ro.bin" "$fakebin/ro.macho" >"$fakebin/ro.out" 2>"$fakebin/ro.err" || rc=$?
[ "$rc" = 0 ] && [ ! -s "$fakebin/ro.out" ] && [ ! -s "$fakebin/ro.err" ] || {
    echo "payload: FAIL: a read-only payload gave rc $rc (want 0, silent)" >&2
    sed -n '1,3p' "$fakebin/ro.err" >&2; exit 1; }
"$mk" "$out/phone.bin" "$fakebin/happy.macho" >/dev/null 2>&1 || {
    echo "payload: FAIL: the happy mkpayload run refused" >&2; exit 1; }
cmp -s "$fakebin/ro.macho" "$fakebin/happy.macho" || {
    echo "payload: FAIL: a read-only payload wrapped differently" >&2; exit 1; }
echo "payload: pass: mkpayload reads a read-only payload"

# Round-6: the input closes before the output opens: under a
# 4-descriptor limit the output fopen still succeeds.
rc=0
( ulimit -n 4; "$mk" "$out/phone.bin" "$fakebin/fd4.macho" ) \
    >"$fakebin/fd4.out" 2>"$fakebin/fd4.err" || rc=$?
[ "$rc" = 0 ] && [ ! -s "$fakebin/fd4.out" ] && [ ! -s "$fakebin/fd4.err" ] || {
    echo "payload: FAIL: a 4-descriptor run gave rc $rc (want 0, silent)" >&2
    sed -n '1,3p' "$fakebin/fd4.err" >&2; exit 1; }
cmp -s "$fakebin/fd4.macho" "$fakebin/happy.macho" || {
    echo "payload: FAIL: a 4-descriptor run wrapped differently" >&2; exit 1; }
echo "payload: pass: mkpayload closes the input before opening the output"

# Round-6: the payload buffer is freed on success (LeakSanitizer).
"$cc" -fsanitize=address -g -O2 -Wall -Wextra -Werror \
    -o "$fakebin/mkpayload-asan" "$here/macho.c" || {
    echo "payload: FAIL: the ASan mkpayload build refused" >&2; exit 1; }
rc=0; "$fakebin/mkpayload-asan" "$out/phone.bin" "$fakebin/asan.macho" \
    >"$fakebin/asan.out" 2>"$fakebin/asan.err" || rc=$?
[ "$rc" = 0 ] && [ ! -s "$fakebin/asan.out" ] && [ ! -s "$fakebin/asan.err" ] || {
    echo "payload: FAIL: the ASan mkpayload gave rc $rc (want 0, silent)" >&2
    sed -n '1,3p' "$fakebin/asan.err" >&2; exit 1; }
cmp -s "$fakebin/asan.macho" "$fakebin/happy.macho" || {
    echo "payload: FAIL: the ASan mkpayload wrapped differently" >&2; exit 1; }
echo "payload: pass: mkpayload frees the payload (ASan clean)"

# Round-11: the cannot-write path frees the payload too (was a leak:
# LeakSanitizer reported the read_all buffer on /dev/full).
rc=0; "$fakebin/mkpayload-asan" "$out/phone.bin" /dev/full \
    >"$fakebin/asanfull.out" 2>"$fakebin/asanfull.err" || rc=$?
[ "$rc" = 1 ] && [ ! -s "$fakebin/asanfull.out" ] &&
    [ "$(sed -n '1p' "$fakebin/asanfull.err")" = "/dev/full: cannot write" ] &&
    [ "$(wc -l <"$fakebin/asanfull.err" | tr -d ' ')" = 1 ] || {
    echo "payload: FAIL: the ASan mkpayload /dev/full run gave rc $rc or wrong output" >&2
    sed -n '1,3p' "$fakebin/asanfull.err" >&2; exit 1; }
echo "payload: pass: mkpayload frees the payload on the cannot-write path (ASan clean)"

# Round-12: check frees its allocations on CHECK failures too: a
# header-flags-patched Mach-O fails after image+code are read, and
# the ASan build must exit 1 with only the FAIL line (no leak report).
"$cc" -fsanitize=address -g -O2 -Wall -Wextra -Werror \
    -o "$fakebin/check-asan" "$here/check.c" "$here/../window/pa1q_window.c" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c" || {
    echo "payload: FAIL: the ASan check build refused" >&2; exit 1; }
cp "$out/pa1q-test.macho" "$fakebin/flags.macho"
patch32 "$fakebin/flags.macho" 24 1
rc=0; "$fakebin/check-asan" "$fakebin/flags.macho" "$out/phone.bin" \
    >"$fakebin/cfasan.out" 2>"$fakebin/cfasan.err" || rc=$?
[ "$rc" = 1 ] &&
    grep -qxF "FAIL: the header flags word is zero" "$fakebin/cfasan.out" &&
    [ ! -s "$fakebin/cfasan.err" ] || {
    echo "payload: FAIL: the ASan check on a flags-patched Mach-O gave rc $rc or stray output" >&2
    sed -n '1,3p' "$fakebin/cfasan.err" >&2; exit 1; }
echo "payload: pass: check frees its allocations on CHECK failures (ASan clean)"

# Round-13: the fail-label frees window too, on a CHECK that fires
# after the window allocation (the flipped last code byte).
rc=0; "$fakebin/check-asan" "$out/pa1q-test.macho" "$out/flipped.bin" \
    >"$fakebin/cfasan2.out" 2>"$fakebin/cfasan2.err" || rc=$?
[ "$rc" = 1 ] && grep -qxF "FAIL: the code is at the entry" "$fakebin/cfasan2.out" &&
    [ ! -s "$fakebin/cfasan2.err" ] || {
    echo "payload: FAIL: the ASan check on a flipped payload gave rc $rc or stray output" >&2
    sed -n '1,3p' "$fakebin/cfasan2.err" >&2; exit 1; }
echo "payload: pass: check frees the window on a post-allocation CHECK failure (ASan clean)"

# Round-14: the fail label also frees copy. The copy block's entry+8
# self-test is skipped for code_size <= 8 (entry+8 is then outside the
# segment file bytes), so a 1-byte payload mkpayload accepts must now
# pass check clean; the ASan build must exit 0 with no stderr. The
# post-allocation fail-label freeing itself is covered by the flipped
# payload window case above.
printf x >"$fakebin/one.bin"
"$mk" "$fakebin/one.bin" "$fakebin/one.macho" >/dev/null 2>&1 || {
    echo "payload: FAIL: mkpayload refused a 1-byte payload" >&2; exit 1; }
rc=0; "$fakebin/check-asan" "$fakebin/one.macho" "$fakebin/one.bin" \
    >"$fakebin/cfasan3.out" 2>"$fakebin/cfasan3.err" || rc=$?
[ "$rc" = 0 ] && grep -qF "payload: pass" "$fakebin/cfasan3.out" &&
    [ ! -s "$fakebin/cfasan3.err" ] || {
    echo "payload: FAIL: the ASan check on a 1-byte payload gave rc $rc or stray output" >&2
    sed -n '1,3p' "$fakebin/cfasan3.err" >&2; exit 1; }
echo "payload: pass: check accepts the 1-byte payload mkpayload emits (ASan clean)"

# Round-14 source pins: no crafted input separates these lines from
# neighbouring logic, so pin the exact lines (round-5 precedent).
grep -qF 'for (i = 384; i < 392 && i < image_size; i++) {' "$here/check.c" || {
    echo "payload: FAIL: check.c lost its exact cpsr scan start line" >&2; exit 1; }
grep -qF 'CHECK(rd32(args + 0x68) == adt_size, "boot_args DeviceTreeLength is the ADT length");' "$here/check.c" || {
    echo "payload: FAIL: check.c lost its exact DeviceTreeLength check line" >&2; exit 1; }
echo "payload: pass: check.c keeps the cpsr scan start and DeviceTreeLength check"

# --- Round-8/9 macho pins and round-6 check pins ---------------------------
# macho.c: the header memset covers the whole 16 KiB header buffer.
grep -qxF '    memset(header, 0, sizeof(header));' "$here/macho.c" || {
    echo "payload: FAIL: macho.c lost its exact header memset line" >&2; exit 1; }

# macho.c: the size cap compares the full ftell value. A forged
# 4294967297 (2^32+1) must refuse as not-a-payload with no output;
# the generous shims (oversize malloc/fread/fwrite served from a
# static buffer) let a truncating cap comparison run to rc0.
cat > "$fakebin/cap.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
extern void *__libc_malloc(size_t);
static char big[131072];
void *malloc(size_t n)
{
    if (n > 65536) return big;
    return __libc_malloc(n);
}
long ftell(FILE *f)
{
    (void)f;
    return 4294967297L;
}
size_t fread(void *p, size_t s, size_t n, FILE *f)
{
    static size_t (*real_read)(void *, size_t, size_t, FILE *);
    if (real_read == NULL) real_read = dlsym(RTLD_NEXT, "fread");
    if (s * n > 65536) {
        size_t got = real_read(p, 1, 65536, f);
        (void)got;
        return s * n;
    }
    return real_read(p, s, n, f);
}
size_t fwrite(const void *p, size_t s, size_t n, FILE *f)
{
    static size_t (*real_write)(const void *, size_t, size_t, FILE *);
    if (real_write == NULL) real_write = dlsym(RTLD_NEXT, "fwrite");
    if (s * n > 65536) {
        (void)real_write(p, 1, 65536, f);
        return s * n;
    }
    return real_write(p, s, n, f);
}
EOF
"$cc" -shared -fPIC -o "$fakebin/cap.so" "$fakebin/cap.c" -ldl || {
    echo "payload: FAIL: the cap preload refused to build" >&2; exit 1; }
rm -f "$fakebin/cap.macho"
rc=0; LD_PRELOAD="$fakebin/cap.so" "$mk" "$out/phone.bin" "$fakebin/cap.macho" \
    >"$fakebin/cap.out" 2>"$fakebin/cap.err" || rc=$?
[ "$rc" = 1 ] && [ ! -e "$fakebin/cap.macho" ] && [ ! -s "$fakebin/cap.out" ] &&
    grep -qxF "$out/phone.bin: not a payload of 1..65536 bytes" "$fakebin/cap.err" || {
    echo "payload: FAIL: a forged 2^32+1 ftell gave rc $rc (want 1, not-a-payload, no macho)" >&2
    sed -n '1,2p' "$fakebin/cap.err" >&2; exit 1; }
echo "payload: pass: mkpayload refuses a forged 2^32+1 size"

# macho.c: the error paths close and free. An empty payload counts one
# non-std fclose; a zero fread counts one free of the payload buffer.
cat > "$fakebin/track.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
extern void *__libc_malloc(size_t);
extern void __libc_free(void *);
static void mark(const char *envname)
{
    const char *path = getenv(envname);
    int fd;
    if (path == NULL) return;
    fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    (void)!write(fd, "x", 1);
    close(fd);
}
int fclose(FILE *f)
{
    static int (*real_close)(FILE *);
    if (real_close == NULL) real_close = dlsym(RTLD_NEXT, "fclose");
    if (f != stdin && f != stdout && f != stderr) mark("PA1Q_FCLOSE_LOG");
    return real_close(f);
}
static void *table[128];
static size_t sizes[128];
static size_t tables;
static size_t tracked_size(void)
{
    const char *at = getenv("PA1Q_TRACK_SIZE");
    return at == NULL ? 0 : (size_t)atoi(at);
}
void *malloc(size_t n)
{
    void *p = __libc_malloc(n);
    if (p != NULL && tables < 128) {
        table[tables] = p;
        sizes[tables] = n;
        tables++;
    }
    return p;
}
void free(void *p)
{
    size_t i;
    if (p == NULL) return;
    for (i = 0; i < tables; i++) {
        if (table[i] == p) {
            size_t n = sizes[i];
            tables--;
            table[i] = table[tables];
            sizes[i] = sizes[tables];
            if (n == tracked_size()) mark("PA1Q_FREE_LOG");
            break;
        }
    }
    __libc_free(p);
}
size_t fread(void *p, size_t s, size_t n, FILE *f)
{
    (void)p; (void)s; (void)n; (void)f;
    return 0;
}
EOF
"$cc" -shared -fPIC -o "$fakebin/track.so" "$fakebin/track.c" -ldl || {
    echo "payload: FAIL: the tracking preload refused to build" >&2; exit 1; }
rm -f "$fakebin/fclose.log" "$fakebin/emptyfree.bin"
: > "$fakebin/emptyfree.bin"
rc=0; PA1Q_FCLOSE_LOG="$fakebin/fclose.log" LD_PRELOAD="$fakebin/track.so" \
    "$mk" "$fakebin/emptyfree.bin" "$fakebin/track.macho" \
    >"$fakebin/track.out" 2>"$fakebin/track.err" || rc=$?
[ "$rc" = 1 ] &&
    grep -qxF "$fakebin/emptyfree.bin: not a payload of 1..65536 bytes" "$fakebin/track.err" &&
    [ "$(wc -c <"$fakebin/fclose.log" 2>/dev/null | tr -d ' ')" = 1 ] || {
    echo "payload: FAIL: an empty payload gave rc $rc or an fclose count != 1" >&2
    sed -n '1,2p' "$fakebin/track.err" >&2; exit 1; }
rm -f "$fakebin/free.log" "$fakebin/fclose.log"
rc=0; PA1Q_FREE_LOG="$fakebin/free.log" PA1Q_FCLOSE_LOG="$fakebin/fclose.log" \
    PA1Q_TRACK_SIZE=$psize LD_PRELOAD="$fakebin/track.so" \
    "$mk" "$out/phone.bin" "$fakebin/track2.macho" \
    >"$fakebin/track2.out" 2>"$fakebin/track2.err" || rc=$?
[ "$rc" = 1 ] && [ ! -e "$fakebin/track2.macho" ] &&
    [ "$(wc -c <"$fakebin/free.log" 2>/dev/null | tr -d ' ')" = 1 ] &&
    [ "$(wc -c <"$fakebin/fclose.log" 2>/dev/null | tr -d ' ')" = 1 ] || {
    echo "payload: FAIL: a zero fread gave rc $rc or a free count != 1" >&2
    sed -n '1,2p' "$fakebin/track2.err" >&2; exit 1; }
echo "payload: pass: mkpayload closes and frees on its error paths"

# Round-11: check.c's read_all closes the file on its ftell error
# branch too (an empty Mach-O), counted through the same preload.
: > "$fakebin/empty.macho"; rm -f "$fakebin/fclose2.log"
rc=0; PA1Q_FCLOSE_LOG="$fakebin/fclose2.log" LD_PRELOAD="$fakebin/track.so" \
    "$out/check" "$fakebin/empty.macho" "$out/phone.bin" \
    >"$fakebin/cf2.log" 2>"$fakebin/cf2.err" || rc=$?
[ "$rc" = 1 ] &&
    grep -qxF "FAIL: the Mach-O reads" "$fakebin/cf2.log" &&
    [ ! -s "$fakebin/cf2.err" ] &&
    [ "$(wc -c <"$fakebin/fclose2.log" 2>/dev/null | tr -d ' ')" = 1 ] || {
    echo "payload: FAIL: an empty Mach-O in check gave rc $rc or an fclose count != 1" >&2
    sed -n '1,2p' "$fakebin/cf2.log" >&2; exit 1; }
echo "payload: pass: check closes the Mach-O on its read error path"

# Round-13: check.c's read_all also closes on its fread error branch
# (track.so fread reads nothing), not only on the ftell branch above.
rm -f "$fakebin/fclose3.log"
rc=0; PA1Q_FCLOSE_LOG="$fakebin/fclose3.log" LD_PRELOAD="$fakebin/track.so" \
    "$out/check" "$out/pa1q-test.macho" "$out/phone.bin" \
    >"$fakebin/cf3.log" 2>"$fakebin/cf3.err" || rc=$?
[ "$rc" = 1 ] &&
    grep -qxF "FAIL: the Mach-O reads" "$fakebin/cf3.log" &&
    [ ! -s "$fakebin/cf3.err" ] &&
    [ "$(wc -c <"$fakebin/fclose3.log" 2>/dev/null | tr -d ' ')" = 1 ] || {
    echo "payload: FAIL: a zero fread in check gave rc $rc or an fclose count != 1" >&2
    sed -n '1,2p' "$fakebin/cf3.log" >&2; exit 1; }
echo "payload: pass: check closes the Mach-O on the fread error path"

# macho.c: the output opens write-only ("wb", not "wb+"): a
# write-only existing output still wraps whole.
printf 'stale' > "$fakebin/wronly.macho"
chmod 0200 "$fakebin/wronly.macho"
rc=0; "$mk" "$out/phone.bin" "$fakebin/wronly.macho" \
    >"$fakebin/wronly.out" 2>"$fakebin/wronly.err" || rc=$?
chmod 0644 "$fakebin/wronly.macho"
[ "$rc" = 0 ] && [ ! -s "$fakebin/wronly.out" ] && [ ! -s "$fakebin/wronly.err" ] &&
    cmp -s "$fakebin/wronly.macho" "$fakebin/happy.macho" || {
    echo "payload: FAIL: a write-only output gave rc $rc (want 0, byte-identical)" >&2
    sed -n '1,2p' "$fakebin/wronly.err" >&2; exit 1; }
echo "payload: pass: mkpayload wraps onto a write-only output"

# macho.c: the read-error path frees the payload buffer. Under ASan
# with a zero fread, pristine stderr is exactly the refusal and no
# Mach-O appears; a leaked buffer adds a LeakSanitizer report.
asan_lib=$(cc -print-file-name=libasan.so)
rm -f "$fakebin/asanfree.macho"
rc=0; LD_PRELOAD="$asan_lib:$fakebin/short.so" \
    "$fakebin/mkpayload-asan" "$out/phone.bin" "$fakebin/asanfree.macho" \
    >"$fakebin/asanfree.out" 2>"$fakebin/asanfree.err" || rc=$?
[ "$rc" = 1 ] && [ ! -e "$fakebin/asanfree.macho" ] && [ ! -s "$fakebin/asanfree.out" ] &&
    grep -qxF "$out/phone.bin: not a payload of 1..65536 bytes" "$fakebin/asanfree.err" || {
    echo "payload: FAIL: the ASan short-read case gave rc $rc or extra stderr" >&2
    sed -n '1,4p' "$fakebin/asanfree.err" >&2; exit 1; }
echo "payload: pass: mkpayload frees the payload on a short read (ASan)"
rm -f "$fakebin/asanfree.macho"

# macho.c: the header memset covers the last header byte. Built with
# pattern auto-init, a short memset leaves 0xFE at offset 16383.
"$cc" -O2 -Wall -Wextra -Werror -ftrivial-auto-var-init=pattern \
    -o "$fakebin/mkpayload-pattern" "$here/macho.c" || {
    echo "payload: FAIL: the pattern-init mkpayload build refused" >&2; exit 1; }
"$fakebin/mkpayload-pattern" "$out/phone.bin" "$fakebin/pattern.macho" \
    >"$fakebin/pattern.out" 2>"$fakebin/pattern.err" || {
    echo "payload: FAIL: the pattern-init mkpayload refused phone.bin" >&2; exit 1; }
[ "$(dd if="$fakebin/pattern.macho" bs=1 skip=16383 count=1 2>/dev/null | od -An -tu1 | tr -d ' ')" = 0 ] || {
    echo "payload: FAIL: header byte 16383 is not zero under pattern-init" >&2; exit 1; }
cmp -s "$fakebin/pattern.macho" "$fakebin/happy.macho" || {
    echo "payload: FAIL: the pattern-init Mach-O differs from the happy one" >&2; exit 1; }
echo "payload: pass: mkpayload zeroes the whole header (pattern-init)"

# check.c: missing and empty inputs refuse at the read, by name.
rm -f "$out/absent.macho"
check_fail "missing macho" "$out/absent.macho" "$out/phone.bin" "the Mach-O reads"
check_fail "missing payload" "$out/pa1q-test.macho" "$out/absent.bin" "the payload reads"
check_fail "empty payload" "$out/pa1q-test.macho" "$out/empty.bin" "the payload reads"

# check.c: field variants the landed pins do not reach.
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 27 1
check_fail "header flags top byte" "$out/patched.macho" "$out/phone.bin" \
    "the header flags word is zero"
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 31 1
check_fail "header reserved top byte" "$out/patched.macho" "$out/phone.bin" \
    "the header reserved word is zero"
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 88 1
check_fail "maxprot one" "$out/patched.macho" "$out/phone.bin" \
    "the segment maxprot is read+execute"
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch8 "$out/patched.macho" 103 1
check_fail "segment flags top byte" "$out/patched.macho" "$out/phone.bin" \
    "the segment flags word is zero"
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 92 4
check_fail "initprot four" "$out/patched.macho" "$out/phone.bin" \
    "the Mach-O parses"
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch64 "$out/patched.macho" 56 4294963200
patch64 "$out/patched.macho" 376 4294963200
check_fail "link base below" "$out/patched.macho" "$out/phone.bin" \
    "the segment is linked at 0x100000000"
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch64 "$out/patched.macho" 64 2048
check_fail "span 2048" "$out/patched.macho" "$out/phone.bin" \
    "the segment span is exactly the page-rounded payload"
cp "$out/pa1q-test.macho" "$out/patched.macho"
truncate -s 20480 "$out/patched.macho"
patch64 "$out/patched.macho" 80 4096
check_fail "file size 4096 in a longer file" "$out/patched.macho" "$out/phone.bin" \
    "the segment fields are read from the right offsets"
echo "payload: pass: check binary round-6 field variants refuse by name"

# check.c: a short Mach-O read frees the image buffer. Under ASan
# with a 1-byte fread, pristine stderr stays empty; a leak adds a
# LeakSanitizer report naming the image allocation.
"$cc" $flags -fsanitize=address -g -o "$out/check-asan" \
    "$here/check.c" "$here/../window/pa1q_window.c" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c" || {
    echo "payload: FAIL: the ASan check build refused" >&2; exit 1; }
rc=0; LD_PRELOAD="$asan_lib:$out/onebyte.so" \
    "$out/check-asan" "$out/pa1q-test.macho" "$out/phone.bin" \
    >"$out/asancheck.log" 2>"$out/asancheck.err" || rc=$?
[ "$rc" = 1 ] && grep -qxF "FAIL: the Mach-O reads" "$out/asancheck.log" &&
    [ ! -s "$out/asancheck.err" ] || {
    echo "payload: FAIL: the ASan 1-byte-fread check gave rc $rc or stderr noise" >&2
    sed -n '1,4p' "$out/asancheck.err" >&2; exit 1; }
echo "payload: pass: check frees the image on a short read (ASan)"

# check.c round-7: the FAIL line ends with a newline. A printf without
# the trailing \n still satisfies the grep -qxF line pins above, so pin
# the byte itself (line count of stdout).
cp "$out/pa1q-test.macho" "$out/patched.macho"
patch32 "$out/patched.macho" 24 1
rc=0; "$out/check" "$out/patched.macho" "$out/phone.bin" \
    >"$out/failnl.log" 2>"$out/failnl.err" || rc=$?
[ "$rc" = 1 ] && [ "$(wc -l <"$out/failnl.log")" = 1 ] &&
    grep -qxF "FAIL: the header flags word is zero" "$out/failnl.log" &&
    [ ! -s "$out/failnl.err" ] || {
    echo "payload: FAIL: the FAIL line lost its trailing newline" >&2
    sed -n '1,3p' "$out/failnl.log" >&2; exit 1; }
echo "payload: pass: the FAIL line ends with a newline"

# check.c round-7: the happy path frees copy/window/code/image before
# returning 0. Under ASan a dropped free is a LeakSanitizer report on
# stderr and rc 1 at exit; pristine is rc 0 with stderr empty. (The
# short-read pin above exits at the Mach-O read, before these frees.)
rc=0; "$out/check-asan" "$out/pa1q-test.macho" "$out/phone.bin" \
    >"$out/asanhappy.log" 2>"$out/asanhappy.err" || rc=$?
[ "$rc" = 0 ] && grep -q "^payload: pass" "$out/asanhappy.log" &&
    [ ! -s "$out/asanhappy.err" ] || {
    echo "payload: FAIL: the ASan happy path gave rc $rc or a leak report" >&2
    sed -n '1,6p' "$out/asanhappy.err" >&2; exit 1; }
echo "payload: pass: check frees copy/window/code/image on the happy path (ASan)"

# Round-15: source pins for lines whose removal is currently
# equivalent (proven round 15: the phys term is always 0 by the
# preceding checks, the fabricated maxprot/cmdlen are unread or
# bounds-preempted, and the macho.c writes land on zeroed
# memory). Pinned so a refactor cannot silently drop them.
grep -qxF -- '              PA1Q_DEFAULT_WINDOW - (layout.phys_base - window_base),' "$here/check.c" &&
grep -qxF -- '        put32(copy + 392 + 4, 8);' "$here/check.c" &&
grep -qxF -- '        put32(copy + 392 + 56, 5);' "$here/check.c" &&
grep -qxF -- '    memcpy(command + 8, segment_name, sizeof(segment_name));' "$here/macho.c" &&
grep -qxF -- '        *bytes = NULL;' "$here/macho.c" &&
grep -qxF -- '    put32(command + 64, 0);                 // nsects' "$here/macho.c" ||
    { echo "payload: FAIL: a round-15 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-15 source pins present"

# Round-16: check opens its inputs read-only ("rb"), so mode-0444
# inputs pass; "rb+" would refuse them needlessly.
rm -f "$fakebin/rocheck.macho" "$fakebin/rocheck.bin"
cp "$out/pa1q-test.macho" "$fakebin/rocheck.macho"
cp "$out/phone.bin" "$fakebin/rocheck.bin"
chmod 0444 "$fakebin/rocheck.macho" "$fakebin/rocheck.bin"
check_pass "read-only check inputs" "$fakebin/rocheck.macho" "$fakebin/rocheck.bin" \
    "payload: pass (228 bytes, args at +16384)"
chmod 0644 "$fakebin/rocheck.macho" "$fakebin/rocheck.bin"

# Round-16: source pins for five more currently-equivalent lines
# (each is preempted by an earlier parser refusal or unreachable
# after its block; pinned against silent refactor loss).
grep -qxF -- '            past += (8 - (past & 7)) & 7;' "$here/check.c" &&
grep -qxF -- '        put32(copy + 20, 72 + 288 + 4);' "$here/check.c" &&
grep -qxF -- '        put32(copy + 392 + 4, 73);' "$here/check.c" &&
grep -qxF -- '        put64(copy + 392 + 40, 0x4000);' "$here/check.c" &&
grep -qxF -- '        copy = NULL;' "$here/check.c" ||
    { echo "payload: FAIL: a round-16 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-16 pins present"

# Round-17: source pins for six more currently-equivalent lines
# (each is preempted by an earlier parser bound or check).
grep -qxF -- '        for (i = 120; i < 376 && i < image_size; i++) {' "$here/check.c" &&
grep -qxF -- '            if (image[i] != 0) { padding_zero = 0; break; }' "$here/check.c" &&
grep -qxF -- '        CHECK(rd64(args + 0x10) == layout.phys_base, "boot_args physBase is phys_base");' "$here/check.c" &&
grep -qxF -- '            uint32_t past = (uint32_t)(image_size - 32) + 512;' "$here/check.c" &&
grep -qxF -- '        put32(copy + 392 + 60, 5);' "$here/check.c" &&
grep -qxF -- '    put32(header + 0x18, 0);                // flags' "$here/macho.c" ||
    { echo "payload: FAIL: a round-17 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-17 pins present"

# Round-18: source pins for ten more currently-equivalent lines
# (preempted by earlier checks, byte-identical on zeroed memory,
# or libc return-contract equivalents).
grep -qxF -- '        CHECK(rd64(args + 0x08) == kernel.base, "boot_args virtBase is the link base");' "$here/check.c" &&
grep -qxF -- '    CHECK(memcmp(image + 32 + 8, "__TEXT\0\0\0\0\0\0\0\0\0\0", 16) == 0,' "$here/check.c" &&
grep -qxF -- '        for (i = 392; i < 0x4000 && i < image_size; i++) {' "$here/check.c" &&
grep -qxF -- '    if (*bytes == NULL || fread(*bytes, 1, (size_t)size, file) != (size_t)size) {' "$here/check.c" &&
grep -qxF -- '        CHECK(rd64(args + 0x60) == kernel.base + (layout.tree - layout.phys_base),' "$here/check.c" &&
grep -qxF -- '        put64(copy + 392 + 32, 0x1000);' "$here/check.c" &&
[ "$(grep -cF 'put32(copy + 392 + 0, 0x99);' "$here/check.c")" = 3 ] &&
[ "$(grep -cF 'put32(copy + 392 + 0, 0x19);' "$here/check.c")" = 1 ] &&
grep -qxF -- '    put32(header + 0x08, 0);                // CPU_SUBTYPE_ARM64_ALL' "$here/macho.c" &&
grep -qxF -- '    put32(command + 68, 0);                 // flags' "$here/macho.c" &&
grep -qxF -- '    if (out != NULL && fclose(out) != 0) {' "$here/macho.c" ||
    { echo "payload: FAIL: a round-18 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-18 pins present"

# Round-19: source pins for seven currently-equivalent lines
# (fabrication values, exact +8 entry asserts, zero-padded segname).
grep -qxF -- '        put32(copy + 32 + 64, 1);' "$here/check.c" &&
grep -qxF -- '        put64(copy + 104 + 272, kernel.base + 2);' "$here/check.c" &&
grep -qxF -- '        CHECK(mutated.entry == kernel.base + 8, "the entry offset is preserved");' "$here/check.c" &&
grep -qxF -- '        CHECK(mutated_layout.entry == mutated_layout.phys_base + 8,' "$here/check.c" &&
grep -qxF -- '        put64(copy + 392 + 24, 0x100000000ull);' "$here/check.c" &&
grep -qxF -- '            put32(copy + 20, past);' "$here/check.c" &&
grep -qxF -- '    static const char segment_name[16] = "__TEXT";' "$here/macho.c" ||
    { echo "payload: FAIL: a round-19 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-19 pins present"

# Round-20: source pins for five currently-equivalent lines (segment
# clauses pinned by earlier checks, past-file cmdlen preempted by the
# sizeofcmds bound, redundant copy memset, fseek return contract).
grep -qxF -- '    CHECK(kernel.segments[0].address == 0x100000000ull &&' "$here/check.c" &&
grep -qxF -- '          kernel.segments[0].size == align_up64(code_size, PA1Q_PAGE),' "$here/check.c" &&
grep -qxF -- '            put32(copy + 392 + 4, 32 + past - 392);' "$here/check.c" &&
[ "$(grep -cF '        memset(copy + 392, 0, 72);' "$here/check.c")" = 4 ] &&
grep -qxF -- '    if (fseek(file, 0, SEEK_END) != 0 || (size = ftell(file)) <= 0 ||' "$here/macho.c" ||
    { echo "payload: FAIL: a round-20 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-20 pins present"

# Round-21: source pins for four currently-equivalent lines (check.c
# fseek return, phys_base gated by its equality check, copy slack size,
# payload NULL init never read before assignment).
grep -qxF -- '    if (fseek(file, 0, SEEK_END) != 0 || (size = ftell(file)) <= 0 ||' "$here/check.c" &&
grep -qxF -- '        (unsigned long)size > PA1Q_MAX_WINDOW) {' "$here/check.c" &&
grep -qxF -- '    CHECK(layout.entry == layout.phys_base, "the physical entry follows physBase");' "$here/check.c" &&
grep -qxF -- '        copy = malloc(image_size + 4096);' "$here/check.c" &&
grep -qxF -- '    uint8_t *payload = NULL;' "$here/macho.c" ||
    { echo "payload: FAIL: a round-21 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-21 pins present"

# Round-22: a one-byte fread into mkpayload refuses as not-a-payload
# (the != size compare, not == 0), and source pins for four more
# currently-equivalent lines.
rm -f "$fakebin/partread.macho"
rc=0; LD_PRELOAD="$out/onebyte.so" "$mk" "$out/phone.bin" "$fakebin/partread.macho" \
    >"$fakebin/partread.out" 2>"$fakebin/partread.err" || rc=$?
[ "$rc" = 1 ] && [ ! -e "$fakebin/partread.macho" ] && [ ! -s "$fakebin/partread.out" ] &&
    grep -qxF "$out/phone.bin: not a payload of 1..65536 bytes" "$fakebin/partread.err" || {
    echo "payload: FAIL: a 1-byte payload fread gave rc $rc (want 1, no macho, not-a-payload)" >&2; exit 1; }
echo "payload: pass: a partial payload fread into mkpayload refuses by name"
[ "$(grep -cF 'memcpy(copy, image, image_size);' "$here/check.c")" = 9 ] &&
[ "$(grep -cF 'if (image[i] != 0) { regs_zero = 0; break; }' "$here/check.c")" = 2 ] &&
grep -qxF -- '    at[3] = (uint8_t)(value >> 24);' "$here/check.c" &&
grep -qxF -- '                (unsigned long long)PA1Q_PAYLOAD_MAX);' "$here/macho.c" ||
    { echo "payload: FAIL: a round-22 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-22 pins present"

# Round-23: source pins for two currently-equivalent lines (code
# memcmp offset gated by the entry==phys_base check, ADT buffer size
# far above the fixed built size).
grep -qxF -- '    CHECK(memcmp(window + (layout.entry - window_base), code, code_size) == 0,' "$here/check.c" &&
grep -qxF -- '    CHECK(pa1q_adt_build(adt, sizeof(adt), &params, &adt_size) == 0, "the ADT builds");' "$here/check.c" ||
    { echo "payload: FAIL: a round-23 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-23 pins present"

# Round-24: source pins for three currently-equivalent lines (the
# mutation-copy NULL check, the args offset gated by phys_base ==
# window_base, the payload size cast).
grep -qxF -- '        CHECK(copy != NULL, "a mutation copy");' "$here/check.c" &&
grep -qxF -- '        const uint8_t *args = window + (layout.args - window_base);' "$here/check.c" &&
grep -qxF -- '        (unsigned long)size > PA1Q_PAYLOAD_MAX) {' "$here/macho.c" ||
    { echo "payload: FAIL: a round-24 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-24 pins present"

# Round-26: source pins for three currently-equivalent lines (the
# pass-printf args offset gated by phys_base == window_base, the
# read_all malloc cast after the size>0 gate, the adt_size init
# overwritten by pa1q_adt_build on the rc0 path).
grep -qxF -- '           (unsigned long long)(layout.args - window_base));' "$here/check.c" &&
grep -qxF -- '    *bytes = malloc((size_t)size);' "$here/check.c" &&
grep -qxF -- '    uint64_t adt_size = 0;' "$here/check.c" ||
    { echo "payload: FAIL: a round-26 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-26 pins present"

# Round-27: source pin for one currently-equivalent line (the args
# alignment CHECK reads layout.phys_base, gated earlier by
# phys_base == window_base).
grep -qxF -- '    CHECK(layout.args == align_up64(layout.phys_base + (kernel.end - kernel.base), 16384),' "$here/check.c" ||
    { echo "payload: FAIL: a round-27 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-27 pins present"

# Round-28: source pins for two currently-equivalent lines (the
# put32 byte-2 shift for every value the oracle fabricates, the
# code_size init overwritten by read_all on the success path).
grep -qxF -- '    at[2] = (uint8_t)(value >> 16);' "$here/check.c" &&
grep -qxF -- '    size_t code_size = 0;' "$here/check.c" ||
    { echo "payload: FAIL: a round-28 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-28 pins present"

# Round-29: source pins for two currently-equivalent lines (the
# length init overwritten by read_all on success, the wb fopen
# mode preserving binary intent off POSIX hosts).
grep -qxF -- '    size_t length = 0;' "$here/macho.c" &&
grep -qxF -- '    out = fopen(argv[2], "wb");' "$here/macho.c" ||
    { echo "payload: FAIL: a round-29 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-29 pins present"

# Round-30: source pins for four currently-equivalent lines (the
# check.c rb fopen and image_size init overwritten by read_all,
# the macho.c length cast redundant with the size gate, the
# vmsize complement width under size_t conversions).
grep -qxF -- '    FILE *file = fopen(path, "rb");' "$here/check.c" &&
grep -qxF -- '    size_t image_size = 0;' "$here/check.c" &&
grep -qxF -- '    *length = (size_t)size;' "$here/macho.c" &&
grep -qxF -- '    vmsize = (length + 0xfffull) & ~0xfffull;' "$here/macho.c" ||
    { echo "payload: FAIL: a round-30 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-30 pins present"

# Round-31: source pins for four currently-equivalent lines (the
# entry CHECK against kernel.base gated by count==1, the mutated
# memcmp offset gated by entry==phys_base+8, the check.c length
# cast gated by ftell>0, the macho.c malloc cast gated 1..65536).
grep -qxF -- '    CHECK(kernel.entry == kernel.base, "the entry is the segment'"'"'s first byte");' "$here/check.c" &&
grep -qxF -- '        CHECK(memcmp(window + (mutated_layout.entry - window_base),' "$here/check.c" &&
grep -qxF -- '    *length = (size_t)size;' "$here/check.c" &&
grep -qxF -- '    *bytes = malloc((size_t)size);' "$here/macho.c" ||
    { echo "payload: FAIL: a round-31 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-31 pins present"

# Round-32: source pins for four currently-equivalent lines (the
# span CHECK gated by count==1, the status decl read-only after
# assignment, sizeof(header) equal to PA1Q_PAYLOAD_FILEOFF by
# declaration, the payload fwrite equality under the fwrite
# contract returning at most nmemb).
grep -qxF -- '    CHECK(kernel.end - kernel.base == align_up64(code_size, PA1Q_PAGE),' "$here/check.c" &&
grep -qxF -- '    int status;' "$here/check.c" &&
grep -qxF -- '             fwrite(header, 1, sizeof(header), out) == sizeof(header) &&' "$here/macho.c" &&
grep -qxF -- '             fwrite(payload, 1, length, out) == length;' "$here/macho.c" ||
    { echo "payload: FAIL: a round-32 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-32 pins present"

# Round-33: source pins for seven currently-equivalent sites (the
# count==1 CHECK gated by parse-OK, kernel.base identical to the
# sole segment address, vmsize fitting u32 under the size gate,
# check.c long size fitting every oracle input, put64 high word
# fitting u16 oracle-wide, four misaligned-block fabrications,
# video_index bounded by 6).
grep -qxF -- '    CHECK(kernel.count == 1, "one segment");' "$here/check.c" &&
grep -qxF -- '    CHECK(kernel.base == 0x100000000ull, "the segment is linked at 0x100000000");' "$here/check.c" &&
grep -qxF -- '    uint64_t vmsize;' "$here/macho.c" &&
grep -qxF -- '    long size;' "$here/check.c" &&
grep -qxF -- '    put32(at + 4, (uint32_t)(value >> 32));' "$here/macho.c" &&
[ "$(grep -cF 'put32(copy + 16, 3);' "$here/check.c")" = 4 ] &&
grep -qxF -- '        uint32_t video_index;' "$here/check.c" ||
    { echo "payload: FAIL: a round-33 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-33 pins present"

# Round-35: source pins for two currently-equivalent decls (the
# kernel struct zeroed by the parser on every filling path, the
# command pointer assigned before its first deref).
grep -qxF -- '    struct pa1q_kernel kernel;' "$here/check.c" &&
grep -qxF -- '    uint8_t *command;' "$here/macho.c" ||
    { echo "payload: FAIL: a round-35 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-35 pins present"

# Round-36: source pin for the currently-equivalent fread
# equality (fread returns at most nmemb by contract, so the
# greater-than case is unreachable).
grep -qxF -- '    if (*bytes == NULL || fread(*bytes, 1, (size_t)size, file) != (size_t)size) {' "$here/macho.c" ||
    { echo "payload: FAIL: a round-36 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-36 pins present"

# Round-38: source pins for two currently-equivalent sites (the
# overlap CHECK text, printed only on a failure no oracle input
# reaches; the out pointer assigned before every read).
grep -qxF -- '              "overlapping segments are refused");' "$here/check.c" &&
grep -qxF -- '    FILE *out;' "$here/macho.c" ||
    { echo "payload: FAIL: a round-38 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-38 pins present"

# Round-39: source pins for two currently-equivalent decls (the
# layout struct written on every OK path before any read, the
# params struct memset before every read).
grep -qxF -- '    struct pa1q_window layout;' "$here/check.c" &&
grep -qxF -- '    struct pa1q_adt_params params;' "$here/check.c" ||
    { echo "payload: FAIL: a round-39 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-39 pins present"

# Round-40: source pin for one currently-equivalent decl (the
# mutated kernel struct is zeroed by the parser before any
# read on the OK path, and unread on error paths).
grep -qxF -- '        struct pa1q_kernel mutated;' "$here/check.c" ||
    { echo "payload: FAIL: a round-40 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-40 pins present"

# Round-41: source pins for three currently-equivalent sites
# (file_offset compared against the fixed 0x4000 contract,
# pass-line %zu, and !ok over a 0/1-only flag).
grep -qxF -- '          kernel.segments[0].file_offset == 0x4000 &&' "$here/check.c" &&
grep -qxF -- '    printf("payload: pass (%zu bytes, args at +%llu)\n", code_size,' "$here/check.c" &&
grep -qxF -- '    if (!ok) {' "$here/macho.c" ||
    { echo "payload: FAIL: a round-41 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-41 pins present"

# Round-42: source pins for two currently-equivalent sites
# (the mutated_layout struct written on the OK path before
# its gated reads, and read_all's 0/-1 return compared != 0).
grep -qxF -- '        struct pa1q_window mutated_layout;' "$here/check.c" &&
grep -qxF -- '    if (read_all(argv[1], &payload, &length) != 0) {' "$here/macho.c" ||
    { echo "payload: FAIL: a round-42 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-42 pins present"

# Round-44: source pins for four currently-equivalent sites
# (mutated-layout cmdline, the OK-status gate, the params
# memset, and a failure-only diagnostic string).
grep -qxF -- '                             window_base, PA1Q_DEFAULT_WINDOW, video, "-v",' "$here/check.c" &&
grep -qxF -- '    CHECK(status == PA1Q_OK, "the payload lays out");' "$here/check.c" &&
grep -qxF -- '    memset(&params, 0, sizeof(params));' "$here/check.c" &&
grep -qxF -- '              "commands past the file are refused");' "$here/check.c" ||
    { echo "payload: FAIL: a round-44 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-44 pins present"

# Round-45: source pins for eight currently-equivalent sites
# (rewind on a fresh stream in both readers, align_up mask
# form, rd32/rd64 composition forms, a tautological args
# CHECK string, the VMADDR macro use, and command += 72).
grep -qxF -- '    rewind(file);' "$here/check.c" &&
grep -qxF -- '    return (value + alignment - 1) & ~(alignment - 1);' "$here/check.c" &&
grep -qxF -- '           ((uint32_t)at[2] << 16) | ((uint32_t)at[3] << 24);' "$here/check.c" &&
grep -qxF -- '    return rd32(at) | ((uint64_t)rd32(at + 4) << 32);' "$here/check.c" &&
grep -qxF -- '          "the args sit exactly 16 KiB-aligned after the segment");' "$here/check.c" &&
grep -qxF -- '    rewind(file);' "$here/macho.c" &&
grep -qxF -- '    put64(command + 24, PA1Q_PAYLOAD_VMADDR);' "$here/macho.c" &&
grep -qxF -- '    command += 72;' "$here/macho.c" ||
    { echo "payload: FAIL: a round-45 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-45 pins present"

# Round-46: source pins for two failure-only CHECK strings
# in the mutated-copy block (never printed on passing runs).
grep -qxF -- '              "a misaligned command length is refused");' "$here/check.c" &&
grep -qxF -- '              "a trailing command past sizeofcmds is refused");' "$here/check.c" ||
    { echo "payload: FAIL: a round-46 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-46 pins present"

# Round-47: source pins for four more failure-only CHECK
# strings and the rd32 low-byte cast form.
grep -qxF -- '              "a truncated header is refused");' "$here/check.c" &&
grep -qxF -- '              "an unaligned entry is refused");' "$here/check.c" &&
grep -qxF -- '              "an entry in a non-executable segment is refused");' "$here/check.c" &&
grep -qxF -- '    return (uint32_t)at[0] | ((uint32_t)at[1] << 8) |' "$here/check.c" &&
grep -qxF -- '        CHECK(status == PA1Q_OK, "the offset-entry payload lays out");' "$here/check.c" &&
grep -qxF -- '              "the code follows the offset entry");' "$here/check.c" ||
    { echo "payload: FAIL: a round-47 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-47 pins present"

# Round-48: source pins for six more failure-only CHECK
# strings, the read_all success gate, and two macro uses
# whose literals would be identical today.
grep -qxF -- '              "boot_args revision/version are 2");' "$here/check.c" &&
grep -qxF -- '              "boot_args MemorySize is the window minus the base offset");' "$here/check.c" &&
grep -qxF -- "                  \"boot_args Video words match the caller's six words\");" "$here/check.c" &&
grep -qxF -- '              "sections past the segment command are refused");' "$here/check.c" &&
grep -qxF -- '              "an entry past the file-backed bytes is refused");' "$here/check.c" &&
grep -qxF -- '              "the physical entry carries the entry offset");' "$here/check.c" &&
grep -qxF -- '    CHECK(read_all(argv[2], &code, &code_size) == 0, "the payload reads");' "$here/check.c" &&
grep -qxF -- '    put64(command + 272, PA1Q_PAYLOAD_VMADDR);' "$here/macho.c" &&
grep -qxF -- '    put64(command + 40, PA1Q_PAYLOAD_FILEOFF);' "$here/macho.c" ||
    { echo "payload: FAIL: a round-48 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-48 pins present"

# Round-49: source pins for three more failure-only CHECK
# strings and the header array sized by the FILEOFF macro.
grep -qxF -- '          "the tree sits one page after the args with the ADT length");' "$here/check.c" &&
grep -qxF -- '              "boot_args DeviceTree is the tree rebased to the link base");' "$here/check.c" &&
grep -qxF -- '              "boot_args MemorySizeActual is the window size");' "$here/check.c" &&
grep -qxF -- '    uint8_t header[PA1Q_PAYLOAD_FILEOFF];' "$here/macho.c" ||
    { echo "payload: FAIL: a round-49 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-49 pins present"

# Round-50: source pins for literal/cast drift sites and
# the code pointer initializer the fail label frees.
grep -qxF -- '    at[0] = (uint8_t)value;' "$here/check.c" &&
grep -qxF -- '    uint8_t *code = NULL;' "$here/check.c" &&
grep -qxF -- '    CHECK(rd32(image + 0x18) == 0, "the header flags word is zero");' "$here/check.c" &&
grep -qxF -- '    CHECK(rd32(image + 32 + 68) == 0, "the segment flags word is zero");' "$here/check.c" &&
grep -qxF -- '    window = malloc(PA1Q_DEFAULT_WINDOW);' "$here/check.c" &&
grep -qxF -- '        put32(copy + 20, 72 + 288 + 72);' "$here/check.c" &&
grep -qxF -- '#define PA1Q_PAYLOAD_VMADDR 0x100000000ull' "$here/macho.c" &&
grep -qxF -- '#define PA1Q_PAYLOAD_MAX 0x10000ull' "$here/macho.c" &&
grep -qxF -- '    put32(header + 0x00, 0xfeedfacf);       // MH_MAGIC_64' "$here/macho.c" &&
grep -qxF -- '    put32(header + 0x14, 72 + 288);         // sizeofcmds' "$here/macho.c" &&
grep -qxF -- '    command = header + 32;' "$here/macho.c" &&
grep -qxF -- '    int ok = out != NULL &&' "$here/macho.c" ||
    { echo "payload: FAIL: a round-50 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-50 pins present"

# Round-51: source pins for nine currently-equivalent
# sites (literal respellings, PA1Q_OK comparison, cast
# removal, explicit null, long/int64_t, reserved-word
# comparison), plus the check.c put32 cast twin.
grep -qxF -- '#define PA1Q_PAYLOAD_FILEOFF 0x4000ull' "$here/macho.c" &&
grep -qxF -- '    put32(header + 0x04, 0x0100000c);       // CPU_TYPE_ARM64' "$here/macho.c" &&
grep -qxF -- '    put32(command + 56, 5);                 // maxprot: read, execute' "$here/macho.c" &&
grep -qxF -- '    put32(command + 8, 6);                  // ARM_THREAD_STATE64' "$here/macho.c" &&
grep -qxF -- '        *bytes = NULL;' "$here/check.c" &&
grep -qxF -- '    CHECK(read_all(argv[1], &image, &image_size) == 0, "the Mach-O reads");' "$here/check.c" &&
grep -qxF -- '    put32(at, (uint32_t)value);' "$here/macho.c" &&
grep -qxF -- '    put32(at, (uint32_t)value);' "$here/check.c" &&
grep -qxF -- '    long size;' "$here/macho.c" &&
grep -qxF -- '    CHECK(rd32(image + 0x1c) == 0, "the header reserved word is zero");' "$here/check.c" ||
    { echo "payload: FAIL: a round-51 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-51 pins present"

# Round-52: source pins for three remaining cast sites
# (at[1] high byte, macho at[3] high byte, put32 high word).
grep -qxF -- '    at[1] = (uint8_t)(value >> 8);' "$here/check.c" &&
grep -qxF -- '    at[3] = (uint8_t)(value >> 24);' "$here/macho.c" &&
grep -qxF -- '    put32(at + 4, (uint32_t)(value >> 32));' "$here/check.c" ||
    { echo "payload: FAIL: a round-52 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-52 pins present"

# Round-53: source pins for the macho.c put32 byte casts,
# its fopen mode, and the check.c image initializer the
# fail label frees.
grep -qxF -- '    at[0] = (uint8_t)value;' "$here/macho.c" &&
grep -qxF -- '    at[1] = (uint8_t)(value >> 8);' "$here/macho.c" &&
grep -qxF -- '    at[2] = (uint8_t)(value >> 16);' "$here/macho.c" &&
grep -qxF -- '    FILE *file = fopen(path, "rb");' "$here/macho.c" &&
grep -qxF -- '    uint8_t *image = NULL;' "$here/check.c" ||
    { echo "payload: FAIL: a round-53 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-53 pins present"

# Round-54: source pins for seven currently-equivalent
# sites (NULL comparison form, error-code comparison at
# the past-file site, +8ull, header offset respellings,
# and two u-suffixed literals).
grep -qxF -- '    CHECK(window != NULL, "a window");' "$here/check.c" &&
grep -B1 -F '"commands past the file are refused"' "$here/check.c" | grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_COMMANDS,' &&
grep -qxF -- '        put64(copy + 104 + 272, kernel.base + 8);' "$here/check.c" &&
grep -qxF -- '    put32(header + 0x0c, 2);                // MH_EXECUTE' "$here/macho.c" &&
grep -qxF -- '    put32(header + 0x10, 2);                // ncmds' "$here/macho.c" &&
grep -qxF -- '    put32(command + 60, 5);                 // initprot: read, execute' "$here/macho.c" &&
grep -qxF -- '    put32(command + 12, 68);' "$here/macho.c" ||
    { echo "payload: FAIL: a round-54 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-54 pins present"

# Round-55: source pins for fourteen currently-equivalent
# sites (integer respellings, put32 parameter type, null
# initializer, cast identities, parenthesized error
# comparisons at two repeated-CHECK sites, operand swap,
# ok&=0 form).
grep -qxF -- '    put32(command + 0, 5);                  // LC_UNIXTHREAD' "$here/macho.c" &&
grep -qxF -- 'static void put32(uint8_t *at, uint32_t value)' "$here/check.c" &&
grep -qxF -- '    uint8_t *window = NULL;' "$here/check.c" &&
grep -qxF -- '          kernel.segments[0].file_size == code_size &&' "$here/check.c" &&
grep -qxF -- '    CHECK(rd32(image + 32 + 56) == 5, "the segment maxprot is read+execute");' "$here/check.c" &&
grep -B1 -F '"a trailing command past sizeofcmds is refused"' "$here/check.c" | grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_COMMANDS,' &&
grep -B1 -F '"an unaligned entry is refused"' "$here/check.c" | grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_ENTRY,' &&
grep -qxF -- '        put32(copy + 392 + 4, 72);' "$here/check.c" &&
grep -qxF -- '    if (file == NULL) {' "$here/macho.c" &&
grep -qxF -- '    put32(command + 0, 0x19);               // LC_SEGMENT_64' "$here/macho.c" &&
grep -qxF -- '    put64(command + 32, vmsize);' "$here/macho.c" &&
grep -qxF -- '    put32(command + 4, 288);' "$here/macho.c" &&
grep -qxF -- '    put64(command + 48, length);' "$here/macho.c" &&
grep -qxF -- '        ok = 0;' "$here/macho.c" ||
    { echo "payload: FAIL: a round-55 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-55 pins present"

# Round-56: source pins for eleven currently-equivalent
# sites (operand swaps, null forms, offset respelling,
# commutative multiply, two parenthesized comparisons
# pair-pinned at repeated-CHECK sites, put32/put64
# parameter types, u-suffixed literal).
grep -qxF -- '    if (file == NULL) {' "$here/check.c" &&
grep -qxF -- '    uint8_t *copy = NULL;' "$here/check.c" &&
grep -qxF -- '    if (argc != 3) {' "$here/check.c" &&
grep -qxF -- '    CHECK(kernel.segments[0].protection == 5, "the segment is read+execute exactly");' "$here/check.c" &&
grep -qxF -- '        CHECK(rd64(args + 0x18) ==' "$here/check.c" &&
grep -qxF -- '            CHECK(rd64(args + 0x28 + video_index * 8) == video[video_index],' "$here/check.c" &&
grep -B1 -F '"sections past the segment command are refused"' "$here/check.c" | grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_SEGMENT,' &&
grep -B1 -F '"overlapping segments are refused"' "$here/check.c" | grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_OVERLAP,' &&
grep -qxF -- 'static void put32(uint8_t *at, uint32_t value)' "$here/macho.c" &&
grep -qxF -- 'static void put64(uint8_t *at, uint64_t value)' "$here/macho.c" &&
grep -qxF -- '    put32(command + 4, 72);' "$here/macho.c" ||
    { echo "payload: FAIL: a round-56 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-56 pins present"

# Round-57: source pins for fourteen currently-equivalent
# sites (operand swaps, LP64 parameter-type respellings,
# flag initializer/truthiness forms, NULL-for-0 layout
# argument, parenthesized returns, argv array form,
# (void)free form).
grep -qxF -- '    CHECK(status == PA1Q_OK, "the Mach-O parses");' "$here/check.c" &&
grep -qxF -- 'static void put64(uint8_t *at, uint64_t value)' "$here/check.c" &&
grep -qxF -- 'static uint16_t rd16(const uint8_t *at)' "$here/check.c" &&
grep -qxF -- '        int regs_zero = 1;' "$here/check.c" &&
grep -qxF -- '        CHECK(regs_zero, "the thread registers and CPSR are zero except pc");' "$here/check.c" &&
grep -qxF -- '    status = pa1q_layout(image, image_size, adt, adt_size, NULL, 0, NULL, 0,' "$here/check.c" &&
grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_OK,' "$here/check.c" &&
grep -qxF -- 'static uint64_t align_up64(uint64_t value, uint64_t alignment)' "$here/check.c" &&
grep -qxF -- '        return 2;' "$here/check.c" &&
grep -qxF -- '        int padding_zero = 1;' "$here/check.c" &&
grep -qxF -- 'int main(int argc, char **argv)' "$here/macho.c" &&
grep -A1 -F '    if (file == NULL) {' "$here/macho.c" | grep -qxF -- '        return -1;' &&
grep -A1 -F 'cannot write' "$here/macho.c" | grep -qxF -- '        free(payload);' &&
grep -qxF -- '        return 2;' "$here/macho.c" ||
    { echo "payload: FAIL: a round-57 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-57 pins present"

# Round-58: source pins for fourteen currently-equivalent
# sites (argv array-form declaration, argv subscript
# respellings, padding_zero truthiness form, array-decay
# argument, three operand swaps pair-pinned at
# repeated-CHECK sites, NULL-for-0 at a second layout
# call, rd32/rd64/read_all signature typedefs).
grep -qxF -- 'int main(int argc, char **argv)' "$here/check.c" &&
grep -qxF -- '        fprintf(stderr, "usage: %s MACHO PAYLOAD.BIN\n", argv[0]);' "$here/check.c" &&
grep -qxF -- '        CHECK(padding_zero, "the header padding to the file offset is zero");' "$here/check.c" &&
grep -qxF -- '                         window_base, PA1Q_DEFAULT_WINDOW, video, "-v", window, &layout);' "$here/check.c" &&
grep -B1 -F '"a misaligned command length is refused"' "$here/check.c" | grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_COMMANDS,' &&
grep -B1 -F '"an entry past the file-backed bytes is refused"' "$here/check.c" | grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_ENTRY,' &&
grep -B1 -F '"an entry in a non-executable segment is refused"' "$here/check.c" | grep -qxF -- '        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_ENTRY,' &&
grep -qxF -- '        status = pa1q_layout(copy, image_size, adt, adt_size, NULL, 0, NULL, 0,' "$here/check.c" &&
grep -qxF -- 'static uint32_t rd32(const uint8_t *at)' "$here/check.c" &&
grep -qxF -- 'static uint64_t rd64(const uint8_t *at)' "$here/check.c" &&
grep -qxF -- '    if (argc != 3) {' "$here/macho.c" &&
grep -qxF -- '        fprintf(stderr, "usage: %s PAYLOAD.BIN OUT.MACHO\n", argv[0]);' "$here/macho.c" &&
grep -qxF -- '        fprintf(stderr, "%s: cannot write\n", argv[2]);' "$here/macho.c" &&
grep -qxF -- 'static int read_all(const char *path, uint8_t **bytes, size_t *length)' "$here/macho.c" ||
    { echo "payload: FAIL: a round-58 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-58 pins present"

# Round-59: source pins for fourteen currently-equivalent
# sites (read_all array-parameter twin, (void)fclose and
# (void)free forms pair/context-pinned in both files,
# CHECK macro grouping, parenthesized call result,
# &window[0] argument, two overwritten loop-counter
# initializers pair-pinned, argv subscript respelling,
# adjacent-literal CHECK text, parenthesized return 0).
grep -qxF -- 'static int read_all(const char *path, uint8_t **bytes, size_t *length)' "$here/check.c" &&
grep -B1 -F '    *length = (size_t)size;' "$here/check.c" | grep -qxF -- '    fclose(file);' &&
grep -B1 -F '    *length = (size_t)size;' "$here/macho.c" | grep -qxF -- '    fclose(file);' &&
grep -B1 -F '        *bytes = NULL;' "$here/check.c" | grep -qxF -- '        free(*bytes);' &&
grep -B1 -F '        *bytes = NULL;' "$here/macho.c" | grep -qxF -- '        free(*bytes);' &&
grep -qF 'printf("FAIL: %s\n", what);' "$here/check.c" &&
grep -qxF -- '    status = pa1q_parse_kernel(image, image_size, &kernel);' "$here/check.c" &&
grep -qxF -- '                             window, &mutated_layout);' "$here/check.c" &&
grep -A1 -F '        size_t i;' "$here/check.c" | grep -qxF -- '        int regs_zero = 1;' &&
grep -A1 -F '        size_t i;' "$here/check.c" | grep -qxF -- '        int padding_zero = 1;' &&
grep -qxF -- '        fprintf(stderr, "%s: not a payload of 1..%llu bytes\n", argv[1],' "$here/macho.c" &&
grep -qxF -- '              "an entry eight bytes in parses");' "$here/check.c" &&
grep -A1 -F '    free(payload);' "$here/macho.c" | grep -qxF -- '    return 0;' &&
grep -A5 -Fx 'fail:' "$here/check.c" | grep -qxF -- '    free(image);' ||
    { echo "payload: FAIL: a round-59 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-59 pins present"

# Round-60: source pins for fourteen currently-equivalent
# sites ((void)fclose on read_all error branches in both
# files context-pinned, parenthesized read_all and
# diagnostic returns context-pinned, macro while(0)
# terminator, (void)free(copy)).
grep -A2 -F '    if (fseek(file, 0, SEEK_END) != 0 || (size = ftell(file)) <= 0 ||' "$here/check.c" | grep -qxF -- '        fclose(file);' &&
grep -A1 -F '    if (*bytes == NULL || fread(*bytes, 1, (size_t)size, file) != (size_t)size) {' "$here/check.c" | grep -qxF -- '        fclose(file);' &&
grep -A1 -F '    if (file == NULL) {' "$here/check.c" | grep -qxF -- '        return -1;' &&
grep -A1 -F '    *length = (size_t)size;' "$here/check.c" | grep -qxF -- '    return 0;' &&
grep -qxF -- '    } while (0)' "$here/check.c" &&
grep -qxF -- '        free(copy);' "$here/check.c" &&
grep -qxF -- '    return 1;' "$here/check.c" &&
grep -A1 -F '        (unsigned long)size > PA1Q_PAYLOAD_MAX) {' "$here/macho.c" | grep -qxF -- '        fclose(file);' &&
grep -A1 -F '    if (*bytes == NULL || fread(*bytes, 1, (size_t)size, file) != (size_t)size) {' "$here/macho.c" | grep -qxF -- '        fclose(file);' &&
grep -A2 -F '        (unsigned long)size > PA1Q_PAYLOAD_MAX) {' "$here/macho.c" | grep -qxF -- '        return -1;' &&
grep -A1 -F '    *length = (size_t)size;' "$here/macho.c" | grep -qxF -- '    return 0;' &&
grep -A1 -F '                (unsigned long long)PA1Q_PAYLOAD_MAX);' "$here/macho.c" | grep -qxF -- '        return 1;' &&
grep -A2 -F 'cannot write' "$here/macho.c" | grep -qxF -- '        return 1;' &&
grep -A1 -F '        *bytes = NULL;' "$here/macho.c" | grep -qxF -- '        return -1;' ||
    { echo "payload: FAIL: a round-60 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-60 pins present"

# Round-61: source pins for thirteen currently-equivalent
# sites (adjacent-literal splits in four CHECK strings,
# (void)printf in the CHECK macro, redundant macro-paren
# grouping, the three transitive #includes, free(window)
# happy-path return context, free(code) in fail context,
# CHECK macro parameter spacing, macho include order).
grep -qxF -- '          "the segment span is exactly the page-rounded payload");' "$here/check.c" &&
grep -qxF -- '          "the segment fields are read from the right offsets");' "$here/check.c" &&
grep -qxF -- '          "the segment name is __TEXT zero padded");' "$here/check.c" &&
grep -qxF -- '          "the code is at the entry");' "$here/check.c" &&
grep -qF '            printf("FAIL: %s\n", what);' "$here/check.c" &&
grep -qF '        if (!(condition)) {' "$here/check.c" &&
grep -qxF -- '#include <stdint.h>' "$here/check.c" &&
grep -qxF -- '#include "../adt/pa1q_adt.h"' "$here/check.c" &&
grep -qxF -- '#include "../window/pa1q_window.h"' "$here/check.c" &&
grep -A3 -F '    free(window);' "$here/check.c" | grep -qxF -- '    return 0;' &&
grep -A3 -Fx 'fail:' "$here/check.c" | grep -qxF -- '    free(code);' &&
grep -qF '#define CHECK(condition, what)' "$here/check.c" &&
grep -A1 -F '#include <stdlib.h>' "$here/macho.c" | grep -qxF -- '#include <string.h>' ||
    { echo "payload: FAIL: a round-61 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-61 pins present"

# Round-62: source pins for fourteen currently-equivalent
# sites (parenthesized returns on the read_all fseek and
# fread branches in check.c, CHECK macro do/goto lines,
# (void)free respellings on happy and fail paths in both
# files, first include pairs swapped in both files, two
# comment wordings, function opening-brace lines).
grep -A3 -F '    if (fseek(file, 0, SEEK_END) != 0 || (size = ftell(file)) <= 0 ||' "$here/check.c" | grep -qxF -- '        return -1;' &&
grep -A1 -F '        *bytes = NULL;' "$here/check.c" | grep -qxF -- '        return -1;' &&
grep -qF '    do {' "$here/check.c" &&
grep -qF '            goto fail;' "$here/check.c" &&
grep -A2 -F '           (unsigned long long)(layout.args - window_base));' "$here/check.c" | grep -qxF -- '    free(code);' &&
grep -A3 -F '           (unsigned long long)(layout.args - window_base));' "$here/check.c" | grep -qxF -- '    free(image);' &&
grep -A1 -Fx 'fail:' "$here/check.c" | grep -qxF -- '    free(copy);' &&
grep -A2 -Fx 'fail:' "$here/check.c" | grep -qxF -- '    free(window);' &&
grep -A1 -F '#include <stdio.h>' "$here/check.c" | grep -qxF -- '#include <stdlib.h>' &&
grep -A1 -F '#include <stdint.h>' "$here/macho.c" | grep -qxF -- '#include <stdio.h>' &&
grep -qxF -- '// stages (built here, so the check does not depend on adt/out).' "$here/check.c" &&
grep -qxF -- '// window base, so the payload itself must be position independent.' "$here/macho.c" &&
grep -A1 -F 'static int read_all(const char *path, uint8_t **bytes, size_t *length)' "$here/check.c" | grep -qxF -- '{' &&
grep -A1 -F 'int main(int argc, char **argv)' "$here/macho.c" | grep -qxF -- '{' ||
    { echo "payload: FAIL: a round-62 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-62 pins present"

# Round-63: source pins for fourteen currently-equivalent
# sites (function opening-brace respelled with a trailing
# comment in both files, CHECK macro closing-brace padding,
# DeviceTreeLength CHECK indent, SPDX identifier in both
# files).
grep -A1 -F 'static uint64_t align_up64(uint64_t value, uint64_t alignment)' "$here/check.c" | grep -qxF -- '{' &&
grep -A1 -F 'static void put32(uint8_t *at, uint32_t value)' "$here/check.c" | grep -qxF -- '{' &&
grep -A1 -F 'static void put64(uint8_t *at, uint64_t value)' "$here/check.c" | grep -qxF -- '{' &&
grep -A1 -F 'static uint16_t rd16(const uint8_t *at)' "$here/check.c" | grep -qxF -- '{' &&
grep -A1 -F 'static uint32_t rd32(const uint8_t *at)' "$here/check.c" | grep -qxF -- '{' &&
grep -A1 -F 'static uint64_t rd64(const uint8_t *at)' "$here/check.c" | grep -qxF -- '{' &&
grep -A1 -F 'int main(int argc, char **argv)' "$here/check.c" | grep -qxF -- '{' &&
grep -A1 -F 'static void put32(uint8_t *at, uint32_t value)' "$here/macho.c" | grep -qxF -- '{' &&
grep -A1 -F 'static void put64(uint8_t *at, uint64_t value)' "$here/macho.c" | grep -qxF -- '{' &&
grep -A1 -F 'static int read_all(const char *path, uint8_t **bytes, size_t *length)' "$here/macho.c" | grep -qxF -- '{' &&
grep -qxF -- '        }                                                                             \' "$here/check.c" &&
grep -qxF -- '        CHECK(rd32(args + 0x68) == adt_size, "boot_args DeviceTreeLength is the ADT length");' "$here/check.c" &&
grep -qxF -- '// SPDX-License-Identifier: BSD-2-Clause-Patent' "$here/check.c" &&
grep -qxF -- '// SPDX-License-Identifier: BSD-2-Clause-Patent' "$here/macho.c" ||
    { echo "payload: FAIL: a round-63 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-63 pins present"

# Round-64: source pins for fourteen currently-equivalent
# sites (CHECK macro line padding before the continuation
# backslash on lines 44-48, three indent respellings,
# three closing-brace trailing comments, two comment
# wordings, one blank line).
grep -qxF -- '#define CHECK(condition, what)                                                        \' "$here/check.c" &&
grep -qxF -- '    do {                                                                              \' "$here/check.c" &&
grep -qxF -- '        if (!(condition)) {                                                           \' "$here/check.c" &&
grep -qxF -- '            printf("FAIL: %s\n", what);                                               \' "$here/check.c" &&
grep -qxF -- '            goto fail;                                                                \' "$here/check.c" &&
grep -qxF -- '        for (i = 384; i < 392 && i < image_size; i++) {' "$here/check.c" &&
grep -A1 -F '        for (i = 120; i < 376 && i < image_size; i++) {' "$here/check.c" | grep -qxF -- '            if (image[i] != 0) { regs_zero = 0; break; }' &&
grep -A1 -F '        for (i = 384; i < 392 && i < image_size; i++) {' "$here/check.c" | grep -qxF -- '            if (image[i] != 0) { regs_zero = 0; break; }' &&
grep -A1 -F '    return (value + alignment - 1) & ~(alignment - 1);' "$here/check.c" | grep -qxF -- '}' &&
grep -A1 -F '    at[3] = (uint8_t)(value >> 24);' "$here/check.c" | grep -qxF -- '}' &&
grep -A1 -F '    at[3] = (uint8_t)(value >> 24);' "$here/macho.c" | grep -qxF -- '}' &&
grep -qxF -- '// The loader parses a 64-bit arm64 Mach-O: one file-backed, executable' "$here/macho.c" &&
grep -qxF -- '// Host check for the first-jump payload: the Mach-O the layout reads, the' "$here/check.c" &&
grep -A1 -F '    put32(header + 0x18, 0);                // flags' "$here/macho.c" | grep -qxF -- '' ||
    { echo "payload: FAIL: a round-64 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-64 pins present"

# Round-65: a directory as the Mach-O refuses by name, not an
# ASan allocation-size abort: ftell on a directory is LONG_MAX,
# so read_all caps the size at PA1Q_MAX_WINDOW before malloc
# (macho.c caps at PA1Q_PAYLOAD_MAX the same way). Uncapped,
# ASan aborts on the LONG_MAX allocation; capped, stderr
# stays empty and the FAIL line prints.
rc=0; "$out/check-asan" "$out" "$out/phone.bin" \
    >"$out/dirascheck.log" 2>"$out/dirascheck.err" || rc=$?
[ "$rc" = 1 ] && grep -qxF "FAIL: the Mach-O reads" "$out/dirascheck.log" &&
    [ ! -s "$out/dirascheck.err" ] ||
    { echo "payload: FAIL: a directory Mach-O gave rc $rc or stderr noise" >&2; exit 1; }
grep -qxF -- '        (unsigned long)size > PA1Q_MAX_WINDOW) {' "$here/check.c" ||
    { echo "payload: FAIL: a round-65 source pin line moved or vanished" >&2; exit 1; }
echo "payload: pass: round-65 directory Mach-O refuses by name"
