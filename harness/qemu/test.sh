#!/bin/sh
# Build and run the real-kernel load test under QEMU.
#
#   ./harness/qemu/test.sh
#
# Unlike test.sh, which exercises the stub contract, this lays the actual
# out/kernel/pa1q-kernel.macho through the injector's own window/pa1q_window.c
# and boots the result on QEMU virt. The ADT is generated from the machine's
# real addresses (harness/qemu/virt-dt.c), so the kernel reaches its platform
# code instead of dying on the first GIC access.
#
# It proves three things no host test can:
#   - the bytes pa1q_layout() writes are a valid EL1 entry image,
#   - boot_args' physBase/virtBase congruence is right (the kernel's bootstrap
#     page tables map the image it was actually given),
#   - the kernel executes past the entry and prints its own boot log, and the
#     first exception (if any) is taken through the vector table it installed.
#
# Needs a host C compiler, an aarch64 cross compiler and linker, python3,
# qemu-system-aarch64, and PA1Q_KERNEL (or out/kernel/pa1q-kernel.macho).
# OUT (out/) and CC/CROSS_CC/CROSS_LD/QEMU name the build output and tools;
# the PA1Q_* replay knobs are tabled in README.md. Nothing here touches a phone.
set -eu
# hexpad()/inside() compare hex strings lexicographically; pin byte-wise
# collation so a locale cannot reorder digits against letters.
export LC_ALL=C

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}
cross_cc=${CROSS_CC:-aarch64-linux-gnu-gcc}
cross_ld=${CROSS_LD:-aarch64-linux-gnu-ld}
qemu=${QEMU:-qemu-system-aarch64}
kernel=${PA1Q_KERNEL:-"$root/out/kernel/pa1q-kernel.macho"}

for tool in "$cc" "$cross_cc" "$cross_ld" "$qemu" python3; do
    command -v "$tool" >/dev/null 2>&1 || { echo "qemu-load: missing $tool" >&2; exit 1; }
done
if [ ! -f "$kernel" ]; then
    echo "qemu-load: missing kernel $kernel" >&2
    exit 1
fi

mkdir -p "$out"
rm -f "$out/window.bin" "$out/layout.env" "$out/entry.elf" "$out/entry.o" \
      "$out/serial.log" "$out/trace.log" "$out/dump.bin" "$out/early.log" "$out/mon" \
      "$out/virt.adt" "$out/full.adt" "$out/derived.adt" "$out/derivedsize.adt" \
      "$out/funk.bin" "$out/defaults.adt" "$out/nv0.adt" "$out/capx.adt" \
      "$out/cpus32.adt" "$out/dram8.adt" "$out/eq.adt" "$out/upseed.adt" "$out/nvhalf.adt"

# A generation that exits 0 without writing must not be masked by the
# previous run's output: purge above, then prove the file after each run.
need_file() {
    [ -s "$1" ] || { echo "qemu-load: FAIL: expected output $1 is missing or empty" >&2; exit 1; }
}

flags="-std=c11 -O2 -Wall -Wextra -Werror -I$root/window -I$root/adt"

# The layout tool is the injector's arithmetic, built for the host.
"$cc" $flags -o "$out/load" "$here/load.c" "$root/window/pa1q_window.c" \
    "$root/window/pa1q_video.c"
"$cc" $flags -o "$out/virt-dt" "$here/virt-dt.c" "$root/adt/adt.c"
# adt-check reads virt-dt's tree back below: every virt-dt option used to be
# validated and then only consumed by the loader (which overwrites the
# dram/window fields anyway), so a discarded option passed unnoticed.
"$cc" $flags -o "$out/adt-check" \
    "$root/adt/adt.c" "$root/adt/pa1q_adt.c" "$root/adt/check.c" \
    "$root/window/pa1q_window.c"

cpus=${PA1Q_CPUS:-1}
mem=${PA1Q_MEM:-1024}
dram=${PA1Q_DRAM:-0x20000000}
panic_log=${PA1Q_PANIC_LOG:-}

# PA1Q_ADT replaces the generated tree below, whose pram PA is what
# PA1Q_PANIC_LOG asserts. Both set would load FUNK at PA1Q_PANIC_LOG into
# a tree naming some other PA and fail as a kernel FUNK-read failure;
# refuse the inconsistent combination by name instead.
if [ -n "${PA1Q_ADT:-}" ] && [ -n "$panic_log" ]; then
    echo "qemu-load: FAIL: PA1Q_ADT and PA1Q_PANIC_LOG both set; the override tree's pram PA is not PA1Q_PANIC_LOG by construction -- drop one" >&2
    exit 2
fi

if [ -n "$panic_log" ]; then
    "$out/virt-dt" --output "$out/virt.adt" --memory 0x10000000 --dram-size "$dram" \
        --cpus "$cpus" --panic-log "$panic_log" --panic-log-size 0x100000
    # LE 0x46554E4B: makes the kernel print its previous-panic warning when it
    # reads the region, which is the proof that it consumed the pram node.
    printf 'KNUF' > "$out/funk.bin"
    need_file "$out/funk.bin"
else
    "$out/virt-dt" --output "$out/virt.adt" --memory 0x10000000 --dram-size "$dram" --cpus "$cpus"
fi
need_file "$out/virt.adt"

# Read the generated tree back with non-default values everywhere: the
# defaults (memory 0x10000000, dram 0x20000000, panic size 0x100000) are
# exactly what the main generation passes, so a generator that validated an
# option and then wrote the default passed. The loader overwrites the
# dram/window fields in the loaded tree, so only a pre-load readback pins
# virt-dt's own wiring.
# Asymmetric nibbles on purpose: a nibble-swapped parse_seed changes
# these bytes, while ff/ee/dd-style pairs swap to themselves.
seed_hex=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
"$out/virt-dt" --output "$out/full.adt" --memory 0x20000000 --dram-size 0x30000000 \
    --cpus 2 --seed "$seed_hex" --panic-log 0x50000000 --panic-log-size 0x200000 \
    --nvram-size 4096 || {
    echo "qemu-load: FAIL: the full-option virt-dt run was refused" >&2
    exit 1
}
need_file "$out/full.adt"
mem_out=$("$out/adt-check" --prop "$out/full.adt" /device-tree/chosen darwinboot-memory-size) || {
    echo "qemu-load: FAIL: cannot read darwinboot-memory-size from the generated tree" >&2
    exit 1
}
[ "$mem_out" = "0x20000000" ] || {
    echo "qemu-load: FAIL: darwinboot-memory-size is '$mem_out', want the --memory value 0x20000000" >&2
    exit 1
}
for spec in "dram-size 0x30000000" "dram-base 0x40000000" "embedded-panic-log-size 0x200000" "nvram-bank-size 0x1000"; do
    set -- $spec
    got=$("$out/adt-check" --prop "$out/full.adt" /device-tree/chosen "$1") || {
        echo "qemu-load: FAIL: cannot read chosen/$1 from the generated tree" >&2
        exit 1
    }
    [ "$got" = "$2" ] || {
        echo "qemu-load: FAIL: chosen/$1 is '$got', want '$2'" >&2
        exit 1
    }
done
reg_out=$("$out/adt-check" --reg "$out/full.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read pram/reg from the generated tree" >&2
    exit 1
}
[ "$reg_out" = "0x50000000 0x200000" ] || {
    echo "qemu-load: FAIL: pram/reg is '$reg_out', want the --panic-log pair 0x50000000 0x200000" >&2
    exit 1
}
# --cpus 2 wired through: cpu0 and cpu1 both present, at MPIDRs 0 and 1.
for spec in "cpu0 0x0" "cpu1 0x1"; do
    set -- $spec
    got=$("$out/adt-check" --prop "$out/full.adt" "/device-tree/cpus/$1" reg) || {
        echo "qemu-load: FAIL: cannot read cpus/$1/reg from the generated tree" >&2
        exit 1
    }
    [ "$got" = "$2" ] || {
        echo "qemu-load: FAIL: cpus/$1/reg is '$got', want '$2'" >&2
        exit 1
    }
done
# Seed bytes, the nvram proxy length and the identity strings, straight from
# the bytes: a nibble-swapped parse_seed or a dropped identity assignment
# (the builder's Samsung defaults then appear) leaves no other trace.
python3 - "$out/full.adt" "$seed_hex" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
seed = bytes.fromhex(sys.argv[2])
# Anchored at the property, not anywhere in the file: the name field is
# 32 bytes, then a 4-byte length, then the value. A seed written at the
# wrong offset (or swapped nibbles) fails here even if it lands somewhere.
at = data.find(b'random-seed')
if at < 0 or int.from_bytes(data[at + 32:at + 36], 'little') != 64 or \
        data[at + 36:at + 100] != seed:
    print('qemu-load: FAIL: chosen/random-seed does not hold the --seed bytes', file=sys.stderr)
    sys.exit(1)
at = data.find(b'nvram-proxy-data')
if at < 0:
    print('qemu-load: FAIL: no nvram-proxy-data property', file=sys.stderr)
    sys.exit(1)
got = int.from_bytes(data[at + 32:at + 36], 'little')
if got != 4096:
    print(f'qemu-load: FAIL: nvram-proxy-data length {got}, want 4096', file=sys.stderr)
    sys.exit(1)
# Exact counts with the NUL terminator: a suffixed identity string
# ("qemu-entry-fixtureX") still contains the bare text, so only the
# terminated form pins the exact value.
for text, want in ((b'qemu-entry-fixture\0', 1), (b'linux,dummy-virt\0', 2), (b'QEMU virt\0', 2)):
    if data.count(text) != want:
        print(f'qemu-load: FAIL: identity string {text!r} appears {data.count(text)} times, want exactly {want}', file=sys.stderr)
        sys.exit(1)
if b'Samsung Galaxy S25' in data or b'SM-S931B' in data:
    print('qemu-load: FAIL: builder default identity leaked into the virt tree', file=sys.stderr)
    sys.exit(1)
PY
echo "qemu-load: pass: virt-dt options read back from the generated tree"

# Derived panic region: no --panic-log given, the region defaults to the
# last 1 MiB of DRAM; an explicit lone size moves it. Both read back.
"$out/virt-dt" --output "$out/derived.adt" --memory 0x10000000 --dram-size 0x20000000 || {
    echo "qemu-load: FAIL: the derived-panic virt-dt run was refused" >&2
    exit 1
}
need_file "$out/derived.adt"
reg_out=$("$out/adt-check" --reg "$out/derived.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read derived pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x5ff00000 0x100000" ] || {
    echo "qemu-load: FAIL: derived pram/reg is '$reg_out', want 0x5ff00000 0x100000" >&2
    exit 1
}
"$out/virt-dt" --output "$out/derivedsize.adt" --memory 0x10000000 --dram-size 0x20000000 \
    --panic-log-size 0x80000 || {
    echo "qemu-load: FAIL: the derived-size virt-dt run was refused" >&2
    exit 1
}
need_file "$out/derivedsize.adt"
reg_out=$("$out/adt-check" --reg "$out/derivedsize.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read derived-size pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x5ff80000 0x80000" ] || {
    echo "qemu-load: FAIL: derived-size pram/reg is '$reg_out', want 0x5ff80000 0x80000" >&2
    exit 1
}
emb_out=$("$out/adt-check" --prop "$out/derivedsize.adt" /device-tree/chosen embedded-panic-log-size) || {
    echo "qemu-load: FAIL: cannot read derived embedded-panic-log-size" >&2
    exit 1
}
[ "$emb_out" = "0x80000" ] || {
    echo "qemu-load: FAIL: derived embedded-panic-log-size is '$emb_out', want 0x80000" >&2
    exit 1
}
echo "qemu-load: pass: derived panic region read back (default size and explicit size)"

# Defaults, no option at all: every default value read back. The runs
# above always pass explicit values, so a changed default (memory,
# dram, seed, cpu count, nvram size, soc) passed unnoticed.
default_stdout=$("$out/virt-dt" --output "$out/defaults.adt") || {
    echo "qemu-load: FAIL: the default virt-dt run was refused" >&2
    exit 1
}
need_file "$out/defaults.adt"
printf '%s\n' "$default_stdout" | grep -Eq '^virt-dt: [0-9]+ bytes, 256 MiB ceiling, 1 cpu, GIC 8000000, timebase 62500000$' || {
    echo "qemu-load: FAIL: default stdout is '$default_stdout'" >&2
    exit 1
}
for spec in "darwinboot-memory-size 0x10000000" "dram-size 0x20000000" \
            "dram-base 0x40000000" "nvram-bank-size 0x2000"; do
    set -- $spec
    got=$("$out/adt-check" --prop "$out/defaults.adt" /device-tree/chosen "$1") || {
        echo "qemu-load: FAIL: cannot read chosen/$1 from the default tree" >&2
        exit 1
    }
    [ "$got" = "$2" ] || {
        echo "qemu-load: FAIL: default chosen/$1 is '$got', want '$2'" >&2
        exit 1
    }
done
reg_out=$("$out/adt-check" --reg "$out/defaults.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read default pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x5ff00000 0x100000" ] || {
    echo "qemu-load: FAIL: default pram/reg is '$reg_out', want 0x5ff00000 0x100000" >&2
    exit 1
}
got=$("$out/adt-check" --prop "$out/defaults.adt" /device-tree/cpus/cpu0 reg) || {
    echo "qemu-load: FAIL: cannot read default cpu0/reg" >&2
    exit 1
}
[ "$got" = "0x0" ] || {
    echo "qemu-load: FAIL: default cpu0/reg is '$got', want 0x0" >&2
    exit 1
}
cpu_nodes=$("$out/adt-check" --parse "$out/defaults.adt" | grep -c '/cpus/cpu' || true)
[ "$cpu_nodes" = 1 ] || {
    echo "qemu-load: FAIL: the default tree has $cpu_nodes cpu nodes, want 1" >&2
    exit 1
}
# The QEMU soc, not the builder's phone defaults: 62.5 MHz timebase and
# the virt GIC register cells (relative to arm-io at 0x08000000).
got=$("$out/adt-check" --prop "$out/defaults.adt" /device-tree/cpus/cpu0 timebase-frequency) || {
    echo "qemu-load: FAIL: cannot read default timebase-frequency" >&2
    exit 1
}
[ "$got" = "0x3b9aca0" ] || {
    echo "qemu-load: FAIL: default timebase-frequency is '$got', want 0x3b9aca0" >&2
    exit 1
}
reg_out=$("$out/adt-check" --reg "$out/defaults.adt" /device-tree/arm-io/intc) || {
    echo "qemu-load: FAIL: cannot read default intc/reg" >&2
    exit 1
}
[ "$reg_out" = "0x0 0x10000 0xa0000 0xf60000" ] || {
    echo "qemu-load: FAIL: default intc/reg is '$reg_out', want 0x0 0x10000 0xa0000 0xf60000" >&2
    exit 1
}
got=$("$out/adt-check" --prop "$out/defaults.adt" /device-tree/defaults vmm-present) || {
    echo "qemu-load: FAIL: cannot read default vmm-present" >&2
    exit 1
}
[ "$got" = "0x1" ] || {
    echo "qemu-load: FAIL: default vmm-present is '$got', want 0x1" >&2
    exit 1
}
if "$out/adt-check" --prop "$out/defaults.adt" /device-tree/defaults sleep-disabled >/dev/null 2>&1; then
    echo "qemu-load: FAIL: the default tree carries sleep-disabled (vmm_present dropped?)" >&2
    exit 1
fi
python3 - "$out/defaults.adt" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
at = data.find(b'random-seed')
if at < 0 or int.from_bytes(data[at + 32:at + 36], 'little') != 64 or \
        data[at + 36:at + 100] != bytes(range(64)):
    print('qemu-load: FAIL: the default seed is not bytes 00..3f at chosen/random-seed', file=sys.stderr)
    sys.exit(1)
at = data.find(b'nvram-proxy-data')
if at < 0 or int.from_bytes(data[at + 32:at + 36], 'little') != 8192:
    print('qemu-load: FAIL: the default nvram-proxy-data length is not 8192', file=sys.stderr)
    sys.exit(1)
# Zeroed params: no trust cache and no ramdisk in a default tree. A
# dropped memset leaves these to stack garbage.
for name in (b'TrustCache', b'RAMDisk'):
    if name in data:
        print(f'qemu-load: FAIL: {name.decode()} leaked into the default tree', file=sys.stderr)
        sys.exit(1)
PY
echo "qemu-load: pass: virt-dt defaults read back from a no-option tree"

# A panic region past the DRAM top used to pass: top - panic_log wrapped to a
# huge value, so the size comparison always succeeded and the tree named a
# pram outside guest RAM. 0x40000000 + 0x20000000 is the top used above.
beyond_rc=0
"$out/virt-dt" --output "$out/beyond.adt" --memory 0x10000000 --dram-size 0x20000000 \
        --panic-log 0x100000000 --panic-log-size 0x100000 2>"$out/beyond.log" || beyond_rc=$?
if [ "$beyond_rc" = 0 ]; then
    echo "qemu-load: FAIL: a panic region past the DRAM top was accepted" >&2
    exit 1
fi
[ "$beyond_rc" = 2 ] || {
    echo "qemu-load: FAIL: a panic region past the DRAM top gave rc $beyond_rc, not 2" >&2
    exit 1
}
[ "$(cat "$out/beyond.log")" = "virt-dt: --panic-log needs a page-aligned region of at least 64 KiB inside DRAM" ] || {
    echo "qemu-load: FAIL: a panic region past the DRAM top gave the wrong refusal" >&2
    exit 1
}
echo "qemu-load: pass: a panic region past the DRAM top is refused"

# A lone --panic-log-size used to be overwritten with the 1 MiB default, so
# a size larger than DRAM was silently shrunk instead of refused.
rc=0
"$out/virt-dt" --output "$out/bigpanic.adt" --memory 0x10000000 --dram-size 0x20000000 \
        --panic-log-size 0x40000000 2>"$out/bigpanic.log" || rc=$?
if [ "$rc" != 2 ]; then
    echo "qemu-load: FAIL: a lone oversized --panic-log-size gave rc $rc, not 2" >&2
    exit 1
fi
[ "$(cat "$out/bigpanic.log")" = "virt-dt: --dram-size is too small for the default panic region" ] || {
    echo "qemu-load: FAIL: the oversized --panic-log-size gave the wrong refusal" >&2
    exit 1
}
echo "qemu-load: pass: a lone oversized --panic-log-size is refused, not shrunk"

# An explicit lone --panic-log-size 0 is not "unset": it used to take the
# 1 MiB default in place of the asked-for region, like adtgen's twin.
rc=0
"$out/virt-dt" --output "$out/zero.adt" --memory 0x10000000 --dram-size 0x20000000 \
        --panic-log-size 0 2>"$out/zero.log" || rc=$?
if [ "$rc" != 2 ]; then
    echo "qemu-load: FAIL: a lone --panic-log-size 0 gave rc $rc, not 2" >&2
    exit 1
fi
[ "$(cat "$out/zero.log")" = "virt-dt: --panic-log-size 0 is not a panic region" ] || {
    echo "qemu-load: FAIL: a lone --panic-log-size 0 gave the wrong refusal" >&2
    exit 1
}
echo "qemu-load: pass: a lone --panic-log-size 0 is refused by name"

# An explicit --panic-log 0 is not "unset" either: relocating it put pram
# at the DRAM top while boot.sh read the panic bytes at address 0.
rc=0
"$out/virt-dt" --output "$out/zeropa.adt" --memory 0x10000000 --dram-size 0x20000000 \
        --panic-log 0 --panic-log-size 0x100000 2>"$out/zeropa.log" || rc=$?
if [ "$rc" != 2 ]; then
    echo "qemu-load: FAIL: an explicit --panic-log 0 gave rc $rc, not 2" >&2
    exit 1
fi
[ "$(cat "$out/zeropa.log")" = "virt-dt: --panic-log 0 is not a panic region" ] || {
    echo "qemu-load: FAIL: an explicit --panic-log 0 gave the wrong refusal" >&2
    exit 1
}
echo "qemu-load: pass: an explicit --panic-log 0 is refused by name"

# Every remaining virt-dt refusal clause, one fixture each: the shared
# panic-region check has six subclauses under one message, and the dram /
# memory / cpus range checks had none. Deleting any single clause passed.
expect_virt_refusal() { # NAME, exact stderr line, virt-dt args...
    _name=$1; _want=$2; shift 2
    rc=0
    "$out/virt-dt" --output "$out/$_name.adt" "$@" 2>"$out/$_name.log" || rc=$?
    if [ "$rc" != 2 ]; then
        echo "qemu-load: FAIL: $_name gave rc $rc, not 2" >&2
        exit 1
    fi
    [ "$(cat "$out/$_name.log")" = "$_want" ] || {
        echo "qemu-load: FAIL: $_name gave the wrong refusal (want: $_want)" >&2
        cat "$out/$_name.log" >&2
        exit 1
    }
    echo "qemu-load: pass: $_name refused by name"
}
PANIC_MSG="virt-dt: --panic-log needs a page-aligned region of at least 64 KiB inside DRAM"
expect_virt_refusal panicunaligned "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000100 --panic-log-size 0x100000
expect_virt_refusal panicsmall "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000 --panic-log-size 0x1000
expect_virt_refusal panicoddsize "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000 --panic-log-size 0x10100
expect_virt_refusal panicbelow "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x30000000 --panic-log-size 0x100000
expect_virt_refusal panictail "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x5ff00000 --panic-log-size 0x200000
expect_virt_refusal dramzero "virt-dt: --dram-size must be in 1..8 GiB" --dram-size 0
expect_virt_refusal drambig "virt-dt: --dram-size must be in 1..8 GiB" --dram-size 0x300000000
expect_virt_refusal memsmall "virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps" --memory 0x8000000
expect_virt_refusal memodd "virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps" --memory 0x10100000
expect_virt_refusal cpuszero "virt-dt: bad --cpus" --cpus 0
expect_virt_refusal cpusbig "virt-dt: bad --cpus" --cpus 33
expect_virt_refusal octal "virt-dt: bad --cpus" --cpus 010
expect_virt_refusal negnpanic "virt-dt: bad --panic-log-size" --panic-log-size -0x100000
expect_virt_refusal badseed "virt-dt: --seed needs 128 hex digits" --seed abc
expect_virt_refusal nvramhuge "virt-dt: bad --nvram-size" --nvram-size 0x100000000
# parse_size's tail/errno/empty clauses, one fixture each: trailing junk
# used to parse silently, an overflowing value wrapped into a downstream
# range refusal (wrong message), and "" armed a zero nvram bank.
expect_virt_refusal memjunk "virt-dt: bad --memory" --memory 0x10000000junk
expect_virt_refusal dramjunk "virt-dt: bad --dram-size" --dram-size 0x20000000junk
expect_virt_refusal nvramjunk "virt-dt: bad --nvram-size" --nvram-size 4096junk
expect_virt_refusal panicjunk "virt-dt: bad --panic-log" --dram-size 0x20000000 --panic-log 0x50000000junk --panic-log-size 0x100000
expect_virt_refusal dramovf "virt-dt: bad --dram-size" --dram-size 18446744073709551616
expect_virt_refusal nvrampempty "virt-dt: bad --nvram-size" --nvram-size ""
# Seed shape: 128 non-hex digits, and 130 hex digits (overlong accepted
# by a weakened length check reaches idx 64 past the buffer end).
gseed=$(printf 'g%.0s' $(seq 1 128))
expect_virt_refusal seednonhex "virt-dt: --seed needs 128 hex digits" --seed "$gseed"
expect_virt_refusal seedlong "virt-dt: --seed needs 128 hex digits" --seed "${seed_hex}00"
# Range upper bounds: memory past 8 GiB, dram past exactly 8 GiB.
expect_virt_refusal membig "virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps" --memory 0x300000000
expect_virt_refusal drambndbig "virt-dt: --dram-size must be in 1..8 GiB" --dram-size 0x200200000

# A leading '+' slips past strtoull's sign handling and past the octal
# guard ("+010" read as 8): --cpus must refuse it, not build 8 CPUs.
rc=0
"$out/virt-dt" --output "$out/plus.adt" --memory 0x10000000 --dram-size 0x20000000 \
    --cpus +010 2>"$out/plus.log" || rc=$?
if [ "$rc" -ne 2 ] || [ "$(cat "$out/plus.log")" != "virt-dt: bad --cpus" ]; then
    echo "qemu-load: FAIL: --cpus +010 gave rc=$rc (want refusal)" >&2
    exit 1
fi
echo "qemu-load: pass: a leading '+' is refused by parse_size"

# parse_size refuses a leading space, and --cpus goes through it too: a
# space-prefixed size used to parse because strtoull skips the space, so a
# typoed harness argument silently named the same machine by luck instead of
# failing. "-1" negated to 2^64-1 the same way.
rc=0
"$out/virt-dt" --output "$out/neg.adt" --memory " 0x10000000" \
    2>"$out/negmem.log" || rc=$?
if [ "$rc" != 2 ] || [ "$(cat "$out/negmem.log")" != "virt-dt: bad --memory" ]; then
    echo "qemu-load: FAIL: a leading-space --memory gave rc=$rc (want 2, bad --memory)" >&2
    exit 1
fi
rc=0
"$out/virt-dt" --output "$out/neg.adt" --cpus " 8" \
    2>"$out/negcpus.log" || rc=$?
if [ "$rc" != 2 ] || [ "$(cat "$out/negcpus.log")" != "virt-dt: bad --cpus" ]; then
    echo "qemu-load: FAIL: a leading-space --cpus gave rc=$rc (want 2, bad --cpus)" >&2
    exit 1
fi
echo "qemu-load: pass: a leading-space size is refused at the parser"

# Boundary successes: 0X spelling (octal guard exemption), exactly
# 32 cpus, exactly 8 GiB dram, dram == panic size (the < check refuses
# only below), nvram-size 0 (the deliberate empty bank, distinct from
# the default), and an uppercase seed (accepted, same bytes).
"$out/virt-dt" --output "$out/capx.adt" --memory 0X20000000 >/dev/null || {
    echo "qemu-load: FAIL: a 0X-spelled --memory was refused" >&2
    exit 1
}
need_file "$out/capx.adt"
got=$("$out/adt-check" --prop "$out/capx.adt" /device-tree/chosen darwinboot-memory-size) || {
    echo "qemu-load: FAIL: cannot read capx darwinboot-memory-size" >&2
    exit 1
}
[ "$got" = "0x20000000" ] || {
    echo "qemu-load: FAIL: capx darwinboot-memory-size is '$got', want 0x20000000" >&2
    exit 1
}
"$out/virt-dt" --output "$out/cpus32.adt" --cpus 32 >/dev/null || {
    echo "qemu-load: FAIL: --cpus 32 was refused" >&2
    exit 1
}
need_file "$out/cpus32.adt"
python3 - "$out/cpus32.adt" <<'PY'
import re, sys
data = open(sys.argv[1], 'rb').read()
count = len(re.findall(rb'cpu[0-9]+\x00', data))
if count != 32 or b'cpu31\x00' not in data or b'cpu32\x00' in data:
    print(f'qemu-load: FAIL: the 32-cpu tree has {count} cpu nodes, want 32 (cpu31 present, cpu32 absent)', file=sys.stderr)
    sys.exit(1)
PY
"$out/virt-dt" --output "$out/dram8.adt" --dram-size 0x200000000 >/dev/null || {
    echo "qemu-load: FAIL: an exactly-8-GiB --dram-size was refused" >&2
    exit 1
}
need_file "$out/dram8.adt"
reg_out=$("$out/adt-check" --reg "$out/dram8.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read 8GiB pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x23ff00000 0x100000" ] || {
    echo "qemu-load: FAIL: 8GiB pram/reg is '$reg_out', want 0x23ff00000 0x100000" >&2
    exit 1
}
"$out/virt-dt" --output "$out/eq.adt" --dram-size 0x100000 >/dev/null || {
    echo "qemu-load: FAIL: --dram-size equal to the panic size was refused" >&2
    exit 1
}
need_file "$out/eq.adt"
reg_out=$("$out/adt-check" --reg "$out/eq.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read equality pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x40000000 0x100000" ] || {
    echo "qemu-load: FAIL: equality pram/reg is '$reg_out', want 0x40000000 0x100000" >&2
    exit 1
}
"$out/virt-dt" --output "$out/nv0.adt" --nvram-size 0 >/dev/null || {
    echo "qemu-load: FAIL: --nvram-size 0 was refused" >&2
    exit 1
}
need_file "$out/nv0.adt"
got=$("$out/adt-check" --prop "$out/nv0.adt" /device-tree/chosen nvram-bank-size) || {
    echo "qemu-load: FAIL: cannot read nv0 nvram-bank-size" >&2
    exit 1
}
[ "$got" = "0x0" ] || {
    echo "qemu-load: FAIL: nv0 nvram-bank-size is '$got', want 0x0" >&2
    exit 1
}
python3 - "$out/nv0.adt" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
at = data.find(b'nvram-proxy-data')
if at < 0 or int.from_bytes(data[at + 32:at + 36], 'little') != 0:
    print('qemu-load: FAIL: --nvram-size 0 did not empty the nvram proxy', file=sys.stderr)
    sys.exit(1)
PY
upper_seed=$(printf '%s' "$seed_hex" | tr 'a-f' 'A-F')
"$out/virt-dt" --output "$out/upseed.adt" --seed "$upper_seed" >/dev/null || {
    echo "qemu-load: FAIL: an uppercase --seed was refused" >&2
    exit 1
}
need_file "$out/upseed.adt"
python3 - "$out/upseed.adt" "$seed_hex" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
at = data.find(b'random-seed')
if at < 0 or data[at + 36:at + 100] != bytes.fromhex(sys.argv[2]):
    print('qemu-load: FAIL: the uppercase seed did not land as the same bytes', file=sys.stderr)
    sys.exit(1)
PY
echo "qemu-load: pass: virt-dt boundary values accepted and read back"

# --nvram-size 0x80000000 passes virt-dt's own u32 bound and is refused
# by the builder instead: rc 1 with the rejection line, not rc 2 "bad".
rc=0
"$out/virt-dt" --output "$out/nvhalf.adt" --nvram-size 0x80000000 2>"$out/nvhalf.log" || rc=$?
if [ "$rc" != 1 ] || [ "$(cat "$out/nvhalf.log")" != "virt-dt: the tree was rejected" ]; then
    echo "qemu-load: FAIL: --nvram-size 0x80000000 gave rc=$rc (want 1, tree rejected)" >&2
    exit 1
fi
echo "qemu-load: pass: a builder-refused nvram size fails rc 1 by name"

# Usage refusals: no --output, an unknown switch, and a switch missing
# its value all print the one usage line and exit 2.
usage_line='usage: virt-dt --output FILE [--memory SIZE] [--dram-size SIZE] [--cpus COUNT] [--seed HEX128] [--panic-log ADDR] [--panic-log-size SIZE] [--nvram-size SIZE]'
expect_usage() { # NAME, virt-dt args...
    _name=$1; shift
    rc=0
    "$out/virt-dt" "$@" 2>"$out/$_name.log" || rc=$?
    if [ "$rc" != 2 ] || [ "$(cat "$out/$_name.log")" != "$usage_line" ]; then
        echo "qemu-load: FAIL: $_name gave rc=$rc (want 2 with the usage line)" >&2
        cat "$out/$_name.log" >&2
        exit 1
    fi
    echo "qemu-load: pass: $_name refused with usage"
}
expect_usage nooutput
expect_usage unknownarg --bogus x
expect_usage missingval --output

# An unwritable output path fails at fopen: perror names the path, rc 1.
rc=0
"$out/virt-dt" --output "$out/no-such-dir/x.adt" 2>"$out/fopen.log" || rc=$?
if [ "$rc" != 1 ] || [ "$(cat "$out/fopen.log")" != "$out/no-such-dir/x.adt: No such file or directory" ]; then
    echo "qemu-load: FAIL: an unwritable --output gave rc=$rc (want 1 with the perror line)" >&2
    cat "$out/fopen.log" >&2
    exit 1
fi
echo "qemu-load: pass: an unwritable --output is refused by name"

# A full device refuses the write: virt-dt must say so by name, not leave a
# partial tree behind a success exit.
if [ -w /dev/full ]; then
    rc=0
    "$out/virt-dt" --output /dev/full --memory 0x10000000 --dram-size 0x20000000 \
            2>"$out/full.log" || rc=$?
    if [ "$rc" != 1 ]; then
        echo "qemu-load: FAIL: a write to /dev/full gave rc $rc, not 1" >&2
        exit 1
    fi
    [ "$(cat "$out/full.log")" = "virt-dt: cannot write /dev/full" ] || {
        echo "qemu-load: FAIL: a write to /dev/full was not refused by name" >&2
        exit 1
    }
    echo "qemu-load: pass: a write to /dev/full is refused by name"
else
    # /dev/full is part of a working Linux /dev; unwritable means the
    # environment cannot prove the short-write refusal, so fail by name
    # rather than pass a short-write mutant in silence.
    echo "qemu-load: FAIL: /dev/full is not writable; the short-write case cannot run in this environment" >&2
    exit 1
fi

# QEMU -m 1024: RAM is 0x40000000..0x80000000. Keep the window clear of the
# fixture at 0x40080000 and of QEMU's own DTB at the top of RAM.
window_base=0x60000000
window_size=0x4000000

"$out/load" "$kernel" "${PA1Q_ADT:-$out/virt.adt}" "$out" "$window_base" "$window_size" \
    ${PA1Q_CMDLINE:+"$PA1Q_CMDLINE"}

# A framebuffer inside the window overlaps the payload the loader just laid
# out; the module refuses that jump, and the loader must refuse it too
# instead of pointing boot_args' Video block into the image.
rc=0
PA1Q_VIDEO=0x61000000 "$out/load" "$kernel" "${PA1Q_ADT:-$out/virt.adt}" "$out" \
    "$window_base" "$window_size" 2>"$out/video-overlap.log" || rc=$?
if [ "$rc" != 1 ] || ! grep -qxF "load: the framebuffer overlaps the window" "$out/video-overlap.log"; then
    echo "qemu-load: FAIL: an in-window PA1Q_VIDEO gave rc=$rc (want 1, overlap refusal)" >&2
    exit 1
fi
echo "qemu-load: pass: an in-window framebuffer is refused by the loader"

# A base with bits inside the first page cannot be represented in the
# mapping boot_args builds, and BootProgress refuses low bits set: the
# loader refuses it at the parser like the module refuses fb=.
rc=0
PA1Q_VIDEO=0x50000100 "$out/load" "$kernel" "${PA1Q_ADT:-$out/virt.adt}" "$out" \
    "$window_base" "$window_size" 2>"$out/video-unaligned.log" || rc=$?
if [ "$rc" != 2 ] || ! grep -qxF "load: bad PA1Q_VIDEO" "$out/video-unaligned.log"; then
    echo "qemu-load: FAIL: an unaligned PA1Q_VIDEO gave rc=$rc (want 2, bad PA1Q_VIDEO)" >&2
    exit 1
fi
echo "qemu-load: pass: an unaligned framebuffer base is refused at the parser"

set -a
. "$out/layout.env"
set +a

# The entry fixture branches to the physical entry the layout produced, with
# x0 = the physical boot_args pointer, exactly like the injector's stub.
"$cross_cc" -c -nostdlib -ffreestanding -fno-pic -fno-stack-protector \
    "-DBOOT_ARGS_PA=$ARGS_PA" "-DKERNEL_ENTRY_PA=$ENTRY_PA" \
    -o "$out/entry.o" "$here/entry.S"
"$cross_ld" -T "$here/link.ld" -o "$out/entry.elf" "$out/entry.o"

# -d int records the guest's exceptions; the fixture prints the same ESR/ELR/FAR
# from its own vector table if the fault lands before XNU installs one. The
# monitor saves guest RAM after the boot has had time to run, so the kernel's
# own early log is available without a serial console.
"$qemu" -M virt,virtualization=on,secure=off,gic-version=3 \
    -accel tcg -cpu cortex-a710 -m "$mem" -smp "$cpus" \
    -display none -monitor "unix:$out/mon,server,nowait" -nic none -no-reboot \
    -serial "file:$out/serial.log" -d int -D "$out/trace.log" \
    -kernel "$out/entry.elf" \
    -device "loader,file=$out/window.bin,addr=$WINDOW_BASE,force-raw=on" \
    ${panic_log:+-device "loader,file=$out/funk.bin,addr=$panic_log,force-raw=on"} \
    >"$out/qemu.stderr" 2>&1 &
pid=$!
# The monitor python below runs under set -e: if it fails (no monitor socket,
# a recv timeout) the script exits at once, and without this trap the guest
# keeps running behind it. boot.sh carries the same trap for the same reason.
trap 'kill "$pid" 2>/dev/null || true' EXIT
trap 'kill "$pid" 2>/dev/null || true; exit 130' INT
trap 'kill "$pid" 2>/dev/null || true; exit 143' TERM
wait=${PA1Q_WAIT:-12}

python3 - "$out" "$wait" "$NEED" "$window_base" <<'PY'
import os, socket, sys, time
work, seconds, need, window_base = sys.argv[1], float(sys.argv[2]), int(sys.argv[3], 0), int(sys.argv[4], 0)
time.sleep(seconds)
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.connect(os.path.join(work, 'mon'))
sock.settimeout(30)
def command(line):
    sock.sendall((line + '\n').encode())
    data = b''
    while not data.endswith(b'(qemu) '):
        chunk = sock.recv(65536)
        if not chunk:
            break
        data += chunk
    return data
command('pmemsave %#x %#x "%s"' % (window_base, need, os.path.join(work, 'dump.bin')))
command('quit')
PY
set +e
wait "$pid"
status=$?
set -e
if [ "$status" -ne 0 ]; then
    echo "qemu-load: FAIL: qemu exited $status" >&2
    exit 1
fi

if ! grep -q "ENTRY-PROBE: entering unchanged kernel" "$out/serial.log"; then
    cat "$out/serial.log" "$out/qemu.stderr" 2>/dev/null || true
    echo "qemu-load: FAIL: the fixture did not reach the kernel entry" >&2
    exit 1
fi

# hex() must poll TXFF before its CR/LF too: a terminator written to a
# full FIFO is dropped and the next probe line merges into this one.
python3 - "$out/serial.log" <<'PY'
import re, sys
data = open(sys.argv[1], 'rb').read()
for label in (rb'CurrentEL', rb'MMFR0', rb'CNTFRQ'):
    if not re.search(label + rb'=0x[0-9a-f]{16}\r\n', data):
        print(f'qemu-load: FAIL: the {label.decode()} hex probe line lost its CR/LF terminator', file=sys.stderr)
        sys.exit(1)
PY
echo "qemu-load: pass: hex probe lines keep their CR/LF terminator"

# grep rc 1 (no match) is a guest that took no traced exception; rc > 1
# (unreadable trace) must fail here, not read as "no guest exception" below.
# A pipeline into awk would mask grep's status behind awk's 0.
elr_rc=0
grep -o "with ELR 0x[0-9a-f]*" "$out/trace.log" >"$out/elr.match" 2>/dev/null || elr_rc=$?
far_rc=0
grep -o "with FAR 0x[0-9a-f]*" "$out/trace.log" >"$out/far.match" 2>/dev/null || far_rc=$?
vector_rc=0
grep -o "to EL1 PC 0x[0-9a-f]*" "$out/trace.log" >"$out/vector.match" 2>/dev/null || vector_rc=$?
if [ "$elr_rc" -gt 1 ] || [ "$far_rc" -gt 1 ] || [ "$vector_rc" -gt 1 ]; then
    echo "qemu-load: FAIL: the exception trace $out/trace.log cannot be read" >&2
    exit 1
fi
elr=$(awk '{print $3; exit}' "$out/elr.match")
far=$(awk '{print $3; exit}' "$out/far.match")
vector=$(awk '{print $4; exit}' "$out/vector.match")

# A fault is expected (the fixture has no I/O for a full boot), but it must be
# inside the image the layout wrote, in either the physical window or the
# kernel's virtual range. A fault in the fixture or in unmapped space is a
# broken layout, not a kernel that ran.
hexpad() {
    value=${1#0x}
    value=${value#0X}
    value=$(printf '%s' "$value" | tr 'ABCDEF' 'abcdef')
    while [ ${#value} -lt 16 ]; do value=0$value; done
    printf '%s' "$value"
}
inside() { # VALUE, LOW, HIGH
    [ -n "$1" ] || return 1
    value=$(hexpad "$1")
    low=$(hexpad "$2")
    high=$(hexpad "$3")
    [ "$value" \< "$high" ] && { [ "$value" \> "$low" ] || [ "$value" = "$low" ]; }
}

if [ -n "$elr" ]; then
    if inside "$elr" "$PHYS_BASE" "$PHYS_END"; then
        where=physical
    elif inside "$elr" "$LINK_BASE" "$LINK_END"; then
        where=virtual
    else
        echo "qemu-load: FAIL: first fault ELR $elr is outside the image" >&2
        echo "  window $WINDOW_BASE+$WINDOW_SIZE, kernel $PHYS_BASE+$USED, link $LINK_BASE" >&2
        echo "  FAR ${far:-none}; trace $out/trace.log" >&2
        exit 1
    fi
    # The kernel is not stripped, so the fixture can name the vector table it
    # installs. A fault through that table means the kernel got past the entry
    # and its bootstrap page tables; a fault through the fixture's table means
    # it did not. If the symbol is absent, fall back to "inside the image".
    #
    # The first exception on this image is a single write fault at
    # _skmem_sysctl_init+0x18 (a level-3 translation fault on the sysctls
    # region, FAR in the kernel map). The kernel's handler makes the page
    # present and returns to the same instruction, and the boot continues to
    # BSD, so it is a normal, recovered exception: what this gate checks is
    # that it was taken through the kernel's vectors, not that none occurred.
    case "${VECTOR_SYMBOL:-0}" in
        0|0x0) vector_symbol=0 ;;
        *) vector_symbol=1 ;;
    esac
    if [ "$vector_symbol" -eq 0 ]; then
        # Without the symbol there is no way to tell a fault through the
        # kernel's vectors from one through the fixture's at 0x40080000:
        # accepting either range passed a kernel that never installed its
        # table. The unstripped kernel this harness boots has the symbol.
        echo "qemu-load: FAIL: the kernel has no _ExceptionVectorsBase to check the fault against" >&2
        echo "  ELR $elr, vector ${vector:-none}; trace $out/trace.log" >&2
        exit 1
    fi
    if ! inside "$vector" "$VECTOR_SYMBOL" "$VECTOR_END"; then
        echo "qemu-load: FAIL: the kernel did not install its exception vectors" >&2
        echo "  ELR $elr, vector $vector, expected $VECTOR_SYMBOL; trace $out/trace.log" >&2
        exit 1
    fi
    reach="$where $elr"
else
    # No traced exception at all: the banner-only log check below would
    # pass a kernel that stalled after printing it, or one whose permissive
    # pmap never took the sysctl fault. The fault through the kernel's
    # vectors is the proof this gate exists for, so its absence fails.
    echo "qemu-load: FAIL: no guest exception was traced; the first fault through the kernel vectors did not occur" >&2
    echo "  trace $out/trace.log" >&2
    exit 1
fi

# The dump holds the kernel's early log ring. Its banner is the proof that the
# bytes pa1q_layout() wrote were not only entered but executed far enough to
# print through the kernel's own kprintf, which the exception trace alone does
# not show (a fault inside the image can still be a kernel that never started).
python3 - "$out" "$panic_log" <<'PY'
import re, sys
work, panic_log = sys.argv[1], sys.argv[2]
raw = open(work + '/dump.bin', 'rb').read()
starts = [m.end() for m in re.finditer(rb'\[ +[0-9]+\.[0-9]{6}\]: ', raw)]
if not starts:
    print('qemu-load: FAIL: no kernel early log in the dump', file=sys.stderr)
    sys.exit(1)
# Every timestamped line in the dump, not just up to the first zero run:
# a 64-byte zero gap inside the ring used to truncate the scan here, and
# a panic below it passed unnoticed.
lines = []
for start in starts:
    end = raw.find(b'\n', start)
    if end < 0:
        end = len(raw)
    lines.append(raw[start:end].decode('latin1', 'replace'))
open(work + '/early.log', 'w').write('\n'.join(lines) + '\n')
if not any('Darwin Kernel Version' in line for line in lines):
    print('qemu-load: FAIL: the early log has no kernel banner', file=sys.stderr)
    print('\n'.join(lines[:20]), file=sys.stderr)
    sys.exit(1)
for line in lines:
    if 'panic(' in line or 'Assertion failed' in line:
        print('qemu-load: FAIL: %s' % line, file=sys.stderr)
        sys.exit(1)
# With PA1Q_PANIC_LOG the funk bytes sit at the pram PA the generated ADT
# names; pe_init prints this warning when it reads the FUNK magic there.
# Its absence means the kernel never consumed the pram node, however far
# the boot got.
if panic_log and not any("didn't extract panic log" in line for line in lines):
    print('qemu-load: FAIL: the kernel never read the FUNK panic region at %s '
          '(no previous-panic warning in the early log)' % panic_log, file=sys.stderr)
    sys.exit(1)
print('qemu-load: %d boot log lines' % len(lines))
PY

echo "qemu-load: pass: $reach, vector ${vector:-none}, entry $ENTRY_PA, used $USED"
rm -f "$out/window.bin" "$out/dump.bin" "$out/mon"
