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
# The truncation sweep runs on the plain build unconditionally: it is logic,
# not only memory safety, and gating it on the sanitizer probe let a missing
# runtime skip the sweep, the boundaries and the exact codes with rc 0.
"$out/window-check-real" --truncate "$1"

# The image is a file the loader reads from /data/local/tmp. The same parser
# under ASan/UBSan on every header prefix and segment boundary of the real
# image (the only lengths whose parse result can differ), so an overrun is a
# host failure instead of an oops before the window is claimed. Skipped only
# if the compiler has no sanitizer runtime.
san="-g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all"
printf 'int main(void){return 0;}\n' >"$out/san-probe.c"
# A probe that cannot build a plain program means the environment is broken,
# not that the sanitizer runtime is absent: failing here keeps an unrelated
# probe failure (disk full, bad flags) from silently skipping the truncation
# pass below. Only a plain program that builds while the sanitizer one does
# not is the documented missing-runtime skip.
if ! "$cc" -x c "$out/san-probe.c" -o "$out/san-probe-plain" 2>/dev/null; then
    echo "window: FAIL: $cc cannot build a plain program; the sanitizer probe cannot be trusted" >&2
    exit 1
fi
rm -f "$out/san-probe-plain"
if "$cc" -x c "$out/san-probe.c" $san \
        -o "$out/san-probe" 2>"$out/san-probe.err"; then
    rm -f "$out/san-probe"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/window-check-real-san" "$here/pa1q_window.c" \
        "$here/check-real.c"
    "$out/window-check-real-san" "$@"
    "$out/window-check-real-san" --truncate "$1"
else
    if grep -qiE 'asan|ubsan|sanitizer' "$out/san-probe.err"; then
        echo "window: WARNING: sanitizer pass skipped (no runtime: $(sed -n '1p' "$out/san-probe.err")); parser memory safety unproven on this host" >&2
    else
        echo "window: FAIL: sanitizer probe failed for a non-runtime reason; refusing to skip the sanitizer pass" >&2
        cat "$out/san-probe.err" >&2
        exit 1
    fi
fi
