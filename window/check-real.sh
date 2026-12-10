#!/bin/sh
# Lay out a real kernel and ADT with the injector's own code.
#
#   window/check-real.sh KERNEL ADT [RAM_START RAM_END]
#
# KERNEL is the Mach-O from the kernel build, ADT a tree from adt/out/adtgen.
# RAM_START/RAM_END default to the Sun map (0x80000000, 14 GiB). This is the
# last host check before the window is handed to EL1: it proves the image
# parses, its segments fit, the chosen window misses the firmware's reserved
# regions, and it prints the addresses the module needs.
#
# CC (defaults to cc) builds the checker; OUT names the build directory.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}

[ $# -eq 2 ] || [ $# -eq 4 ] || { echo "usage: $0 KERNEL ADT [RAM_START RAM_END]" >&2; exit 2; }
[ -f "$1" ] || { echo "window: no kernel at $1" >&2; exit 1; }
[ -f "$2" ] || { echo "window: no ADT at $2" >&2; exit 1; }
command -v "$cc" >/dev/null 2>&1 || { echo "window: missing $cc" >&2; exit 1; }
mkdir -p "$out"

"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/window-check-real" "$here/pa1q_window.c" "$here/check-real.c"
"$out/window-check-real" "$@"

# The image is a file the loader reads from /data/local/tmp. The same parser
# under ASan/UBSan on every header prefix and segment boundary of the real
# image (the only lengths whose parse result can differ), so an overrun is a
# host failure instead of an oops before the window is claimed. Skipped only
# if the compiler has no sanitizer runtime.
san="-g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all"
if printf 'int main(void){return 0;}\n' | "$cc" -x c - $san \
        -o "$out/san-probe" 2>/dev/null; then
    rm -f "$out/san-probe"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/window-check-real-san" "$here/pa1q_window.c" \
        "$here/check-real.c"
    "$out/window-check-real-san" --truncate "$1"
else
    echo "window: kernel truncation skipped (no ASan/UBSan runtime)"
fi
