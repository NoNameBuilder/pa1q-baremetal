#!/bin/sh
# Build the pa1q first-jump test payload: a Mach-O the window layout accepts.
#
#   ./build.sh
#
# Outputs (in out/):
#   phone.bin          the position-independent code
#   phone.elf          the same code linked at 0x100000000
#   pa1q-test.macho    the file pa1qgo --image takes
#   mkpayload          the host tool that wraps phone.bin as a Mach-O
#
# It needs an aarch64 assembler and linker. CC defaults to clang, which
# assembles for aarch64 with --target and needs no sysroot for this file; the
# NDK's aarch64-linux-android26-clang works too. LD/OBJCOPY default to
# ld.lld/llvm-objcopy, HOSTCC to cc (it builds mkpayload, which runs here),
# and OUT to out/.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-clang}
ld=${LD:-ld.lld}
objcopy=${OBJCOPY:-llvm-objcopy}
hostcc=${HOSTCC:-cc}
vmaddr=0x100000000

for tool in "$cc" "$ld" "$objcopy" "$hostcc" od tr grep; do
    command -v "$tool" >/dev/null 2>&1 || { echo "payload: missing $tool" >&2; exit 1; }
done
mkdir -p "$out"

"$cc" --target=aarch64-linux-gnu -Wall -Wextra -Werror -c -nostdlib -ffreestanding -fno-pic \
      -fno-stack-protector -mgeneral-regs-only -o "$out/phone.o" "$here/phone.S"
"$ld" -Ttext="$vmaddr" -e _start -o "$out/phone.elf" "$out/phone.o"
"$objcopy" -O binary "$out/phone.elf" "$out/phone.bin"

if [ ! -s "$out/phone.bin" ]; then
    echo "payload: FAIL: the payload is empty" >&2
    exit 1
fi
# An unresolved `b`/`bl` is `b .+0`/`bl .+0`: it branches to itself. The stub's
# build refuses the same signature; here it would be a payload that never
# reaches its own halt.
# Dump to files first: a pipeline's status is its last command's, so a
# failing od/tr would look like "signature absent" and skip the check.
od -An -tx4 -v "$out/phone.bin" > "$out/phone.dump" ||
    { echo "payload: FAIL: cannot dump the payload" >&2; exit 1; }
if grep -qwE '14000000|94000000' "$out/phone.dump"; then
    echo "payload: FAIL: the payload has an unresolved branch" >&2
    exit 1
fi
od -An -tx1 -v "$out/phone.bin" > "$out/phone.dump" ||
    { echo "payload: FAIL: cannot dump the payload" >&2; exit 1; }
# The segment is linked at 0x100000000 and rebased to the window base, so a
# literal of the link address would point at the wrong place; the payload is
# PC-relative/register addressing only.
tr -d ' \n' < "$out/phone.dump" > "$out/phone.hex" ||
    { echo "payload: FAIL: cannot flatten the payload dump" >&2; exit 1; }
if grep -q '0000000001000000' "$out/phone.hex"; then
    echo "payload: FAIL: the payload holds its link address" >&2
    exit 1
fi
rm -f "$out/phone.dump" "$out/phone.hex"

# mkpayload runs on this host, so the HOST compiler builds it: with the NDK's
# aarch64 clang as CC that produced an aarch64 binary the host cannot exec.
"$hostcc" -O2 -Wall -Wextra -Werror -o "$out/mkpayload" "$here/macho.c"
"$out/mkpayload" "$out/phone.bin" "$out/pa1q-test.macho"
code_bytes=$(wc -c < "$out/phone.bin")
macho_bytes=$(wc -c < "$out/pa1q-test.macho")
echo "payload: $code_bytes bytes of code, $macho_bytes bytes Mach-O"
