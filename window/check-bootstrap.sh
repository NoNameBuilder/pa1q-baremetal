#!/bin/sh
# Model start.s's bootstrap page tables for a real kernel and window.
#
#   window/check-bootstrap.sh KERNEL ADT [RAM_START RAM_END] [FB_PA FB_BYTES]
#
# KERNEL is the Mach-O from the kernel build, ADT a tree from adt/out/adtgen.
# RAM_START/RAM_END default to the Sun map (0x80000000, 0xb00000000) and the
# screen to the bootloader's splash carveout (0xfc800000, 45088768 bytes). The
# harness refuses a window the patched kernel would reset on before a console
# exists, and sweeps every clear 2 MiB window in the map.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}

[ $# -ge 2 ] || { echo "usage: $0 KERNEL ADT [RAM_START RAM_END] [FB_PA FB_BYTES]" >&2; exit 2; }
[ -f "$1" ] || { echo "bootstrap: no kernel at $1" >&2; exit 1; }
[ -f "$2" ] || { echo "bootstrap: no ADT at $2" >&2; exit 1; }
command -v "$cc" >/dev/null 2>&1 || { echo "bootstrap: missing $cc" >&2; exit 1; }
mkdir -p "$out"

"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/window-check-bootstrap" "$here/pa1q_window.c" "$here/check-bootstrap.c"
"$out/window-check-bootstrap" "$@"
