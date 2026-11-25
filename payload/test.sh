#!/bin/sh
# Build the first-jump payload and check the Mach-O and its window layout.
#
#   ./test.sh
#
# Needs an aarch64 assembler/linker (CC defaults to clang) and a host C
# compiler. Nothing here touches a phone, and nothing here boots QEMU.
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
