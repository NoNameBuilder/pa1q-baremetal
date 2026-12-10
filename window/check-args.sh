#!/bin/sh
# Check the boot_args a real kernel and ADT produce, field by field.
#
#   window/check-args.sh KERNEL ADT [WINDOW_BASE] [FB_PA FB_BYTES]
#
# KERNEL is the Mach-O from the kernel build, ADT a tree from adt/out/adtgen.
# Without WINDOW_BASE the harness picks the window the injector would; the
# screen defaults to the bootloader's splash carveout (0xfc800000, 45088768
# bytes). It asserts every field XNU reads against the structure's offsets and
# the values the layout promised.
#
# CC (defaults to cc) builds the checker; OUT names the build directory.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}

[ $# -ge 2 ] || { echo "usage: $0 KERNEL ADT [WINDOW_BASE] [FB_PA FB_BYTES]" >&2; exit 2; }
[ -f "$1" ] || { echo "args: no kernel at $1" >&2; exit 1; }
[ -f "$2" ] || { echo "args: no ADT at $2" >&2; exit 1; }
command -v "$cc" >/dev/null 2>&1 || { echo "args: missing $cc" >&2; exit 1; }
mkdir -p "$out"

"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/window-check-args" "$here/pa1q_window.c" "$here/pa1q_video.c" \
    "$here/check-args.c"
"$out/window-check-args" "$@"
