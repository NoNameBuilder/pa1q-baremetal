#!/bin/sh
# Build and run the flat device tree checks.
#
#   adt/test.sh
#
# Needs a host C compiler. The encoder is the same code the injector will call;
# this only exercises it on the host and reads the bytes back.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}
window=$(cd "$here/../window" && pwd)

command -v "$cc" >/dev/null 2>&1 || { echo "adt: missing $cc" >&2; exit 1; }
mkdir -p "$out"

flags="-std=c11 -O2 -Wall -Wextra -Werror -I$here -I$window"

"$cc" $flags -o "$out/adt-check" \
    "$here/adt.c" "$here/pa1q_adt.c" "$here/check.c" "$window/pa1q_window.c"
"$cc" $flags -o "$out/adtgen" \
    "$here/adt.c" "$here/pa1q_adt.c" "$here/gen.c"

"$out/adt-check"

# The file the injector would stage, parsed by the same strict decoder. No
# --trust: the injector is handed no trust cache yet (there is no real one for
# a native-only build), and the layout refuses a tree that names one while the
# caller passes none. The trust pair is exercised by adt-check's own cases; a
# tree with it comes back with `--trust` when there is a cache to stage.
"$out/adtgen" --output "$out/pa1q.adt" --memory 0x10000000 \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
"$out/adtgen" --output "$out/pa1q-trust.adt" --memory 0x10000000 --trust \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
"$out/adt-check" --parse "$out/pa1q.adt" >"$out/pa1q.paths"
grep -qx "/device-tree/arm-io/intc" "$out/pa1q.paths"
grep -qx "/device-tree/chosen/memory-map" "$out/pa1q.paths"
grep -qx "/device-tree/cpus/cpu0" "$out/pa1q.paths"

echo "adt: pass"
