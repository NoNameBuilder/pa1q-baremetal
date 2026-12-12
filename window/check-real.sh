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

rm -f "$out/window-check-real"
"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/window-check-real" "$here/pa1q_window.c" "$here/check-real.c"
[ -x "$out/window-check-real" ] || { echo "window: FAIL: building window-check-real produced no executable" >&2; exit 1; }
"$out/window-check-real" "$@"

# Operator-address refusals: the default argv never reaches parse_ram, so
# every silent-accept clause (space, minus, octal, trailing junk, overflow)
# was deletable while the suite passed. Each spelling must refuse rc 2 by
# name in the RAM_START and RAM_END slots.
for bad in '' '-1' ' 0x1' '010' '0xzz' '0x1g' '0x10000000000000000'; do
    if "$out/window-check-real" "$1" "$2" "$bad" 0xb00000000 \
            >"$out/parse-probe.log" 2>&1; then
        echo "window: FAIL: RAM_START '$bad' was accepted" >&2
        exit 1
    fi
    grep -Fq "check-real: RAM_START is not a number: $bad" "$out/parse-probe.log" || {
        echo "window: FAIL: RAM_START '$bad' gave the wrong refusal" >&2
        cat "$out/parse-probe.log" >&2
        exit 1
    }
done
echo "window: pass: malformed RAM_START spellings are refused"

for bad in '' '-1' ' 0x1' '010' '0xzz' '0x1g' '0x10000000000000000'; do
    if "$out/window-check-real" "$1" "$2" 0x80000000 "$bad" \
            >"$out/parse-probe.log" 2>&1; then
        echo "window: FAIL: RAM_END '$bad' was accepted" >&2
        exit 1
    fi
    grep -Fq "check-real: RAM_END is not a number: $bad" "$out/parse-probe.log" || {
        echo "window: FAIL: RAM_END '$bad' gave the wrong refusal" >&2
        cat "$out/parse-probe.log" >&2
        exit 1
    }
done
echo "window: pass: malformed RAM_END spellings are refused"

# A tree naming a trust cache and a ramdisk: the staged ADT names neither,
# so the payload branches (alloc, patterned readback) never ran. Build
# adtgen here rather than trusting adt/out to be fresh, name both payloads,
# and require the layout to place a 4096-byte trust cache.
rm -f "$out/adtgen"
"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here/../adt" \
    -o "$out/adtgen" "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c" \
    "$here/../adt/gen.c" || { echo "window: FAIL: cannot build adtgen for the payload fixture" >&2; exit 1; }
[ -x "$out/adtgen" ] || { echo "window: FAIL: building adtgen produced no executable" >&2; exit 1; }
"$out/adtgen" --output "$out/payload.adt" --memory 0x10000000 --cpus 8 \
    --trust --ramdisk >"$out/adtgen.log" 2>&1 || {
    echo "window: FAIL: adtgen cannot emit the trust+ramdisk fixture" >&2
    cat "$out/adtgen.log" >&2
    exit 1
}
"$out/window-check-real" "$1" "$out/payload.adt" >"$out/payload.log" 2>&1 || {
    echo "window: FAIL: the trust+ramdisk tree does not lay out" >&2
    cat "$out/payload.log" >&2
    exit 1
}
grep -Eq 'trust [0-9a-f]+\+4096$' "$out/payload.log" || {
    echo "window: FAIL: the trust+ramdisk run placed no 4096-byte trust cache" >&2
    cat "$out/payload.log" >&2
    exit 1
}
grep -Eq 'ramdisk [0-9a-f]+\+4096$' "$out/payload.log" || {
    echo "window: FAIL: the trust+ramdisk run placed no 4096-byte ramdisk" >&2
    cat "$out/payload.log" >&2
    exit 1
}
echo "window: pass: a trust+ramdisk tree lays out with patterned payloads"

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
    rm -f "$out/window-check-real-san"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/window-check-real-san" "$here/pa1q_window.c" \
        "$here/check-real.c"
    [ -x "$out/window-check-real-san" ] || { echo "window: FAIL: building window-check-real-san produced no executable" >&2; exit 1; }
    "$out/window-check-real-san" "$@"
    "$out/window-check-real-san" --truncate "$1"
else
    # Exact linker phrases only: a whole-file substring match let any
    # unrelated failure whose path or text mentioned "asan" skip the pass.
    if grep -Eq 'cannot find -lasan|cannot find -lubsan|libclang_rt\.asan|library not found for -lasan|undefined reference to __(asan|ubsan)_' "$out/san-probe.err"; then
        echo "window: WARNING: sanitizer pass skipped (no runtime: $(sed -n '1p' "$out/san-probe.err")); parser memory safety unproven on this host" >&2
    else
        echo "window: FAIL: sanitizer probe failed for a non-runtime reason; refusing to skip the sanitizer pass" >&2
        cat "$out/san-probe.err" >&2
        exit 1
    fi
fi
