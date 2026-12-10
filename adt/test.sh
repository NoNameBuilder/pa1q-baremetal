#!/bin/sh
# Build and run the flat device tree checks.
#
#   adt/test.sh
#
# Needs a host C compiler (CC, defaults to cc; OUT names the build directory).
# The encoder is the same code the injector will call;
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
# pram.reg's host placeholder: only its size is meaningful to the phone run.
# The module rewrites the pair at load to the runtime ramoops region (the
# AP-owned region firmware allocates from alloc-ranges), because this slice
# sits inside adspslpi_region -- the ADSP firmware image itself -- and AP
# reads into that span abort on the fabric. XNU's panic path writes through
# panic_info without a null check, so a tree without this node makes every
# panic unresolvable.
"$out/adtgen" --output "$out/pa1q.adt" --memory 0x10000000 --cpus 8 \
    --panic-log 0xa1b80000 --panic-log-size 0x80000 \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
"$out/adtgen" --output "$out/pa1q-trust.adt" --memory 0x10000000 --trust \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
"$out/adtgen" --output "$out/pa1q-ramdisk.adt" --memory 0x10000000 --ramdisk \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
"$out/adt-check" --parse "$out/pa1q.adt" >"$out/pa1q.paths"
grep -qx "/device-tree/pram" "$out/pa1q.paths"
if ! reg_out=$("$out/adt-check" --reg "$out/pa1q.adt" /device-tree/pram); then
    echo "adt: FAIL: adt-check --reg pram failed" >&2; exit 1
fi
[ "$reg_out" = "0xa1b80000 0x80000" ] ||
    { echo "adt: FAIL: pram.reg does not name the panic region" >&2; exit 1; }
# The XNU side needs the pair too: chosen/embedded-panic-log-size must
# exist and equal the pram reg size, or pe_init refuses the region.
if ! panic_size=$("$out/adt-check" --prop "$out/pa1q.adt" /device-tree/chosen embedded-panic-log-size); then
    echo "adt: FAIL: adt-check --prop embedded-panic-log-size failed" >&2; exit 1
fi
[ "$panic_size" = "0x80000" ] ||
    { echo "adt: FAIL: embedded-panic-log-size is '$panic_size', want 0x80000" >&2; exit 1; }
# --memory must reach darwinboot-memory-size, not just validate: every
# successful case above used the 0x10000000 default, so a generator that
# discards --memory passed. A non-default size read back pins it.
"$out/adtgen" --output "$out/mem.adt" --memory 0x20000000 --cpus 8 \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
if ! mem_size=$("$out/adt-check" --prop "$out/mem.adt" /device-tree/chosen darwinboot-memory-size); then
    echo "adt: FAIL: adt-check --prop darwinboot-memory-size failed" >&2; exit 1
fi
[ "$mem_size" = "0x20000000" ] ||
    { echo "adt: FAIL: darwinboot-memory-size is '$mem_size', want 0x20000000" >&2; exit 1; }
echo "adt: pass: --memory and the panic pair are read back from the generated tree"
# The seed must come back byte for byte: a nibble-swapped or zeroed --seed
# left every path and pram.reg untouched, so nothing read it back.
python3 - "$out/pa1q.adt" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
if data.find(bytes(range(64))) < 0:
    print('adt: FAIL: chosen/random-seed does not hold the --seed bytes', file=sys.stderr)
    sys.exit(1)
PY
# The --trust tree must actually carry the pair, and the plain tree must
# not. Read back through --prop as the two zero cells the builder emits:
# a raw substring grep could not tell a pair from a stray name anywhere
# in the file, and never saw the contents at all.
"$out/adt-check" --parse "$out/pa1q-trust.adt" >"$out/pa1q-trust.paths"
if ! trust_pair=$("$out/adt-check" --prop "$out/pa1q-trust.adt" /device-tree/chosen/memory-map TrustCache); then
    echo "adt: FAIL: adt-check --prop TrustCache failed on the --trust tree" >&2; exit 1
fi
[ "$trust_pair" = "0x0 0x0" ] ||
    { echo "adt: FAIL: TrustCache pair is '$trust_pair', want 0x0 0x0" >&2; exit 1; }
if "$out/adt-check" --prop "$out/pa1q.adt" /device-tree/chosen/memory-map TrustCache \
        >"$out/notrust.out" 2>"$out/notrust.err"; then
    echo "adt: FAIL: the no-trust tree carries a TrustCache pair" >&2
    exit 1
fi
if ! ramdisk_pair=$("$out/adt-check" --prop "$out/pa1q-ramdisk.adt" /device-tree/chosen/memory-map RAMDisk); then
    echo "adt: FAIL: adt-check --prop RAMDisk failed on the --ramdisk tree" >&2; exit 1
fi
[ "$ramdisk_pair" = "0x0 0x0" ] ||
    { echo "adt: FAIL: RAMDisk pair is '$ramdisk_pair', want 0x0 0x0" >&2; exit 1; }
if "$out/adt-check" --prop "$out/pa1q-ramdisk.adt" /device-tree/chosen/memory-map TrustCache \
        >"$out/notrust2.out" 2>"$out/notrust2.err"; then
    echo "adt: FAIL: the --ramdisk tree carries a TrustCache pair" >&2
    exit 1
fi
echo "adt: pass: the seed bytes and the trust/ramdisk pairs are read back from the trees"
grep -qx "/device-tree/arm-io/intc" "$out/pa1q.paths"
grep -qx "/device-tree/chosen/memory-map" "$out/pa1q.paths"
for cpu in 0 1 2 3 4 5 6 7; do
    grep -qx "/device-tree/cpus/cpu$cpu" "$out/pa1q.paths" ||
        { echo "adt: FAIL: the phone tree has no cpu$cpu" >&2; exit 1; }
done
if grep -qx "/device-tree/cpus/cpu8" "$out/pa1q.paths"; then
    echo "adt: FAIL: the phone tree has a ninth CPU" >&2
    exit 1
fi

# The generated phone tree's exact node sequence: existence greps above
# cannot see a reordered, duplicated or extra node.
cat >"$out/pa1q.want" <<'EOF'
/device-tree
/device-tree/chosen
/device-tree/chosen/memory-map
/device-tree/chosen/manifest-properties
/device-tree/cpus
/device-tree/cpus/cpu0
/device-tree/cpus/cpu1
/device-tree/cpus/cpu2
/device-tree/cpus/cpu3
/device-tree/cpus/cpu4
/device-tree/cpus/cpu5
/device-tree/cpus/cpu6
/device-tree/cpus/cpu7
/device-tree/psci
/device-tree/arm-io
/device-tree/arm-io/intc
/device-tree/pram
/device-tree/defaults
/device-tree/options
/device-tree/product
EOF
cmp -s "$out/pa1q.paths" "$out/pa1q.want" ||
    { echo "adt: FAIL: the phone tree node sequence drifted:" >&2
      diff "$out/pa1q.want" "$out/pa1q.paths" >&2; exit 1; }
echo "adt: pass: the phone tree carries exactly the twenty nodes, in order"

# parse_size refuses a leading space, a minus sign and a leading-zero octal
# at the parser: strtoull used to skip the space (rc 0), negate "-1" to
# 2^64-1 (refused later by the builder, rc 1) and read "010000000" as octal.
# All must now fail as a bad --memory, rc 2.
for bad in " 0x10000000" "-1" "010000000"; do
    if "$out/adtgen" --output "$out/neg.adt" --memory "$bad" 2>"$out/neg.err"; then
        echo "adt: FAIL: adtgen accepted --memory '$bad'" >&2
        exit 1
    else
        rc=$?
    fi
    [ "$rc" = 2 ] || { echo "adt: FAIL: --memory '$bad' gave rc $rc, not 2" >&2; exit 1; }
    grep -qx "adtgen: bad --memory" "$out/neg.err" ||
        { echo "adt: FAIL: --memory '$bad' was not refused at the parser" >&2; exit 1; }
done
echo "adt: pass: a leading-space, negative or octal --memory is refused at the parser"

# A lone --panic-log-size used to reach the builder's pair check and fail as a
# generic rejection, and an explicit --panic-log-size 0 was silently replaced
# by the 256 KiB default. Both are refused at the parser now, rc 2.
if "$out/adtgen" --output "$out/lone.adt" --panic-log-size 0x80000 2>"$out/lone.err"; then
    echo "adt: FAIL: adtgen accepted a lone --panic-log-size" >&2
    exit 1
else
    rc=$?
fi
[ "$rc" = 2 ] || { echo "adt: FAIL: a lone --panic-log-size gave rc $rc, not 2" >&2; exit 1; }
grep -qx "adtgen: --panic-log-size needs --panic-log" "$out/lone.err" ||
    { echo "adt: FAIL: a lone --panic-log-size was not refused by name" >&2; exit 1; }
if "$out/adtgen" --output "$out/zero.adt" --panic-log 0xa1b80000 --panic-log-size 0 2>"$out/zero.err"; then
    echo "adt: FAIL: adtgen accepted an explicit --panic-log-size 0" >&2
    exit 1
else
    rc=$?
fi
[ "$rc" = 2 ] || { echo "adt: FAIL: --panic-log-size 0 gave rc $rc, not 2" >&2; exit 1; }
grep -qx "adtgen: --panic-log-size 0 is not a panic region" "$out/zero.err" ||
    { echo "adt: FAIL: --panic-log-size 0 was not refused by name" >&2; exit 1; }
echo "adt: pass: a lone or zero --panic-log-size is refused at the parser"
# An explicit --panic-log 0 alone used to equal omitting the flag: exit 0
# and a tree with no pram node at all.
if "$out/adtgen" --output "$out/zeroaddr.adt" --panic-log 0 2>"$out/zeroaddr.err"; then
    echo "adt: FAIL: adtgen accepted an explicit --panic-log 0" >&2
    exit 1
else
    rc=$?
fi
[ "$rc" = 2 ] || { echo "adt: FAIL: --panic-log 0 gave rc $rc, not 2" >&2; exit 1; }
grep -qx "adtgen: --panic-log 0 is not a panic region" "$out/zeroaddr.err" ||
    { echo "adt: FAIL: --panic-log 0 was not refused by name" >&2; exit 1; }
echo "adt: pass: an explicit --panic-log 0 is refused at the parser"

# A full device refuses the write: adtgen must say so by name, not leave a
# partial tree behind a success exit.
if [ -w /dev/full ]; then
    rc=0
    "$out/adtgen" --output /dev/full --memory 0x10000000 --cpus 8 \
            --panic-log 0xa1b80000 --panic-log-size 0x80000 2>"$out/full.err" || rc=$?
    if [ "$rc" != 1 ]; then
        echo "adt: FAIL: a write to /dev/full gave rc $rc, not 1" >&2
        exit 1
    fi
    grep -qx "adtgen: cannot write /dev/full" "$out/full.err" ||
        { echo "adt: FAIL: a write to /dev/full was not refused by name" >&2; exit 1; }
    echo "adt: pass: a write to /dev/full is refused by name"
else
    echo "adt: FAIL: /dev/full is not writable; the short-write case cannot run in this environment" >&2
    exit 1
fi

# Builder refusals that used to emit a tree: a panic region wrapping past
# 2^64, a model/target-type that truncates in XNU's fixed buffers, and a
# ninth CPU whose redistributor frame starts past the GICR region end
# (8 frames * 0x40000 stride = the 0x200000 region exactly).
for name in wrap longmodel longproduct ninecpus plusmemory; do
    # Defaults first, then the one offending option replaces (never appends
    # a second --memory/--cpus): a duplicate-option reply must not be what
    # "refuses" a case, and each case names its exact rc and refusal line.
    extra="--memory 0x10000000 --cpus 8"
    want_rc=1
    want="adtgen: the tree was rejected"
    case $name in
        wrap) extra="$extra --panic-log 0xfffffffffffff000 --panic-log-size 0x2000" ;;
        longmodel) extra="$extra --model 0123456789012345678901234567890123456789" ;;
        longproduct) extra="$extra --product 01234567890123456789" ;;
        ninecpus) extra="--memory 0x10000000 --cpus 9" ;;
        plusmemory)
            extra="--memory +010 --cpus 8"; want_rc=2; want="adtgen: bad --memory" ;;
    esac
    rm -f "$out/$name.adt"
    rc=0
    # shellcheck disable=SC2086 -- $extra is the option list built above
    "$out/adtgen" --output "$out/$name.adt" $extra \
            --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f \
            2>"$out/$name.err" || rc=$?
    if [ "$rc" = 0 ]; then
        echo "adt: FAIL: adtgen accepted $name ($extra)" >&2
        exit 1
    fi
    [ "$rc" = "$want_rc" ] ||
        { echo "adt: FAIL: $name gave rc $rc, not $want_rc" >&2; exit 1; }
    grep -qxF "$want" "$out/$name.err" ||
        { echo "adt: FAIL: $name was not refused by name (want '$want')" >&2; exit 1; }
    if [ -e "$out/$name.adt" ]; then
        echo "adt: FAIL: $name left an output tree behind its refusal" >&2
        exit 1
    fi
    echo "adt: pass: $name is refused"
done

# gen.c CLI refusals, one per clause, each pinned to its rc and exact
# line: every one of these paths used to be reachable only on paper.
seed128=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f
usage_line="usage: adtgen --output FILE [--memory SIZE] [--cpus COUNT] [--trust] [--ramdisk] [--seed HEX128] [--random] [--soc pa1q|qemu] [--model NAME] [--product NAME] [--panic-log ADDR [--panic-log-size SIZE]]"
expect_gen_refusal() {
    _name=$1; _want_rc=$2; _want=$3; shift 3
    rm -f "$out/cli-$_name.adt"
    _rc=0
    "$out/adtgen" --output "$out/cli-$_name.adt" "$@" --seed "$seed128" \
        2>"$out/cli-$_name.err" || _rc=$?
    [ "$_rc" = "$_want_rc" ] ||
        { echo "adt: FAIL: $_name gave rc $_rc, not $_want_rc" >&2; exit 1; }
    grep -qxF "$_want" "$out/cli-$_name.err" ||
        { echo "adt: FAIL: $_name was not refused by name (want '$_want')" >&2
          cat "$out/cli-$_name.err" >&2; exit 1; }
    if [ -e "$out/cli-$_name.adt" ]; then
        echo "adt: FAIL: $_name left an output tree behind its refusal" >&2
        exit 1
    fi
    echo "adt: pass: $_name is refused (rc $_want_rc)"
}
expect_gen_refusal cpus0 2 "adtgen: bad --cpus" --cpus 0
expect_gen_refusal cpus65 2 "adtgen: bad --cpus" --cpus 65
expect_gen_refusal trailgarbage 2 "adtgen: bad --memory" --memory 0x10000000g
expect_gen_refusal overflow 2 "adtgen: bad --memory" --memory 0xfffffffffffffffff
expect_gen_refusal socbogus 2 "adtgen: bad --soc" --soc bogus
expect_gen_refusal unknownopt 2 "$usage_line" --bogus

# Usage with no --output, and a trailing option with no value.
rc=0
"$out/adtgen" --memory 0x10000000 --seed "$seed128" 2>"$out/cli-nooutput.err" || rc=$?
[ "$rc" = 2 ] || { echo "adt: FAIL: missing --output gave rc $rc, not 2" >&2; exit 1; }
grep -qxF "$usage_line" "$out/cli-nooutput.err" ||
    { echo "adt: FAIL: missing --output was not refused with the usage line" >&2; exit 1; }
echo "adt: pass: missing --output is refused with the usage line"
rc=0
"$out/adtgen" --output "$out/cli-noval.adt" --memory 2>"$out/cli-noval.err" || rc=$?
[ "$rc" = 2 ] || { echo "adt: FAIL: a valueless --memory gave rc $rc, not 2" >&2; exit 1; }
grep -qxF "$usage_line" "$out/cli-noval.err" ||
    { echo "adt: FAIL: a valueless --memory was not refused with the usage line" >&2; exit 1; }
echo "adt: pass: a trailing option without a value is refused with the usage line"

# Bad seeds: too short, and the right length with a non-hex digit.
rc=0
"$out/adtgen" --output "$out/cli-seedshort.adt" --seed abcd 2>"$out/cli-seedshort.err" || rc=$?
[ "$rc" = 2 ] || { echo "adt: FAIL: a short --seed gave rc $rc, not 2" >&2; exit 1; }
grep -qxF "adtgen: --seed needs 128 hex digits" "$out/cli-seedshort.err" ||
    { echo "adt: FAIL: a short --seed was not refused by name" >&2; exit 1; }
badseed=""
while [ ${#badseed} -lt 128 ]; do badseed="${badseed}g"; done
rc=0
"$out/adtgen" --output "$out/cli-seednonhex.adt" --seed "$badseed" 2>"$out/cli-seednonhex.err" || rc=$?
[ "$rc" = 2 ] || { echo "adt: FAIL: a non-hex --seed gave rc $rc, not 2" >&2; exit 1; }
grep -qxF "adtgen: --seed needs 128 hex digits" "$out/cli-seednonhex.err" ||
    { echo "adt: FAIL: a non-hex --seed was not refused by name" >&2; exit 1; }
echo "adt: pass: short and non-hex seeds are refused by name"

# An uppercase 128-digit seed is the same seed: bytes must come back.
"$out/adtgen" --output "$out/upper.adt" --memory 0x10000000 \
    --seed 000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F303132333435363738393A3B3C3D3E3F
python3 - "$out/upper.adt" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
if data.find(bytes(range(64))) < 0:
    print('adt: FAIL: an uppercase --seed did not decode to the same bytes', file=sys.stderr)
    sys.exit(1)
PY
echo "adt: pass: an uppercase seed decodes to the same 64 bytes"

# --panic-log alone defaults its size to 0x40000 in both records.
"$out/adtgen" --output "$out/panicalone.adt" --memory 0x10000000 \
    --panic-log 0xa1b80000 --seed "$seed128"
if ! alone_size=$("$out/adt-check" --prop "$out/panicalone.adt" /device-tree/chosen embedded-panic-log-size); then
    echo "adt: FAIL: adt-check --prop embedded-panic-log-size failed on the lone --panic-log tree" >&2; exit 1
fi
[ "$alone_size" = "0x40000" ] ||
    { echo "adt: FAIL: a lone --panic-log embedded size is '$alone_size', want 0x40000" >&2; exit 1; }
if ! alone_reg=$("$out/adt-check" --reg "$out/panicalone.adt" /device-tree/pram); then
    echo "adt: FAIL: adt-check --reg pram failed on the lone --panic-log tree" >&2; exit 1
fi
[ "$alone_reg" = "0xa1b80000 0x40000" ] ||
    { echo "adt: FAIL: a lone --panic-log pram.reg is '$alone_reg', want 0xa1b80000 0x40000" >&2; exit 1; }
echo "adt: pass: a lone --panic-log defaults its size to 0x40000 in both records"

# The phone has eight cores, so the staged tree names all eight: one running,
# seven waiting. The module rewrites their reg values to the live MPIDRs and
# marks the core it runs on as the boot CPU before the branch.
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
# --soc qemu must move the interrupt controller, not only add PSCI: pin
# both trees' intc reg (arm-io-relative offsets) so a gen.c that ignores
# --soc fails here instead of passing on the shared node shape.
if ! qemu_reg=$("$out/adt-check" --reg "$out/pa1q-qemu.adt" /device-tree/arm-io/intc); then
    echo "adt: FAIL: adt-check --reg qemu intc failed" >&2; exit 1
fi
[ "$qemu_reg" = "0x0 0x10000 0xa0000 0xf60000" ] ||
    { echo "adt: FAIL: qemu intc reg is '$qemu_reg', want the QEMU GIC offsets" >&2; exit 1; }
if ! phone_reg=$("$out/adt-check" --reg "$out/pa1q.adt" /device-tree/arm-io/intc); then
    echo "adt: FAIL: adt-check --reg phone intc failed" >&2; exit 1
fi
[ "$phone_reg" = "0x0 0x10000 0x80000 0x200000" ] ||
    { echo "adt: FAIL: phone intc reg is '$phone_reg', want the phone GIC offsets" >&2; exit 1; }
echo "adt: pass: --soc qemu names the QEMU interrupt controller, the phone tree its own"
# The QEMU SoC's timer rate moves with --soc too; the phone value is pinned
# by adt-check's direct build, this pins the generated qemu tree's own.
if ! qemu_tb=$("$out/adt-check" --prop "$out/pa1q-qemu.adt" /device-tree/cpus/cpu0 timebase-frequency); then
    echo "adt: FAIL: adt-check --prop qemu timebase-frequency failed" >&2; exit 1
fi
[ "$qemu_tb" = "0x3b9aca0" ] ||
    { echo "adt: FAIL: qemu timebase-frequency is '$qemu_tb', want 0x3b9aca0 (62500000)" >&2; exit 1; }
if ! phone_tb=$("$out/adt-check" --prop "$out/pa1q.adt" /device-tree/cpus/cpu0 timebase-frequency); then
    echo "adt: FAIL: adt-check --prop phone timebase-frequency failed" >&2; exit 1
fi
[ "$phone_tb" = "0x124f800" ] ||
    { echo "adt: FAIL: phone timebase-frequency is '$phone_tb', want 0x124f800 (19200000)" >&2; exit 1; }
echo "adt: pass: generated trees name their own timebase-frequency"

# The decoder runs on a file from the phone's filesystem, in the kernel. The
# same checks and the same real tree under ASan/UBSan, where an out-of-bounds
# read is visible instead of being a kernel oops. Skipped only if the compiler
# has no runtime.
san="-g -fsanitize=address,undefined -fno-sanitize-recover=all"
parse_check=$out/adt-check
printf 'int main(void){return 0;}\n' > "$out/san-probe.c"
if "$cc" -x c "$out/san-probe.c" $san -o "$out/san-probe" 2>"$out/san-probe.err"; then
    rm -f "$out/san-probe"
    "$cc" $flags $san -o "$out/adt-check-san" \
        "$here/adt.c" "$here/pa1q_adt.c" "$here/check.c" "$window/pa1q_window.c"
    "$out/adt-check-san"
    "$out/adt-check-san" --parse "$out/pa1q.adt" >/dev/null
    parse_check=$out/adt-check-san
    echo "adt: sanitizer pass clean"
else
    if grep -Eq 'cannot find -lasan|cannot find -lubsan|libclang_rt\.asan|library not found for -lasan|undefined reference to __(asan|ubsan)_' "$out/san-probe.err"; then
        echo "adt: WARNING: sanitizers unavailable (probe failed: $(sed -n '1p' "$out/san-probe.err")); parser memory safety unproven on this host" >&2
    else
        echo "adt: FAIL: sanitizer probe failed for a non-runtime reason; refusing to skip the sanitizer pass" >&2
        cat "$out/san-probe.err" >&2
        exit 1
    fi
fi

# A truncated tree is the realistic corruption: a short read, a copy that was
# cut off, a file that is not the tree at all. Every prefix must be rejected
# without reading past the buffer. The sanitizer build is used when it exists,
# so a parser overrun shows up as a failure here instead of an oops on the
# phone.
for n in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 24 32 40 48 64 100 200 \
         400 800 1600 3200 6400 9000; do
    head -c "$n" "$out/pa1q.adt" > "$out/trunc.adt"
    # Pin the clean rejection: rc 1 and no sanitizer report. Any nonzero
    # used to pass, so a parser overread aborting under ASan (also rc 1,
    # but with a report) or segfaulting counted as a refusal.
    rc=0
    "$parse_check" --parse "$out/trunc.adt" >"$out/trunc.out" 2>"$out/trunc.err" || rc=$?
    if [ "$rc" = 0 ]; then
        echo "adt: FAIL: a $n-byte prefix parsed as a tree" >&2
        exit 1
    fi
    if [ "$rc" != 1 ]; then
        echo "adt: FAIL: a $n-byte prefix gave rc $rc, not the clean parse refusal 1" >&2
        exit 1
    fi
    if grep -q "AddressSanitizer\|runtime error:" "$out/trunc.err"; then
        echo "adt: FAIL: a $n-byte prefix crashed the parser instead of refusing:" >&2
        sed -n '1,5p' "$out/trunc.err" >&2
        exit 1
    fi
done
echo "adt: pass: sampled truncated prefixes are rejected"
# The same claim at every length, in-process (the loop above is the CLI path
# at sampled lengths only).
"$parse_check" --truncate "$out/pa1q.adt"
# Same sweep against the production scanner the injector runs (pa1q_scan_adt
# in window/pa1q_window.c), which the fixture decoder's sweep never touches.
"$parse_check" --scan-truncate "$out/pa1q.adt"

echo "adt: pass"
