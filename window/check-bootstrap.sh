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
#
# CC (defaults to cc) builds the checker; OUT names the build directory.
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

# A frame near the top of the address space used to wrap the rounded-up
# limit under the TTBR0 check and map zero blocks, so an absurd FB_PA
# passed the sweep instead of being refused.
if "$out/window-check-bootstrap" "$1" "$2" 0x80000000 0xb00000000 \
        0xfffff00000000000 0x1000 >"$out/fbtop.log" 2>&1; then
    echo "bootstrap: FAIL: a frame past the TTBR0 range was accepted" >&2
    exit 1
fi
grep -q "past the 38-bit TTBR0 range" "$out/fbtop.log" || {
    echo "bootstrap: FAIL: the past-range frame gave the wrong refusal" >&2
    exit 1
}
echo "bootstrap: pass: a frame past the TTBR0 range is refused"

# A RAM top at 2^64-1 used to wrap the sweep bounds (base + window_size) and
# the V=P limit sum back under VA_LIMIT, so the sweep never ended. The run
# must refuse quickly, not hang (timeout rc 124) or pass.
if command -v timeout >/dev/null 2>&1; then
    rc=0
    timeout 10 "$out/window-check-bootstrap" "$1" "$2" \
        0xffffffff00000000 0xffffffffffffffff 0xfc800000 45088768 \
        >"$out/ramtop.log" 2>&1 || rc=$?
    if [ "$rc" = 0 ] || [ "$rc" = 124 ]; then
        echo "bootstrap: FAIL: a RAM top at 2^64-1 was accepted or hung (rc $rc)" >&2
        exit 1
    fi
    # Any other nonzero status (segfault 139, abort, exec failure 127) also
    # lands here, so the refusal itself must be in the log, not just the code.
    grep -q "past the 38-bit TTBR0 range" "$out/ramtop.log" || {
        echo "bootstrap: FAIL: the RAM-top run gave the wrong refusal (rc $rc)" >&2
        sed -n '1,10p' "$out/ramtop.log" >&2
        exit 1
    }
    echo "bootstrap: pass: a RAM top at 2^64-1 is refused"
else
    # Without timeout the wrap test cannot be run bounded at all; skipping it
    # silently would let a reintroduced hang ship on such a host.
    echo "bootstrap: WARNING: RAM-top wrap test skipped (no timeout on PATH)" >&2
fi

# FB_PA=0 skips the frame map, so a huge FB_BYTES there used to skip the
# wrap check too and the block count printed wrapped to 0. Refuse by name.
if "$out/window-check-bootstrap" "$1" "$2" 0x80000000 0xb00000000 \
        0 0xffffffffffffffff >"$out/fbzero.log" 2>&1; then
    echo "bootstrap: FAIL: a frame at FB_PA=0 with huge FB_BYTES was accepted" >&2
    exit 1
fi
grep -q "past the 38-bit TTBR0 range" "$out/fbzero.log" || {
    echo "bootstrap: FAIL: the FB_PA=0 huge frame gave the wrong refusal" >&2
    exit 1
}
echo "bootstrap: pass: a frame at FB_PA=0 with huge FB_BYTES is refused"

"$out/window-check-bootstrap" "$@"

# The same run under ASan/UBSan: the model walks attacker-shaped addresses
# (the sweep bounds, the frame limit), and a plain-only pass leaves those
# reads unproven. A non-runtime probe failure refuses instead of skipping.
san="-g -O1 -fsanitize=address,undefined -fno-sanitize-recover=all"
printf 'int main(void){return 0;}\n' >"$out/san-probe.c"
if ! "$cc" -x c "$out/san-probe.c" -o "$out/san-probe-plain" 2>/dev/null; then
    echo "bootstrap: FAIL: $cc cannot build a plain program; the sanitizer probe cannot be trusted" >&2
    exit 1
fi
rm -f "$out/san-probe-plain"
if "$cc" -x c "$out/san-probe.c" $san \
        -o "$out/san-probe" 2>"$out/san-probe.err"; then
    rm -f "$out/san-probe"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/window-check-bootstrap-san" "$here/pa1q_window.c" \
        "$here/check-bootstrap.c"
    "$out/window-check-bootstrap-san" "$@"
    echo "bootstrap: sanitizer pass clean"
else
    if grep -qiE 'asan|ubsan|sanitizer' "$out/san-probe.err"; then
        echo "bootstrap: WARNING: sanitizer pass skipped (no runtime: $(sed -n '1p' "$out/san-probe.err"))" >&2
    else
        echo "bootstrap: FAIL: sanitizer probe failed for a non-runtime reason; refusing to skip the sanitizer pass" >&2
        cat "$out/san-probe.err" >&2
        exit 1
    fi
fi
