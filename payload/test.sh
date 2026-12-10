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

OUT="$out" "$here/build.sh"

flags="-std=c11 -O2 -Wall -Wextra -Werror -I$here -I$here/../adt -I$here/../window"
"$cc" $flags -o "$out/check" \
    "$here/check.c" "$here/../window/pa1q_window.c" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"
"$out/check" "$out/pa1q-test.macho" "$out/phone.bin"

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
grep -q "not a payload" "$out/empty.log" || {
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
grep -q "not a payload" "$out/big.log" || {
    echo "payload: FAIL: mkpayload gave the wrong refusal for an oversize payload" >&2
    exit 1
}
echo "payload: pass: mkpayload refuses empty and oversize payloads"
