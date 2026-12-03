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
# The panic log lives in the spare reserved window the probe proved writable and
# persistent (sec_debug_region, 0xa1400000..0xa1c00000). XNU's panic path writes
# through panic_info without a null check, so a tree without this node makes every
# panic unresolvable. 0xa1b80000 leaves the 35-row framebuffer band that starts at
# 0xa1500000 its full 0x61a000 bytes.
"$out/adtgen" --output "$out/pa1q.adt" --memory 0x10000000 \
    --panic-log 0xa1b80000 --panic-log-size 0x80000 \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
"$out/adtgen" --output "$out/pa1q-trust.adt" --memory 0x10000000 --trust \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
"$out/adt-check" --parse "$out/pa1q.adt" >"$out/pa1q.paths"
grep -qx "/device-tree/pram" "$out/pa1q.paths"
[ "$("$out/adt-check" --reg "$out/pa1q.adt" /device-tree/pram)" = \
  "0xa1b80000 0x80000" ] ||
    { echo "adt: FAIL: pram.reg does not name the panic region" >&2; exit 1; }
grep -qx "/device-tree/arm-io/intc" "$out/pa1q.paths"
grep -qx "/device-tree/chosen/memory-map" "$out/pa1q.paths"
grep -qx "/device-tree/cpus/cpu0" "$out/pa1q.paths"

# The phone has eight cores. The staged tree still names one boot CPU, but the
# encoder must be able to describe all eight (one running, seven waiting) and
# the decoder must see exactly those nodes. This is the same shape the QEMU
# boot has already run with an eight-CPU ADT.
# The same tree shape pointed at a machine that models its addresses. Only the
# interrupt controller, timer and PSCI conduit move; this is what lets the phone's
# node shape be booted on QEMU. Both variants carry /psci: the payload's ArmCpu
# driver starts secondaries through it, and the injector replaces its method with
# the live tree's own while the module loads.
# --panic-log is inside QEMU's RAM here, not at the phone's reserved address: the
# point of this tree is the node shape, and a region outside guest RAM cannot be
# written or read back.
"$out/adtgen" --output "$out/pa1q-qemu.adt" --memory 0x10000000 --cpus 8 --soc qemu \
    --panic-log 0x51000000 --panic-log-size 0x80000 \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
grep -qx "/device-tree/psci" "$out/pa1q.paths" ||
    { echo "adt: FAIL: the phone tree must name the PSCI conduit" >&2; exit 1; }
"$out/adt-check" --parse "$out/pa1q-qemu.adt" >"$out/pa1q-qemu.paths"
grep -qx "/device-tree/psci" "$out/pa1q-qemu.paths"

"$out/adtgen" --output "$out/pa1q-8cpu.adt" --memory 0x10000000 --cpus 8 \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
"$out/adt-check" --parse "$out/pa1q-8cpu.adt" >"$out/pa1q-8cpu.paths"
for cpu in 0 1 2 3 4 5 6 7; do
    grep -qx "/device-tree/cpus/cpu$cpu" "$out/pa1q-8cpu.paths" ||
        { echo "adt: FAIL: the eight-CPU tree has no cpu$cpu" >&2; exit 1; }
done
if grep -qx "/device-tree/cpus/cpu8" "$out/pa1q-8cpu.paths"; then
    echo "adt: FAIL: the eight-CPU tree has a ninth CPU" >&2
    exit 1
fi

# The decoder runs on a file from the phone's filesystem, in the kernel. The
# same checks and the same real tree under ASan/UBSan, where an out-of-bounds
# read is visible instead of being a kernel oops. Skipped only if the compiler
# has no runtime.
san="-g -fsanitize=address,undefined -fno-sanitize-recover=all"
parse_check=$out/adt-check
if printf 'int main(void){return 0;}\n' | "$cc" -x c - $san -o "$out/san-probe" 2>/dev/null; then
    rm -f "$out/san-probe"
    "$cc" $flags $san -o "$out/adt-check-san" \
        "$here/adt.c" "$here/pa1q_adt.c" "$here/check.c" "$window/pa1q_window.c"
    "$out/adt-check-san"
    "$out/adt-check-san" --parse "$out/pa1q.adt" >/dev/null
    parse_check=$out/adt-check-san
    echo "adt: sanitizer pass clean"
else
    echo "adt: sanitizers skipped (no ASan/UBSan runtime)"
fi

# A truncated tree is the realistic corruption: a short read, a copy that was
# cut off, a file that is not the tree at all. Every prefix must be rejected
# without reading past the buffer. The sanitizer build is used when it exists,
# so a parser overrun shows up as a failure here instead of an oops on the
# phone.
for n in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 24 32 40 48 64 100 200 \
         400 800 1600 3200 6400 9000; do
    head -c "$n" "$out/pa1q.adt" > "$out/trunc.adt"
    if "$parse_check" --parse "$out/trunc.adt" >/dev/null 2>&1; then
        echo "adt: FAIL: a $n-byte prefix parsed as a tree" >&2
        exit 1
    fi
done
echo "adt: pass: every truncated prefix is rejected"

echo "adt: pass"
