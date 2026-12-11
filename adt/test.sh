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
# Round-5: the whole-file find above matches one byte early (the prop
# length's zero), so a seed shifted by one still passes it. Read the
# chosen/random-seed property scoped and exact instead.
seed_prop=$("$out/adt-check" --prop "$out/pa1q.adt" /device-tree/chosen random-seed) ||
    { echo "adt: FAIL: chosen/random-seed cannot be read back" >&2; exit 1; }
[ "$seed_prop" = "0x706050403020100 0xf0e0d0c0b0a0908 0x1716151413121110 0x1f1e1d1c1b1a1918 0x2726252423222120 0x2f2e2d2c2b2a2928 0x3736353433323130 0x3f3e3d3c3b3a3938" ] ||
    { echo "adt: FAIL: chosen/random-seed is '$seed_prop', want the --seed bytes in place" >&2; exit 1; }
echo "adt: pass: random-seed reads back scoped and exact"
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
# Round-adtgen: --product as the final argv pair still builds (the
# index+1 < argc guard must admit the last pair, not just earlier ones).
"$out/adtgen" --output "$out/prodfinal.adt" --seed "$seed128" --product ProdY >/dev/null ||
    { echo "adt: FAIL: --product as final pair did not build rc0" >&2; exit 1; }
python3 - "$out/prodfinal.adt" <<'PYEOF' ||
import sys
sys.exit(0 if b"ProdY\0" in open(sys.argv[1], "rb").read() else 1)
PYEOF
    { echo "adt: FAIL: final-pair --product ProdY did not land" >&2; exit 1; }
echo "adt: pass: --product as the final pair builds and lands"
expect_gen_refusal cpus0 2 "adtgen: bad --cpus" --cpus 0
expect_gen_refusal cpus65 2 "adtgen: bad --cpus" --cpus 65
# 64 is gen.c's exact ceiling: it builds under the qemu soc (whose stride
# gate is off; the phone GICR frames cap at 8). The decoder's 32-node
# fixture cap cannot read a 64-CPU tree back, so the summary line pins it.
"$out/adtgen" --output "$out/cpus64.adt" --cpus 64 --soc qemu --seed "$seed128" >"$out/cpus64.out"
cpus64_size=$(wc -c <"$out/cpus64.adt" | tr -d ' ')
grep -qxF "adtgen: $cpus64_size bytes, 256 MiB window, 64 cpus, seed 00010203..., no trust cache, no ramdisk" "$out/cpus64.out" ||
    { echo "adt: FAIL: --cpus 64 summary drifted" >&2; exit 1; }
echo "adt: pass: --cpus 64 builds at the gen.c ceiling"
# Node names are decimal: cpu63 present, cpu3f (hex) absent. The raw
# scan stands in for the decoder, which caps at 32 nodes.
python3 - "$out/cpus64.adt" <<'PYEOF' ||
import sys
data = open(sys.argv[1], "rb").read()
sys.exit(0 if b"cpu63\0" in data and b"cpu3f\0" not in data else 1)
PYEOF
    { echo "adt: FAIL: --cpus 64 node names are not decimal (cpu63)" >&2; exit 1; }
echo "adt: pass: --cpus 64 node names are decimal"
# The summary names trust and ramdisk independently: each flag alone
# flips only its own half of the ", " pair.
"$out/adtgen" --output "$out/trustonly.adt" --memory 0x10000000 --trust \
    --seed "$seed128" >"$out/trustonly.out"
grep -qF "trust cache, no ramdisk" "$out/trustonly.out" ||
    { echo "adt: FAIL: --trust-only summary drifted" >&2; exit 1; }
echo "adt: pass: --trust-only summary names trust cache, no ramdisk"
"$out/adtgen" --output "$out/ramdiskonly.adt" --memory 0x10000000 --ramdisk \
    --seed "$seed128" >"$out/ramdiskonly.out"
grep -qF "no trust cache, ramdisk" "$out/ramdiskonly.out" ||
    { echo "adt: FAIL: --ramdisk-only summary drifted" >&2; exit 1; }
echo "adt: pass: --ramdisk-only summary names no trust cache, ramdisk"
# --truncate takes exactly its file: a trailing extra argument is a
# usage refusal, not a silent sweep.
rc=0
"$out/adt-check" --truncate "$out/pa1q-trust.adt" extra >"$out/trunc.out" 2>&1 || rc=$?
[ "$rc" = 2 ] ||
    { echo "adt: FAIL: --truncate with an extra argument gave rc $rc, not 2" >&2; exit 1; }
echo "adt: pass: --truncate with an extra argument is refused"
expect_gen_refusal trailgarbage 2 "adtgen: bad --memory" --memory 0x10000000g
expect_gen_refusal overflow 2 "adtgen: bad --memory" --memory 0xfffffffffffffffff
expect_gen_refusal socbogus 2 "adtgen: bad --soc" --soc bogus
expect_gen_refusal unknownopt 2 "$usage_line" --bogus
expect_gen_refusal cpusgarbage 2 "adtgen: bad --cpus" --cpus 8g
expect_gen_refusal panicloggarbage 2 "adtgen: bad --panic-log" --panic-log xyz
expect_gen_refusal paniclogsizegarbage 2 "adtgen: bad --panic-log-size" \
    --panic-log 0xa1b80000 --panic-log-size xyz
expect_gen_refusal memoryempty 2 "adtgen: bad --memory" --memory ""
expect_gen_refusal memory0Xtrail 2 "adtgen: bad --memory" --memory 0X10000000g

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

# One bad digit per nibble position: an all-bad seed is refused by either
# half's check alone, so the positions are broken one at a time here.
seedrest=${seed128#?}
for badseed in "g$seedrest" "0g${seedrest#?}" '`'"$seedrest" "G$seedrest" "@$seedrest"; do
    rm -f "$out/cli-seednib.adt"
    rc=0
    "$out/adtgen" --output "$out/cli-seednib.adt" --seed "$badseed" \
        2>"$out/cli-seednib.err" || rc=$?
    [ "$rc" = 2 ] || { echo "adt: FAIL: a seed with one bad nibble gave rc $rc, not 2" >&2; exit 1; }
    grep -qxF "adtgen: --seed needs 128 hex digits" "$out/cli-seednib.err" ||
        { echo "adt: FAIL: a seed with one bad nibble was not refused by name" >&2; exit 1; }
    [ ! -e "$out/cli-seednib.adt" ] ||
        { echo "adt: FAIL: a seed with one bad nibble left a tree" >&2; exit 1; }
done
echo "adt: pass: a bad seed digit in either nibble position is refused"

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

# Round-4 gen pins: the seed length is exact (a trailing 129th digit is a
# refusal, not ignored), a later --soc overrides an earlier one, --model and
# --product land whole in the tree, and regeneration into an existing file
# truncates it (the injector regenerates into a stale-named output).
rm -f "$out/cli-seed129.adt"
rc=0
"$out/adtgen" --output "$out/cli-seed129.adt" --seed "${seed128}0" \
    2>"$out/cli-seed129.err" || rc=$?
[ "$rc" = 2 ] || { echo "adt: FAIL: a 129-digit --seed gave rc $rc, not 2" >&2; exit 1; }
grep -qxF "adtgen: --seed needs 128 hex digits" "$out/cli-seed129.err" ||
    { echo "adt: FAIL: a 129-digit --seed was not refused by name" >&2; exit 1; }
[ ! -e "$out/cli-seed129.adt" ] ||
    { echo "adt: FAIL: a 129-digit --seed left a tree" >&2; exit 1; }
echo "adt: pass: a 129-digit seed is refused by name"

"$out/adtgen" --output "$out/soc-default.adt" --seed "$seed128" >/dev/null
"$out/adtgen" --output "$out/soc-override.adt" --soc qemu --soc pa1q \
    --seed "$seed128" >/dev/null
cmp -s "$out/soc-default.adt" "$out/soc-override.adt" ||
    { echo "adt: FAIL: --soc qemu --soc pa1q kept the qemu tree" >&2; exit 1; }
echo "adt: pass: a later --soc overrides an earlier one"

"$out/adtgen" --output "$out/modelx.adt" --model ModelX --seed "$seed128" >/dev/null
"$out/adtgen" --output "$out/prody.adt" --product ProdY --seed "$seed128" >/dev/null
python3 - "$out/modelx.adt" "$out/prody.adt" <<'PY'
import sys
model = open(sys.argv[1], 'rb').read()
product = open(sys.argv[2], 'rb').read()
if b"ModelX\0" not in model:
    print('adt: FAIL: --model ModelX did not land whole in the tree', file=sys.stderr)
    sys.exit(1)
if b"ProdY\0" not in product:
    print('adt: FAIL: --product ProdY did not land whole in the tree', file=sys.stderr)
    sys.exit(1)
PY
echo "adt: pass: --model and --product land whole in the tree"

dd if=/dev/zero of="$out/prefill.adt" bs=20000 count=1 2>/dev/null
"$out/adtgen" --output "$out/prefill.adt" --seed "$seed128" >"$out/prefill.out"
_prefill_size=$(wc -c <"$out/prefill.adt" | tr -d ' ')
_prefill_want=$(sed -n 's/^adtgen: \([0-9][0-9]*\) bytes.*/\1/p' "$out/prefill.out")
[ "$_prefill_size" = "$_prefill_want" ] ||
    { echo "adt: FAIL: regeneration into a 20000-byte file left $_prefill_size bytes, summary says $_prefill_want" >&2; exit 1; }
"$out/adt-check" --parse "$out/prefill.adt" >/dev/null ||
    { echo "adt: FAIL: a regenerated tree does not parse clean" >&2; exit 1; }
echo "adt: pass: regeneration truncates an existing output"

# The no-seed path refuses a missing /dev/urandom by name at rc 1, and a
# failed tree allocation likewise: both used to be reachable only unverified.
cat >"$out/failurandom.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
typedef FILE *(*fopen_fn)(const char *, const char *);
FILE *fopen(const char *path, const char *mode)
{
    static fopen_fn real_fopen;
    if (path != NULL && strcmp(path, "/dev/urandom") == 0) {
        errno = ENOENT;
        return NULL;
    }
    if (real_fopen == NULL) {
        real_fopen = (fopen_fn)dlsym(RTLD_NEXT, "fopen");
    }
    return real_fopen(path, mode);
}
EOF
"$cc" -shared -fPIC -o "$out/failurandom.so" "$out/failurandom.c" -ldl
rm -f "$out/urandom.adt"
rc=0
LD_PRELOAD="$out/failurandom.so" \
    "$out/adtgen" --output "$out/urandom.adt" 2>"$out/urandom.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a missing /dev/urandom gave rc $rc, not 1" >&2; exit 1; }
grep -qxF "adtgen: /dev/urandom: No such file or directory" "$out/urandom.err" ||
    { echo "adt: FAIL: a missing /dev/urandom was not refused by name" >&2
      cat "$out/urandom.err" >&2; exit 1; }
[ ! -e "$out/urandom.adt" ] ||
    { echo "adt: FAIL: a missing /dev/urandom left a tree" >&2; exit 1; }
echo "adt: pass: a missing /dev/urandom is refused by name at rc 1"

cat >"$out/nullmalloc-gen.c" <<'EOF'
#include <stddef.h>
#include <stdlib.h>
#include <errno.h>
extern void *__libc_malloc(size_t);
void *malloc(size_t n)
{
    if (n == 65536) { errno = ENOMEM; return NULL; }
    return __libc_malloc(n);
}
EOF
"$cc" -shared -fPIC -o "$out/nullmalloc-gen.so" "$out/nullmalloc-gen.c"
rc=0
LD_PRELOAD="$out/nullmalloc-gen.so" \
    "$out/adtgen" --output "$out/nullmalloc.adt" --seed "$seed128" \
    2>"$out/nullmalloc.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a failed tree malloc gave rc $rc, not 1" >&2; exit 1; }
grep -qxF "adtgen: malloc: Cannot allocate memory" "$out/nullmalloc.err" ||
    { echo "adt: FAIL: a failed tree malloc was not refused by name" >&2
      cat "$out/nullmalloc.err" >&2; exit 1; }
echo "adt: pass: a failed tree malloc is refused by name at rc 1"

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

# --- CLI success pins and remaining refusal paths ------------------------------
# An uppercase 0X prefix is hex like 0x; the default --memory (no flag at
# all) is 0x10000000 in the tree, not only in the summary line.
"$out/adtgen" --output "$out/mem0X.adt" --memory 0X10000000 --seed "$seed128" >/dev/null
if ! v=$("$out/adt-check" --prop "$out/mem0X.adt" /device-tree/chosen darwinboot-memory-size); then
    echo "adt: FAIL: adt-check --prop failed on the 0X tree" >&2; exit 1
fi
[ "$v" = "0x10000000" ] || { echo "adt: FAIL: --memory 0X10000000 read back '$v'" >&2; exit 1; }
"$out/adtgen" --output "$out/memdefault.adt" --seed "$seed128" >/dev/null
if ! v=$("$out/adt-check" --prop "$out/memdefault.adt" /device-tree/chosen darwinboot-memory-size); then
    echo "adt: FAIL: adt-check --prop failed on the default-memory tree" >&2; exit 1
fi
[ "$v" = "0x10000000" ] || { echo "adt: FAIL: the default --memory read back '$v', want 0x10000000" >&2; exit 1; }
echo "adt: pass: 0X memory parses and the default memory is 256 MiB in the tree"

# A decimal --memory above the leading-zero trap is decimal, not refused
# for its second digit: 268435456 must land as 0x10000000 in the tree.
"$out/adtgen" --output "$out/memdec.adt" --memory 268435456 --seed "$seed128" >/dev/null
if ! v=$("$out/adt-check" --prop "$out/memdec.adt" /device-tree/chosen darwinboot-memory-size); then
    echo "adt: FAIL: adt-check --prop failed on the decimal tree" >&2; exit 1
fi
[ "$v" = "0x10000000" ] || { echo "adt: FAIL: --memory 268435456 read back '$v'" >&2; exit 1; }
echo "adt: pass: a decimal --memory parses as decimal"

# --soc pa1q is the phone SoC explicitly: byte-identical to the default tree
# built with the same options and seed.
"$out/adtgen" --output "$out/pa1q-soc.adt" --memory 0x10000000 --cpus 8 --soc pa1q \
    --panic-log 0xa1b80000 --panic-log-size 0x80000 --seed "$seed128" >/dev/null
cmp -s "$out/pa1q.adt" "$out/pa1q-soc.adt" ||
    { echo "adt: FAIL: --soc pa1q differs from the default phone tree" >&2; exit 1; }
echo "adt: pass: --soc pa1q builds the byte-identical phone tree"

# --random after --seed discards the seed: the tree's seed is fresh bytes,
# not the given all-zero seed.
zeros=""; i=0
while [ "$i" -lt 128 ]; do zeros="${zeros}0"; i=$((i + 1)); done
"$out/adtgen" --output "$out/rand.adt" --memory 0x10000000 --seed "$zeros" --random >/dev/null
seedcells=$("$out/adt-check" --prop "$out/rand.adt" /device-tree/chosen random-seed) || {
    echo "adt: FAIL: the --random tree has no random-seed" >&2; exit 1; }
[ "$seedcells" != "0x0 0x0 0x0 0x0 0x0 0x0 0x0 0x0" ] ||
    { echo "adt: FAIL: --random kept the discarded all-zero seed" >&2; exit 1; }
echo "adt: pass: --random replaces a discarded --seed with fresh bytes"

# Every value option trailing with no value refuses at usage rc2, never
# building (or dereferencing the missing argv entry).
for opt in --memory --cpus --soc --seed --model --product --panic-log --panic-log-size; do
    rm -f "$out/cli-trail.adt"
    rc=0
    "$out/adtgen" --output "$out/cli-trail.adt" --seed "$seed128" "$opt" \
        2>"$out/cli-trail.err" || rc=$?
    [ "$rc" = 2 ] || { echo "adt: FAIL: trailing $opt gave rc $rc, not 2" >&2; exit 1; }
    grep -qxF "$usage_line" "$out/cli-trail.err" ||
        { echo "adt: FAIL: trailing $opt was not refused with the usage line" >&2; exit 1; }
    [ ! -e "$out/cli-trail.adt" ] || { echo "adt: FAIL: trailing $opt left a tree" >&2; exit 1; }
done
rc=0
"$out/adtgen" --seed "$seed128" --output 2>"$out/cli-trailout.err" || rc=$?
[ "$rc" = 2 ] || { echo "adt: FAIL: a trailing --output gave rc $rc, not 2" >&2; exit 1; }
grep -qxF "$usage_line" "$out/cli-trailout.err" ||
    { echo "adt: FAIL: a trailing --output was not refused with the usage line" >&2; exit 1; }
echo "adt: pass: every trailing value option is refused with the usage line"

# An unwritable output path refuses rc1 naming the path (perror), and a
# close-only failure (fclose fails after a buffered write succeeds) is the
# same rc1 `cannot write`, never a success exit.
rc=0
"$out/adtgen" --output "$out/no-dir/x.adt" --seed "$seed128" 2>"$out/badout.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a bad output directory gave rc $rc, not 1" >&2; exit 1; }
grep -qxF "$out/no-dir/x.adt: No such file or directory" "$out/badout.err" ||
    { echo "adt: FAIL: a bad output directory was not refused by name" >&2; exit 1; }
cat > "$out/fclose-fail.c" <<'EOF'
#include <stdio.h>
int fclose(FILE *file) { (void)file; return EOF; }
EOF
"$cc" -shared -fPIC -o "$out/fclose-fail.so" "$out/fclose-fail.c"
rc=0
LD_PRELOAD="$out/fclose-fail.so" "$out/adtgen" --output "$out/fc.adt" --seed "$seed128" \
    2>"$out/fc.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a fclose failure gave rc $rc, not 1" >&2; exit 1; }
grep -qxF "adtgen: cannot write $out/fc.adt" "$out/fc.err" ||
    { echo "adt: FAIL: a fclose failure was not refused by name" >&2; exit 1; }
echo "adt: pass: bad output paths and close failures are refused by name"

# The stdout summary, exact: byte count from the file itself, the MiB
# figure from the memory size, cpu pluralization, trust/ramdisk words.
"$out/adtgen" --output "$out/sum.adt" --seed "$seed128" >"$out/sum.out"
sum_size=$(wc -c <"$out/sum.adt" | tr -d ' ')
grep -qxF "adtgen: $sum_size bytes, 256 MiB window, 1 cpu, seed 00010203..., no trust cache, no ramdisk" \
    "$out/sum.out" || { echo "adt: FAIL: the default summary line drifted" >&2; cat "$out/sum.out" >&2; exit 1; }
"$out/adtgen" --output "$out/sum2.adt" --seed "$seed128" --cpus 8 --trust --ramdisk >"$out/sum2.out"
sum2_size=$(wc -c <"$out/sum2.adt" | tr -d ' ')
grep -qxF "adtgen: $sum2_size bytes, 256 MiB window, 8 cpus, seed 00010203..., trust cache, ramdisk" \
    "$out/sum2.out" || { echo "adt: FAIL: the trust/ramdisk summary line drifted" >&2; cat "$out/sum2.out" >&2; exit 1; }
echo "adt: pass: the summary line is exact for default and trust/ramdisk trees"

# adt-check with an unknown mode is a usage refusal rc2, not a full pass.
rc=0
"$out/adt-check" --bogus 2>"$out/check-bogus.err" || rc=$?
[ "$rc" = 2 ] || { echo "adt: FAIL: adt-check --bogus gave rc $rc, not 2" >&2; exit 1; }
grep -q "^usage:" "$out/check-bogus.err" ||
    { echo "adt: FAIL: adt-check --bogus printed no usage line" >&2; exit 1; }
echo "adt: pass: adt-check --bogus is refused with usage rc2"

# An extra argument keeps every mode's argc exact: a >= match would run
# the mode and ignore the trailing word.
expect_check_usage() {
    _label=$1; shift
    rc=0
    "$out/adt-check" "$@" 2>"$out/$_label.err" || rc=$?
    [ "$rc" = 2 ] || { echo "adt: FAIL: $_label gave rc $rc, not 2" >&2; exit 1; }
    grep -qxF "usage: $out/adt-check [--parse FILE] [--truncate FILE] [--scan-truncate FILE] [--reg FILE NODE] [--prop FILE NODE NAME]" "$out/$_label.err" ||
        { echo "adt: FAIL: $_label was not refused with the usage line" >&2; exit 1; }
    echo "adt: pass: $_label is refused with usage rc2"
}
expect_check_usage parseextra --parse "$out/pa1q.adt" extra
expect_check_usage regextra --reg "$out/pa1q.adt" /device-tree/pram extra
expect_check_usage propextra --prop "$out/pa1q.adt" /device-tree/chosen darwinboot-memory-size extra

# A check binary with one forced failure must exit 1, not pass: the
# failures counter is the only thing between a red check and rc0.
sed -e 's/^    check_tree();/    failures = 1;\n    check_tree();/' \
    -e 's|\.\./window/pa1q_window\.h|window/pa1q_window.h|' \
    "$here/check.c" >"$out/check-broken.c"
"$cc" $flags -I"$here/.." -o "$out/adt-check-broken" \
    "$here/adt.c" "$here/pa1q_adt.c" "$out/check-broken.c" "$window/pa1q_window.c"
rc=0
"$out/adt-check-broken" >"$out/broken.out" 2>"$out/broken.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a failing check suite gave rc $rc, not 1" >&2; exit 1; }
grep -q "check(s) failed" "$out/broken.err" ||
    { echo "adt: FAIL: a failing check suite printed no failure count" >&2; exit 1; }
echo "adt: pass: a failing check suite exits 1 by name"

# Crafted layouts the generated tree cannot reach, through --parse and the
# sweep modes. Each must refuse rc1 cleanly (no sanitizer report).
python3 - "$out" <<'PY'
import os, struct, sys
out = sys.argv[1]
def prop(name, value):
    return name.ljust(32, b'\0') + struct.pack('<I', len(value)) + value + b'\0' * ((4 - len(value) % 4) % 4)
def node(name, extra_props, children=b'', nchildren=0):
    props = [prop(b'name', name)] + extra_props
    return struct.pack('<II', len(props), nchildren) + b''.join(props) + children
def chain(depth):
    body = node(b'n\0', [], b'', 0)
    for _ in range(depth - 1):
        body = node(b'n\0', [], body, 1)
    return body
files = {
    'namelen0.adt': node(b'r\0', [])[:8] + prop(b'', b'r\0'),
    'namelen32.adt': node(b'r\0', [])[:8] + prop(b'x' * 32, b'v\0'),
    'firstnotname.adt': node(b'r\0', [])[:8] + prop(b'xval', b'r\0'),
    'namenonul.adt': node(b'rootXX', []),
    'align47.adt': (struct.pack('<II', 1, 1) + b'name'.ljust(32, b'\0')
                    + struct.pack('<I', 3) + b'xy\0'),
    'deep40.adt': chain(40),
    'deep70.adt': chain(70),
    'reg12.adt': node(b'device-tree\0', [], node(b'pram\0', [prop(b'reg', bytes(12))]), 1),
    'proplen0.adt': node(b'device-tree\0', [prop(b'x', b'')]),
    'reglen0.adt': node(b'device-tree\0', [], node(b'pram\0', [prop(b'reg', b'')]), 1),
    'prop6.adt': node(b'device-tree\0', [prop(b'x', bytes([1, 2, 3, 4, 5, 6]))]),
    # Second-property decoder edges: an empty or unterminated name field on
    # the first property refuses at the props[0] name check either way, so
    # these sit behind a good first property to reach the clause they name.
    'secondemptyname.adt': (struct.pack('<II', 2, 0) + prop(b'name', b'x\0')
                            + prop(b'', b'v\0')),
    'secondname32.adt': (struct.pack('<II', 2, 0) + prop(b'name', b'x\0')
                         + prop(b'x' * 32, b'v\0')),
    'props25.adt': (struct.pack('<II', 25, 0) + prop(b'name', b'x\0')
                    + b''.join(prop(b'p%d' % i, b'v\0') for i in range(24))),
    'firstlen0.adt': (struct.pack('<II', 1, 0) + b'name'.ljust(32, b'\0')
                      + struct.pack('<I', 0)),
    'chain33.adt': chain(33),
}
for name, data in files.items():
    open(os.path.join(out, name), 'wb').write(data)
PY
expect_parse_refusal() {
    # $1 label, $2 file, $3 mode args after --parse-style file
    rc=0
    "$parse_check" $3 "$out/$2" >"$out/$1.out" 2>"$out/$1.err" || rc=$?
    if [ "$rc" != 1 ] || grep -q "AddressSanitizer\|runtime error:" "$out/$1.err"; then
        echo "adt: FAIL: $1 ($2) gave rc $rc, want a clean refusal rc1" >&2
        sed -n '1,3p' "$out/$1.err" >&2; exit 1
    fi
}
expect_parse_refusal namelen0 namelen0.adt --parse
expect_parse_refusal namelen32 namelen32.adt --parse
expect_parse_refusal firstnotname firstnotname.adt --parse
expect_parse_refusal namenonul namenonul.adt --parse
expect_parse_refusal align47 align47.adt --parse
expect_parse_refusal deep40 deep40.adt --parse
expect_parse_refusal secondemptyname secondemptyname.adt --parse
expect_parse_refusal secondname32 secondname32.adt --parse
expect_parse_refusal props25 props25.adt --parse
expect_parse_refusal firstlen0 firstlen0.adt --parse
expect_parse_refusal chain33 chain33.adt --parse
rc=0
"$out/adt-check" --reg "$out/reg12.adt" /device-tree/pram >"$out/reg12.out" 2>"$out/reg12.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a 12-byte reg gave rc $rc, not 1" >&2; exit 1; }
rc=0
"$out/adt-check" --prop "$out/proplen0.adt" /device-tree x >"$out/proplen0.out" 2>"$out/proplen0.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a zero-length prop gave rc $rc, not 1" >&2; exit 1; }
grep -qxF "$out/proplen0.adt: /device-tree has no x" "$out/proplen0.err" ||
    { echo "adt: FAIL: a zero-length prop was not refused by name" >&2; exit 1; }
rc=0
"$out/adt-check" --reg "$out/reglen0.adt" /device-tree/pram >"$out/reglen0.out" 2>"$out/reglen0.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a zero-length reg gave rc $rc, not 1" >&2; exit 1; }
# A 6-byte property is not whole cells: --prop refuses it by name instead
# of printing the whole 4-byte cells it happens to contain.
rc=0
"$out/adt-check" --prop "$out/prop6.adt" /device-tree x >"$out/prop6.out" 2>"$out/prop6.err" || rc=$?
[ "$rc" = 1 ] || { echo "adt: FAIL: a 6-byte prop gave rc $rc, not 1" >&2; exit 1; }
grep -qxF "$out/prop6.adt: /device-tree x is 6 bytes, not whole cells" "$out/prop6.err" ||
    { echo "adt: FAIL: a 6-byte prop was not refused by name" >&2; exit 1; }
cp "$out/pa1q.adt" "$out/trailing.adt"
printf '\0' >>"$out/trailing.adt"
expect_parse_refusal trailing trailing.adt --parse
head -c 100 /dev/zero >"$out/zeros100.adt"
expect_parse_refusal zeros100 zeros100.adt --truncate
expect_parse_refusal deep70 deep70.adt --scan-truncate
echo "adt: pass: crafted layouts and invalid sweep inputs are refused cleanly"

# Round-6 gen.c pins. gen6 NAME ARGS... runs adtgen verbatim.
gen6() {
    _name=$1; shift
    rm -f "$out/g6-$_name.adt"
    _rc=0
    "$out/adtgen" "$@" >"$out/g6-$_name.out" 2>"$out/g6-$_name.err" || _rc=$?
}
g6fail() { echo "adt: FAIL: $1" >&2; sed -n '1,3p' "$out/g6-$2.err" "$out/g6-$2.out" >&2; exit 1; }
_seedcolon=":$(printf '0%.0s' $(seq 127))"
gen6 colonseed --output "$out/g6-colonseed.adt" --seed "$_seedcolon"
[ "$_rc" = 2 ] && grep -qxF "adtgen: --seed needs 128 hex digits" "$out/g6-colonseed.err" &&
    [ ! -e "$out/g6-colonseed.adt" ] || g6fail "a ':' seed digit was not refused rc2" colonseed
echo "adt: pass: a ':' seed digit is refused rc2"
_tab=$(printf '\t')
gen6 tabmem --output "$out/g6-tabmem.adt" --memory "${_tab}0x10000000" --seed "$seed128"
[ "$_rc" = 2 ] && grep -qxF "adtgen: bad --memory" "$out/g6-tabmem.err" &&
    [ ! -e "$out/g6-tabmem.adt" ] || g6fail "a tab-prefixed --memory was not refused rc2" tabmem
echo "adt: pass: a tab-prefixed --memory is refused rc2"
gen6 maxmem --output "$out/g6-maxmem.adt" --memory 0xffffffffffffffff --seed "$seed128"
[ "$_rc" = 1 ] && grep -qxF "adtgen: the tree was rejected" "$out/g6-maxmem.err" &&
    [ ! -e "$out/g6-maxmem.adt" ] || g6fail "a UINT64_MAX --memory was not tree-rejected rc1" maxmem
echo "adt: pass: a UINT64_MAX --memory is tree-rejected rc1"
gen6 unknowneol --bogus
[ "$_rc" = 2 ] && [ "$(tail -c1 "$out/g6-unknowneol.err" | od -An -tx1 | tr -d ' ')" = 0a ] ||
    g6fail "the usage line lost its trailing newline" unknowneol
echo "adt: pass: the usage line ends in a newline"
gen6 trustlast --output "$out/g6-trustlast.adt" --seed "$seed128" --cpus 8 --trust
[ "$_rc" = 0 ] && grep -qF "trust cache, no ramdisk" "$out/g6-trustlast.out" ||
    g6fail "a trailing --trust did not build rc0" trustlast
echo "adt: pass: a trailing --trust builds"
gen6 modpref --output "$out/g6-modpref.adt" --mod ModelX --seed "$seed128"
[ "$_rc" = 2 ] && grep -qxF "$usage_line" "$out/g6-modpref.err" &&
    [ ! -e "$out/g6-modpref.adt" ] || g6fail "a --mod prefix was not refused with usage" modpref
echo "adt: pass: a --mod prefix is refused with usage"
gen6 prodpref --output "$out/g6-prodpref.adt" --prod X --seed "$seed128"
[ "$_rc" = 2 ] && grep -qxF "$usage_line" "$out/g6-prodpref.err" &&
    [ ! -e "$out/g6-prodpref.adt" ] || g6fail "a --prod prefix was not refused with usage" prodpref
echo "adt: pass: a --prod prefix is refused with usage"
gen6 randpref --output "$out/g6-randpref.adt" --seed "$seed128" --rand
[ "$_rc" = 2 ] && grep -qxF "$usage_line" "$out/g6-randpref.err" &&
    [ ! -e "$out/g6-randpref.adt" ] || g6fail "a --rand prefix was not refused with usage" randpref
echo "adt: pass: a --rand prefix is refused with usage"
gen6 socpref --output "$out/g6-socpref.adt" --soc qemuX --seed "$seed128"
[ "$_rc" = 2 ] && grep -qxF "adtgen: bad --soc" "$out/g6-socpref.err" &&
    [ ! -e "$out/g6-socpref.adt" ] || g6fail "a qemuX --soc was not refused rc2" socpref
echo "adt: pass: a qemuX --soc is refused rc2"
rm -f "$out/g6-dupout1.adt" "$out/g6-dupout2.adt"
gen6 dupout --output "$out/g6-dupout1.adt" --output "$out/g6-dupout2.adt" --seed "$seed128"
[ "$_rc" = 0 ] && [ -e "$out/g6-dupout2.adt" ] && [ ! -e "$out/g6-dupout1.adt" ] ||
    g6fail "a duplicate --output did not keep the last" dupout
echo "adt: pass: a duplicate --output keeps the last"
gen6 dupseed --output "$out/g6-dupseed.adt" --seed "$(printf 'Z%.0s' $(seq 128))" --seed "$seed128"
[ "$_rc" = 0 ] || g6fail "a duplicate --seed did not build rc0" dupseed
_dupseed_got=$("$out/adt-check" --prop "$out/g6-dupseed.adt" /device-tree/chosen random-seed)
[ "$_dupseed_got" = "0x706050403020100 0xf0e0d0c0b0a0908 0x1716151413121110 0x1f1e1d1c1b1a1918 0x2726252423222120 0x2f2e2d2c2b2a2928 0x3736353433323130 0x3f3e3d3c3b3a3938" ] ||
    { echo "adt: FAIL: a duplicate --seed kept '$ _dupseed_got', want the last seed" >&2; exit 1; }
echo "adt: pass: a duplicate --seed keeps the last"
gen6 dupcpus --output "$out/g6-dupcpus.adt" --cpus 8 --cpus 2 --seed "$seed128"
[ "$_rc" = 0 ] && grep -qF "2 cpus" "$out/g6-dupcpus.out" ||
    g6fail "a duplicate --cpus did not keep the last" dupcpus
echo "adt: pass: a duplicate --cpus keeps the last"
gen6 dupplog --output "$out/g6-dupplog.adt" --panic-log 0xa1b80000 --panic-log 0xa1c00000 --panic-log-size 0x80000 --seed "$seed128"
[ "$_rc" = 0 ] || g6fail "a duplicate --panic-log did not build rc0" dupplog
_dupplog_reg=$("$out/adt-check" --reg "$out/g6-dupplog.adt" /device-tree/pram)
[ "$_dupplog_reg" = "0xa1c00000 0x80000" ] ||
    { echo "adt: FAIL: a duplicate --panic-log kept '$_dupplog_reg', want the last" >&2; exit 1; }
echo "adt: pass: a duplicate --panic-log keeps the last"
gen6 dupplogsz --output "$out/g6-dupplogsz.adt" --panic-log 0xa1b80000 --panic-log-size 0x80000 --panic-log-size 0x90000 --seed "$seed128"
[ "$_rc" = 0 ] || g6fail "a duplicate --panic-log-size did not build rc0" dupplogsz
_dupsz_reg=$("$out/adt-check" --reg "$out/g6-dupplogsz.adt" /device-tree/pram)
[ "$_dupsz_reg" = "0xa1b80000 0x90000" ] ||
    { echo "adt: FAIL: a duplicate --panic-log-size kept '$_dupsz_reg', want the last" >&2; exit 1; }
echo "adt: pass: a duplicate --panic-log-size keeps the last"
gen6 modeltrust --output "$out/g6-modeltrust.adt" --model --trust --seed "$seed128"
[ "$_rc" = 0 ] && grep -qF "no trust cache" "$out/g6-modeltrust.out" &&
    grep -qF -- "--trust" "$out/g6-modeltrust.adt" ||
    g6fail "a dash --model value did not land verbatim" modeltrust
echo "adt: pass: a dash --model value lands verbatim"
gen6 modelempty --output "$out/g6-modelempty.adt" --model '' --seed "$seed128"
[ "$_rc" = 1 ] && grep -qxF "adtgen: the tree was rejected" "$out/g6-modelempty.err" &&
    [ ! -e "$out/g6-modelempty.adt" ] || g6fail "an empty --model was not tree-rejected rc1" modelempty
echo "adt: pass: an empty --model is tree-rejected rc1"
gen6 outempty --output '' --seed "$seed128"
[ "$_rc" = 1 ] && grep -qxF "No such file or directory" "$out/g6-outempty.err" ||
    g6fail "an empty --output was not refused rc1 by name" outempty
echo "adt: pass: an empty --output is refused rc1 by name"
gen6 pairnocpus --output "$out/g6-pairnocpus.adt" --panic-log 0xa1b80000 --panic-log-size 0x80000 --seed "$seed128"
[ "$_rc" = 0 ] || g6fail "an explicit panic pair without --cpus did not build rc0" pairnocpus
echo "adt: pass: an explicit panic pair without --cpus builds"
gen6 lonewithcpus --output "$out/g6-lonewithcpus.adt" --cpus 8 --panic-log 0xa1b80000 --seed "$seed128"
[ "$_rc" = 0 ] || g6fail "a lone --panic-log with --cpus did not build rc0" lonewithcpus
_lone_sz=$("$out/adt-check" --prop "$out/g6-lonewithcpus.adt" /device-tree/chosen embedded-panic-log-size)
[ "$_lone_sz" = "0x40000" ] ||
    { echo "adt: FAIL: a lone --panic-log with --cpus embedded size is '$_lone_sz', want 0x40000" >&2; exit 1; }
echo "adt: pass: a lone --panic-log with --cpus defaults its size"
_lowseed="ffaabbcc$(printf '0%.0s' $(seq 120))"
gen6 lowseed --output "$out/g6-lowseed.adt" --seed "$_lowseed"
[ "$_rc" = 0 ] && grep -qF "seed ffaabbcc..." "$out/g6-lowseed.out" &&
    [ "$(tail -c1 "$out/g6-lowseed.out" | od -An -tx1 | tr -d ' ')" = 0a ] ||
    g6fail "the summary seed/terminator drifted" lowseed
echo "adt: pass: the summary seed is lowercase and newline-terminated"
cat >"$out/shortseed.c" <<'EOF'
#include <stdio.h>
#include <errno.h>
size_t fread(void *p, size_t s, size_t n, FILE *f)
{ (void)p; (void)s; (void)n; (void)f; errno = EIO; return 63; }
EOF
"$cc" -shared -fPIC -o "$out/shortseed.so" "$out/shortseed.c"
rm -f "$out/g6-shortseed.adt"
_rc=0
LD_PRELOAD="$out/shortseed.so" \
    "$out/adtgen" --output "$out/g6-shortseed.adt" >"$out/g6-shortseed.out" 2>"$out/g6-shortseed.err" || _rc=$?
[ "$_rc" = 1 ] && grep -qxF "adtgen: /dev/urandom: Input/output error" "$out/g6-shortseed.err" &&
    [ ! -e "$out/g6-shortseed.adt" ] ||
    { echo "adt: FAIL: a 63-byte urandom read gave rc $_rc (want 1, no tree)" >&2
      cat "$out/g6-shortseed.err" >&2; exit 1; }
echo "adt: pass: a short urandom read is refused rc1"
grep -qxF '    memset(&params, 0, sizeof(params));' "$here/gen.c" ||
    { echo "adt: FAIL: gen.c lost its exact memset line" >&2; exit 1; }
echo "adt: pass: gen.c zeroes the whole params struct"
# Round-adtgen: the build-capacity source pin (behaviorally the cap is
# unreachable from the CLI; the exact line is the contract).
grep -qxF '    if (pa1q_adt_build(buffer, 65536, &params, &size) != 0) {' "$here/gen.c" ||
    { echo "adt: FAIL: gen.c lost its exact 65536 build cap" >&2; exit 1; }
echo "adt: pass: gen.c builds into the exact 65536 buffer"

echo "adt: pass"
