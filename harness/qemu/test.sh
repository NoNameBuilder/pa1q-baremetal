#!/bin/sh
# Build and run the real-kernel load test under QEMU.
#
#   ./harness/qemu/test.sh
#
# Unlike boot.sh, which enters through the real stub, this lays the actual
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

# Sentinel: a run that ends rc 0 before setting _pa1q_prefix_done just
# above the STATIC-PREFIX-BOUNDARY marker (a truncation, an early
# exit 0, an extraction cut between sections) is a silent pass of
# nothing. Fail it by name instead. Nonzero exits keep their own FAIL
# line and are not relabelled.
_pa1q_prefix_done=
trap '
    _trap_rc=$?
    if [ "$_trap_rc" = 0 ] && [ "${_pa1q_prefix_done:-}" != 1 ]; then
        _pa1q_prefix_done=1
        echo "qemu-load: FAIL: test.sh ended rc 0 before the STATIC-PREFIX-BOUNDARY sentinel" >&2
        exit 1
    fi
' EXIT

command -v dirname >/dev/null 2>&1 || { echo "qemu-load: missing dirname" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}
cross_cc=${CROSS_CC:-aarch64-linux-gnu-gcc}
cross_ld=${CROSS_LD:-aarch64-linux-gnu-ld}
qemu=${QEMU:-qemu-system-aarch64}
objdump=${OBJDUMP:-aarch64-linux-gnu-objdump}
readelf=${READELF:-readelf}
kernel=${PA1Q_KERNEL:-"$root/out/kernel/pa1q-kernel.macho"}

for tool in "$cc" "$cross_cc" "$cross_ld" "$qemu" "$objdump" "$readelf" python3; do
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
      "$out/cpus32.adt" "$out/dram8.adt" "$out/eq.adt" "$out/upseed.adt" "$out/nvhalf.adt" \
      "$out/mem8.adt" "$out/panicmin.adt" "$out/cpus2.adt" "$out/nvmax.adt" \
      "$out/mallocfail.adt" "$out/closefail.adt" "$out/missingval.adt" \
      "$out/fault.c" "$out/fault.so"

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
panic_log=${PA1Q_PANIC_LOG:-}
# An explicit PA1Q_DRAM wins; unset, dram-size derives from PA1Q_MEM so the
# tree names the RAM QEMU gets (-m "$mem" below) instead of a fixed size.
if [ -n "${PA1Q_DRAM:-}" ]; then
    dram=$PA1Q_DRAM
else
    case $mem in
        ''|*[!0-9]*)
            echo "qemu-load: FAIL: PA1Q_MEM=$mem is not a numeric MiB count in 512..16777215" >&2
            exit 2
            ;;
    esac
    while [ "${#mem}" -gt 1 ]; do
        case $mem in 0*) mem=${mem#0} ;; *) break ;; esac
    done
    # Digit-length bound before arithmetic, like boot.sh QEMU_MEM: a huge
    # count wrapped the shift below into a small derived dram-size.
    if [ "${#mem}" -gt 8 ] || [ "$mem" -gt 16777215 ] || [ "$mem" -lt 512 ]; then
        echo "qemu-load: FAIL: PA1Q_MEM=$mem is not a numeric MiB count in 512..16777215" >&2
        exit 2
    fi
    dram=$(printf '0x%x' $((mem << 20)))
fi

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
got=$("$out/adt-check" --prop "$out/virt.adt" /device-tree/chosen dram-size) || {
    echo "qemu-load: FAIL: cannot read dram-size from the main generated tree" >&2
    exit 1
}
[ "$got" = "$dram" ] || {
    echo "qemu-load: FAIL: the main tree dram-size is '$got', want '$dram' (the PA1Q_DRAM/mem derivation)" >&2
    exit 1
}
echo "qemu-load: pass: the main tree dram-size is the derived/explicit value"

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
# Content, not just length: rebuild the expected CHRP bank byte for byte
# (three headers, adler over the tail) so a bank of zeros or garbage at
# the right length fails here.
bank = bytearray(4096)
def hdr(off, size, name):
    bank[off] = 0x70
    bank[off + 2:off + 4] = (size // 16).to_bytes(2, 'little')
    bank[off + 4:off + 4 + len(name)] = name
    c = sum(bank[off:off + 16])
    while c > 255:
        c = (c & 255) + (c >> 8)
    bank[off + 1] = c
hdr(0, 32, b'nvram')
hdr(32, 2064, b'common')
hdr(2096, 4096 - 2096, b'free')
a, b = 1, 0
for byte in bank[20:]:
    a = (a + byte) % 65521
    b = (b + a) % 65521
bank[16:20] = ((b << 16) | a).to_bytes(4, 'little')
if data[at + 36:at + 36 + 4096] != bytes(bank):
    print('qemu-load: FAIL: nvram-proxy-data does not hold the CHRP bank headers/adler', file=sys.stderr)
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
# The rest of the default chosen/cpu/psci/arm-io values, read back: the
# nvram bank pair, both PSCI conduit spellings (chosen and /psci read
# the same smc fallback), the QEMU cpu clock, the arm-io cell counts
# and the ranges span. A changed constant in any of these passed
# unnoticed because nothing read them from the virt tree.
for spec in "nvram-bank-count 0x1" "nvram-current-bank 0x0" \
            "psci-method 0x636d73"; do
    set -- $spec
    got=$("$out/adt-check" --prop "$out/defaults.adt" /device-tree/chosen "$1") || {
        echo "qemu-load: FAIL: cannot read default chosen/$1" >&2
        exit 1
    }
    [ "$got" = "$2" ] || {
        echo "qemu-load: FAIL: default chosen/$1 is '$got', want $2" >&2
        exit 1
    }
done
for spec in "/device-tree/psci method 0x636d73" \
            "/device-tree/cpus/cpu0 clock-frequency 0x3b9aca00" \
            "/device-tree/arm-io #address-cells 0x2" \
            "/device-tree/arm-io #size-cells 0x2"; do
    set -- $spec
    got=$("$out/adt-check" --prop "$out/defaults.adt" "$1" "$2") || {
        echo "qemu-load: FAIL: cannot read default $1/$2" >&2
        exit 1
    }
    [ "$got" = "$3" ] || {
        echo "qemu-load: FAIL: default $1/$2 is '$got', want $3" >&2
        exit 1
    }
done
got=$("$out/adt-check" --prop "$out/defaults.adt" /device-tree/arm-io ranges) || {
    echo "qemu-load: FAIL: cannot read default arm-io/ranges" >&2
    exit 1
}
[ "$got" = "0x0 0x8000000 0x4000000" ] || {
    echo "qemu-load: FAIL: default arm-io/ranges is '$got', want '0x0 0x8000000 0x4000000'" >&2
    exit 1
}
echo "qemu-load: pass: virt-dt default bank/psci/clock/arm-io values read back"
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

# Structured string and length reads the shell --prop cannot print
# (strings are not whole cells): the env/hash/interrupt-controller
# values, the three compatible strings at exactly one cpu, no
# redistributor-stride on the stride-less QEMU soc, the single boot
# cpu running, and both bank/panic sizes as 4-byte cells (the window
# walker and handoff read only length-4 cells).
def prop(name):
    at = data.find(name)
    if at < 0:
        print(f'qemu-load: FAIL: {name.decode()} missing from the default tree', file=sys.stderr)
        sys.exit(1)
    ln = int.from_bytes(data[at + 32:at + 36], 'little')
    return data[at + 36:at + 36 + ln], ln

for name, want in ((b'osenvironment', b'main\0'),
                   (b'crypto-hash-method', b'sha2-384\0'),
                   (b'interrupt-controller', b'master\0')):
    val, _ = prop(name)
    if val != want:
        print(f'qemu-load: FAIL: default {name.decode()} is {val!r}, want {want!r}',
              file=sys.stderr)
        sys.exit(1)
for val in (b'arm,cortex-a710\0', b'arm,gic-v3\0', b'arm,psci-1.0\0'):
    if data.count(val) != 1:
        print(f'qemu-load: FAIL: default tree compatible {val!r} count is '
              f'{data.count(val)}, want 1', file=sys.stderr)
        sys.exit(1)
if b'redistributor-stride' in data:
    print('qemu-load: FAIL: the default tree carries redistributor-stride '
          'on the stride-less QEMU soc', file=sys.stderr)
    sys.exit(1)
if data.count(b'running\0') != 1 or data.count(b'waiting\0') != 0:
    print('qemu-load: FAIL: the default tree cpu states are not 1 running / '
          '0 waiting', file=sys.stderr)
    sys.exit(1)
for name in (b'nvram-bank-size', b'embedded-panic-log-size'):
    _, ln = prop(name)
    if ln != 4:
        print(f'qemu-load: FAIL: default {name.decode()} length is {ln}, want 4',
              file=sys.stderr)
        sys.exit(1)
PY
echo "qemu-load: pass: virt-dt default strings, compatibles and cell lengths read back"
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
# Boundaries the coarse fixtures above cannot see: dram one byte past
# 8 GiB (the 3 GiB fixture passes a bound widened by any amount under
# 1 GiB; an explicit valid panic-log keeps a widened bound from hiding
# behind the panic-region refusal), the memory alignment mask's low
# bit (0x10000001 is in range and page-aligned but not 2 MiB), the
# panic alignment masks' low bit on both fields, and a --cpus value
# parse_size rejects wholesale (8junk: a dropped parse-failure
# disjunct reads the uninitialized value instead).
expect_virt_refusal drambndplus "virt-dt: --dram-size must be in 1..8 GiB" --dram-size 0x200000001 --panic-log 0x50000000 --panic-log-size 0x100000
expect_virt_refusal memlowbit "virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps" --memory 0x10000001
expect_virt_refusal panicalignlsb "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000001 --panic-log-size 0x100000
expect_virt_refusal panicsizealignlsb "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000 --panic-log-size 0x10001
# Round-4 virt-dt pins: the panic alignment masks' bit 11 on both
# fields (0x800-offset fixtures pass a mask halved to 0x7ff at the
# builder, wrong rc), the 64 KiB minimum's interior (0xf000 refuses
# here, builds under a lowered minimum), an overhang of exactly one
# page past DRAM top, and memory 2 MiB past the 8 GiB ceiling.
expect_virt_refusal panicalignbit11 "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000800 --panic-log-size 0x100000
expect_virt_refusal panicsizealignbit11 "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000 --panic-log-size 0x10800
expect_virt_refusal panicmininterior "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000 --panic-log-size 0xf000
expect_virt_refusal panictailpage "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x5ff00000 --panic-log-size 0x101000
expect_virt_refusal membndplus "virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps" --memory 0x200200000
# parse_size's whitespace guard covers every isspace byte, not just
# space/tab: vertical tab, form feed, CR and LF prefixes all refuse.
for oct in 013 014 015 012; do
    wsmem=$(printf "\\$oct"'0x10000000')
    expect_virt_refusal "memws$oct" "virt-dt: bad --memory" --memory "$wsmem"
done
expect_virt_refusal cpusjunk "virt-dt: bad --cpus" --cpus 8junk
# parse_size's isspace guard covers every whitespace byte, not just
# space: a tab-prefixed memory must refuse the same way.
tabmem=$(printf '\t0x10000000')
expect_virt_refusal memtab "virt-dt: bad --memory" --memory "$tabmem"
# Seed alphabet boundaries, one bad digit per seed (a seed holding
# several bad digits refuses on the first under any single-char
# widening): each char adjacent to a hex range (: / @ G `) and each
# nibble position of parse_seed separately (an all-g seed refuses
# when either per-nibble check is deleted, via the other nibble).
zeros127=$(printf '0%.0s' $(seq 1 127))
zeros126=$(printf '0%.0s' $(seq 1 126))
for oct in 072 057 100 107 140; do
    badchar=$(printf "\\$oct")
    expect_virt_refusal "seedbad$oct" "virt-dt: --seed needs 128 hex digits" --seed "${badchar}${zeros127}"
done
expect_virt_refusal seedhighbad "virt-dt: --seed needs 128 hex digits" --seed "g0${zeros126}"
expect_virt_refusal seedlowbad "virt-dt: --seed needs 128 hex digits" --seed "0g${zeros126}"
# Round-6 virt-dt pins: the dram floor's interior (0x8000 is refused
# by the default-panic-size clause, not the range clause), the panic
# base's low edge (one page below DRAM base), the memory floor's
# interior (254 MiB), and a missing --output under a zero dram.
expect_virt_refusal dramtiny "virt-dt: --dram-size is too small for the default panic region" --dram-size 0x8000
expect_virt_refusal panicjustbelow "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x3ffff000 --panic-log-size 0x100000
expect_virt_refusal memjustbelow "virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps" --memory 0x0fe00000
rc=0
"$out/virt-dt" --dram-size 0 2>"$out/nooutputdram0.log" || rc=$?
if [ "$rc" != 2 ] || [ "$(cat "$out/nooutputdram0.log")" != "usage: virt-dt --output FILE [--memory SIZE] [--dram-size SIZE] [--cpus COUNT] [--seed HEX128] [--panic-log ADDR] [--panic-log-size SIZE] [--nvram-size SIZE]" ]; then
    echo "qemu-load: FAIL: no --output with --dram-size 0 gave rc $rc, not the usage refusal" >&2
    cat "$out/nooutputdram0.log" >&2
    exit 1
fi
echo "qemu-load: pass: missing --output is the usage refusal even at dram 0"
# A repeated option takes its last value: the second --output alone
# is created, and the second --seed alone shapes the tree.
rm -f "$out/dup-first.adt" "$out/dup-second.adt"
rc=0
"$out/virt-dt" --output "$out/dup-first.adt" --output "$out/dup-second.adt" \
    2>"$out/dupout.log" || rc=$?
if [ "$rc" != 0 ] || [ -e "$out/dup-first.adt" ] || [ ! -s "$out/dup-second.adt" ]; then
    echo "qemu-load: FAIL: a repeated --output gave rc $rc or wrote the first path" >&2
    exit 1
fi
echo "qemu-load: pass: a repeated --output takes the last value"
zeros128=$(printf '0%.0s' $(seq 1 128))
ones128=$(printf '1%.0s' $(seq 1 128))
"$out/virt-dt" --output "$out/dupseed.adt" --seed "$zeros128" --seed "$ones128" \
    2>"$out/dupseed.log" || { echo "qemu-load: FAIL: a repeated --seed run was refused" >&2; exit 1; }
"$out/virt-dt" --output "$out/oneseed.adt" --seed "$ones128" \
    2>"$out/oneseed.log" || { echo "qemu-load: FAIL: the single-seed run was refused" >&2; exit 1; }
cmp -s "$out/dupseed.adt" "$out/oneseed.adt" || {
    echo "qemu-load: FAIL: a repeated --seed did not take the last value" >&2
    exit 1
}
echo "qemu-load: pass: a repeated --seed takes the last value"
# The output is truncated, never appended: a longer sentinel seeded
# at the output path must be gone byte for byte.
printf 'SENTINEL%.0s' $(seq 1 2000) >"$out/trunc.adt"
"$out/virt-dt" --output "$out/trunc.adt" --output "$out/trunc-fresh.adt" \
    2>"$out/trunc.log" || { echo "qemu-load: FAIL: the truncate run was refused" >&2; exit 1; }
printf 'SENTINEL%.0s' $(seq 1 2000) >"$out/trunc.adt"
"$out/virt-dt" --output "$out/trunc.adt" 2>"$out/trunc2.log" || {
    echo "qemu-load: FAIL: the sentinel run was refused" >&2; exit 1; }
cmp -s "$out/trunc.adt" "$out/trunc-fresh.adt" || {
    echo "qemu-load: FAIL: a seeded output kept sentinel bytes" >&2; exit 1; }
echo "qemu-load: pass: the virt-dt output is truncated, not appended"
# A short fwrite is a write failure: the preload returns size-1.
cat >"$out/partwrite.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
size_t fwrite(const void *ptr, size_t size, size_t nmemb, FILE *stream) {
    static size_t (*real_fwrite)(const void *, size_t, size_t, FILE *);
    size_t total = size * nmemb;
    if (!real_fwrite) real_fwrite = dlsym(RTLD_NEXT, "fwrite");
    if (total > 10) return real_fwrite(ptr, 1, total - 1, stream);
    return real_fwrite(ptr, size, nmemb, stream);
}
EOF
"$cc" -shared -fPIC -o "$out/partwrite.so" "$out/partwrite.c" -ldl || {
    echo "qemu-load: FAIL: cannot build the partial-fwrite preload" >&2; exit 1; }
printf 'GOOD-SENTINEL' > "$out/partwrite.adt"
rc=0
LD_PRELOAD="$out/partwrite.so" "$out/virt-dt" --output "$out/partwrite.adt" \
    >"$out/partwrite.out" 2>"$out/partwrite.log" || rc=$?
if [ "$rc" != 1 ] || [ "$(cat "$out/partwrite.log")" != "virt-dt: cannot write $out/partwrite.adt" ]; then
    echo "qemu-load: FAIL: a partial fwrite gave rc $rc, not the cannot-write refusal" >&2
    cat "$out/partwrite.log" >&2
    exit 1
fi
echo "qemu-load: pass: a partial fwrite is refused as cannot-write"
printf 'GOOD-SENTINEL' > "$out/partwrite.want"
cmp -s "$out/partwrite.want" "$out/partwrite.adt" || {
    echo "qemu-load: FAIL: a partial fwrite clobbered the prior good output" >&2
    exit 1
}
[ ! -e "$out/partwrite.adt.tmp" ] || {
    echo "qemu-load: FAIL: a partial fwrite left the temp tree behind" >&2
    exit 1
}
echo "qemu-load: pass: a partial fwrite keeps the prior good output and leaves no temp"
# A rename onto an existing directory fails by name, temp removed: the
# temp+rename publish must not report cannot-write for a rename refusal.
mkdir -p "$out/renamedir.adt"
rc=0
"$out/virt-dt" --output "$out/renamedir.adt" >"$out/rename.out" 2>"$out/rename.log" || rc=$?
if [ "$rc" != 1 ] || [ "$(cat "$out/rename.log")" != "virt-dt: cannot rename $out/renamedir.adt.tmp to $out/renamedir.adt" ]; then
    echo "qemu-load: FAIL: a rename onto a directory gave rc $rc, not the cannot-rename refusal" >&2
    cat "$out/rename.log" >&2
    exit 1
fi
[ -d "$out/renamedir.adt" ] && [ ! -e "$out/renamedir.adt.tmp" ] || {
    echo "qemu-load: FAIL: a failed rename clobbered the output or left the temp behind" >&2
    exit 1
}
echo "qemu-load: pass: a failed rename is refused by name and leaves no temp"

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
# Exactly-8-GiB memory is the bound's acceptance side (a >= mutant
# refuses it), and a panic region of exactly the 64 KiB minimum is the
# min-size check's acceptance side (a <= mutant refuses it).
"$out/virt-dt" --output "$out/mem8.adt" --memory 0x200000000 >/dev/null || {
    echo "qemu-load: FAIL: an exactly-8-GiB --memory was refused" >&2
    exit 1
}
need_file "$out/mem8.adt"
got=$("$out/adt-check" --prop "$out/mem8.adt" /device-tree/chosen darwinboot-memory-size) || {
    echo "qemu-load: FAIL: cannot read mem8 darwinboot-memory-size" >&2
    exit 1
}
[ "$got" = "0x200000000" ] || {
    echo "qemu-load: FAIL: mem8 darwinboot-memory-size is '$got', want 0x200000000" >&2
    exit 1
}
# The memory mask is 2 MiB (the builder's contract), not 4 MiB: a
# 2 MiB-step memory builds and reads back whole.
"$out/virt-dt" --output "$out/mem2m.adt" --memory 0x10200000 >/dev/null || {
    echo "qemu-load: FAIL: a 2 MiB-step --memory was refused" >&2
    exit 1
}
need_file "$out/mem2m.adt"
got=$("$out/adt-check" --prop "$out/mem2m.adt" /device-tree/chosen darwinboot-memory-size) || {
    echo "qemu-load: FAIL: cannot read mem2m darwinboot-memory-size" >&2
    exit 1
}
[ "$got" = "0x10200000" ] || {
    echo "qemu-load: FAIL: mem2m darwinboot-memory-size is '$got', want 0x10200000" >&2
    exit 1
}
echo "qemu-load: pass: a 2 MiB-step --memory is accepted whole"
# Below the 64 KiB panic minimum refuses by name, on the size clause
# alone (aligned, inside DRAM): 32 KiB is the loosened-mask side.
rc=0
"$out/virt-dt" --output "$out/panic32k.adt" --dram-size 0x20000000 \
        --panic-log 0x50000000 --panic-log-size 0x8000 2>"$out/panic32k.log" || rc=$?
[ "$rc" = 2 ] || {
    echo "qemu-load: FAIL: a 32 KiB --panic-log-size gave rc $rc, not 2" >&2
    exit 1
}
[ "$(cat "$out/panic32k.log")" = "virt-dt: --panic-log needs a page-aligned region of at least 64 KiB inside DRAM" ] || {
    echo "qemu-load: FAIL: a 32 KiB --panic-log-size gave the wrong refusal" >&2
    exit 1
}
echo "qemu-load: pass: a 32 KiB --panic-log-size is refused by name"
"$out/virt-dt" --output "$out/panicmin.adt" --dram-size 0x20000000 \
        --panic-log 0x50000000 --panic-log-size 0x10000 >/dev/null || {
    echo "qemu-load: FAIL: a minimum-size --panic-log was refused" >&2
    exit 1
}
need_file "$out/panicmin.adt"
reg_out=$("$out/adt-check" --reg "$out/panicmin.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read panicmin pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x50000000 0x10000" ] || {
    echo "qemu-load: FAIL: panicmin pram/reg is '$reg_out', want 0x50000000 0x10000" >&2
    exit 1
}
got=$("$out/adt-check" --prop "$out/panicmin.adt" /device-tree/chosen embedded-panic-log-size) || {
    echo "qemu-load: FAIL: cannot read panicmin embedded-panic-log-size" >&2
    exit 1
}
[ "$got" = "0x10000" ] || {
    echo "qemu-load: FAIL: panicmin embedded-panic-log-size is '$got', want 0x10000" >&2
    exit 1
}
# The stdout summary, plural form and byte count: the default run
# above pins the singular form with a wildcard byte count, so an
# always-empty plural or an off-by-one size print passed.
cpus2_stdout=$("$out/virt-dt" --output "$out/cpus2.adt" --cpus 2) || {
    echo "qemu-load: FAIL: the --cpus 2 virt-dt run was refused" >&2
    exit 1
}
need_file "$out/cpus2.adt"
printf '%s\n' "$cpus2_stdout" | grep -Eq '^virt-dt: [0-9]+ bytes, 256 MiB ceiling, 2 cpus, GIC 8000000, timebase 62500000$' || {
    echo "qemu-load: FAIL: --cpus 2 stdout is '$cpus2_stdout', want the plural form" >&2
    exit 1
}
printed=$(printf '%s' "$cpus2_stdout" | sed -n 's/^virt-dt: \([0-9][0-9]*\) bytes.*/\1/p')
actual=$(wc -c < "$out/cpus2.adt" | tr -d ' ')
[ "$printed" = "$actual" ] || {
    echo "qemu-load: FAIL: virt-dt printed $printed bytes but wrote $actual" >&2
    exit 1
}
echo "qemu-load: pass: virt-dt stdout plural and byte count are exact"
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

# The nvram bound's acceptance side is the builder's refusal, not bad
# --nvram-size: exactly 0xffffffff parses under the u32 bound and is
# rejected by the builder at rc 1 (a >= mutant refuses it at rc 2).
rc=0
"$out/virt-dt" --output "$out/nvmax.adt" --nvram-size 0xffffffff 2>"$out/nvmax.log" || rc=$?
if [ "$rc" != 1 ] || [ "$(cat "$out/nvmax.log")" != "virt-dt: the tree was rejected" ]; then
    echo "qemu-load: FAIL: --nvram-size 0xffffffff gave rc=$rc (want 1, tree rejected)" >&2
    exit 1
fi
echo "qemu-load: pass: the maximum nvram size reaches the builder and fails rc 1"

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
# Every value-taking switch missing its value also prints usage: a
# dropped index+1 guard segfaults (parse_size on NULL) or, for --seed,
# silently builds with the default seed.
for opt in --memory --dram-size --cpus --nvram-size --seed --panic-log --panic-log-size; do
    expect_usage "miss${opt##--}" --output "$out/missingval.adt" "$opt"
done

# Round 5: an empty --output is not a usage refusal: the tree builds
# into ".tmp" in the cwd, the rename to "" fails rc1 by name, and no
# temp is left behind. Run inside $out so the temp stays contained.
case $out in
    /*) _vd=$out/virt-dt ;;
    *)  _vd=$PWD/$out/virt-dt ;;
esac
rc=0
(cd "$out" && "$_vd" --output "") >"$out/emptyout.out" 2>"$out/emptyout.err" || rc=$?
if [ "$rc" != 1 ] || [ -s "$out/emptyout.out" ] ||
    ! grep -qxF 'virt-dt: cannot rename .tmp to ' "$out/emptyout.err" ||
    [ -e "$out/.tmp" ]; then
    echo "qemu-load: FAIL: --output '' gave rc=$rc without the rename refusal (or left .tmp)" >&2
    cat "$out/emptyout.err" >&2
    exit 1
fi
echo "qemu-load: pass: an empty --output is refused at rename, no temp left"

# Round-7 pins: interior mask bits the boundary fixtures cannot see
# (memory mask bits 1/11/19, panic addr bits 1/9, panic size bits
# 2/10: a mask narrowed below any one bit still refuses the bit0
# and bit11 fixtures), a panic base past the DRAM top under the
# default dram, validation order (panic region before memory
# before seed; explicit --panic-log 0 before --panic-log-size 0),
# last-wins duplicates for the size options, and byte-exact
# success stdout including its single trailing newline.
MEM_MSG="virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps"
expect_virt_refusal membit1 "$MEM_MSG" --memory 0x10000002
expect_virt_refusal membit11 "$MEM_MSG" --memory 0x10000800
expect_virt_refusal membit19 "$MEM_MSG" --memory 0x10080000
expect_virt_refusal panicalignbit1 "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000002 --panic-log-size 0x100000
expect_virt_refusal panicalignbit9 "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000200 --panic-log-size 0x100000
expect_virt_refusal panicsizebit2 "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000 --panic-log-size 0x10004
expect_virt_refusal panicsizebit10 "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000 --panic-log-size 0x10400
expect_virt_refusal panictoppast "$PANIC_MSG" --panic-log 0x60001000 --panic-log-size 0x10000
expect_virt_refusal ordermemseed "$MEM_MSG" --memory 0x10000002 --seed abc
expect_virt_refusal orderpanicmem "$PANIC_MSG" --panic-log 0x50000002 --panic-log-size 0x100000 --memory 0x10000002
expect_virt_refusal orderpanicseed "$PANIC_MSG" --panic-log 0x50000002 --panic-log-size 0x100000 --seed abc
expect_virt_refusal paniczeros "virt-dt: --panic-log 0 is not a panic region" --panic-log 0 --panic-log-size 0
rm -f "$out/v7default.adt"
"$out/virt-dt" --output "$out/v7default.adt" >"$out/v7default.out" 2>"$out/v7default.err" || {
    echo "qemu-load: FAIL: the default virt-dt run was refused" >&2
    exit 1
}
printf 'virt-dt: 10516 bytes, 256 MiB ceiling, 1 cpu, GIC 8000000, timebase 62500000\n' >"$out/v7default.want"
cmp -s "$out/v7default.want" "$out/v7default.out" || {
    echo "qemu-load: FAIL: default stdout is not the exact summary line" >&2
    cat "$out/v7default.out" >&2
    exit 1
}
[ -s "$out/v7default.err" ] && {
    echo "qemu-load: FAIL: the default run printed a diagnostic" >&2
    exit 1
}
reg_out=$("$out/adt-check" --reg "$out/v7default.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read default pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x5ff00000 0x100000" ] || {
    echo "qemu-load: FAIL: default pram/reg is '$reg_out', want 0x5ff00000 0x100000" >&2
    exit 1
}
echo "qemu-load: pass: default stdout and pram read back exact"
rm -f "$out/v7dupmem.adt" "$out/v7dupdram.adt" "$out/v7duppanic.adt" "$out/v7dupsize.adt"
"$out/virt-dt" --output "$out/v7dupmem.adt" --memory 0x20000000 --memory 0x10000000 >/dev/null 2>&1 || {
    echo "qemu-load: FAIL: the duplicate --memory run was refused" >&2
    exit 1
}
got=$("$out/adt-check" --prop "$out/v7dupmem.adt" /device-tree/chosen darwinboot-memory-size) || {
    echo "qemu-load: FAIL: cannot read dupmem darwinboot-memory-size" >&2
    exit 1
}
[ "$got" = "0x10000000" ] || {
    echo "qemu-load: FAIL: duplicate --memory kept '$got', want the last 0x10000000" >&2
    exit 1
}
"$out/virt-dt" --output "$out/v7dupdram.adt" --dram-size 0x10000000 --dram-size 0x20000000 >/dev/null 2>&1 || {
    echo "qemu-load: FAIL: the duplicate --dram-size run was refused" >&2
    exit 1
}
reg_out=$("$out/adt-check" --reg "$out/v7dupdram.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read dupdram pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x5ff00000 0x100000" ] || {
    echo "qemu-load: FAIL: duplicate --dram-size pram/reg is '$reg_out', want 0x5ff00000 0x100000" >&2
    exit 1
}
"$out/virt-dt" --output "$out/v7duppanic.adt" --panic-log 0x50000000 --panic-log 0x51000000 --panic-log-size 0x100000 >/dev/null 2>&1 || {
    echo "qemu-load: FAIL: the duplicate --panic-log run was refused" >&2
    exit 1
}
reg_out=$("$out/adt-check" --reg "$out/v7duppanic.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read duppanic pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x51000000 0x100000" ] || {
    echo "qemu-load: FAIL: duplicate --panic-log pram/reg is '$reg_out', want 0x51000000 0x100000" >&2
    exit 1
}
"$out/virt-dt" --output "$out/v7dupsize.adt" --panic-log 0x50000000 --panic-log-size 0x200000 --panic-log-size 0x100000 >/dev/null 2>&1 || {
    echo "qemu-load: FAIL: the duplicate --panic-log-size run was refused" >&2
    exit 1
}
reg_out=$("$out/adt-check" --reg "$out/v7dupsize.adt" /device-tree/pram) || {
    echo "qemu-load: FAIL: cannot read dupsize pram/reg" >&2
    exit 1
}
[ "$reg_out" = "0x50000000 0x100000" ] || {
    echo "qemu-load: FAIL: duplicate --panic-log-size pram/reg is '$reg_out', want 0x50000000 0x100000" >&2
    exit 1
}
echo "qemu-load: pass: repeated size options take the last value"
rm -f "$out/v7cpus3.adt"
"$out/virt-dt" --output "$out/v7cpus3.adt" --cpus 2 --cpus 3 >"$out/v7cpus3.out" 2>"$out/v7cpus3.err" || {
    echo "qemu-load: FAIL: the duplicate --cpus run was refused" >&2
    exit 1
}
printf 'virt-dt: 11132 bytes, 256 MiB ceiling, 3 cpus, GIC 8000000, timebase 62500000\n' >"$out/v7cpus3.want"
cmp -s "$out/v7cpus3.want" "$out/v7cpus3.out" || {
    echo "qemu-load: FAIL: duplicate --cpus stdout is not the exact 3-cpu summary" >&2
    cat "$out/v7cpus3.out" >&2
    exit 1
}
python3 - "$out/v7cpus3.adt" <<'PY'
import re, sys
data = open(sys.argv[1], 'rb').read()
count = len(re.findall(rb'cpu[0-9]+\x00', data))
if count != 3 or data.count(b'running\0') != 1 or data.count(b'waiting\0') != 2:
    print(f'qemu-load: FAIL: the dup-cpus tree has {count} cpu nodes, want 3 (1 running / 2 waiting)', file=sys.stderr)
    sys.exit(1)
PY
echo "qemu-load: pass: a repeated --cpus takes the last value, stdout exact"
rc=0
"$out/virt-dt" >"$out/v7usage.out" 2>"$out/v7usage.err" || rc=$?
if [ "$rc" != 2 ] || [ -s "$out/v7usage.out" ]; then
    echo "qemu-load: FAIL: no-args virt-dt gave rc $rc or printed to stdout" >&2
    exit 1
fi
printf '%s\n' "$usage_line" >"$out/v7usage.want"
cmp -s "$out/v7usage.want" "$out/v7usage.err" || {
    echo "qemu-load: FAIL: no-args usage stderr is not byte-exact" >&2
    exit 1
}
echo "qemu-load: pass: no-args usage stderr is byte-exact"

# A flag-like --output value is a missing value, not a filename:
# "--output --memory" must refuse rc2 with the usage line and write
# nothing, instead of publishing a tree to a file named --memory.
rc=0
"$out/virt-dt" --output --memory >"$out/v7flagout.out" 2>"$out/v7flagout.err" || rc=$?
if [ "$rc" != 2 ] || [ -s "$out/v7flagout.out" ]; then
    echo "qemu-load: FAIL: --output --memory gave rc $rc or printed to stdout" >&2
    exit 1
fi
printf '%s\n' "$usage_line" >"$out/v7flagout.want"
cmp -s "$out/v7flagout.want" "$out/v7flagout.err" || {
    echo "qemu-load: FAIL: --output --memory stderr is not the usage line" >&2
    exit 1
}
[ ! -e "$out/--memory" ] && [ ! -e "./--memory" ] || {
    echo "qemu-load: FAIL: --output --memory wrote a file named --memory" >&2
    exit 1
}
echo "qemu-load: pass: --output --memory refuses rc2 and writes nothing"
rc=0
"$out/virt-dt" --output -- >"$out/v7flagout2.out" 2>"$out/v7flagout2.err" || rc=$?
if [ "$rc" != 2 ] || ! cmp -s "$out/v7flagout.want" "$out/v7flagout2.err"; then
    echo "qemu-load: FAIL: --output -- gave rc $rc without the usage line" >&2
    exit 1
fi
echo "qemu-load: pass: --output -- refuses rc2 with the usage line"

# An unwritable output path fails at fopen: perror names the path, rc 1.
rc=0
"$out/virt-dt" --output "$out/no-such-dir/x.adt" 2>"$out/fopen.log" || rc=$?
if [ "$rc" != 1 ] || [ "$(cat "$out/fopen.log")" != "$out/no-such-dir/x.adt: No such file or directory" ]; then
    echo "qemu-load: FAIL: an unwritable --output gave rc=$rc (want 1 with the perror line)" >&2
    cat "$out/fopen.log" >&2
    exit 1
fi
echo "qemu-load: pass: an unwritable --output is refused by name"

# A full device refuses publication: with temp+rename the temp beside
# /dev/full cannot be created, so the tmp open fails rc 1 by name (the
# perror line names the output) and nothing partial is published. The
# ! -w /dev guard keeps a root run, which could create the temp and
# rename over the device node, out of this case.
if [ -w /dev/full ] && [ ! -w /dev ]; then
    rc=0
    "$out/virt-dt" --output /dev/full --memory 0x10000000 --dram-size 0x20000000 \
            2>"$out/full.log" || rc=$?
    if [ "$rc" != 1 ]; then
        echo "qemu-load: FAIL: a write to /dev/full gave rc $rc, not 1" >&2
        exit 1
    fi
    [ "$(cat "$out/full.log")" = "/dev/full: Permission denied" ] || {
        echo "qemu-load: FAIL: a write to /dev/full was not refused by name" >&2
        cat "$out/full.log" >&2
        exit 1
    }
    echo "qemu-load: pass: a write to /dev/full is refused by name"
else
    # /dev/full is part of a working Linux /dev; unwritable (or a writable
    # /dev, where the temp case cannot run safely) means the environment
    # cannot prove the refusal, so fail by name rather than pass a
    # short-write mutant in silence.
    echo "qemu-load: FAIL: the /dev/full temp-publish case cannot run in this environment" >&2
    exit 1
fi

# Allocation and close faults: /dev/full fails fwrite while fclose
# succeeds, so a dropped closed clause passed there. Each fault must
# refuse rc 1 by name (the malloc perror, and cannot-write for fclose).
cat > "$out/fault.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
void *malloc(size_t n)
{
    const char *at = getenv("PA1Q_VIRT_FAIL_MALLOC");
    static void *(*real_malloc)(size_t);
    if (at != NULL && at[0] == '1') { errno = ENOMEM; return NULL; }
    if (real_malloc == NULL) real_malloc = dlsym(RTLD_NEXT, "malloc");
    return real_malloc(n);
}
int fclose(FILE *f)
{
    const char *at = getenv("PA1Q_VIRT_FAIL_FCLOSE");
    static int (*real_close)(FILE *);
    if (real_close == NULL) real_close = dlsym(RTLD_NEXT, "fclose");
    if (at != NULL && at[0] == '1') return EOF;
    return real_close(f);
}
EOF
"$cc" -shared -fPIC -o "$out/fault.so" "$out/fault.c" -ldl || {
    echo "qemu-load: FAIL: cannot build the fault-injection stub" >&2
    exit 1
}
rc=0
env PA1Q_VIRT_FAIL_MALLOC=1 LD_PRELOAD="$out/fault.so" "$out/virt-dt" \
        --output "$out/mallocfail.adt" 2>"$out/mallocfail.log" || rc=$?
if [ "$rc" != 1 ] || [ "$(cat "$out/mallocfail.log")" != "virt-dt: malloc: Cannot allocate memory" ]; then
    echo "qemu-load: FAIL: a failed buffer malloc gave rc=$rc (want 1, perror line)" >&2
    cat "$out/mallocfail.log" >&2
    exit 1
fi
echo "qemu-load: pass: a failed buffer malloc is refused by name"
printf 'GOOD-SENTINEL' > "$out/closefail.adt"
rc=0
env PA1Q_VIRT_FAIL_FCLOSE=1 LD_PRELOAD="$out/fault.so" "$out/virt-dt" \
        --output "$out/closefail.adt" 2>"$out/closefail.log" || rc=$?
if [ "$rc" != 1 ] || [ "$(cat "$out/closefail.log")" != "virt-dt: cannot write $out/closefail.adt" ]; then
    echo "qemu-load: FAIL: a failed fclose gave rc=$rc (want 1, cannot write)" >&2
    cat "$out/closefail.log" >&2
    exit 1
fi
echo "qemu-load: pass: a failed fclose after a full write is refused by name"
printf 'GOOD-SENTINEL' > "$out/closefail.want"
cmp -s "$out/closefail.want" "$out/closefail.adt" || {
    echo "qemu-load: FAIL: a failed fclose clobbered the prior good output" >&2
    exit 1
}
[ ! -e "$out/closefail.adt.tmp" ] || {
    echo "qemu-load: FAIL: a failed fclose left the temp tree behind" >&2
    exit 1
}
echo "qemu-load: pass: a failed fclose keeps the prior good output and leaves no temp"

# Round-8 pins: the panic-size default when only --panic-log is given
# (size 0 refuses; an assumed 1 MiB default would pass), dram one page
# under the default panic size (the "too small" refusal, not the
# panic-region one), interior mask bits 5/6 the round-7 bits miss
# (memory bit 5, panic addr bit 5, panic size bit 6), and the success
# path freeing the build buffer (ASan leak check).
expect_virt_refusal paniconly "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000
expect_virt_refusal dramjustunder "virt-dt: --dram-size is too small for the default panic region" --dram-size 0xfffff
expect_virt_refusal membit5 "$MEM_MSG" --memory 0x10000020
expect_virt_refusal panicalignbit5 "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000020 --panic-log-size 0x100000
expect_virt_refusal panicsizebit6 "$PANIC_MSG" --dram-size 0x20000000 --panic-log 0x50000000 --panic-log-size 0x100040
echo "qemu-load: pass: round-8 virt-dt refusal edges (default size, dram one page under, mask bits 5/6)"
"$cc" $flags -fsanitize=address -g -o "$out/virt-dt-asan" "$here/virt-dt.c" "$root/adt/adt.c" || {
    echo "qemu-load: FAIL: the ASan virt-dt build refused" >&2
    exit 1
}
rm -f "$out/asanfree.adt"
rc=0; "$out/virt-dt-asan" --output "$out/asanfree.adt" >"$out/asanfree.out" 2>"$out/asanfree.err" || rc=$?
if [ "$rc" != 0 ] || [ -s "$out/asanfree.err" ] || [ ! -s "$out/asanfree.adt" ]; then
    echo "qemu-load: FAIL: the ASan default run gave rc=$rc or a leak report" >&2
    sed -n '1,6p' "$out/asanfree.err" >&2
    exit 1
fi
echo "qemu-load: pass: virt-dt frees the build buffer on the success path (ASan)"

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

# load.c's own parser and entry guards, one fixture each. parse_size is
# shared by the window args, PA1Q_VIDEO and BOOT_MPIDR, so each spelling
# class (leading space/+/-, octal trap, trailing junk, empty, overflow)
# is refused by name at every consumer; deleting any subclause of the
# parser used to pass because only the unaligned-video case was pinned.
probe_dir=$out/loadprobe
_mpidr_set=
_video_set=
_width_set=
_height_set=
expect_load() { # NAME WANT_RC WANT_ERR BASE SIZE
    _name=$1; _want_rc=$2; _want_err=$3; _base=$4; _size=$5
    rm -rf "$probe_dir"
    mkdir -p "$probe_dir"
    if [ -n "$_mpidr_set" ]; then export BOOT_MPIDR="$_mpidr_val"; else unset BOOT_MPIDR; fi
    if [ -n "$_video_set" ]; then export PA1Q_VIDEO="$_video_val"; else unset PA1Q_VIDEO; fi
    if [ -n "$_width_set" ]; then export PA1Q_VIDEO_WIDTH="$_width_val"; else unset PA1Q_VIDEO_WIDTH; fi
    if [ -n "$_height_set" ]; then export PA1Q_VIDEO_HEIGHT="$_height_val"; else unset PA1Q_VIDEO_HEIGHT; fi
    _rc=0
    "$out/load" "$kernel" "$out/virt.adt" "$probe_dir" "$_base" "$_size" \
        >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
    unset PA1Q_VIDEO BOOT_MPIDR PA1Q_VIDEO_WIDTH PA1Q_VIDEO_HEIGHT
    _video_set=
    _mpidr_set=
    _width_set=
    _height_set=
    if [ "$_rc" != "$_want_rc" ]; then
        echo "qemu-load: FAIL: $_name gave rc=$_rc, want $_want_rc" >&2
        cat "$out/probe.err" >&2
        exit 1
    fi
    if [ -n "$_want_err" ] && ! grep -qxF -- "$_want_err" "$out/probe.err"; then
        echo "qemu-load: FAIL: $_name gave the wrong refusal (want: $_want_err)" >&2
        cat "$out/probe.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: $_name"
}
BADWIN="load: bad window base or size"
for bad_base in " 0x60000000" "-1" "+0x60000000" "010" "0x60000000junk" "" "18446744073709551616"; do
    expect_load "bad window base [$bad_base]" 2 "$BADWIN" "$bad_base" 0x4000000
done
expect_load "bad window size junk" 2 "$BADWIN" 0x60000000 "0x4000000junk"
expect_load "window size leading space" 2 "$BADWIN" 0x60000000 " 67108864"
expect_load "0X window base accepted" 0 "" 0X60000000 0x4000000
BADVID="load: bad PA1Q_VIDEO"
for bad_video in "0" "0x0" " 0x50000000" "-8" "+8" "010" "0x50000000junk"; do
    _video_set=1; _video_val=$bad_video
    expect_load "bad PA1Q_VIDEO [$bad_video]" 2 "$BADVID" 0x60000000 0x4000000
done
_video_set=1; _video_val=""
expect_load "empty PA1Q_VIDEO means unset" 0 "" 0x60000000 0x4000000
_video_set=1; _video_val="0xfffffffffffff000"
expect_load "top-of-memory PA1Q_VIDEO refused by setup" 1 "load: the video request is invalid" 0x60000000 0x4000000
BADMPIDR="load: bad BOOT_MPIDR"
for bad_mpidr in "junk" " 8" "+8" "010"; do
    _mpidr_set=1; _mpidr_val=$bad_mpidr
    expect_load "bad BOOT_MPIDR [$bad_mpidr]" 2 "$BADMPIDR" 0x60000000 0x4000000
done
_mpidr_set=1; _mpidr_val=""
expect_load "empty BOOT_MPIDR means unset" 0 "" 0x60000000 0x4000000
_mpidr_set=1; _mpidr_val="0x9999"
expect_load "an unnamed MPIDR falls back to cpu 0" 0 "" 0x60000000 0x4000000
grep -qxF "load: boot cpu 0 for MPIDR 0x9999" "$out/probe.out" || {
    echo "qemu-load: FAIL: the fallback MPIDR run did not name cpu 0 for 0x9999" >&2
    cat "$out/probe.out" >&2
    exit 1
}
# Round-4 loader pins: a tab-prefixed base refuses like a space one;
# BOOT_MPIDR=0 is a real cpu-0 selection, not the octal trap.
expect_load "bad window base [tab]" 2 "$BADWIN" "$(printf '\t0x60000000')" 0x4000000
for oct in 013 014 015 012; do
    expect_load "bad window base [ws$oct]" 2 "$BADWIN" "$(printf "\\$oct"'0x60000000')" 0x4000000
done
_mpidr_set=1; _mpidr_val="0"
expect_load "BOOT_MPIDR 0 selects cpu 0" 0 "" 0x60000000 0x4000000
grep -qxF "load: boot cpu 0 for MPIDR 0" "$out/probe.out" || {
    echo "qemu-load: FAIL: BOOT_MPIDR=0 did not name cpu 0 for MPIDR 0" >&2
    cat "$out/probe.out" >&2
    exit 1
}
# A default-geometry video base outside the window loads clean.
_video_set=1; _video_val="0x50000000"
expect_load "PA1Q_VIDEO outside the window accepted" 0 "" 0x60000000 0x4000000
# The stub touches only the bar (fb_bytes >> 4, entry.S) and host.S maps
# one 1 GiB block for it: a bar crossing the block boundary refuses in
# load.c, while a whole frame crossing it with the bar inside loads.
_video_set=1; _video_val="0x7ff67000"
expect_load "PA1Q_VIDEO bar crossing a 1 GiB block refused" 1 "load: the framebuffer bar crosses a 1 GiB block boundary" 0x60000000 0x4000000
_video_set=1; _video_val="0x7ff60000"
expect_load "PA1Q_VIDEO whole frame crossing the block, bar inside, accepted" 0 "" 0x60000000 0x4000000
# Zero-video-block seam: PA1Q_VIDEO_WIDTH/HEIGHT inside setup limits but
# outside BootProgress geometry (width > 8192, height < 294) make
# pa1q_video_boot_args zero the block; load refuses instead of booting
# headless. Bad spellings refuse rc2 at the shared parser; empty or
# unset keeps the panel defaults.
_video_set=1; _video_val="0x50000000"; _width_set=1; _width_val="8193"
expect_load "PA1Q_VIDEO_WIDTH beyond BootProgress limit refused" 1 "load: PA1Q_VIDEO geometry is outside the BootProgress limits" 0x60000000 0x4000000
_video_set=1; _video_val="0x50000000"; _height_set=1; _height_val="100"
expect_load "PA1Q_VIDEO_HEIGHT below BootProgress minimum refused" 1 "load: PA1Q_VIDEO geometry is outside the BootProgress limits" 0x60000000 0x4000000
_video_set=1; _video_val="0x50000000"; _width_set=1; _width_val="junk"
expect_load "bad PA1Q_VIDEO_WIDTH" 2 "load: bad PA1Q_VIDEO_WIDTH" 0x60000000 0x4000000
_video_set=1; _video_val="0x50000000"; _height_set=1; _height_val="010"
expect_load "bad PA1Q_VIDEO_HEIGHT" 2 "load: bad PA1Q_VIDEO_HEIGHT" 0x60000000 0x4000000
_video_set=1; _video_val="0x50000000"; _width_set=1; _width_val=""
expect_load "empty PA1Q_VIDEO_WIDTH means panel default" 0 "" 0x60000000 0x4000000
_video_set=1; _video_val="0x50000000"; _width_set=1; _width_val="1080"
expect_load "PA1Q_VIDEO_WIDTH at the panel width accepted" 0 "" 0x60000000 0x4000000
# WIDTH/HEIGHT parse unconditionally, like BOOT_MPIDR: a bad spelling
# with PA1Q_VIDEO unset (or set empty) refuses rc2 by name instead of
# being silently ignored on a headless load. Valid or empty values
# without PA1Q_VIDEO are parsed and still load (unused, not unchecked).
_width_set=1; _width_val="junk"
expect_load "bad PA1Q_VIDEO_WIDTH without PA1Q_VIDEO refused" 2 "load: bad PA1Q_VIDEO_WIDTH" 0x60000000 0x4000000
_height_set=1; _height_val="010"
expect_load "bad PA1Q_VIDEO_HEIGHT without PA1Q_VIDEO refused" 2 "load: bad PA1Q_VIDEO_HEIGHT" 0x60000000 0x4000000
_video_set=1; _video_val=""; _width_set=1; _width_val="-1080"
expect_load "bad PA1Q_VIDEO_WIDTH with empty PA1Q_VIDEO refused" 2 "load: bad PA1Q_VIDEO_WIDTH" 0x60000000 0x4000000
_width_set=1; _width_val="1080"; _height_set=1; _height_val=""
expect_load "valid/empty WIDTH/HEIGHT without PA1Q_VIDEO accepted" 0 "" 0x60000000 0x4000000

# Ordering failures: a rejected layout writes nothing, a bad Mach-O is
# refused by the layout check, and an unwritable output directory fails
# at the window write by name.
expect_load "a too-small window is rejected by the layout" 1 "load: the layout rejects the inputs (-7)" 0x60000000 0x1000
[ ! -e "$probe_dir/window.bin" ] && [ ! -e "$probe_dir/layout.env" ] || {
    echo "qemu-load: FAIL: a layout-rejected load left outputs behind" >&2
    exit 1
}
_rc=0
"$out/load" "$out/virt.adt" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: the layout rejects the inputs (-2)" "$out/probe.err"; then
    echo "qemu-load: FAIL: a non-Mach-O kernel gave rc=$_rc (want 1, layout refusal)" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a non-Mach-O kernel is refused by the layout check"
_rc=0
"$out/load" "$kernel" "$out/virt.adt" "$probe_dir/no-such" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "$probe_dir/no-such/window.bin: No such file or directory" "$out/probe.err"; then
    echo "qemu-load: FAIL: an unwritable output directory gave rc=$_rc without the perror line" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: an unwritable output directory fails at the window write"
_rc=0
"$out/load" "$probe_dir/nope" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "$probe_dir/nope: No such file or directory" "$out/probe.err"; then
    echo "qemu-load: FAIL: a missing kernel gave rc=$_rc without the perror line" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a missing kernel fails by name"
# Exactly that one line: a combined NULL guard weakened to && falls
# through and adds boot-cpu/layout chatter after the perror.
if [ "$(wc -l <"$out/probe.err" | tr -d ' ')" != 1 ]; then
    echo "qemu-load: FAIL: a missing kernel left more than the single perror line" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a missing kernel leaves exactly the perror line"
# argc is refused with the usage line, never a dereference of argv[5].
for argc_probe in "" "a b c d" "a b c d e f g"; do
    _rc=0
    # shellcheck disable=SC2086
    "$out/load" $argc_probe >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
    if [ "$_rc" != 2 ] || ! grep -qxF "usage: $out/load KERNEL ADT OUTDIR WINDOW_BASE WINDOW_SIZE [CMDLINE]" "$out/probe.err"; then
        echo "qemu-load: FAIL: load with args [$argc_probe] gave rc=$_rc (want 2, usage)" >&2
        cat "$out/probe.err" >&2
        exit 1
    fi
done
echo "qemu-load: pass: load argc is refused with the usage line"

set -a
. "$out/layout.env"
set +a

# layout.env arithmetic, exact: the vector must end one page past the
# symbol, both image ends must span the same byte count, and the two
# fields no consumer reads must stay deleted.
case "${VECTOR_SYMBOL:-0}" in
    0|0x0)
        echo "qemu-load: FAIL: layout.env has no _ExceptionVectorsBase" >&2
        exit 1
        ;;
esac
[ $((VECTOR_END - VECTOR_SYMBOL)) -eq 4096 ] || {
    echo "qemu-load: FAIL: VECTOR_END-VECTOR_SYMBOL is $((VECTOR_END - VECTOR_SYMBOL)), want 4096" >&2
    exit 1
}
[ $((PHYS_END - PHYS_BASE)) -gt 0 ] && [ $((PHYS_END - PHYS_BASE)) -eq $((LINK_END - LINK_BASE)) ] || {
    echo "qemu-load: FAIL: PHYS_END/LINK_END spans disagree" >&2
    exit 1
}
if grep -q '^TREE_PA=' "$out/layout.env" || grep -q '^DEVICE_TREE=' "$out/layout.env"; then
    echo "qemu-load: FAIL: layout.env carries the deleted dead fields TREE_PA/DEVICE_TREE" >&2
    exit 1
fi
echo "qemu-load: pass: layout.env vector/image arithmetic is exact, dead fields gone"

# Round-4 happy-run values, exact: every layout.env field, the full
# window size on disk, both summary lines, the default cmdline in
# the boot_args, and an all-zero video block with no framebuffer.
for _want in \
    "WINDOW_BASE=0x60000000" "WINDOW_SIZE=0x4000000" "USED=0x1360000" \
    "NEED=0x1400000" "PHYS_BASE=0x60004000" "ARGS_PA=0x6135c000" \
    "ENTRY_PA=0x6044d488" "LINK_BASE=0xfffffff007004000" \
    "PHYS_END=0x6135c000" "LINK_END=0xfffffff00835c000" \
    "VECTOR_SYMBOL=0xfffffff007449000" "VECTOR_END=0xfffffff00744a000"
do
    grep -qxF -- "$_want" "$out/layout.env" || {
        echo "qemu-load: FAIL: layout.env lacks the exact line $_want" >&2
        cat "$out/layout.env" >&2
        exit 1
    }
done
echo "qemu-load: pass: layout.env happy-run values are exact"
[ "$(wc -c <"$out/window.bin" | tr -d ' ')" = 67108864 ] || {
    echo "qemu-load: FAIL: window.bin is not the full 0x4000000 window" >&2
    exit 1
}
echo "qemu-load: pass: window.bin carries the full window size"
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
unset PA1Q_VIDEO BOOT_MPIDR PA1Q_VIDEO_WIDTH PA1Q_VIDEO_HEIGHT
"$out/load" "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || {
    echo "qemu-load: FAIL: the summary probe run was refused" >&2
    cat "$out/probe.err" >&2
    exit 1
}
grep -qxF "load: window 60000000+4000000, kernel phys 60004000, args 6135c000, tree 6135d000, used 1360000, need 1400000" "$out/probe.out" || {
    echo "qemu-load: FAIL: the load summary window line is wrong" >&2
    cat "$out/probe.out" >&2
    exit 1
}
grep -qxF "load: entry 6044d488, device tree fffffff00835d000" "$out/probe.out" || {
    echo "qemu-load: FAIL: the load summary entry line is wrong" >&2
    cat "$out/probe.out" >&2
    exit 1
}
echo "qemu-load: pass: load summary lines are exact"
grep -a -qF -- "-v serial=0 debug=0x14e" "$probe_dir/window.bin" || {
    echo "qemu-load: FAIL: the default cmdline is not in the boot_args" >&2
    exit 1
}
echo "qemu-load: pass: the default cmdline reaches the boot_args"
# od output goes to a file with its rc checked before counting: in an
# od|awk pipeline a failed od prints nothing, awk counts 0, and an
# all-zero check passes on a read that never happened.
od -An -v -tu8 -j $((0x135c028)) -N 48 "$probe_dir/window.bin" >"$out/od.txt" || {
    echo "qemu-load: FAIL: od cannot read the boot_args video block" >&2
    exit 1
}
[ "$(awk '{for (i=1;i<=NF;i++) if ($i != 0) c++} END {print c+0}' "$out/od.txt")" = 0 ] || {
    echo "qemu-load: FAIL: the no-framebuffer video block is not all zero" >&2
    exit 1
}
echo "qemu-load: pass: the no-framebuffer video block is all zero"
# A 7-argument load embeds the caller's cmdline, not the default.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
"$out/load" "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    "MYCMDLINE42" >/dev/null 2>&1 || {
    echo "qemu-load: FAIL: a 7-argument load was refused" >&2
    exit 1
}
grep -a -qF "MYCMDLINE42" "$probe_dir/window.bin" || {
    echo "qemu-load: FAIL: a 7-argument load ignored the caller cmdline" >&2
    exit 1
}
echo "qemu-load: pass: a 7-argument load embeds the caller cmdline"
# With a framebuffer the boot_args video block carries its base.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
PA1Q_VIDEO=0x50000000 "$out/load" "$kernel" "$out/virt.adt" "$probe_dir" \
    0x60000000 0x4000000 >/dev/null 2>&1 || {
    echo "qemu-load: FAIL: a PA1Q_VIDEO load was refused" >&2
    exit 1
}
[ "$(od -An -v -tu8 -j $((0x135c028)) -N 8 "$probe_dir/window.bin" | tr -d ' ')" = 1342177280 ] || {
    echo "qemu-load: FAIL: the boot_args video base is not the framebuffer" >&2
    exit 1
}
echo "qemu-load: pass: the boot_args video base carries the framebuffer"
# An output path filling the 4096 buffer exactly refuses by name.
# (The .tmp publish path is 4 chars longer than the final one, so
# the boundary sits 4 chars lower than the window.bin path alone.)
longdir=$(printf 'a%.0s' $(seq 1 4081))
_rc=0
"$out/load" "$kernel" "$out/virt.adt" "$longdir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 2 ] || ! grep -qxF "load: output path too long" "$out/probe.err"; then
    echo "qemu-load: FAIL: a buffer-filling output path gave rc=$_rc, not the too-long refusal" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a buffer-filling output path is refused by name"
# One char shorter fits the 4096 buffer: the refusal is the fopen
# perror (rc1), not the too-long rc2.
longdir=$(printf 'a%.0s' $(seq 1 4080))
_rc=0
"$out/load" "$kernel" "$out/virt.adt" "$longdir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || grep -qxF "load: output path too long" "$out/probe.err"; then
    echo "qemu-load: FAIL: a 4095-char output path gave rc=$_rc, want the fopen rc1" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a one-char-shorter output path takes the fopen refusal"
# need == window and used+BLOCK == window both fit (inclusive):
# grow __LINKEDIT by 0xa0000 in a copied kernel so NEED lands
# exactly on a 0x1600000 window.
cp "$kernel" "$probe_dir/biglinkedit.macho"
python3 - "$probe_dir/biglinkedit.macho" <<'PY'
import struct, sys
path = sys.argv[1]
data = bytearray(open(path, 'rb').read())
ncmds = struct.unpack_from('<I', data, 16)[0]
off = 32
done = False
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from('<2I', data, off)
    if cmd == 0x19 and data[off+8:off+24].rstrip(b'\0') == b'__LINKEDIT':
        vm = struct.unpack_from('<Q', data, off + 32)[0]
        assert vm == 0x694000, hex(vm)
        struct.pack_into('<Q', data, off + 32, 0x734000)
        done = True
    off += cmdsize
assert done, 'no __LINKEDIT segment'
open(path, 'wb').write(bytes(data))
PY
rm -rf "$probe_dir/bigout"
mkdir -p "$probe_dir/bigout"
"$out/load" "$probe_dir/biglinkedit.macho" "$out/virt.adt" "$probe_dir/bigout" \
    0x60000000 0x1600000 >/dev/null 2>"$out/probe.err" || {
    echo "qemu-load: FAIL: need==window was refused" >&2
    cat "$out/probe.err" >&2
    exit 1
}
grep -qxF "USED=0x1400000" "$probe_dir/bigout/layout.env" &&
grep -qxF "NEED=0x1600000" "$probe_dir/bigout/layout.env" || {
    echo "qemu-load: FAIL: the grown kernel USED/NEED are wrong" >&2
    cat "$probe_dir/bigout/layout.env" >&2
    exit 1
}
echo "qemu-load: pass: need and used+BLOCK exactly filling the window are accepted"

# Round-5/6 loader pins. find_symbol's bounds and walk order, read_file's
# allocation and short-read failures, parse_size's errno reset, the
# layout.env line order, and both output-write failures: a clause deleted
# from any of these used to pass the happy run above.
symdir=$out/symvars
rm -rf "$symdir"
mkdir -p "$symdir"
python3 - "$kernel" "$symdir" <<'PYEOF'
import struct, sys, os
src, outdir = sys.argv[1], sys.argv[2]
base = bytearray(open(src, 'rb').read())
size = len(base)
ncmds, sizeofcmds = struct.unpack_from('<2I', base, 16)
name = b'_ExceptionVectorsBase'
symtab_at = None
off = 32
for _ in range(ncmds):
    cmd, ln = struct.unpack_from('<2I', base, off)
    if cmd == 0x2:
        assert symtab_at is None, 'two LC_SYMTAB commands'
        symtab_at = off
    off += ln
assert symtab_at is not None, 'no LC_SYMTAB'
symoff, nsyms, stroff, strsize = struct.unpack_from('<4I', base, symtab_at + 8)
entry_at = entry_strx = entry_val = None
for s in range(nsyms):
    e = symoff + s * 16
    strx = struct.unpack_from('<I', base, e)[0]
    if (strx < strsize and
            base[stroff + strx:stroff + strx + len(name)] == name and
            base[stroff + strx + len(name)] == 0):
        assert entry_at is None, 'duplicate vector symbol'
        entry_at, entry_strx = e, strx
        entry_val = struct.unpack_from('<Q', base, e + 8)[0]
assert entry_at is not None, 'no vector symbol'
cmds_end = 32 + sizeofcmds
def save(tag, data):
    open(os.path.join(outdir, tag + '.macho'), 'wb').write(bytes(data))
d = bytearray(base); struct.pack_into('<I', d, symtab_at + 8, 0x7fff0000); save('symoff', d)
d = bytearray(base); struct.pack_into('<I', d, symtab_at + 16, 0x7fff0000); save('stroff', d)
d = bytearray(base); d[stroff + entry_strx + len(name)] = ord('X'); save('byte21', d)
d = bytearray(base); d[stroff + entry_strx + len(name) - 1] = ord('X'); save('byte20', d)
d = bytearray(base); struct.pack_into('<I', d, symtab_at, 0); save('idzero', d)
d = bytearray(base); struct.pack_into('<I', d, symtab_at, 0)
struct.pack_into('<2I', d, cmds_end, 0x2, 24)
struct.pack_into('<4I', d, cmds_end + 8, symoff, nsyms, stroff, strsize); save('dup5808', d)
d = bytearray(base)
d[40:40 + sizeofcmds] = bytes(base[32:32 + sizeofcmds])
struct.pack_into('<2I', d, 32, 0x26, 8)
struct.pack_into('<I', d, 16, ncmds + 1)
struct.pack_into('<I', d, 20, sizeofcmds + 8); save('shift8', d)
d = bytearray(base)
new_strx = strsize - (len(name) + 1)
struct.pack_into('<I', d, entry_at, new_strx)
d[stroff + new_strx:stroff + new_strx + len(name) + 1] = name + b'\0'; save('streateof', d)
d = bytearray(base)
struct.pack_into('<I', d, symtab_at + 8, size - 16)
struct.pack_into('<I', d, symtab_at + 12, 1)
struct.pack_into('<I', d, size - 16, entry_strx)
struct.pack_into('<Q', d, size - 16 + 8, entry_val); save('nsyms1', d)
d = bytearray(base)
next_at = symtab_at + 24
plant = cmds_end + 24; plantstr = plant + 16
d[stroff + entry_strx] = ord('X')
struct.pack_into('<I', d, plant, 0)
struct.pack_into('<Q', d, plant + 8, entry_val)
struct.pack_into('<I', d, next_at, 0x2); d[plantstr:plantstr + len(name) + 1] = name + b'\0'
struct.pack_into('<4I', d, next_at + 8, plant, 1, plantstr, len(name) + 1); save('fake5352', d)
d = bytearray(base); struct.pack_into('<Q', d, entry_at + 8, 0xffffffffffffefff); save('valeff', d)
d = bytearray(base); struct.pack_into('<Q', d, entry_at + 8, 0xffffffffffffe000); save('vale00', d)
d = bytearray(base)
off = 32
for _ in range(ncmds):
    cmd, ln = struct.unpack_from('<2I', d, off)
    if cmd == 0x19 and bytes(d[off + 8:off + 24]).rstrip(b'\0') == b'__LINKEDIT':
        assert struct.unpack_from('<Q', d, off + 32)[0] == 0x694000
        struct.pack_into('<Q', d, off + 32, 0x733000)
    off += ln
save('linkedit733', d)
PYEOF
VAL="VECTOR_SYMBOL=0xfffffff007449000"
VALEND="VECTOR_END=0xfffffff00744a000"
expect_vector() { # NAME FILE WANT_SYMBOL WANT_END
    rm -rf "$probe_dir"
    mkdir -p "$probe_dir"
    _rc=0
    "$out/load" "$2" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
        >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
    if [ "$_rc" != 0 ]; then
        echo "qemu-load: FAIL: $1 gave rc=$_rc" >&2
        cat "$out/probe.err" >&2
        exit 1
    fi
    grep -qxF -- "$3" "$probe_dir/layout.env" && grep -qxF -- "$4" "$probe_dir/layout.env" || {
        echo "qemu-load: FAIL: $1 vector lines wrong (want $3 / $4)" >&2
        cat "$probe_dir/layout.env" >&2
        exit 1
    }
    echo "qemu-load: pass: $1"
}
expect_vector "a wild symoff refuses the symbol search" "$symdir/symoff.macho" "VECTOR_SYMBOL=0x0" "VECTOR_END=0x0"
expect_vector "a wild stroff refuses the symbol search" "$symdir/stroff.macho" "VECTOR_SYMBOL=0x0" "VECTOR_END=0x0"
expect_vector "a string with no NUL after the name does not match" "$symdir/byte21.macho" "VECTOR_SYMBOL=0x0" "VECTOR_END=0x0"
expect_vector "the last name byte must match" "$symdir/byte20.macho" "VECTOR_SYMBOL=0x0" "VECTOR_END=0x0"
expect_vector "a zeroed LC_SYMTAB id leaves no vector" "$symdir/idzero.macho" "VECTOR_SYMBOL=0x0" "VECTOR_END=0x0"
expect_vector "commands past the count are not walked" "$symdir/dup5808.macho" "VECTOR_SYMBOL=0x0" "VECTOR_END=0x0"
expect_vector "the first LC_SYMTAB miss ends the search" "$symdir/fake5352.macho" "VECTOR_SYMBOL=0x0" "VECTOR_END=0x0"
expect_vector "commands shifted by a pad still find the vector" "$symdir/shift8.macho" "$VAL" "$VALEND"
expect_vector "a name ending flush at the string table end matches" "$symdir/streateof.macho" "$VAL" "$VALEND"
expect_vector "a one-symbol table at the file end matches" "$symdir/nsyms1.macho" "$VAL" "$VALEND"
expect_vector "a vector at the top-of-memory boundary fits its page" "$symdir/valeff.macho" "VECTOR_SYMBOL=0xffffffffffffefff" "VECTOR_END=0xffffffffffffffff"
expect_vector "a vector one page lower ends one page lower" "$symdir/vale00.macho" "VECTOR_SYMBOL=0xffffffffffffe000" "VECTOR_END=0xfffffffffffff000"
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
"$out/load" "$symdir/linkedit733.macho" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >/dev/null 2>"$out/probe.err" || {
    echo "qemu-load: FAIL: the 0x733000 LINKEDIT kernel was refused" >&2
    cat "$out/probe.err" >&2
    exit 1
}
grep -qxF "USED=0x1400000" "$probe_dir/layout.env" &&
grep -qxF "NEED=0x1600000" "$probe_dir/layout.env" || {
    echo "qemu-load: FAIL: the 0x733000 LINKEDIT USED/NEED are wrong" >&2
    cat "$probe_dir/layout.env" >&2
    exit 1
}
echo "qemu-load: pass: a 0x733000 LINKEDIT aligns up to the same USED"
# layout.env line order: USED is line 3, NEED line 4, not just present.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
"$out/load" "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >/dev/null 2>&1 || {
    echo "qemu-load: FAIL: the line-order probe run was refused" >&2
    exit 1
}
[ "$(sed -n '3p' "$probe_dir/layout.env")" = "USED=0x1360000" ] &&
[ "$(sed -n '4p' "$probe_dir/layout.env")" = "NEED=0x1400000" ] || {
    echo "qemu-load: FAIL: layout.env lines 3/4 are not USED/NEED" >&2
    cat "$probe_dir/layout.env" >&2
    exit 1
}
echo "qemu-load: pass: layout.env USED and NEED are lines 3 and 4"
# Decimal spellings of the window args land on the same bases.
expect_load "decimal window base and size accepted" 0 "" 1610612736 67108864
grep -qxF "WINDOW_BASE=0x60000000" "$probe_dir/layout.env" &&
grep -qxF "WINDOW_SIZE=0x4000000" "$probe_dir/layout.env" || {
    echo "qemu-load: FAIL: decimal window args gave wrong layout.env bases" >&2
    exit 1
}
echo "qemu-load: pass: decimal window args give the hex layout bases"
# No BOOT_MPIDR on a two-cpu tree still names cpu 0 for MPIDR 0.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
env -u BOOT_MPIDR "$out/load" "$kernel" "$out/cpus2.adt" "$probe_dir" \
    0x60000000 0x4000000 >"$out/probe.out" 2>"$out/probe.err" || {
    echo "qemu-load: FAIL: the unset-MPIDR cpus2 run was refused" >&2
    cat "$out/probe.err" >&2
    exit 1
}
grep -qxF "load: boot cpu 0 for MPIDR 0" "$out/probe.out" || {
    echo "qemu-load: FAIL: the unset-MPIDR run did not name cpu 0 for MPIDR 0" >&2
    cat "$out/probe.out" >&2
    exit 1
}
echo "qemu-load: pass: an unset BOOT_MPIDR names cpu 0 on a two-cpu tree"
# Round-10: BOOT_MPIDR=1 on the same tree selects cpu 1, by MPIDR.
rm -rf "$probe_dir"; mkdir -p "$probe_dir"
BOOT_MPIDR=1 "$out/load" "$kernel" "$out/cpus2.adt" "$probe_dir" \
    0x60000000 0x4000000 >"$out/probe.out" 2>"$out/probe.err" || {
    echo "qemu-load: FAIL: the BOOT_MPIDR=1 cpus2 run was refused" >&2; cat "$out/probe.err" >&2; exit 1; }
grep -qxF "load: boot cpu 1 for MPIDR 0x1" "$out/probe.out" || {
    echo "qemu-load: FAIL: BOOT_MPIDR=1 did not name cpu 1" >&2; cat "$out/probe.out" >&2; exit 1; }
echo "qemu-load: pass: BOOT_MPIDR=1 names cpu 1 on a two-cpu tree"
_video_set=1; _video_val="0x50000800"
expect_load "PA1Q_VIDEO with 0x800 low bits refused" 2 "$BADVID" 0x60000000 0x4000000
_video_set=1; _video_val="0x50000001"
expect_load "PA1Q_VIDEO with bit0 set refused" 2 "$BADVID" 0x60000000 0x4000000
_video_set=1; _video_val="0x5f65c000"
expect_load "PA1Q_VIDEO ending just below the window accepted" 0 "" 0x60000000 0x4000000
# Empty inputs refuse by name; an empty ADT prints no boot-cpu line.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
: >"$probe_dir/empty"
_rc=0
"$out/load" "$probe_dir/empty" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: the layout rejects the inputs (-1)" "$out/probe.err"; then
    echo "qemu-load: FAIL: an empty kernel gave rc=$_rc (want 1, layout refusal -1)" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: an empty kernel is refused by the layout check"
_rc=0
"$out/load" "$kernel" "$probe_dir/empty" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: the tree names no cpu" "$out/probe.err" || [ -s "$out/probe.out" ]; then
    echo "qemu-load: FAIL: an empty ADT gave rc=$_rc or boot-cpu chatter" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: an empty ADT is refused with no boot-cpu line"
# Allocation and short-read failures in read_file, by name.
cat >"$out/loadfault.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
void *malloc(size_t n)
{
    const char *at = getenv("PA1Q_LOAD_FAIL_MALLOC");
    static void *(*real_malloc)(size_t);
    if (at != NULL && at[0] == '1' && n > (1u << 20)) { errno = ENOMEM; return NULL; }
    if (real_malloc == NULL) real_malloc = dlsym(RTLD_NEXT, "malloc");
    return real_malloc(n);
}
void *calloc(size_t nmemb, size_t size)
{
    const char *at = getenv("PA1Q_LOAD_FAIL_CALLOC");
    static void *(*real_calloc)(size_t, size_t);
    if (at != NULL && at[0] == '1' && nmemb * size > (1u << 20)) { errno = ENOMEM; return NULL; }
    if (real_calloc == NULL) real_calloc = dlsym(RTLD_NEXT, "calloc");
    return real_calloc(nmemb, size);
}
size_t fread(void *ptr, size_t size, size_t nmemb, FILE *stream)
{
    const char *at = getenv("PA1Q_LOAD_FAIL_FREAD");
    const char *grow = getenv("PA1Q_LOAD_GROW");
    static size_t (*real_fread)(void *, size_t, size_t, FILE *);
    if (at != NULL && at[0] == '1' && nmemb > (1u << 20)) { errno = EIO; return 0; }
    if (grow != NULL && grow[0] == '1' && nmemb > (1u << 20)) {
        /* Append one byte to the file being read, mid-read: the read
           itself still returns the old length, so only a post-read
           size re-check can refuse the torn input. */
        char linkpath[64], target[4096];
        ssize_t n;
        snprintf(linkpath, sizeof(linkpath), "/proc/self/fd/%d", fileno(stream));
        n = readlink(linkpath, target, sizeof(target) - 1);
        if (n > 0) {
            int fd;
            target[n] = '\0';
            fd = open(target, O_WRONLY | O_APPEND);
            if (fd >= 0) { (void)!write(fd, "X", 1); close(fd); }
        }
        unsetenv("PA1Q_LOAD_GROW");
    }
    if (real_fread == NULL) real_fread = dlsym(RTLD_NEXT, "fread");
    return real_fread(ptr, size, nmemb, stream);
}
__attribute__((constructor)) static void set_errno_erange(void)
{
    const char *at = getenv("PA1Q_LOAD_ERRNO_ERANGE");
    if (at != NULL && at[0] == '1') errno = ERANGE;
}
EOF
"$cc" -shared -fPIC -o "$out/loadfault.so" "$out/loadfault.c" -ldl || {
    echo "qemu-load: FAIL: cannot build the loader fault preload" >&2
    exit 1
}
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
_rc=0
env PA1Q_LOAD_FAIL_MALLOC=1 LD_PRELOAD="$out/loadfault.so" "$out/load" \
    "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || [ "$(cat "$out/probe.err")" != "malloc: Cannot allocate memory" ]; then
    echo "qemu-load: FAIL: a failed kernel malloc gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a failed kernel malloc is refused by name"
_rc=0
env PA1Q_LOAD_FAIL_CALLOC=1 LD_PRELOAD="$out/loadfault.so" "$out/load" \
    "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || [ "$(cat "$out/probe.err")" != "calloc: Cannot allocate memory" ]; then
    echo "qemu-load: FAIL: a failed window calloc gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a failed window calloc is refused by name"
_rc=0
env PA1Q_LOAD_FAIL_FREAD=1 LD_PRELOAD="$out/loadfault.so" "$out/load" \
    "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "$kernel: Input/output error" "$out/probe.err"; then
    echo "qemu-load: FAIL: a short kernel read gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a short kernel read is refused by name"
# Non-regular inputs refuse by name before any blocking read: a FIFO
# kernel used to block in fopen forever, a directory kernel reported a
# bogus malloc ENOMEM, and /dev/null slipped through as a 0-byte file.
# timeout turns a regression back into a hang back into a failure.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
mkfifo "$probe_dir/fifo"
_rc=0
timeout 5 "$out/load" "$probe_dir/fifo" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
rm -f "$probe_dir/fifo"
if [ "$_rc" != 1 ] || ! grep -qxF "load: $probe_dir/fifo is not a regular file" "$out/probe.err"; then
    echo "qemu-load: FAIL: a FIFO kernel gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a FIFO kernel is refused by name without blocking"
_rc=0
timeout 5 "$out/load" "$probe_dir" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: $probe_dir is not a regular file" "$out/probe.err"; then
    echo "qemu-load: FAIL: a directory kernel gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a directory kernel is refused by name instead of a bogus malloc error"
_rc=0
timeout 5 "$out/load" /dev/null "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: /dev/null is not a regular file" "$out/probe.err"; then
    echo "qemu-load: FAIL: a /dev/null kernel gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a /dev/null kernel is refused by name"
# A kernel that grows mid-read: the preload appends a byte during the
# kernel fread; the read returns the old length in full, so only the
# post-read size re-check refuses it. The copy keeps the shared kernel
# fixture intact for later pins.
cp "$kernel" "$probe_dir/growk.macho"
_rc=0
env PA1Q_LOAD_GROW=1 LD_PRELOAD="$out/loadfault.so" "$out/load" \
    "$probe_dir/growk.macho" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: $probe_dir/growk.macho changed size while reading" "$out/probe.err"; then
    echo "qemu-load: FAIL: a kernel growing mid-read gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a kernel growing mid-read is refused by name"
# An output naming an input refuses rc 2 by name and destroys nothing:
# a kernel copy at OUTDIR/window.bin, and an ADT copy at
# OUTDIR/layout.env, both used to publish rc 0 over the input file.
cp "$kernel" "$probe_dir/window.bin"
_rc=0
"$out/load" "$probe_dir/window.bin" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 2 ] || ! grep -qxF "load: output $probe_dir/window.bin would overwrite kernel input $probe_dir/window.bin" "$out/probe.err" ||
    ! cmp -s "$probe_dir/window.bin" "$kernel"; then
    echo "qemu-load: FAIL: a kernel at the window.bin output gave rc=$_rc or was overwritten" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a kernel naming the window.bin output is refused and preserved"
cp "$out/virt.adt" "$probe_dir/layout.env"
_rc=0
"$out/load" "$kernel" "$probe_dir/layout.env" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 2 ] || ! grep -qxF "load: output $probe_dir/layout.env would overwrite ADT input $probe_dir/layout.env" "$out/probe.err" ||
    ! cmp -s "$probe_dir/layout.env" "$out/virt.adt"; then
    echo "qemu-load: FAIL: an ADT at the layout.env output gave rc=$_rc or was overwritten" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: an ADT naming the layout.env output is refused and preserved"
_rc=0
env PA1Q_LOAD_ERRNO_ERANGE=1 LD_PRELOAD="$out/loadfault.so" "$out/load" \
    "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 0 ] || ! grep -qxF "load: boot cpu 0 for MPIDR 0" "$out/probe.out"; then
    echo "qemu-load: FAIL: a preset ERANGE errno broke a clean parse (rc=$_rc)" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a preset ERANGE errno does not poison the window parse"
# A 1024-char cmdline fails the layout and writes nothing.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
longcmd=$(printf 'A%.0s' $(seq 1 1024))
_rc=0
"$out/load" "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 "$longcmd" \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: the layout failed (-1)" "$out/probe.err"; then
    echo "qemu-load: FAIL: a 1024-char cmdline gave rc=$_rc (want 1, layout failure -1)" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
[ ! -e "$probe_dir/window.bin" ] && [ ! -e "$probe_dir/layout.env" ] || {
    echo "qemu-load: FAIL: a layout-failed load left outputs behind" >&2
    exit 1
}
echo "qemu-load: pass: a 1024-char cmdline fails the layout writing nothing"
# Both output writes publish via temp+rename and refuse by name: a
# write onto /dev/full (via the .tmp symlink) fails by name, removes
# the temp, and leaves a prior good output untouched; layout.env as
# a directory fails at the rename by name.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
printf 'prior-good-window' >"$probe_dir/window.bin"
ln -s /dev/full "$probe_dir/window.bin.tmp"
_rc=0
"$out/load" "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: cannot write $probe_dir/window.bin" "$out/probe.err"; then
    echo "qemu-load: FAIL: window.bin onto /dev/full gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
[ "$(cat "$probe_dir/window.bin")" = "prior-good-window" ] &&
    [ ! -e "$probe_dir/window.bin.tmp" ] || {
    echo "qemu-load: FAIL: a failed window write clobbered the prior window.bin" >&2
    exit 1
}
echo "qemu-load: pass: window.bin onto /dev/full is refused by name, prior output kept"
rm -rf "$probe_dir"
mkdir -p "$probe_dir/layout.env"
_rc=0
"$out/load" "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: cannot rename $probe_dir/layout.env.tmp to $probe_dir/layout.env" "$out/probe.err"; then
    echo "qemu-load: FAIL: layout.env as a directory gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
[ -d "$probe_dir/layout.env" ] && [ ! -e "$probe_dir/layout.env.tmp" ] || {
    echo "qemu-load: FAIL: a failed layout rename left a temp behind" >&2
    exit 1
}
echo "qemu-load: pass: layout.env as a directory fails by name"
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
printf 'prior-good-layout' >"$probe_dir/layout.env"
ln -s /dev/full "$probe_dir/layout.env.tmp"
_rc=0
"$out/load" "$kernel" "$out/virt.adt" "$probe_dir" 0x60000000 0x4000000 \
    >"$out/probe.out" 2>"$out/probe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -qxF "load: cannot write $probe_dir/layout.env" "$out/probe.err"; then
    echo "qemu-load: FAIL: layout.env onto /dev/full gave rc=$_rc" >&2
    cat "$out/probe.err" >&2
    exit 1
fi
[ "$(cat "$probe_dir/layout.env")" = "prior-good-layout" ] &&
    [ ! -e "$probe_dir/layout.env.tmp" ] || {
    echo "qemu-load: FAIL: a failed layout write clobbered the prior layout.env" >&2
    exit 1
}
echo "qemu-load: pass: layout.env onto /dev/full is refused by name, prior output kept"
# The window buffer is calloc-zeroed: under MALLOC_PERTURB_ a plain
# malloc would leave pattern bytes past the used region.
rm -rf "$probe_dir"
mkdir -p "$probe_dir"
MALLOC_PERTURB_=170 "$out/load" "$kernel" "$out/virt.adt" "$probe_dir" \
    0x60000000 0x4000000 >/dev/null 2>&1 || {
    echo "qemu-load: FAIL: the MALLOC_PERTURB_ probe run was refused" >&2
    exit 1
}
od -An -v -tu1 -j 50331648 -N 16 "$probe_dir/window.bin" >"$out/od.txt" || {
    echo "qemu-load: FAIL: od cannot read the window past the used region" >&2
    exit 1
}
[ "$(awk '{for (i=1;i<=NF;i++) if ($i != 0) c++} END {print c+0}' "$out/od.txt")" = 0 ] || {
    echo "qemu-load: FAIL: the window past the used region is not zeroed" >&2
    exit 1
}
echo "qemu-load: pass: the window buffer is zeroed past the used region"

# Round 5: virt-dt output bytes do not depend on the environment:
# same argv under MALLOC_PERTURB_/TZ/LANG produces the same tree.
"$out/virt-dt" --output "$out/det1.adt" --cpus 8 \
    --seed 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \
    >/dev/null || {
    echo "qemu-load: FAIL: the determinism baseline virt-dt run was refused" >&2
    exit 1
}
MALLOC_PERTURB_=170 TZ=Pacific/Kiritimati LC_ALL=C \
    "$out/virt-dt" --output "$out/det2.adt" --cpus 8 \
    --seed 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef \
    >/dev/null || {
    echo "qemu-load: FAIL: the perturbed-environment virt-dt run was refused" >&2
    exit 1
}
cmp -s "$out/det1.adt" "$out/det2.adt" || {
    echo "qemu-load: FAIL: virt-dt bytes differ across environments for identical argv" >&2
    exit 1
}
echo "qemu-load: pass: virt-dt bytes are environment-independent"

# The entry fixture branches to the physical entry the layout produced, with
# x0 = the physical boot_args pointer, exactly like the injector's stub.
"$cross_cc" -c -nostdlib -ffreestanding -fno-pic -fno-stack-protector \
    "-DBOOT_ARGS_PA=$ARGS_PA" "-DKERNEL_ENTRY_PA=$ENTRY_PA" \
    -o "$out/entry.o" "$here/entry.S"
"$cross_ld" -T "$here/link.ld" -o "$out/entry.elf" "$out/entry.o"

# hex() polls TXFF before its digit and both terminator bytes: three
# tbnz w6, #5 loops in the linked fixture. The serial-log checks below
# cannot see a dropped poll loop (the -serial file: backend drains
# instantly; a real PL011 FIFO does not), so count the encodings:
# TBNZ with imm5=5, Rt=w6 is 0x37280006 under mask 0xFFF8001F.
python3 - "$out/entry.elf" <<'PY'
import struct, sys
data = open(sys.argv[1], 'rb').read()
words = struct.unpack('<%dI' % (len(data) // 4), data[:len(data) // 4 * 4])
count = sum(1 for w in words if w & 0xFFF8001F == 0x37280006)
if count != 3:
    print(f'qemu-load: FAIL: entry fixture has {count} TXFF poll loops on w6, want 3', file=sys.stderr)
    sys.exit(1)
# puts() polls TXFF on w3 before its first byte: the serial log cannot
# see a poll on the wrong register or bit (the file: backend drains
# instantly), so count that encoding too (imm5=5, Rt=w3 is 0x37280003).
count3 = sum(1 for w in words if w & 0xFFF8001F == 0x37280003)
if count3 != 1:
    print(f'qemu-load: FAIL: entry fixture has {count3} TXFF poll loops on w3, want 1', file=sys.stderr)
    sys.exit(1)
PY
echo "qemu-load: pass: hex() keeps all three TXFF poll loops"
# Round-11 static pins (the EL3 path never runs under secure=off, and
# the kernel installs its own vectors before any fault the oracle
# checks, so neither is observable at runtime): SCR_EL3 NS bit set,
# and all sixteen vector slots branch to the exception handler.
"$objdump" -d "$out/entry.elf" >"$out/entry.dis" || {
    echo "qemu-load: FAIL: objdump cannot disassemble entry.elf" >&2; exit 1; }
grep -Eq 'orr[[:space:]]+x0, x0, #0x400[[:space:]]*$' "$out/entry.dis" || {
    echo "qemu-load: FAIL: entry fixture lost orr x0, x0, #0x400 (SCR_EL3 NS)" >&2; exit 1; }
[ "$(grep -cE 'b[[:space:]]+[0-9a-f]+ <exception>$' "$out/entry.dis")" = 16 ] || {
    echo "qemu-load: FAIL: entry fixture vector slots do not all branch to <exception>" >&2; exit 1; }
echo "qemu-load: pass: entry.elf SCR_EL3/vector pins"
"$readelf" -h "$out/entry.elf" >"$out/readelf-h.txt" || {
    echo "qemu-load: FAIL: readelf -h cannot read entry.elf" >&2; exit 1; }
grep -q "Entry point address:.*0x40080000" "$out/readelf-h.txt" || {
    echo "qemu-load: FAIL: entry.elf entry is not 0x40080000 (link.ld)" >&2; exit 1; }
"$readelf" -lW "$out/entry.elf" >"$out/readelf-l.txt" || {
    echo "qemu-load: FAIL: readelf -l cannot read entry.elf" >&2; exit 1; }
grep -q "0x0000000040080000 0x0000000040080000" "$out/readelf-l.txt" || {
    echo "qemu-load: FAIL: entry.elf LOAD paddr is not 0x40080000" >&2; exit 1; }
echo "qemu-load: pass: entry.elf entry/LOAD pins"

# Boundary guard (round 5): everything above the marker line directly
# below is the no-emulation static prefix. Extract it with
#   sed -n '1,/^# STATIC-PREFIX-BOUNDARY$/p' harness/qemu/test.sh
# This guard fails if the marker is missing from $0 (an extraction that
# cut it off) or if a real QEMU execution line appears above it, so a
# future edit cannot silently pull the QEMU run into the prefix. The
# execution pattern is built by printf so this block cannot match
# itself, and the marker search is anchored to a whole comment line so
# neither this block nor the extraction range can end early.
_qemu_exec_pat=$(printf '"%s" -M' '$qemu')
_marker_line=$(grep -n '^# STATIC-PREFIX-BOUNDARY$' "$0" | head -n 1 | cut -d: -f1)
[ -n "$_marker_line" ] || {
    echo "qemu-load: FAIL: STATIC-PREFIX-BOUNDARY marker missing from $0; prefix extraction must include it" >&2
    exit 1
}
_first_exec_line=$(grep -nF -- "$_qemu_exec_pat" "$0" | head -n 1 | cut -d: -f1)
[ -n "$_first_exec_line" ] || _first_exec_line=999999999
[ "$_first_exec_line" -gt "$_marker_line" ] || {
    echo "qemu-load: FAIL: QEMU execution at line $_first_exec_line is above the STATIC-PREFIX-BOUNDARY marker at $_marker_line" >&2
    exit 1
}
echo "qemu-load: pass: no QEMU execution above the STATIC-PREFIX-BOUNDARY"
# Pass-echo census: moving the marker up past whole sections used to
# shrink the no-emulation prefix silently. Count the pass lines in this
# source above the marker (and, when the QEMU run is present below it,
# in the whole file) and hold the floor: deleting a section deletes its
# pass line and fails here. Floors are the counts at the time of the
# census pin; raise them when a section is added, never lower one to
# make a deletion pass.
_prefix_passes=$(awk -v m="$_marker_line" 'NR < m && /^echo "qemu-load: pass:/ {c++} END {print c+0}' "$0")
[ "$_prefix_passes" -ge 84 ] || {
    echo "qemu-load: FAIL: only $_prefix_passes pass lines above the STATIC-PREFIX-BOUNDARY marker, want >= 84 (a prefix section was cut)" >&2
    exit 1
}
if [ "$_first_exec_line" != 999999999 ]; then
    _total_passes=$(grep -c '^echo "qemu-load: pass:' "$0")
    [ "$_total_passes" -ge 100 ] || {
        echo "qemu-load: FAIL: only $_total_passes pass lines in test.sh, want >= 100 (a suffix section was cut)" >&2
        exit 1
    }
fi
echo "qemu-load: pass: the pass-line census holds above the STATIC-PREFIX-BOUNDARY"
# Sentinel for the EXIT trap at the top: reaching this line with the
# marker guard passing is what makes an rc-0 end honest.
_pa1q_prefix_done=1
# STATIC-PREFIX-BOUNDARY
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
for _ in range(100):
    try:
        sock.connect(os.path.join(work, 'mon'))
        break
    except FileNotFoundError:
        time.sleep(0.1)
else:
    raise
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
# Shape alone passes with the hex digit table mangled (a/b swapped):
# QEMU virt CNTFRQ is 62.5 MHz, so the printed digits must be exact.
if b'CNTFRQ=0x0000000003b9aca0\r\n' not in data:
    print('qemu-load: FAIL: the CNTFRQ probe line is not exactly 0x3b9aca0 (digit table?)', file=sys.stderr)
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

# check-boot.py clauses, driven with synthetic dumps: every needle,
# forbidden line, region panic, FUNK warning, deliberate-panic channel
# and video threshold refuses (or passes at its boundary) by name.
# Before extraction these lived only inside boot.sh's heredoc, reachable
# solely through a full QEMU boot, so deleting any one passed.
python3 - "$here/check-boot.py" "$out/checkprobe" <<'PY'
import array, os, subprocess, sys

checker, root = sys.argv[1], sys.argv[2]
LINES = [
    '[    0.000000]: Darwin Kernel Version 23.0.0',
    "[    0.100000]: didn't extract panic log",
    '[    0.200000]: corecrypto_kext_start completed successfully',
    '[    0.300000]: all tests PASSED',
    '[    0.400000]: FIPSPOST_KEXT benign mention only',
    '[    0.500000]: bsd_autoconf: calling kminit',
]

def dump(lines):
    return ('\n'.join(lines) + '\n').encode('latin1') + b'\0' * 128

def video(bands=0, white=0, total=131072):
    words = array.array('I', bytes(total))
    for i in range(bands):
        words[i] = 0xffff4040
    for i in range(white):
        words[i] = 0xffffffff
    return words.tobytes()

def solid(color, n, total=131072):
    words = array.array('I', bytes(total))
    for i in range(n):
        words[i] = color
    return words.tobytes()

def painted(white_at, black_n, total=600000):
    words = array.array('I', bytes(total * 4))
    for i in range(black_n):
        words[i] = 0xff000000
    for i in white_at:
        words[i] = 0xffffffff
    return words.tobytes()

def case(name, want_rc, needle, dump_bytes=None, panic=b'\0' * 4096,
         video_bytes=None, video_pa='0', nvram=''):
    work = os.path.join(root, name)
    os.makedirs(work, exist_ok=True)
    open(work + '/dump.bin', 'wb').write(dump(LINES) if dump_bytes is None else dump_bytes)
    open(work + '/panic.bin', 'wb').write(panic)
    if video_bytes is not None:
        open(work + '/video.bin', 'wb').write(video_bytes)
    run = subprocess.run([sys.executable, checker, work, video_pa, nvram],
                         capture_output=True, text=True)
    if run.returncode != want_rc or needle not in (run.stdout + run.stderr):
        print(f'qemu-load: FAIL: check-boot case {name} gave rc={run.returncode} '
              f'(want {want_rc}) without {needle!r}', file=sys.stderr)
        print(run.stdout + run.stderr, file=sys.stderr)
        sys.exit(1)
    print(f'qemu-load: pass: check-boot case {name}')

case('ok-normal', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached')
case('no-log', 1, 'no kernel early log in the dump', dump_bytes=b'no timestamps here')
case('missing-fips', 1, "missing 'all tests PASSED'",
     dump_bytes=dump([l for l in LINES if 'all tests PASSED' not in l]))
case('forbidden-panic-line', 1, 'panic(cpu 0): synthetic',
     dump_bytes=dump(LINES + ['[    0.600000]: panic(cpu 0): synthetic']))
case('forbidden-assert-line', 1, 'Assertion failed: synthetic',
     dump_bytes=dump(LINES + ['[    0.600000]: Assertion failed: synthetic']))
case('forbidden-fipspost', 1, 'FIPSPOST_KEXT FAILED',
     dump_bytes=dump(LINES + ['[    0.600000]: FIPSPOST_KEXT FAILED']))
case('region-panic', 1, 'a panic is present in the embedded region',
     panic=b'xx panic(fake_symbol) yy\0')
case('region-panic-print', 1, 'panic(fake_symbol) yy',
     panic=b'xx panic(fake_symbol) yy\0')
case('region-panic-head', 1, 'qemu-boot: panic log read back from the embedded region:',
     panic=b'xx panic(fake_symbol) yy\0')
case('ok-prints-log', 0, 'Darwin Kernel Version 23.0.0')
case('funk-missing', 1, 'never read the FUNK panic region',
     dump_bytes=dump([l for l in LINES if "didn't extract" not in l]))
case('deliberate-headless-ok', 0, 'deliberate panic text in the embedded log',
     panic=b'log NVRAM size is 0 bytes, possibly due to bad config\0',
     nvram='0')
case('deliberate-headless-missing', 1, 'did not reach the embedded log', nvram='0')
case('deliberate-video-11999', 1, 'did not paint the screen (11999 band words)',
     video_bytes=video(bands=11999), video_pa='0x50000000', nvram='0')
case('deliberate-video-12000', 0, 'deliberate panic painted the screen (12000 band words)',
     video_bytes=video(bands=12000), video_pa='0x50000000', nvram='0')
case('normal-video-low', 1, 'the text console stopped painting',
     video_bytes=video(white=10), video_pa='0x50000000')

# A zero gap inside the ring must not truncate the scan: a panic below
# it refuses, and a required line below it still satisfies the run.
_gap = ('\n'.join(LINES) + '\n').encode('latin1') + b'\0' * 64
case('gap64-panic-below', 1, 'panic(cpu 0): below the gap',
     dump_bytes=_gap + b'[    0.600000]: panic(cpu 0): below the gap\n')
_pre_gap = [l for l in LINES if 'bsd_autoconf' not in l]
case('gap64-required-below', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=('\n'.join(_pre_gap) + '\n').encode('latin1') + b'\0' * 64 +
                b'[    0.500000]: bsd_autoconf: calling kminit\n')

# Deliberate panic exits on its own channel before the normal-run
# required checks: a headless pass with no required lines at all.
case('deliberate-headless-minimal', 0, 'deliberate panic text in the embedded log',
     dump_bytes=dump(["[    0.100000]: didn't extract panic log"]),
     panic=b'log NVRAM size is 0 bytes, possibly due to bad config\0',
     nvram='0')
case('deliberate-headless-0x0', 0, 'deliberate panic text in the embedded log',
     panic=b'log NVRAM size is 0 bytes, possibly due to bad config\0',
     nvram='0x0')

for _name, _needle in (('missing-darwin', 'Darwin Kernel Version'),
                       ('missing-corecrypto', 'corecrypto_kext_start completed successfully'),
                       ('missing-bsd', 'bsd_autoconf: calling kminit')):
    case(_name, 1, "missing '%s'" % _needle,
         dump_bytes=dump([l for l in LINES if _needle not in l]))

case('region-assert', 1, 'a panic is present in the embedded region',
     panic=b'xx Assertion failed: fake\0')

# Every deliberate band color counts, at the boundary both ways.
case('deliberate-video-green', 0, '(12000 band words)',
     video_bytes=solid(0xff40ff40, 12000), video_pa='0x50000000', nvram='0')
case('deliberate-video-blue', 0, '(12000 band words)',
     video_bytes=solid(0xff4080ff, 12000), video_pa='0x50000000', nvram='0')
case('deliberate-video-green-11999', 1, '(11999 band words)',
     video_bytes=solid(0xff40ff40, 11999), video_pa='0x50000000', nvram='0')

# Each normal-video clause isolated: exactly one threshold violated
# refuses; all three at their boundaries passes with the exact counts.
case('video-white-only-low', 1, 'the text console stopped painting',
     video_bytes=painted(range(500000, 500500), 20000), video_pa='0x50000000')
case('video-black-only-low', 1, 'the text console stopped painting',
     video_bytes=painted(range(500000, 502000), 5000), video_pa='0x50000000')
case('video-row-only-low', 1, 'the text console stopped painting',
     video_bytes=painted(range(0, 2000), 20000), video_pa='0x50000000')
case('video-boundary-pass', 0, 'pass: text console painted 1000 white glyph words '
     'on 10000 background words, through row 400',
     video_bytes=painted(range(432000, 433000), 10000), video_pa='0x50000000')

# Malformed timestamps never start a log line: five fraction digits, no
# space after '[', and an empty integer part each leave zero matches.
case('badts-5digit', 1, 'no kernel early log in the dump',
     dump_bytes=dump(['[    0.50000]: Darwin Kernel Version 23.0.0']))
case('badts-nospace', 1, 'no kernel early log in the dump',
     dump_bytes=dump(['[0.500000]: Darwin Kernel Version 23.0.0']))
case('badts-noint', 1, 'no kernel early log in the dump',
     dump_bytes=dump(['[    .500000]: Darwin Kernel Version 23.0.0']))

# A latin1 byte inside a timestamped line survives into early.log.
case('latin1-line', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=('\n'.join(LINES) + '\n').encode('latin1') +
                b'[    0.600000]: caf\xe9 note\n' + b'\0' * 128)

# No trailing newline and no zero padding: the final line is read to
# EOF exactly, required or forbidden.
case('noeol-required', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=('\n'.join(LINES)).encode('latin1'))
case('noeol-panic', 1, 'panic(cpu 0): no newline at eof',
     dump_bytes=('\n'.join(LINES) + '\n[    0.600000]: panic(cpu 0): no newline at eof').encode('latin1'))

# The FUNK warning must match in full: a truncated sighting does not
# count, and a deliberate-panic run without the warning refuses on
# that check before its own channel is consulted.
case('funk-truncated', 1, 'never read the FUNK panic region',
     dump_bytes=dump([l.replace("didn't extract panic log",
                                 "didn't extract panic lo") for l in LINES]))
case('deliberate-no-funk', 1, 'never read the FUNK panic region',
     dump_bytes=dump([l for l in LINES if "didn't extract" not in l]), nvram='0')

# Forbidden needles are substrings: a benign FAIL line passes, an
# 'Assertion failed' embedded in a longer word still refuses.
case('benign-fail-line', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=dump(LINES + ['[    0.600000]: some benign FAIL note']))
case('assert-in-word', 1, 'Assertion failedness: embedded',
     dump_bytes=dump(LINES + ['[    0.600000]: Assertion failedness: embedded']))

# The checker's operator logs are part of its output: early.log is the log
# segment exactly as extracted, panic.log the region text from the needle.
early = open(root + '/ok-normal/early.log').read()
if early != '\n'.join(LINES) + '\n':
    print('qemu-load: FAIL: check-boot early.log is not the extracted log segment',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot writes the extracted early log')
plog = open(root + '/region-panic/panic.log').read()
if plog != 'panic(fake_symbol) yy':
    print('qemu-load: FAIL: check-boot panic.log is not the region text', file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot writes the region panic log')
alog = open(root + '/region-assert/panic.log').read()
if alog != 'Assertion failed: fake':
    print('qemu-load: FAIL: check-boot panic.log is not the assertion text', file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot writes the region assertion log')
# early.log is written before the FUNK verdict, so a FUNK refusal still
# leaves the extracted segment; a clean run writes no panic.log at all.
if open(root + '/funk-missing/early.log').read() != '\n'.join(
        [l for l in LINES if "didn't extract" not in l]) + '\n':
    print('qemu-load: FAIL: check-boot early.log missing on the FUNK-fail path',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot writes early.log on the FUNK-fail path')
if os.path.exists(root + '/ok-normal/panic.log'):
    print('qemu-load: FAIL: check-boot wrote a panic.log on a clean run',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot writes no panic.log on a clean run')
# The café byte from the latin1 case reached early.log as that character.
if 'caf\xe9' not in open(root + '/latin1-line/early.log').read():
    print('qemu-load: FAIL: check-boot early.log lost the latin1 byte',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot early.log keeps the latin1 byte')
# Region needles are tried in tuple order, not position order: with
# both present the panic.log starts at 'Assertion failed' even when
# 'panic(' sits earlier in the region.
case('region-both-order', 1, 'a panic is present in the embedded region',
     panic=b'panic(early) then Assertion failed: late\0')
if open(root + '/region-both-order/panic.log').read() != 'Assertion failed: late':
    print('qemu-load: FAIL: check-boot region needle order is not tuple order',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot tries region needles in tuple order')
# The printed region text is capped at 4000 chars; panic.log keeps it all.
_long = b'panic(long) ' + b'y' * 4500 + b'\0'
case('region-long-print', 1, 'a panic is present in the embedded region',
     panic=_long)
if len(open(root + '/region-long-print/panic.log').read()) != 4512:
    print('qemu-load: FAIL: check-boot panic.log truncated the region text',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot panic.log keeps the full region text')
# The stdout copy of that text stops at 4000 characters.
_work = os.path.join(root, 'region-long-print')
_run = subprocess.run([sys.executable, checker, _work, '0', ''],
                      capture_output=True, text=True)
_printed = _run.stdout[_run.stdout.index('panic(long) '):]
if _printed[:4000] != 'panic(long) ' + 'y' * 3988 or _printed[4000] == 'y':
    print('qemu-load: FAIL: check-boot printed region text is not capped at 4000',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot caps the printed region text at 4000 chars')
# A missing panic.bin is rc1 by name (the checker opens it directly).
_work = os.path.join(root, 'missing-panic-bin')
os.makedirs(_work, exist_ok=True)
open(_work + '/dump.bin', 'wb').write(dump(LINES))
_run = subprocess.run([sys.executable, checker, _work, '0', ''],
                      capture_output=True, text=True)
if _run.returncode != 1 or 'panic.bin' not in _run.stderr:
    print('qemu-load: FAIL: check-boot missing panic.bin gave '
          f'rc={_run.returncode} without naming it', file=sys.stderr)
    print(_run.stdout + _run.stderr, file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot refuses a missing panic.bin by name')

# --- Round-3 pins: regex shape, channels, region text, clause order,
# video thresholds at their exact edges. Direct runs assert the channel
# (stdout vs stderr) too, which the merged case() check cannot see.

def raw_run(work, video_pa='0', nvram=''):
    return subprocess.run([sys.executable, checker, work, video_pa, nvram],
                          capture_output=True, text=True)

def chan_fail(name, cond, why):
    if not cond:
        print(f'qemu-load: FAIL: check-boot {name}: {why}', file=sys.stderr)
        sys.exit(1)

# Timestamp regex: exactly six fraction digits, a space after '[', at
# least one integer digit, a space before the text. Each shape refuses
# (single-line dumps give zero matches); a two-digit integer accepts.
case('badts-7digit', 1, 'no kernel early log in the dump',
     dump_bytes=dump(['[    0.5000000]: Darwin Kernel Version 23.0.0']))
case('badts-tab', 1, 'no kernel early log in the dump',
     dump_bytes=dump(['[\t0.500000]: Darwin Kernel Version 23.0.0']))
case('badts-nospace-after-colon', 1, 'no kernel early log in the dump',
     dump_bytes=dump(['[    0.500000]:Darwin Kernel Version 23.0.0']))
case('ts-2digit-int', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=dump([l.replace('[    0.', '[ 12.', 1) for l in LINES]))

# No-log refusal: exact stderr line, stdout empty.
_r = raw_run(os.path.join(root, 'no-log'))
chan_fail('nolog-prefix', _r.returncode == 1 and _r.stdout == '' and
          _r.stderr == 'qemu-boot: FAIL: no kernel early log in the dump\n',
          f'rc={_r.returncode} stdout={_r.stdout!r} stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot no-log refusal is exact stderr')

# Clean run: the extracted log and the pass line are on stdout, stderr
# empty, and the log print carries its own trailing newline.
_r = raw_run(os.path.join(root, 'ok-normal'))
_log = '\n'.join(LINES) + '\n'
chan_fail('printlog-channels', _r.returncode == 0 and _r.stderr == '' and
          _r.stdout.startswith(_log + '\n') and
          'pass: kalloc, FIPS POST and BSD autoconf reached' in _r.stdout,
          f'rc={_r.returncode} stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot log and pass lines stay on stdout')

# The log prints before the FUNK verdict: a FUNK refusal still shows it.
_r = raw_run(os.path.join(root, 'funk-missing'))
chan_fail('printlog-after-funk', _r.returncode == 1 and
          'Darwin Kernel Version 23.0.0' in _r.stdout and
          'never read the FUNK panic region' in _r.stderr,
          f'rc={_r.returncode} stdout={_r.stdout[:80]!r} stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot prints the log before the FUNK verdict')

# Region needles are exact: truncated or lengthened sightings are not
# a region panic; a no-colon 'Assertion failed' is.
case('region-assert-trunc', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     panic=b'xx Assertion faile\0')
case('region-assert-nocolon', 1, 'a panic is present in the embedded region',
     panic=b'xx Assertion failed\0')
case('region-panic-word', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     panic=b'xx panic word\0')
# The region text starts at the FIRST needle occurrence and runs to the
# NUL (or EOF): both occurrences stay, and a missing NUL keeps the
# last character.
case('region-two-panics', 1, 'a panic is present in the embedded region',
     panic=b'panic(first) mid panic(second)\0')
if open(root + '/region-two-panics/panic.log').read() != 'panic(first) mid panic(second)':
    print('qemu-load: FAIL: check-boot panic.log is not from the first needle',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot panic.log starts at the first needle')
case('region-no-nul', 1, 'a panic is present in the embedded region',
     panic=b'xx panic(forever)')
if open(root + '/region-no-nul/panic.log').read() != 'panic(forever)':
    print('qemu-load: FAIL: check-boot panic.log dropped a character without NUL',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot panic.log keeps the last byte without NUL')
case('region-latin1', 1, 'a panic is present in the embedded region',
     panic=b'panic(caf\xe9)\0')
if open(root + '/region-latin1/panic.log').read() != 'panic(caf\xe9)':
    print('qemu-load: FAIL: check-boot panic.log mangled the latin1 byte',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot panic.log decodes latin1')

# The FUNK warning must be inside a timestamped line, not raw junk.
case('funk-junk-only', 1, 'never read the FUNK panic region',
     dump_bytes=dump([l for l in LINES if "didn't extract" not in l]) +
                b"didn't extract panic log\n")
# Deliberate bands count only the three colors: white glyph words do
# not paint the screen, however many there are.
case('deliberate-video-white', 1, 'did not paint the screen (0 band words)',
     video_bytes=solid(0xffffffff, 12000), video_pa='0x50000000', nvram='0')
# The headless deliberate needle is 'NVRAM size is 0 bytes' exactly:
# truncated refuses, and no trailing comma is required.
case('deliberate-headless-trunc', 1, 'did not reach the embedded log',
     panic=b'log NVRAM size is 0 byte\0', nvram='0')
case('deliberate-headless-nocomma', 0, 'deliberate panic text in the embedded log',
     panic=b'log NVRAM size is 0 bytes', nvram='0')

# Required needles are checked in the timestamped log, in order, and
# the refusal names the needle and its why.
case('required-darwin-junk', 1, "missing 'Darwin Kernel Version'",
     dump_bytes=dump([l for l in LINES if 'Darwin' not in l]) +
                b'Darwin Kernel Version junk\n')
case('required-order', 1, "missing 'Darwin Kernel Version'",
     dump_bytes=dump([l for l in LINES
                      if 'Darwin' not in l and 'bsd_autoconf' not in l]))
_r = raw_run(os.path.join(root, 'required-order'))
chan_fail('required-order-channels', _r.returncode == 1 and
          _r.stderr == "qemu-boot: FAIL: missing 'Darwin Kernel Version' "
                       "(the kernel printed its banner)\n",
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot required refusals are ordered and exact')

# Forbidden needles: per-line, exact substrings, FIPSPOST needs FAILED
# on the same segment. Needle order beats line order on stderr.
case('forbidden-fipspost-fail-word', 0,
     'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=dump(LINES + ['[    0.600000]: FIPSPOST_KEXT FAIL']))
case('forbidden-failed-separate-line', 0,
     'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=dump(LINES + ['[    0.600000]: FIPSPOST_KEXT ok',
                              '[    0.700000]: FAILED separately']))
case('forbidden-assert-trunc-line', 0,
     'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=dump(LINES + ['[    0.600000]: Assertion faile: x']))
case('forbidden-panic-symbol', 1, 'panic(fake_symbol)',
     dump_bytes=dump(LINES + ['[    0.600000]: panic(fake_symbol)']))
case('forbidden-fipspost-nel', 0,
     'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=dump(LINES + ['[    0.600000]: FIPSPOST_KEXT \x85FAILED']))
case('forbidden-order', 1, 'Assertion failed: earlier needle',
     dump_bytes=dump(LINES + ['[    0.600000]: panic(cpu 0): first line',
                              '[    0.700000]: Assertion failed: earlier needle']))
_r = raw_run(os.path.join(root, 'forbidden-order'))
chan_fail('forbidden-order-channels', _r.returncode == 1 and
          _r.stderr == 'qemu-boot: FAIL: [    0.700000]: '
                       'Assertion failed: earlier needle\n',
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot forbidden refusal is the exact line')

# Required checks run before forbidden and region verdicts.
case('required-before-forbidden', 1, "missing 'all tests PASSED'",
     dump_bytes=dump([l for l in LINES if 'all tests PASSED' not in l] +
                     ['[    0.600000]: panic(cpu 0): synthetic']))
case('required-before-region', 1, "missing 'all tests PASSED'",
     dump_bytes=dump([l for l in LINES if 'all tests PASSED' not in l]),
     panic=b'panic(fake_symbol)\0')

# Normal-video thresholds at their exact edges, with the counts named:
# 999 white / 9999 black / last row 399 each refuse; row 400 passes
# from max index 432000 (432000//1080), and zero white reports row -1.
case('video-white-999', 1, '(999 white glyph words on 20000 background '
     'words, last row 400)',
     video_bytes=painted(range(432000, 432999), 20000),
     video_pa='0x50000000')
case('video-black-9999', 1, '(2000 white glyph words on 9999 background '
     'words, last row 400)',
     video_bytes=painted(range(431000, 433000), 9999),
     video_pa='0x50000000')
case('video-row-399', 1, '(1000 white glyph words on 20000 background '
     'words, last row 399)',
     video_bytes=painted(range(431000, 432000), 20000),
     video_pa='0x50000000')
case('video-row400-exact-index', 0, 'through row 400',
     video_bytes=painted(range(431001, 432001), 10000),
     video_pa='0x50000000')
case('video-no-white', 1, '(0 white glyph words on 20000 background '
     'words, last row -1)',
     video_bytes=painted(range(0), 20000), video_pa='0x50000000')

# --- Round-4 pins: timestamp regex shapes, verdict channels, clause
# order between FUNK/required/forbidden/region, nvram spellings the
# numeric parse accepts, and the exact band/white word values.

# The bracket and the dot are literal: bracketless lines and a
# letter where the decimal point belongs start no log line at all.
case('badts-nobracket', 1, 'no kernel early log in the dump',
     dump_bytes=dump([l[1:] for l in LINES]))
case('badts-letterdot', 1, 'no kernel early log in the dump',
     dump_bytes=dump([l.replace('0.', '0x', 1) for l in LINES]))
# The space run after '[' is unbounded: five spaces still timestamps.
case('ts-5space', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=dump([l.replace('[    ', '[     ', 1) for l in LINES]))

# A region panic: header and text on stdout, verdict exact on stderr.
_r = raw_run(os.path.join(root, 'region-panic'))
chan_fail('region-channels', _r.returncode == 1 and
          'qemu-boot: panic log read back from the embedded region:' in _r.stdout and
          'panic(fake_symbol) yy' in _r.stdout and
          _r.stderr == 'qemu-boot: FAIL: a panic is present in the '
                       'embedded region (see panic log read back above)\n',
          f'rc={_r.returncode} stdout={_r.stdout[-120:]!r} stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot region panic channels are exact')
# 'FAILED' alone in the region is not a region needle.
case('region-failed-only', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     panic=b'xx FAILED only\0')
# The FUNK refusal names its why, exactly.
_r = raw_run(os.path.join(root, 'funk-missing'))
chan_fail('funk-why-text', _r.returncode == 1 and
          _r.stderr == 'qemu-boot: FAIL: the kernel never read the FUNK '
                       'panic region (no previous-panic warning in the '
                       'early log)\n',
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot FUNK refusal text is exact')
# The warning needle is "didn't extract", not any "extract panic log":
# "couldn't extract panic log" does not prove the FUNK read.
case('funk-couldnt', 1, 'never read the FUNK panic region',
     dump_bytes=dump([l.replace("didn't extract panic log",
                                 "couldn't extract panic log")
                      for l in LINES]))
# FUNK is judged before the region verdict, but the region text was
# already read back: header on stdout, panic.log written.
case('funk-before-region', 1, 'never read the FUNK panic region',
     dump_bytes=dump([l for l in LINES if "didn't extract" not in l]),
     panic=b'panic(regtext)\0')
_r = raw_run(os.path.join(root, 'funk-before-region'))
chan_fail('funk-before-region-channels', _r.returncode == 1 and
          'qemu-boot: panic log read back from the embedded region:' in _r.stdout and
          'panic(regtext)' in _r.stdout,
          f'stdout tail={_r.stdout[-120:]!r}')
if open(root + '/funk-before-region/panic.log').read() != 'panic(regtext)':
    print('qemu-load: FAIL: check-boot panic.log missing on the FUNK-fail path',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot FUNK verdict follows the region readback')

# nvram parses as a number: -1 is not the deliberate panic (normal
# run passes), and 0x00/0X0 spell zero like 0x0 does.
case('nvram-neg1-normal', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     nvram='-1')
case('deliberate-headless-0x00', 0, 'deliberate panic text in the embedded log',
     panic=b'log NVRAM size is 0 bytes, possibly due to bad config\0',
     nvram='0x00')
case('deliberate-headless-0X0', 0, 'deliberate panic text in the embedded log',
     panic=b'log NVRAM size is 0 bytes, possibly due to bad config\0',
     nvram='0X0')
# Deliberate passes keep stderr empty (headless and video channels).
_r = raw_run(os.path.join(root, 'deliberate-headless-ok'), nvram='0')
chan_fail('headless-pass-channels', _r.returncode == 0 and _r.stderr == '' and
          'deliberate panic text in the embedded log' in _r.stdout,
          f'rc={_r.returncode} stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot headless deliberate pass keeps stderr empty')
_r = raw_run(os.path.join(root, 'video-boundary-pass'), video_pa='0x50000000')
chan_fail('video-pass-channels', _r.returncode == 0 and _r.stderr == '' and
          'pass: text console painted 1000 white glyph words' in _r.stdout,
          f'rc={_r.returncode} stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot video pass keeps stderr empty')
# Black background words are not deliberate-panic band colors.
case('deliberate-video-black', 1, 'did not paint the screen (0 band words)',
     video_bytes=solid(0xff000000, 12000), video_pa='0x50000000', nvram='0')

# Required refusals: exact why for corecrypto, Darwin judged first.
_r = raw_run(os.path.join(root, 'missing-corecrypto'))
chan_fail('corecrypto-why-text', _r.returncode == 1 and
          _r.stderr == "qemu-boot: FAIL: missing 'corecrypto_kext_start "
                       "completed successfully' (the source corecrypto "
                       "bootstrap finished)\n",
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot corecrypto refusal text is exact')
case('required-swap-darwin-corecrypto', 1, "missing 'Darwin Kernel Version'",
     dump_bytes=dump([l for l in LINES
                      if 'Darwin Kernel Version' not in l and
                      'corecrypto_kext_start' not in l]))
_r = raw_run(os.path.join(root, 'required-swap-darwin-corecrypto'))
chan_fail('required-swap-channels', _r.returncode == 1 and
          _r.stderr == "qemu-boot: FAIL: missing 'Darwin Kernel Version' "
                       "(the kernel printed its banner)\n",
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot Darwin is judged before corecrypto')

# Forbidden log lines are judged before the region verdict.
case('forbidden-before-region', 1, 'panic(cpu 0): synth',
     dump_bytes=dump(LINES + ['[    0.600000]: panic(cpu 0): synth']),
     panic=b'panic(regtext)\0')
_r = raw_run(os.path.join(root, 'forbidden-before-region'))
chan_fail('forbidden-before-region-channels', _r.returncode == 1 and
          _r.stderr == 'qemu-boot: FAIL: [    0.600000]: panic(cpu 0): synth\n',
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot forbidden lines beat the region verdict')

# The last video word counts: 999 whites plus the decisive final word
# (index 433000 of 433001, row 400 on its own) reaches both edges.
case('video-final-word', 0, 'pass: text console painted 1000 white glyph '
     'words on 10000 background words, through row 400',
     video_bytes=painted(list(range(431001, 432000)) + [433000], 10000,
                         total=433001),
     video_pa='0x50000000')
# Only exact 0xffffffff is white: near-white at row 400 does not count.
_words = array.array('I', bytes(600000 * 4))
for _i in range(10000):
    _words[_i] = 0xff000000
for _i in range(431000, 431500):
    _words[_i] = 0xffffffff
for _i in range(432000, 432500):
    _words[_i] = 0xfffffffe
case('video-nearwhite', 1, '(500 white glyph words on 10000 background '
     'words, last row 399)',
     video_bytes=_words.tobytes(), video_pa='0x50000000')

# Round-6 check-boot pins: the video gate is truthiness, not > 0
# (a -1 base still takes the painted channel on both branches); the
# FIPS and BSD refusal texts are exact; the FUNK warning is matched
# case-sensitively; only an uppercase FAILED condemns a FIPSPOST
# line; dump.bin is read before panic.bin; and early.log is written
# before the log prints, so an unwritable early.log leaves stdout
# empty.
case('deliberate-video-negpa', 0, 'deliberate panic painted the screen (12000 band words)',
     video_bytes=video(bands=12000), video_pa='-1', nvram='0')
case('normal-video-negpa', 0, 'pass: text console painted 1000 white glyph words '
     'on 10000 background words, through row 400',
     video_bytes=painted(range(432000, 433000), 10000), video_pa='-1')
_r = raw_run(os.path.join(root, 'missing-fips'))
chan_fail('fips-why-text', _r.returncode == 1 and
          _r.stderr == "qemu-boot: FAIL: missing 'all tests PASSED' "
                       "(the FIPS POST passed every KAT)\n",
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot FIPS refusal text is exact')
_r = raw_run(os.path.join(root, 'missing-bsd'))
chan_fail('bsd-why-text', _r.returncode == 1 and
          _r.stderr == "qemu-boot: FAIL: missing 'bsd_autoconf: calling "
                       "kminit' (BSD autoconf ran)\n",
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot BSD refusal text is exact')
case('funk-uppercase', 1, 'never read the FUNK panic region',
     dump_bytes=dump([l.replace("didn't extract panic log",
                                 "DIDN'T EXTRACT PANIC LOG") for l in LINES]))
case('fipspost-lower-failed', 0, 'pass: kalloc, FIPS POST and BSD autoconf reached',
     dump_bytes=dump(LINES + ['[    0.600000]: FIPSPOST_KEXT failed quietly']))
_empty = os.path.join(root, 'missing-both')
os.makedirs(_empty, exist_ok=True)
_r = subprocess.run([sys.executable, checker, _empty, '0', ''],
                    capture_output=True, text=True)
chan_fail('dump-read-first', _r.returncode == 1 and 'dump.bin' in _r.stderr
          and 'panic.bin' not in _r.stderr,
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot reads dump.bin before panic.bin')
_nowrite = os.path.join(root, 'earlylog-dir')
os.makedirs(_nowrite + '/early.log', exist_ok=True)
open(_nowrite + '/dump.bin', 'wb').write(dump(LINES))
open(_nowrite + '/panic.bin', 'wb').write(b'\0' * 4096)
_r = subprocess.run([sys.executable, checker, _nowrite, '0', ''],
                    capture_output=True, text=True)
chan_fail('earlylog-before-print', _r.returncode == 1 and _r.stdout == '',
          f'rc={_r.returncode} stdout={_r.stdout!r}')
print('qemu-load: pass: check-boot writes early.log before printing')

# Round-4b pins: deliberate/video verdict channels exact, required and
# forbidden needle order both ways, timestamp regex residue classes,
# region text from the first tuple needle (not the first in the bytes),
# and band/black counting past the first words.
_r = raw_run(os.path.join(root, 'deliberate-video-12000'), '0x50000000', '0')
chan_fail('painted-pass-channels', _r.returncode == 0 and _r.stderr == '' and
          'deliberate panic painted the screen (12000 band words)' in _r.stdout,
          f'rc={_r.returncode} stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot painted pass keeps stderr empty')
_r = raw_run(os.path.join(root, 'deliberate-video-11999'), '0x50000000', '0')
chan_fail('paint-fail-channels', _r.returncode == 1 and
          _r.stderr == 'qemu-boot: FAIL: the deliberate panic did not paint '
                       'the screen (11999 band words)\n',
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot paint refusal is exact stderr')
_r = raw_run(os.path.join(root, 'deliberate-headless-missing'), '0', '0')
chan_fail('headless-fail-channels', _r.returncode == 1 and
          _r.stderr == 'qemu-boot: FAIL: the deliberate panic did not reach '
                       'the embedded log\n',
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot headless refusal is exact stderr')
_r = raw_run(os.path.join(root, 'video-white-999'), '0x50000000', '')
chan_fail('video-fail-channels', _r.returncode == 1 and
          _r.stderr == 'qemu-boot: FAIL: the text console stopped painting '
                       '(999 white glyph words on 20000 background words, '
                       'last row 400)\n',
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot video refusal is exact stderr')
case('required-swap-fips-bsd', 1, "missing 'all tests PASSED'",
     dump_bytes=dump([l for l in LINES
                      if 'all tests PASSED' not in l and 'bsd_autoconf' not in l]))
_r = raw_run(os.path.join(root, 'required-swap-fips-bsd'))
chan_fail('required-swap-fips-bsd-channels', _r.returncode == 1 and
          _r.stderr == "qemu-boot: FAIL: missing 'all tests PASSED' "
                       "(the FIPS POST passed every KAT)\n",
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot FIPS is judged before BSD')
case('required-swap-corecrypto-fips', 1,
     "missing 'corecrypto_kext_start completed successfully'",
     dump_bytes=dump([l for l in LINES
                      if 'corecrypto_kext_start' not in l and
                      'all tests PASSED' not in l]))
_r = raw_run(os.path.join(root, 'required-swap-corecrypto-fips'))
chan_fail('required-swap-corecrypto-fips-channels', _r.returncode == 1 and
          _r.stderr == "qemu-boot: FAIL: missing "
                       "'corecrypto_kext_start completed successfully' "
                       "(the source corecrypto bootstrap finished)\n",
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot corecrypto is judged before FIPS')
case('forbidden-swap-panic-fipspost', 1, 'panic(cpu 0): later line',
     dump_bytes=dump(LINES + ['[    0.600000]: FIPSPOST_KEXT FAILED earlier',
                              '[    0.700000]: panic(cpu 0): later line']))
_r = raw_run(os.path.join(root, 'forbidden-swap-panic-fipspost'))
chan_fail('forbidden-swap-channels', _r.returncode == 1 and
          _r.stderr == 'qemu-boot: FAIL: [    0.700000]: panic(cpu 0): later line\n',
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot panic beats FIPSPOST regardless of line order')
case('badts-colon-tab', 1, 'no kernel early log in the dump',
     dump_bytes=dump([l.replace(']: ', ']:\t') for l in LINES]))
print('qemu-load: pass: check-boot rejects a tab after the colon')
case('badts-int-hex', 1, 'no kernel early log in the dump',
     dump_bytes=dump([l.replace('[    0.', '[    1a.') for l in LINES]))
print('qemu-load: pass: check-boot rejects a hex letter in the integer part')
case('badts-frac-hex', 1, 'no kernel early log in the dump',
     dump_bytes=dump([l[:7] + '00000a' + l[13:] for l in LINES]))
print('qemu-load: pass: check-boot rejects a hex letter in the fraction')
case('region-first100', 1, 'a panic is present in the embedded region',
     panic=b'\0' * 200 + b'panic(deep) yy\0')
if open(root + '/region-first100/panic.log').read() != 'panic(deep) yy':
    print('qemu-load: FAIL: check-boot panic.log missed a deep region needle',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot panic.log reads past 200 leading NULs')
case('region-assert-first-needle', 1, 'a panic is present in the embedded region',
     panic=b'panic(early) Assertion failed: late\0')
if open(root + '/region-assert-first-needle/panic.log').read() != 'Assertion failed: late':
    print('qemu-load: FAIL: check-boot panic.log is not from the assert needle',
          file=sys.stderr)
    sys.exit(1)
print('qemu-load: pass: check-boot panic.log starts at the assert needle first')
_words = array.array('I', bytes(131072))
for _i in range(20000, 32000):
    _words[_i] = 0xffff4040
case('deliberate-video-late-bands', 0, '(12000 band words)',
     video_bytes=_words.tobytes(), video_pa='0x50000000', nvram='0')
_words = array.array('I', bytes(600000 * 4))
for _i in range(20000, 30000):
    _words[_i] = 0xff000000
for _i in range(432000, 433000):
    _words[_i] = 0xffffffff
case('video-late-blacks', 0, 'through row 400',
     video_bytes=_words.tobytes(), video_pa='0x50000000')
case('forbidden-two-panic-lines', 1, 'panic(cpu 0): first line',
     dump_bytes=dump(LINES + ['[    0.600000]: panic(cpu 0): first line',
                              '[    0.700000]: panic(cpu 0): second line']))
_r = raw_run(os.path.join(root, 'forbidden-two-panic-lines'))
chan_fail('forbidden-two-lines-channels', _r.returncode == 1 and
          _r.stderr == 'qemu-boot: FAIL: [    0.600000]: panic(cpu 0): first line\n',
          f'stderr={_r.stderr!r}')
print('qemu-load: pass: check-boot names the first of two panic lines')
PY

# boot.sh guards that must fire before the kernel is prepared, so a fake
# kernel suffices: the one-page stub gate (empty and oversized) and the
# two ADT_FILE combinations. Ambient boot knobs are cleared once here:
# an exported VIDEO_PA/NVRAM_SIZE/KEEP/STUB_BIN from the invoker would
# otherwise pre-empt or bend every case below (per-case prefixes still
# set exactly the knob each case means to test).
unset VIDEO_PA NVRAM_SIZE SMP ADT_CPUS BOOT_SECONDS ADT_FILE PANIC_PA \
    WINDOW_BASE WINDOW_SIZE QEMU_MEM KEEP STUB_BIN CMDLINE PA1Q_VIDEO
printf '' > "$out/stub0.bin"
head -c 4097 /dev/zero > "$out/stubbig.bin"
head -c 4096 /dev/zero > "$out/stub4096.bin"
printf 'x' > "$out/stub1.bin"
printf 'fake kernel\n' > "$out/fake.macho"
expect_boot_refusal() { # NAME WANT_RC WANT_ERR, env assignments already exported
    _name=$1; _want_rc=$2; _want_err=$3
    _rc=0
    OUT="$out/bootprobe" "$here/boot.sh" >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
    if [ "$_rc" != "$_want_rc" ] || ! grep -qxF -- "$_want_err" "$out/bootprobe.err"; then
        echo "qemu-load: FAIL: $_name gave rc=$_rc (want $_want_rc: $_want_err)" >&2
        cat "$out/bootprobe.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: $_name"
}
STUB_BIN="$out/stub0.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "empty stub refused" 1 "qemu-boot: FAIL: $out/stub0.bin is 0 bytes, not 1..4096 (one page)"
STUB_BIN="$out/stubbig.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "oversized stub refused" 1 "qemu-boot: FAIL: $out/stubbig.bin is 4097 bytes, not 1..4096 (one page)"
# The gate boundaries themselves pass the gate (the run then dies at
# prepare.py on the fake kernel, never at the gate): 4096 bytes is one
# page, 1 byte is a stub. A -gt 4095 or -lt 2 mutation refuses both here.
for _stub in stub4096 stub1; do
    _rc=0
    STUB_BIN="$out/$_stub.bin" PA1Q_KERNEL="$out/fake.macho" \
        OUT="$out/bootprobe" "$here/boot.sh" >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
    if [ "$_rc" = 0 ] || grep -qF "not 1..4096" "$out/bootprobe.err"; then
        echo "qemu-load: FAIL: a $_stub-byte stub was refused at the size gate (rc=$_rc)" >&2
        cat "$out/bootprobe.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: a $_stub-byte stub passes the size gate"
done
# QEMU_MEM must be a numeric MiB count in 512..16777215: below, junk and
# over refuse by name rc 2 before anything is prepared; exactly 512
# passes validation (then dies at prepare.py on the fake kernel, never
# at this gate). The ceiling is the overflow bound: past it the <<20
# derivation wrapped a huge request into a small tree.
QEMU_MEM=256 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "QEMU_MEM below 512 refused" 2 "qemu-boot: FAIL: QEMU_MEM=256 is not a numeric MiB count in 512..16777215"
QEMU_MEM=junk STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "junk QEMU_MEM refused" 2 "qemu-boot: FAIL: QEMU_MEM=junk is not a numeric MiB count in 512..16777215"
QEMU_MEM=17592186045440 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "huge QEMU_MEM refused instead of wrapping" 2 "qemu-boot: FAIL: QEMU_MEM=17592186045440 is not a numeric MiB count in 512..16777215"
QEMU_MEM=16777216 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "QEMU_MEM one past the ceiling refused" 2 "qemu-boot: FAIL: QEMU_MEM=16777216 is not a numeric MiB count in 512..16777215"
_rc=0
QEMU_MEM=512 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    OUT="$out/bootprobe" "$here/boot.sh" >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
if [ "$_rc" = 0 ] || grep -qF "QEMU_MEM=" "$out/bootprobe.err"; then
    echo "qemu-load: FAIL: QEMU_MEM=512 was refused at the mem gate (rc=$_rc)" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
fi
echo "qemu-load: pass: QEMU_MEM=512 passes the mem gate"
_rc=0
QEMU_MEM=16777215 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    OUT="$out/bootprobe" "$here/boot.sh" >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
if [ "$_rc" = 0 ] || grep -qF "QEMU_MEM=" "$out/bootprobe.err"; then
    echo "qemu-load: FAIL: QEMU_MEM=16777215 was refused at the mem gate (rc=$_rc)" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
fi
echo "qemu-load: pass: QEMU_MEM=16777215 passes the mem gate"
unset QEMU_MEM
# The other numeric knobs refuse rc2 by name before preparation, like
# QEMU_MEM: BOOT_SECONDS reached float()/time.sleep() only after QEMU
# launched (garbage/negative/nan/huge), SMP/ADT_CPUS reached -smp,
# virt-dt and the tree checker's int(x, 0) late, and PANIC_PA (with
# ADT_FILE) was never re-checked by virt-dt at all. A refusal rc2 here
# with the fake kernel proves the gate sits before prepare.py.
BOOT_SECONDS=garbage STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "garbage BOOT_SECONDS refused early" 2 "qemu-boot: FAIL: BOOT_SECONDS=garbage is not a non-negative number of seconds"
BOOT_SECONDS=-5 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "negative BOOT_SECONDS refused early" 2 "qemu-boot: FAIL: BOOT_SECONDS=-5 is not a non-negative number of seconds"
BOOT_SECONDS=nan STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "nan BOOT_SECONDS refused early" 2 "qemu-boot: FAIL: BOOT_SECONDS=nan is not a non-negative number of seconds"
BOOT_SECONDS=999999999999999999999999 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "huge BOOT_SECONDS refused early" 2 "qemu-boot: FAIL: BOOT_SECONDS=999999999999999999999999 is not a non-negative number of seconds"
SMP=garbage STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "garbage SMP refused early" 2 "qemu-boot: FAIL: SMP=garbage is not a CPU count in 1..64"
SMP=0 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "zero SMP refused early" 2 "qemu-boot: FAIL: SMP=0 is not a CPU count in 1..64"
ADT_CPUS=garbage STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "garbage ADT_CPUS refused early" 2 "qemu-boot: FAIL: ADT_CPUS=garbage is not a CPU count in 1..64"
PANIC_PA=garbage STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "garbage PANIC_PA refused early" 2 "qemu-boot: FAIL: PANIC_PA=garbage is not a page-aligned panic region inside guest RAM"
PANIC_PA=0 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "zero PANIC_PA refused early" 2 "qemu-boot: FAIL: PANIC_PA=0 is not a page-aligned panic region inside guest RAM"
PANIC_PA=0x51000100 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "unaligned PANIC_PA refused early" 2 "qemu-boot: FAIL: PANIC_PA=0x51000100 is not a page-aligned panic region inside guest RAM"
PANIC_PA=0x80000000 STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "PANIC_PA at the RAM top refused early" 2 "qemu-boot: FAIL: PANIC_PA=0x80000000 is not a page-aligned panic region inside guest RAM"
WINDOW_BASE=garbage STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "garbage WINDOW_BASE refused early" 2 "qemu-boot: FAIL: WINDOW_BASE=garbage is not a valid window base"
WINDOW_SIZE=" 8" STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "spaced WINDOW_SIZE refused early" 2 "qemu-boot: FAIL: WINDOW_SIZE= 8 is not a valid window size"
NVRAM_SIZE=garbage STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "garbage NVRAM_SIZE refused early" 2 "qemu-boot: FAIL: NVRAM_SIZE=garbage is not a bank size in 0..4294967295"
VIDEO_PA=garbage STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "garbage VIDEO_PA refused early" 2 "qemu-boot: FAIL: VIDEO_PA=garbage is not a valid framebuffer address (0 disables)"
# Arguments are ignored nowhere: --help and positionals refuse rc2.
# expect_boot_refusal runs boot.sh with no arguments, so pin these two
# inline for the exact rc and stderr line.
_rc=0
OUT="$out/bootprobe" STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    "$here/boot.sh" --help >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
if [ "$_rc" != 2 ] || ! grep -qxF "qemu-boot: usage: boot.sh (no arguments; set BOOT_SECONDS/SMP/ADT_CPUS/CMDLINE/ADT_FILE/VIDEO_PA/PANIC_PA/WINDOW_BASE/WINDOW_SIZE/QEMU_MEM/NVRAM_SIZE/KEEP in the environment)" "$out/bootprobe.err"; then
    echo "qemu-load: FAIL: boot.sh --help gave rc=$_rc without the usage refusal" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
fi
echo "qemu-load: pass: boot.sh --help refused rc2 by name"
_rc=0
OUT="$out/bootprobe" STUB_BIN="$out/stub1.bin" PA1Q_KERNEL="$out/fake.macho" \
    "$here/boot.sh" some-positional >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
if [ "$_rc" != 2 ] || ! grep -qxF "qemu-boot: usage: boot.sh (no arguments; set BOOT_SECONDS/SMP/ADT_CPUS/CMDLINE/ADT_FILE/VIDEO_PA/PANIC_PA/WINDOW_BASE/WINDOW_SIZE/QEMU_MEM/NVRAM_SIZE/KEEP in the environment)" "$out/bootprobe.err"; then
    echo "qemu-load: FAIL: boot.sh with a positional gave rc=$_rc without the usage refusal" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
fi
echo "qemu-load: pass: boot.sh with a positional refused rc2 by name"
unset BOOT_SECONDS SMP ADT_CPUS PANIC_PA WINDOW_BASE WINDOW_SIZE NVRAM_SIZE VIDEO_PA
# Guard precedence and emptiness: the stub gate runs before the ADT_FILE
# guards, and an empty PANIC_PA is not an explicit PANIC_PA.
STUB_BIN="$out/stubbig.bin" ADT_FILE="$out/virt.adt" NVRAM_SIZE=0 PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "stub gate precedes the ADT guards" 1 "qemu-boot: FAIL: $out/stubbig.bin is 4097 bytes, not 1..4096 (one page)"
PANIC_PA= ADT_FILE="$out/virt.adt" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "empty PANIC_PA is not explicit" 2 "qemu-boot: FAIL: ADT_FILE with no explicit PANIC_PA; set PANIC_PA to the fixed tree's pram PA, or drop ADT_FILE"
# The stale work dir survives an ADT-guard refusal: the clear runs after
# the last by-name refusal (tools, kernel, stub, guards), so a refused
# run destroys nothing, while a run that proceeds still starts from a
# fresh dir cleared before anything consumes it.
mkdir -p "$out/bootprobe/boot"
printf 'stale' > "$out/bootprobe/boot/stale.txt"
ADT_FILE="$out/virt.adt" NVRAM_SIZE=0 PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "NVRAM_SIZE guard before the work-dir clear" 2 "qemu-boot: FAIL: NVRAM_SIZE=0 has no effect with ADT_FILE (the tree is fixed); unset NVRAM_SIZE or drop ADT_FILE"
[ -e "$out/bootprobe/boot/stale.txt" ] || {
    echo "qemu-load: FAIL: a guard refusal destroyed the stale boot work dir" >&2
    exit 1
}
echo "qemu-load: pass: the stale boot work dir survives a guard refusal"
# Two missing tools name the first in loop order (host cc before qemu).
CC="$out/no-cc" QEMU="$out/no-qemu" PA1Q_KERNEL="$out/fake.macho" STUB_BIN="$out/stub0.bin" \
    expect_boot_refusal "first missing tool named" 1 "qemu-boot: missing $out/no-cc"
unset CC QEMU PANIC_PA
ADT_FILE="$out/virt.adt" NVRAM_SIZE=0 PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "NVRAM_SIZE with ADT_FILE refused" 2 "qemu-boot: FAIL: NVRAM_SIZE=0 has no effect with ADT_FILE (the tree is fixed); unset NVRAM_SIZE or drop ADT_FILE"
ADT_FILE="$out/virt.adt" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "ADT_FILE without PANIC_PA refused" 2 "qemu-boot: FAIL: ADT_FILE with no explicit PANIC_PA; set PANIC_PA to the fixed tree's pram PA, or drop ADT_FILE"
# Missing tool/kernel/stub refuse by name before anything is prepared:
# without these, the first cp/wc failure masks which input is absent.
QEMU="$out/no-qemu" PA1Q_KERNEL="$out/fake.macho" STUB_BIN="$out/stub0.bin" \
    expect_boot_refusal "missing qemu refused" 1 "qemu-boot: missing $out/no-qemu"
CC="$out/no-cc" QEMU="$qemu" PA1Q_KERNEL="$out/fake.macho" STUB_BIN="$out/stub0.bin" \
    expect_boot_refusal "missing host cc refused" 1 "qemu-boot: missing $out/no-cc"
CROSS_CC="$out/no-cross-cc" CC="$cc" QEMU="$qemu" PA1Q_KERNEL="$out/fake.macho" STUB_BIN="$out/stub0.bin" \
    expect_boot_refusal "missing cross cc refused" 1 "qemu-boot: missing $out/no-cross-cc"
CROSS_LD="$out/no-cross-ld" CROSS_CC="$cross_cc" CC="$cc" QEMU="$qemu" PA1Q_KERNEL="$out/fake.macho" STUB_BIN="$out/stub0.bin" \
    expect_boot_refusal "missing cross ld refused" 1 "qemu-boot: missing $out/no-cross-ld"
PA1Q_KERNEL="$out/no-kernel.macho" STUB_BIN="$out/stub0.bin" \
    expect_boot_refusal "missing kernel refused" 1 "qemu-boot: missing kernel $out/no-kernel.macho"
# A directory named as the kernel is missing, not present: the -f test,
# not -e, is what refuses it by name before any cp.
PA1Q_KERNEL="$out" STUB_BIN="$out/stub0.bin" \
    expect_boot_refusal "directory kernel refused as missing" 1 "qemu-boot: missing kernel $out"
STUB_BIN="$out/no-stub.bin" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "missing stub refused" 1 "qemu-boot: missing $out/no-stub.bin (run injector/build.sh)"
# A directory named as the stub is missing, not present: the -f test,
# not -e, refuses it by name before wc ever sees it.
mkdir -p "$out/stubdir"
STUB_BIN="$out/stubdir" PA1Q_KERNEL="$out/fake.macho" \
    expect_boot_refusal "directory stub refused as missing" 1 "qemu-boot: missing $out/stubdir (run injector/build.sh)"
# prepare.py diagnostics stay on boot.sh's stderr: prepare.log takes
# stdout only, so a truncated kernel names itself on stderr and the
# log stays empty (a 2>&1 on the prepare line inverts both channels).
rm -rf "$out/bootprobe"
_rc=0
KEEP=1 STUB_BIN="$out/stub4096.bin" PA1Q_KERNEL="$out/fake.macho" \
    OUT="$out/bootprobe" "$here/boot.sh" >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
if [ "$_rc" != 1 ] || [ -s "$out/bootprobe/boot/prepare.log" ] || \
   ! grep -qxF "$out/bootprobe/boot/kernel.macho: truncated or malformed Mach-O (unpack_from requires a buffer of at least 28 bytes for unpacking 28 bytes at offset 0 (actual buffer size is 12))" "$out/bootprobe.err"; then
    echo "qemu-load: FAIL: a truncated kernel gave rc=$_rc or prepare diagnostics moved channel" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
fi
echo "qemu-load: pass: prepare diagnostics stay on boot.sh stderr, prepare.log is stdout only"
# python3 is the loop's bare-name entry: a PATH holding only dirname (the
# one external command boot.sh runs before the loop) refuses it by name.
# Inline rather than expect_boot_refusal: a PATH prefix on a function
# would persist into the rest of the suite.
mkdir -p "$out/nopython3-bin"
ln -sf "$(command -v dirname)" "$out/nopython3-bin/dirname"
_oldpath=$PATH
_rc=0
PATH="$out/nopython3-bin" CC="$cc" CROSS_CC="$cross_cc" CROSS_LD="$cross_ld" \
    QEMU="$qemu" PA1Q_KERNEL="$out/fake.macho" STUB_BIN="$out/stub0.bin" \
    "$here/boot.sh" >"$out/nopython3.out" 2>"$out/nopython3.err" || _rc=$?
PATH="$_oldpath"
if [ "$_rc" != 1 ] || ! grep -qxF "qemu-boot: missing python3" "$out/nopython3.err"; then
    echo "qemu-load: FAIL: a missing python3 gave rc=$_rc without its refusal" >&2
    cat "$out/nopython3.err" >&2
    exit 1
fi
echo "qemu-load: pass: a missing python3 is refused by name"
# head is a later external (the window-prefix cut): without the guard
# it surfaced as a bare 127 after the load had already run.
mkdir -p "$out/noheadmode-bin"
for _t in dirname python3 wc tr cp mkdir rm head; do
    [ "$_t" = head ] && continue
    ln -sf "$(command -v "$_t")" "$out/noheadmode-bin/$_t" || { echo "qemu-load: FAIL: cannot farm $_t" >&2; exit 1; }
done
for _t in "$cc" "$cross_cc" "$cross_ld" "$qemu"; do
    ln -sf "$(command -v "$_t")" "$out/noheadmode-bin/${_t##*/}" || { echo "qemu-load: FAIL: cannot farm $_t" >&2; exit 1; }
done
_oldpath=$PATH
_rc=0
PATH="$out/noheadmode-bin" CC="$cc" CROSS_CC="$cross_cc" CROSS_LD="$cross_ld" \
    QEMU="$qemu" PA1Q_KERNEL="$out/fake.macho" STUB_BIN="$out/stub0.bin" \
    "$here/boot.sh" >"$out/nohead.out" 2>"$out/nohead.err" || _rc=$?
PATH="$_oldpath"
if [ "$_rc" != 1 ] || ! grep -qxF "qemu-boot: missing head" "$out/nohead.err"; then
    echo "qemu-load: FAIL: a missing head gave rc=$_rc without its refusal" >&2
    cat "$out/nohead.err" >&2
    exit 1
fi
echo "qemu-load: pass: a missing head is refused by name"
# dirname is boot.sh's first external: a PATH without it refuses by
# name at the pre-guard, never a bare 127 before the tool loop.
mkdir -p "$out/nodirname-bin"
_oldpath=$PATH
_rc=0
PATH="$out/nodirname-bin" CC="$cc" CROSS_CC="$cross_cc" CROSS_LD="$cross_ld" \
    QEMU="$qemu" PA1Q_KERNEL="$out/fake.macho" STUB_BIN="$out/stub0.bin" \
    "$here/boot.sh" >"$out/nodirname.out" 2>"$out/nodirname.err" || _rc=$?
PATH="$_oldpath"
if [ "$_rc" != 1 ] || ! grep -qxF "qemu-boot: missing dirname" "$out/nodirname.err"; then
    echo "qemu-load: FAIL: a missing dirname gave rc=$_rc without its refusal" >&2
    cat "$out/nodirname.err" >&2
    exit 1
fi
echo "qemu-load: pass: a missing dirname is refused by name"
# The kernel default is the repo out/ path: an empty PA1Q_KERNEL picks
# it and names it when absent (skipped where a built kernel sits there).
_default_kernel="$(cd "$here/../.." && pwd)/out/kernel/pa1q-kernel.macho"
if [ ! -f "$_default_kernel" ]; then
    PA1Q_KERNEL= STUB_BIN="$out/stub0.bin" \
        expect_boot_refusal "default kernel path named" 1 "qemu-boot: missing kernel $_default_kernel"
else
    echo "qemu-load: pass: default kernel path case skipped (a built kernel is present)"
fi
unset STUB_BIN ADT_FILE NVRAM_SIZE PANIC_PA QEMU CC CROSS_CC CROSS_LD PA1Q_KERNEL

# The inline ADT cpu-count check: a fixed tree naming a different cpu
# count than ADT_CPUS fails by name after preparation, before any boot.
_rc=0
ADT_FILE="$out/virt.adt" PANIC_PA=0x51000000 ADT_CPUS=8 BOOT_SECONDS=0 \
    OUT="$out/bootprobe" PA1Q_KERNEL="$kernel" "$here/boot.sh" \
    >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
if [ "$_rc" != 1 ] || ! grep -q 'qemu-boot: FAIL: the ADT has' "$out/bootprobe.err" \
        || ! grep -q 'waiting CPUs, want 1 and 7' "$out/bootprobe.err"; then
    echo "qemu-load: FAIL: a cpu-count mismatched ADT_FILE gave rc=$_rc without the count refusal" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
fi
echo "qemu-load: pass: a cpu-count mismatched ADT_FILE is refused by name"
# The refusal line's counts are running-then-waiting, exactly: count the
# tree independently and compare the whole line (a swapped format would
# print the waiting count first and slip past substring greps).
_rcount=$(python3 -c 'import sys; raw = open(sys.argv[1], "rb").read(); print(raw.count(b"running\0"))' "$out/virt.adt")
_wcount=$(python3 -c 'import sys; raw = open(sys.argv[1], "rb").read(); print(raw.count(b"waiting\0"))' "$out/virt.adt")
grep -qxF "qemu-boot: FAIL: the ADT has $_rcount running and $_wcount waiting CPUs, want 1 and 7" "$out/bootprobe.err" || {
    echo "qemu-load: FAIL: the cpu-count refusal line is not exact (tree $_rcount/$_wcount)" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
}
echo "qemu-load: pass: the cpu-count refusal line is exact"
# The refusal is the whole run: exactly that one stderr line, and the
# loader never ran (an exit-0 checker would print the line, continue
# into load/QEMU, and still fail rc1 later under a different name).
[ "$(wc -l <"$out/bootprobe.err" | tr -d ' ')" = 1 ] || {
    echo "qemu-load: FAIL: the cpu-count refusal is not the only stderr line" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
}
[ ! -e "$out/bootprobe/boot/load.log" ] || {
    echo "qemu-load: FAIL: the loader ran past a refused cpu count" >&2
    exit 1
}
echo "qemu-load: pass: a refused cpu count stops before the loader, one line only"

# boot.sh compiles its load/virt-dt tools with -Werror: a wrapper cc that
# turns a warning into a failure only when -Werror reaches it pins the
# flag; without it the warning would compile straight past the gate.
cc_abs=$(command -v "$cc")
cat > "$out/fake-cc" <<EOF
#!/bin/sh
if [ -n "\${FAKE_CC_ARGV:-}" ]; then printf '%s\n' "\$@" >> "\$FAKE_CC_ARGV"; fi
for a in "\$@"; do
    if [ "\$a" = "-Werror" ] && [ -n "\${FAKE_CC_WARN:-}" ]; then
        echo "fake-cc: synthetic warning" >&2
        exit 1
    fi
done
exec $cc_abs "\$@"
EOF
chmod +x "$out/fake-cc"
rm -f "$out/fake-cc-argv.txt"
_rc=0
FAKE_CC_WARN=1 FAKE_CC_ARGV="$out/fake-cc-argv.txt" CC="$out/fake-cc" PA1Q_KERNEL="$kernel" \
    OUT="$out/bootprobe" "$here/boot.sh" >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
for _flag in "-std=c11" "-O2" "-Wall" "-Wextra" "-Werror"; do
    grep -qxF -- "$_flag" "$out/fake-cc-argv.txt" || {
        echo "qemu-load: FAIL: boot.sh tool builds lack the $_flag flag" >&2
        exit 1
    }
done
echo "qemu-load: pass: boot.sh tool builds carry -std=c11 -O2 -Wall -Wextra -Werror"
if [ "$_rc" != 1 ] || ! grep -qxF "fake-cc: synthetic warning" "$out/bootprobe.err"; then
    echo "qemu-load: FAIL: a warning under -Werror gave rc=$_rc without the warning diagnostic" >&2
    cat "$out/bootprobe.err" >&2
    exit 1
fi
echo "qemu-load: pass: boot.sh builds its tools with -Werror"
unset FAKE_CC_WARN

# boot.sh end to end under a fake QEMU: the monitor socket serves the
# dumps the checker expects, so argv, the VIDEO_PA=0 unset of an
# inherited PA1Q_VIDEO, the deliberate-panic channels and a nonzero
# QEMU exit are pinned without a guest. Skipped on the self-invoked
# panic-log run below, which would otherwise recurse through here.
if [ -z "${PA1Q_QEMU_PROBE_DONE:-}" ]; then
    cat > "$out/fake-qemu" <<'FAKEEOF'
#!/usr/bin/env python3
import array, os, re, socket, sys

argv = sys.argv[1:]
if os.environ.get('FAKE_QEMU_ARGV'):
    open(os.environ['FAKE_QEMU_ARGV'], 'w').write('\n'.join(argv) + '\n')
if os.environ.get('FAKE_QEMU_STDERR'):
    print(os.environ['FAKE_QEMU_STDERR'], file=sys.stderr)
if os.environ.get('FAKE_QEMU_STDOUT'):
    print(os.environ['FAKE_QEMU_STDOUT'])
mon = None
for i, a in enumerate(argv):
    if a == '-monitor' and argv[i + 1].startswith('unix:'):
        mon = argv[i + 1][5:].split(',')[0]
if os.environ.get('FAKE_QEMU_DELAY_BIND'):
    import time
    if os.environ.get('FAKE_QEMU_PIDFILE'):
        open(os.environ['FAKE_QEMU_PIDFILE'], 'w').write(str(os.getpid()))
    time.sleep(float(os.environ['FAKE_QEMU_DELAY_BIND']))
if os.environ.get('FAKE_QEMU_TRAP_TERM'):
    # Bind then close the monitor socket like the stall fake, but trap
    # SIGTERM and record the signal number: a kill -9 EXIT trap leaves
    # no markfile, the plain kill writes 15.
    import signal, time
    _tmark = os.environ['FAKE_QEMU_TRAP_TERM']
    def _on_term(signum, frame):
        open(_tmark, 'w').write(str(signum))
        os._exit(0)
    signal.signal(signal.SIGTERM, _on_term)
    _t = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    _t.bind(mon)
    _t.close()
    if os.environ.get('FAKE_QEMU_PIDFILE'):
        open(os.environ['FAKE_QEMU_PIDFILE'], 'w').write(str(os.getpid()))
    time.sleep(60)
    sys.exit(0)
if os.environ.get('FAKE_QEMU_STALL'):
    # Bind then close the monitor socket and sleep holding nothing: the
    # client's connect is refused at once, so boot.sh exits while this
    # process is still alive for its traps to kill.
    import time
    stall = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    stall.bind(mon)
    stall.close()
    open(os.environ['FAKE_QEMU_STALL'], 'w').write(str(os.getpid()))
    time.sleep(60)
    sys.exit(0)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(mon)
srv.listen(1)
conn, _ = srv.accept()
_prebuf = b''
if os.environ.get('FAKE_QEMU_SPLIT_PROMPT'):
    # Send the greeting in two pieces. The client pipelines its first
    # command before reading any prompt, so read exactly that one line
    # (byte at a time, leaving anything later buffered), then probe:
    # a client acting on the first chunk (while not data) sends its
    # second command into the pause; a client waiting for the whole
    # prompt sends nothing more.
    import select, time
    conn.sendall(b'(qe')
    while b'\n' not in _prebuf:
        _prebuf += conn.recv(1)
    _r, _, _ = select.select([conn], [], [], 1.0)
    open(os.environ['FAKE_QEMU_SPLIT_PROMPT'], 'w').write('EARLY-CMD' if _r else 'NO-EARLY')
    conn.sendall(b'mu) ')
else:
    conn.sendall(b'(qemu) ')
if os.environ.get('FAKE_QEMU_CLOSE'):
    conn.close()
    sys.exit(0)
LOG = [
    '[    0.000000]: Darwin Kernel Version 23.0.0',
    "[    0.100000]: didn't extract panic log",
    '[    0.200000]: corecrypto_kext_start completed successfully',
    '[    0.300000]: all tests PASSED',
    '[    0.500000]: bsd_autoconf: calling kminit',
]
commands = []
buf = _prebuf
while True:
    # Line-buffered: the client can run ahead of us and coalesce several
    # commands into one recv; treating that blob as one line would match
    # only the first pmemsave and silently drop the rest.
    while b'\n' not in buf:
        chunk = conn.recv(65536)
        if not chunk:
            break
        buf += chunk
    if b'\n' not in buf:
        break
    raw_line, buf = buf.split(b'\n', 1)
    line = raw_line.decode('latin1').strip()
    commands.append(line)
    m = re.match(r'pmemsave\s+\S+\s+(\S+)\s+"([^"]+)"', line)
    if m:
        size = int(m.group(1), 0)
        path = m.group(2)
        name = os.path.basename(path)
        if name == 'dump.bin':
            out = ('\n'.join(LOG) + '\n').encode('latin1')
            out = out + b'\0' * max(0, size - len(out))
        elif name == 'video.bin':
            words = array.array('I', bytes(size))
            if os.environ.get('FAKE_VIDEO_MODE') == 'bands':
                for i in range(12000):
                    words[i] = 0xffff4040
            elif os.environ.get('FAKE_VIDEO_MODE') == 'blank':
                for i in range(len(words)):
                    words[i] = 0xff000000
            else:
                for i in range(len(words)):
                    words[i] = 0xff000000
                for i in range(432000, 434000):
                    words[i] = 0xffffffff
            out = words.tobytes()
        elif name == 'panic.bin':
            out = bytearray(size)
            if os.environ.get('FAKE_PANIC_MODE') == 'deliberate':
                text = b'panic log NVRAM size is 0 bytes, possibly due to bad config\n'
                out[:len(text)] = text
            out = bytes(out)
        else:
            out = bytes(size)
        open(path, 'wb').write(out)
    try:
        conn.sendall(b'(qemu) ')
    except BrokenPipeError:
        pass
    if line == 'quit':
        break
if os.environ.get('FAKE_QEMU_CMDS'):
    open(os.environ['FAKE_QEMU_CMDS'], 'w').write('\n'.join(commands) + '\n')
sys.exit(int(os.environ.get('FAKE_QEMU_EXIT', '0')))
FAKEEOF
    chmod +x "$out/fake-qemu"
    expect_fake_boot() { # NAME WANT_RC WANT_NEEDLE(combined stdout+stderr)
        _name=$1; _want_rc=$2; _needle=$3
        rm -rf "$out/fakeboot"
        _rc=0
        BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
            PA1Q_KERNEL="$kernel" "$here/boot.sh" \
            >"$out/fakeboot.out" 2>"$out/fakeboot.err" || _rc=$?
        cat "$out/fakeboot.out" "$out/fakeboot.err" > "$out/fakeboot.all"
        if [ "$_rc" != "$_want_rc" ] || ! grep -qF -- "$_needle" "$out/fakeboot.all"; then
            echo "qemu-load: FAIL: fake boot $_name gave rc=$_rc (want $_want_rc: $_needle)" >&2
            cat "$out/fakeboot.all" >&2
            exit 1
        fi
        echo "qemu-load: pass: fake boot $_name"
    }
    export FAKE_QEMU_ARGV="$out/fake-argv.txt" FAKE_QEMU_CMDS="$out/fake-cmds.txt"
    expect_fake_boot "happy framebuffer boot" 0 "pass: text console painted"
    for want in "-kernel" "loader,file=$out/fakeboot/boot/window-prefix.bin,addr=0x60000000,force-raw=on" \
                "loader,file=$out/fakeboot/boot/funk.bin,addr=0x51000000,force-raw=on" \
                "-m" "1024" "-smp" "8" "-cpu" "cortex-a710" \
                "-nic" "none" "-serial" "file:$out/fakeboot/boot/serial.log" \
                "-display" "none" "-no-reboot" "-accel" "tcg" \
                "-d" "int" "-D" "$out/fakeboot/boot/trace.log" \
                "virt,virtualization=on,secure=off,gic-version=3"
    do
        grep -qxF -- "$want" "$out/fake-argv.txt" || {
            echo "qemu-load: FAIL: fake QEMU argv lacks exact entry: $want" >&2
            exit 1
        }
    done
    stub_addr=$(sed -n 's/.*stub\.bin,addr=\([0-9]*\).*/\1/p' "$out/fake-argv.txt")
    need_val=$(sed -n 's/^NEED=0x\([0-9a-f]*\)$/\1/p' "$out/fakeboot/boot/layout.env")
    if [ -z "$stub_addr" ] || [ -z "$need_val" ] \
            || [ "$stub_addr" != $((0x60000000 + 0x$need_val - 0x1000)) ]; then
        echo "qemu-load: FAIL: fake QEMU stub loader addr '$stub_addr' is not WINDOW_BASE+NEED-0x1000" >&2
        exit 1
    fi
    echo "qemu-load: pass: fake QEMU argv pins (kernel, loaders, cpu, mem, smp)"
    # The monitor conversation itself, exactly: window dump at the claim
    # base with the layout NEED size, the 2 MiB video dump at the default
    # VIDEO_PA, the panic-size dump at the default PANIC_PA, then quit.
    # Dropping ,nowait, swapping the -kernel image, losing force-raw on
    # the stub loader, or resizing any dump changes one of these lines.
    grep -qxF "unix:$out/fakeboot/boot/mon,server,nowait" "$out/fake-argv.txt" || {
        echo "qemu-load: FAIL: the monitor entry lost ,nowait or its socket path" >&2
        exit 1
    }
    _kimg=$(grep -A1 -xF -- "-kernel" "$out/fake-argv.txt" | sed -n '2p')
    [ "$_kimg" = "$out/fakeboot/boot/host.elf" ] || {
        echo "qemu-load: FAIL: -kernel names '$_kimg', not the built host.elf" >&2
        exit 1
    }
    grep -qxF "loader,file=$out/fakeboot/boot/stub.bin,addr=$stub_addr,force-raw=on" "$out/fake-argv.txt" || {
        echo "qemu-load: FAIL: the stub loader entry is not exact (force-raw/addr)" >&2
        exit 1
    }
    {
        printf 'pmemsave 0x60000000 0x%s "%s"\n' "$need_val" "$out/fakeboot/boot/dump.bin"
        printf 'pmemsave 0x50000000 0x200000 "%s"\n' "$out/fakeboot/boot/video.bin"
        printf 'pmemsave 0x51000000 0x80000 "%s"\n' "$out/fakeboot/boot/panic.bin"
        printf 'quit\n'
    } > "$out/fake-cmds-want.txt"
    cmp -s "$out/fake-cmds-want.txt" "$out/fake-cmds.txt" || {
        echo "qemu-load: FAIL: the monitor cmds are not the exact four lines" >&2
        diff "$out/fake-cmds-want.txt" "$out/fake-cmds.txt" >&2
        exit 1
    }
    echo "qemu-load: pass: monitor entry, -kernel image, stub loader and dump cmds exact"
    # The run's logs land in the work dir as files (prepare/load/qemu
    # stderr), and the default KEEP=0 cleanup removes exactly the four
    # big dumps, nothing else.
    for f in prepare.log load.log qemu.stderr panic.bin; do
        [ -f "$out/fakeboot/boot/$f" ] || {
            echo "qemu-load: FAIL: fake boot left no $f in the work dir" >&2; exit 1; }
    done
    for f in window.bin window-prefix.bin dump.bin video.bin; do
        [ ! -e "$out/fakeboot/boot/$f" ] || {
            echo "qemu-load: FAIL: the default cleanup kept $f" >&2; exit 1; }
    done
    grep -qxF "WINDOW_SIZE=0x4000000" "$out/fakeboot/boot/layout.env" || {
        echo "qemu-load: FAIL: the default WINDOW_SIZE is not 0x4000000 in layout.env" >&2; exit 1; }
    echo "qemu-load: pass: default cleanup removes the dumps and keeps the logs"
    # Round-5: a check-boot refusal propagates as boot.sh's rc1 (the
    # restored set -e after wait is the only propagation path): a blank
    # frame fails the checker and must fail the boot by name. (Placed
    # after the cleanup asserts: the failed run keeps its dumps.)
    _rc=0
    FAKE_VIDEO_MODE=blank BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" \
        >"$out/blankboot.out" 2>"$out/blankboot.err" || _rc=$?
    if [ "$_rc" != 1 ] || ! grep -qF -- "qemu-boot: FAIL: the text console stopped painting (0 white glyph words" "$out/blankboot.err"; then
        echo "qemu-load: FAIL: a blank frame gave rc=$_rc (want rc1 checker refusal)" >&2
        cat "$out/blankboot.out" "$out/blankboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: a check-boot refusal fails the boot rc1"
    # KEEP is the exact string "1": KEEP=01 cleans up like the default.
    KEEP=01 expect_fake_boot "KEEP=01 cleans up like the default" 0 "pass: text console painted"
    for f in window.bin dump.bin video.bin; do
        [ ! -e "$out/fakeboot/boot/$f" ] || {
            echo "qemu-load: FAIL: KEEP=01 kept $f (KEEP is not the string 1)" >&2; exit 1; }
    done
    grep -qF "kept $out/fakeboot/boot" "$out/fakeboot.all" && {
        echo "qemu-load: FAIL: KEEP=01 announced kept dumps" >&2; exit 1; }
    echo "qemu-load: pass: KEEP=01 cleans up (only the exact string 1 keeps)"
    unset KEEP
    # KEEP=1 keeps every dump and says so; the kept window carries the
    # default CMDLINE, and the generated tree names eight CPUs (the SMP
    # default) and the full-size NVRAM bank.
    KEEP=1 expect_fake_boot "KEEP=1 keeps the dumps" 0 "qemu-boot: kept $out/fakeboot/boot"
    unset KEEP
    # The seal/refill step really ran: its log is kept, nonempty and
    # ends in the HMAC verdict, and its sidecar sits beside the kept
    # kernel. (Byte-identity against the input copy cannot prove
    # this: prepare.py is idempotent, so an already-sealed input
    # legitimately copies byte for byte.)
    grep -q "POST HMAC matches" "$out/fakeboot/boot/prepare.log" || {
        echo "qemu-load: FAIL: prepare.log has no HMAC verdict (prepare.py did not run)" >&2; exit 1; }
    [ -s "$out/fakeboot/boot/kernel.macho.prepare.json" ] || {
        echo "qemu-load: FAIL: the prepare sidecar is missing (prepare.py did not run)" >&2; exit 1; }
    echo "qemu-load: pass: the booted kernel is prepare.py output with its log kept"
    for f in window.bin window-prefix.bin dump.bin video.bin; do
        [ -f "$out/fakeboot/boot/$f" ] || {
            echo "qemu-load: FAIL: KEEP=1 lost $f" >&2; exit 1; }
    done
    grep -a -qF -- "-v serial=0 debug=0x14e" "$out/fakeboot/boot/window.bin" || {
        echo "qemu-load: FAIL: the default CMDLINE is not in the loaded window" >&2; exit 1; }
    "$out/adt-check" --parse "$out/fakeboot/boot/virt.adt" >"$out/keep-tree.txt" || {
        echo "qemu-load: FAIL: adt-check cannot parse the kept tree" >&2; exit 1; }
    grep -qxF "/device-tree/cpus/cpu7" "$out/keep-tree.txt" || {
        echo "qemu-load: FAIL: the generated tree has no cpu7 (ADT_CPUS default)" >&2; exit 1; }
    grep -qxF "/device-tree/cpus/cpu8" "$out/keep-tree.txt" && {
        echo "qemu-load: FAIL: the generated tree names a ninth CPU" >&2; exit 1; }
    v=$("$out/adt-check" --prop "$out/fakeboot/boot/virt.adt" /device-tree/chosen nvram-bank-size)
    [ "$v" = "0x2000" ] || {
        echo "qemu-load: FAIL: the default nvram-bank-size read back '$v', want 0x2000" >&2; exit 1; }
    echo "qemu-load: pass: KEEP=1 keeps dumps; default CMDLINE, 8-CPU tree and NVRAM bank pinned"
    # The kept small artifacts pin boot.sh's literal seams: the FUNK
    # bytes at the panic PA, the window prefix as exactly the first
    # NEED-0x1000 bytes of the window, and the generated tree's
    # virt-dt plumbing (--memory, --dram-size, panic size, pram reg).
    printf 'KNUF' > "$out/funk-want.bin"
    cmp -s "$out/funk-want.bin" "$out/fakeboot/boot/funk.bin" || {
        echo "qemu-load: FAIL: the kept funk.bin is not exactly KNUF" >&2; exit 1; }
    _prefix_bytes=$(wc -c < "$out/fakeboot/boot/window-prefix.bin" | tr -d ' ')
    [ "$_prefix_bytes" = $((0x$need_val - 4096)) ] || {
        echo "qemu-load: FAIL: window-prefix.bin is $_prefix_bytes bytes, want NEED-4096" >&2; exit 1; }
    head -c $((0x$need_val - 4096)) "$out/fakeboot/boot/window.bin" > "$out/prefix-want.bin"
    cmp -s "$out/prefix-want.bin" "$out/fakeboot/boot/window-prefix.bin" || {
        echo "qemu-load: FAIL: window-prefix.bin is not the first NEED-4096 window bytes" >&2; exit 1; }
    for _want in "dram-size 0x40000000" "darwinboot-memory-size 0x10000000" \
                 "embedded-panic-log-size 0x80000"; do
        _prop=${_want%% *}; _wantv=${_want##* }
        v=$("$out/adt-check" --prop "$out/fakeboot/boot/virt.adt" /device-tree/chosen "$_prop") || {
            echo "qemu-load: FAIL: adt-check --prop $_prop failed on the kept tree" >&2; exit 1; }
        [ "$v" = "$_wantv" ] || {
            echo "qemu-load: FAIL: kept tree $_prop read back '$v', want $_wantv (virt-dt plumbing)" >&2; exit 1; }
    done
    v=$("$out/adt-check" --prop "$out/fakeboot/boot/virt.adt" /device-tree/pram reg) || {
        echo "qemu-load: FAIL: adt-check --prop pram/reg failed on the kept tree" >&2; exit 1; }
    [ "$v" = "0x51000000 0x80000" ] || {
        echo "qemu-load: FAIL: kept tree pram/reg read back '$v', want the PANIC_PA default region" >&2; exit 1; }
    echo "qemu-load: pass: funk bytes, window prefix and generated-tree values pinned"
    # Host4 pins on the kept host.elf (the fake QEMU never executes it,
    # so only its link contract and disassembly are observable): entry
    # and LOAD paddr at the host.ld base, the literal pool carrying
    # WINDOW_VA (not WINDOW_SIZE) and STUB_PA, the L1 device entry's
    # AF bit, the UART TXFF poll, the mmu_on call, and the 8 KiB stack
    # above the L1 table.
    hostelf="$out/fakeboot/boot/host.elf"
    [ -f "$hostelf" ] || {
        echo "qemu-load: FAIL: KEEP=1 lost host.elf" >&2; exit 1; }
    "$readelf" -h "$hostelf" | grep -q "Entry point address:.*0x40080000" || {
        echo "qemu-load: FAIL: host.elf entry is not 0x40080000 (host.ld)" >&2; exit 1; }
    "$readelf" -lW "$hostelf" | grep -q "0x0000000040080000 0x0000000040080000" || {
        echo "qemu-load: FAIL: host.elf LOAD paddr is not 0x40080000" >&2; exit 1; }
    "$objdump" -d "$hostelf" >"$out/host.dis" || {
        echo "qemu-load: FAIL: objdump cannot disassemble host.elf" >&2; exit 1; }
    _winbase=$(sed -n 's/^WINDOW_BASE=//p' "$out/fakeboot/boot/layout.env")
    grep -qE "\.word[[:space:]]+${_winbase}$" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf pool lacks WINDOW_VA=${_winbase}" >&2; exit 1; }
    grep -qE "\.word[[:space:]]+0x$(printf '%x' "$stub_addr")$" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf pool lacks STUB_PA from the stub loader addr" >&2; exit 1; }
    grep -qF "mov	x1, #0x401" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf L1 device entry lost its AF bit (0x401)" >&2; exit 1; }
    grep -qE "\.word[[:space:]]+0x0*ff00$" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf pool lacks the MAIR value 0xff00" >&2; exit 1; }
    grep -Eq 'orr[[:space:]]+x1, x1, #0x1[[:space:]]*$' "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf SCTLR setup lost orr x1, x1, #0x1 (M bit)" >&2; exit 1; }
    # Round-11: the rest of the never-executed setup: SCTLR C and I
    # bits, the TCR and L1 RAM pool words, and UARTCR UARTEN|TXE|RXE.
    grep -Eq 'orr[[:space:]]+x1, x1, #0x4[[:space:]]*$' "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf SCTLR setup lost orr x1, x1, #0x4 (C bit)" >&2; exit 1; }
    grep -Eq 'orr[[:space:]]+x1, x1, #0x1000[[:space:]]*$' "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf SCTLR setup lost orr x1, x1, #0x1000 (I bit)" >&2; exit 1; }
    grep -qE "\.word[[:space:]]+0x0*803519$" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf pool lacks the TCR value 0x803519" >&2; exit 1; }
    grep -qE "\.word[[:space:]]+0x0*40000705$" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf pool lacks the L1 RAM entry 0x40000705" >&2; exit 1; }
    grep -qF "mov	w2, #0x301" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf UARTCR lost mov w2, #0x301 (UARTEN|TXE|RXE)" >&2; exit 1; }
    [ "$(grep -c 'tbnz	w11, #5' "$out/host.dis")" = 1 ] || {
        echo "qemu-load: FAIL: host.elf UART poll is not exactly one tbnz w11, #5" >&2; exit 1; }
    grep -q "bl.*<mmu_on>" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf never calls mmu_on" >&2; exit 1; }
    _stack_addr=$("$readelf" -sW "$hostelf" | awk '$8=="stack_top"{print $2}')
    _l1_addr=$("$readelf" -sW "$hostelf" | awk '$8=="l1_table"{print $2}')
    _stack_gap=$((0x$_stack_addr - 0x$_l1_addr))
    [ "$_stack_gap" = 8192 ] || {
        echo "qemu-load: FAIL: host.elf stack_top-l1_table is '$_stack_gap', want 8192" >&2; exit 1; }
    # The host's boot registers are boot.sh's own defines: ARGS_PA and
    # ENTRY_PA from layout.env must sit in the pool unswapped.
    _args_pa=$(sed -n 's/^ARGS_PA=//p' "$out/fakeboot/boot/layout.env")
    _entry_pa=$(sed -n 's/^ENTRY_PA=//p' "$out/fakeboot/boot/layout.env")
    grep -qE "\.word[[:space:]]+${_args_pa}$" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf pool lacks BOOT_ARGS_PA=${_args_pa}" >&2; exit 1; }
    grep -qE "\.word[[:space:]]+${_entry_pa}$" "$out/host.dis" || {
        echo "qemu-load: FAIL: host.elf pool lacks ENTRY_PA=${_entry_pa}" >&2; exit 1; }
    echo "qemu-load: pass: host.elf entry/LOAD/pool/UART/MMU/stack pins"
    # A custom STUB_BIN is copied byte for byte into the work dir the
    # loader device names: loading the default stub instead would leave
    # different bytes behind.
    printf 'pa1q-stub-pin\n' > "$out/custom-stub.bin"
    head -c 100 /dev/zero >> "$out/custom-stub.bin"
    STUB_BIN="$out/custom-stub.bin" expect_fake_boot "custom STUB_BIN boot" 0 "pass: text console painted"
    unset STUB_BIN
    cmp -s "$out/custom-stub.bin" "$out/fakeboot/boot/stub.bin" || {
        echo "qemu-load: FAIL: the booted stub differs from the custom STUB_BIN" >&2; exit 1; }
    echo "qemu-load: pass: a custom STUB_BIN is copied byte for byte"
    # Empty CROSS_CC/CROSS_LD/STUB_BIN default (:-, not -): an empty
    # tool name would refuse as `qemu-boot: missing ` before any boot.
    CROSS_CC= expect_fake_boot "empty CROSS_CC defaults to the cross gcc" 0 "pass: text console painted"
    unset CROSS_CC
    CROSS_LD= expect_fake_boot "empty CROSS_LD defaults to the cross ld" 0 "pass: text console painted"
    unset CROSS_LD
    STUB_BIN= expect_fake_boot "empty STUB_BIN defaults to the injector stub" 0 "pass: text console painted"
    unset STUB_BIN
    # The inherited PA1Q_VIDEO is in-window (0x61000000): if boot.sh did
    # not unset it, load.c refuses the overlap and this case fails. (The
    # old 0x50000000 equalled the default, so a missing unset passed.)
    VIDEO_PA=0 PA1Q_VIDEO=0x61000000 expect_fake_boot "VIDEO_PA=0 unsets inherited PA1Q_VIDEO" 0 "pass: kalloc, FIPS POST and BSD autoconf reached"
    grep -q 'video.bin' "$out/fake-cmds.txt" && {
        echo "qemu-load: FAIL: a headless fake boot still dumped a video region" >&2
        exit 1
    }
    echo "qemu-load: pass: headless fake boot dumps no video region"
    # Every zero spelling disables the framebuffer (0x0, 00), and a good
    # VIDEO_PA exports over an in-window inherited PA1Q_VIDEO.
    VIDEO_PA=0x0 expect_fake_boot "VIDEO_PA=0x0 is headless" 0 "pass: kalloc, FIPS POST and BSD autoconf reached"
    VIDEO_PA=00 expect_fake_boot "VIDEO_PA=00 is headless" 0 "pass: kalloc, FIPS POST and BSD autoconf reached"
    VIDEO_PA=0X0 expect_fake_boot "VIDEO_PA=0X0 is headless" 0 "pass: kalloc, FIPS POST and BSD autoconf reached"
    VIDEO_PA=0x expect_fake_boot "VIDEO_PA=0x is headless" 0 "pass: kalloc, FIPS POST and BSD autoconf reached"
    VIDEO_PA=0x50000000 PA1Q_VIDEO=0x61000000 expect_fake_boot "good VIDEO_PA overrides inherited PA1Q_VIDEO" 0 "pass: text console painted"
    # A framebuffer outside guest RAM (0x40000000..top for QEMU_MEM)
    # refuses in boot.sh after load, before QEMU starts: below the
    # base, and past the top with only the whole frame over (the bar
    # fits its block, so load.c accepts and this check refuses).
    VIDEO_PA=0x30000000 expect_fake_boot "framebuffer below guest RAM refused" 2 \
        "qemu-boot: FAIL: framebuffer 0x30000000+0x9a3f80 outside guest RAM (top 2147483648)"
    VIDEO_PA=0x7ff60000 expect_fake_boot "framebuffer past guest RAM top refused" 2 \
        "qemu-boot: FAIL: framebuffer 0x7ff60000+0x9a3f80 outside guest RAM (top 2147483648)"
    unset VIDEO_PA PA1Q_VIDEO
    # SMP and ADT_CPUS are separate knobs: the tree names ADT_CPUS CPUs
    # (defaulting to SMP) and the cpu-count check holds the tree to
    # ADT_CPUS, while -smp carries SMP. (Pin source so later unsets in
    # this block cannot leak a knob into the next case.)
    SMP=2 expect_fake_boot "SMP=2 alone boots a 2-CPU tree" 0 "pass: text console painted"
    _smp_argv=$(grep -A1 -xF -- "-smp" "$out/fake-argv.txt" | sed -n '2p')
    [ "$_smp_argv" = "2" ] || {
        echo "qemu-load: FAIL: SMP=2 gave -smp argv '$_smp_argv', want 2" >&2; exit 1; }
    "$out/adt-check" --parse "$out/fakeboot/boot/virt.adt" >"$out/keep-tree.txt" || {
        echo "qemu-load: FAIL: adt-check cannot parse the SMP=2 tree" >&2; exit 1; }
    grep -qxF "/device-tree/cpus/cpu1" "$out/keep-tree.txt" || {
        echo "qemu-load: FAIL: the SMP=2 tree has no cpu1 (ADT_CPUS did not follow SMP)" >&2; exit 1; }
    grep -qxF "/device-tree/cpus/cpu2" "$out/keep-tree.txt" && {
        echo "qemu-load: FAIL: the SMP=2 tree names a third CPU (ADT_CPUS default is not SMP)" >&2; exit 1; }
    echo "qemu-load: pass: SMP=2 steers -smp and defaults ADT_CPUS to 2"
    unset SMP
    KEEP=1 ADT_CPUS=2 SMP=8 expect_fake_boot "ADT_CPUS=2 with SMP=8 boots" 0 "pass: text console painted"
    unset KEEP ADT_CPUS SMP
    "$out/adt-check" --parse "$out/fakeboot/boot/virt.adt" >"$out/keep-tree.txt" || {
        echo "qemu-load: FAIL: adt-check cannot parse the ADT_CPUS=2 tree" >&2; exit 1; }
    grep -qxF "/device-tree/cpus/cpu1" "$out/keep-tree.txt" || {
        echo "qemu-load: FAIL: the ADT_CPUS=2 tree has no cpu1" >&2; exit 1; }
    grep -qxF "/device-tree/cpus/cpu2" "$out/keep-tree.txt" && {
        echo "qemu-load: FAIL: the ADT_CPUS=2 tree names a third CPU (check read SMP)" >&2; exit 1; }
    _smp_argv=$(grep -A1 -xF -- "-smp" "$out/fake-argv.txt" | sed -n '2p')
    [ "$_smp_argv" = "8" ] || {
        echo "qemu-load: FAIL: -smp argv is '$_smp_argv', want the SMP value 8" >&2; exit 1; }
    echo "qemu-load: pass: ADT_CPUS steers the tree and its check; SMP steers -smp"
    # ADT_CPUS is parsed base-0 on both sides: virt-dt (strtoull base 0)
    # and the inline checker (int(x, 0)) both take the 0x spelling.
    ADT_CPUS=0x2 expect_fake_boot "ADT_CPUS=0x2 boots a 2-CPU tree" 0 "pass: text console painted"
    unset ADT_CPUS
    # The remaining env knobs reach their sinks: CMDLINE into the loaded
    # window, QEMU_MEM into -m, WINDOW_BASE/WINDOW_SIZE into layout.env,
    # the loader addr and the dump, PANIC_PA into the funk loader addr,
    # the panic dump and the tree's pram reg.
    CMDLINE="-v custommarker" KEEP=1 expect_fake_boot "custom CMDLINE boot" 0 "pass: text console painted"
    unset CMDLINE KEEP
    grep -a -qF -- "-v custommarker" "$out/fakeboot/boot/window.bin" || {
        echo "qemu-load: FAIL: the custom CMDLINE is not in the loaded window" >&2; exit 1; }
    grep -a -qF -- "serial=0" "$out/fakeboot/boot/window.bin" && {
        echo "qemu-load: FAIL: the default CMDLINE survived a custom CMDLINE" >&2; exit 1; }
    echo "qemu-load: pass: a custom CMDLINE reaches the loaded window"
    QEMU_MEM=777 expect_fake_boot "QEMU_MEM=777 boot" 0 "pass: text console painted"
    unset QEMU_MEM
    _mem_argv=$(grep -A1 -xF -- "-m" "$out/fake-argv.txt" | sed -n '2p')
    [ "$_mem_argv" = "777" ] || {
        echo "qemu-load: FAIL: QEMU_MEM=777 gave -m argv '$_mem_argv', want 777" >&2; exit 1; }
    echo "qemu-load: pass: QEMU_MEM steers -m"
    v=$("$out/adt-check" --prop "$out/fakeboot/boot/virt.adt" /device-tree/chosen dram-size) || {
        echo "qemu-load: FAIL: adt-check --prop dram-size failed on the QEMU_MEM=777 tree" >&2; exit 1; }
    [ "$v" = "0x30900000" ] || {
        echo "qemu-load: FAIL: QEMU_MEM=777 tree dram-size is '$v', want 0x30900000 (777 MiB derived)" >&2; exit 1; }
    echo "qemu-load: pass: QEMU_MEM derives the tree dram-size"
    WINDOW_BASE=0x62000000 WINDOW_SIZE=0x2000000 \
        expect_fake_boot "custom window boot" 0 "pass: text console painted"
    unset WINDOW_BASE WINDOW_SIZE
    grep -qxF "WINDOW_BASE=0x62000000" "$out/fakeboot/boot/layout.env" || {
        echo "qemu-load: FAIL: layout.env lacks the custom WINDOW_BASE" >&2; exit 1; }
    grep -qxF "WINDOW_SIZE=0x2000000" "$out/fakeboot/boot/layout.env" || {
        echo "qemu-load: FAIL: layout.env lacks the custom WINDOW_SIZE" >&2; exit 1; }
    grep -qxF "loader,file=$out/fakeboot/boot/window-prefix.bin,addr=0x62000000,force-raw=on" "$out/fake-argv.txt" || {
        echo "qemu-load: FAIL: the window loader addr is not the custom WINDOW_BASE" >&2; exit 1; }
    sed -n '1p' "$out/fake-cmds.txt" | grep -qF 'pmemsave 0x62000000 ' || {
        echo "qemu-load: FAIL: the window dump addr is not the custom WINDOW_BASE" >&2; exit 1; }
    echo "qemu-load: pass: WINDOW_BASE and WINDOW_SIZE reach layout, loader and dump"
    PANIC_PA=0x52000000 expect_fake_boot "custom PANIC_PA boot" 0 "pass: text console painted"
    unset PANIC_PA
    grep -qxF "loader,file=$out/fakeboot/boot/funk.bin,addr=0x52000000,force-raw=on" "$out/fake-argv.txt" || {
        echo "qemu-load: FAIL: the funk loader addr is not the custom PANIC_PA" >&2; exit 1; }
    grep -qxF "pmemsave 0x52000000 0x80000 \"$out/fakeboot/boot/panic.bin\"" "$out/fake-cmds.txt" || {
        echo "qemu-load: FAIL: the panic dump is not at the custom PANIC_PA" >&2; exit 1; }
    v=$("$out/adt-check" --prop "$out/fakeboot/boot/virt.adt" /device-tree/pram reg) || {
        echo "qemu-load: FAIL: adt-check --prop pram/reg failed on the custom tree" >&2; exit 1; }
    [ "$v" = "0x52000000 0x80000" ] || {
        echo "qemu-load: FAIL: custom PANIC_PA tree pram/reg is '$v', want 0x52000000 0x80000" >&2; exit 1; }
    echo "qemu-load: pass: PANIC_PA steers funk addr, panic dump and pram reg"
    KEEP=1 VIDEO_PA=0 NVRAM_SIZE=0 FAKE_PANIC_MODE=deliberate \
        expect_fake_boot "deliberate headless panic" 0 "deliberate panic text in the embedded log"
    v=$("$out/adt-check" --prop "$out/fakeboot/boot/virt.adt" /device-tree/chosen nvram-bank-size) || {
        echo "qemu-load: FAIL: adt-check --prop failed on the deliberate tree" >&2; exit 1; }
    [ "$v" = "0x0" ] || {
        echo "qemu-load: FAIL: NVRAM_SIZE=0 did not reach the tree (nvram-bank-size '$v')" >&2; exit 1; }
    echo "qemu-load: pass: NVRAM_SIZE reaches the generated tree"
    NVRAM_SIZE=0 FAKE_VIDEO_MODE=bands \
        expect_fake_boot "deliberate painted panic" 0 "deliberate panic painted the screen (12000 band words)"
    FAKE_QEMU_EXIT=3 FAKE_QEMU_STDERR="fake-qemu-stderr-marker" \
        FAKE_QEMU_STDOUT="fake-qemu-stdout-marker" \
        expect_fake_boot "qemu failure propagates" 1 "qemu-boot: FAIL: qemu exited 3"
    unset FAKE_QEMU_EXIT FAKE_QEMU_STDERR FAKE_QEMU_STDOUT
    grep -qxF "fake-qemu-stderr-marker" "$out/fakeboot/boot/qemu.stderr" || {
        echo "qemu-load: FAIL: QEMU stderr did not land in qemu.stderr" >&2
        exit 1
    }
    echo "qemu-load: pass: QEMU stderr lands in qemu.stderr"
    grep -qxF "fake-qemu-stdout-marker" "$out/fakeboot/boot/qemu.stderr" || {
        echo "qemu-load: FAIL: QEMU stdout did not land in qemu.stderr" >&2
        exit 1
    }
    grep -qF "fake-qemu-stdout-marker" "$out/fakeboot.out" && {
        echo "qemu-load: FAIL: QEMU stdout leaked onto the boot stdout" >&2
        exit 1
    }
    echo "qemu-load: pass: QEMU stdout lands in qemu.stderr, not the boot stdout"
    # Fractional BOOT_SECONDS is parsed as a float, not truncated to int.
    rm -rf "$out/fakeboot"
    _rc=0
    BOOT_SECONDS=0.5 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/fracboot.out" 2>"$out/fracboot.err" || _rc=$?
    if [ "$_rc" != 0 ]; then
        echo "qemu-load: FAIL: a BOOT_SECONDS=0.5 run gave rc=$_rc" >&2
        cat "$out/fracboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: fractional BOOT_SECONDS boots"
    # The monitor connect retries while QEMU creates its socket: a fake
    # that binds 6 seconds late still boots (a shrunken retry range
    # would exhaust first and raise).
    rm -rf "$out/fakeboot"
    _rc=0
    FAKE_QEMU_DELAY_BIND=6 BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/delayboot.out" 2>"$out/delayboot.err" || _rc=$?
    unset FAKE_QEMU_DELAY_BIND
    if [ "$_rc" != 0 ]; then
        echo "qemu-load: FAIL: a 6s-late monitor bind gave rc=$_rc" >&2
        cat "$out/delayboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: a late monitor socket is retried until it binds"
    # The monitor waits BOOT_SECONDS before dumping: a 2-second run must
    # actually take it (the real default is source-pinned below, since a
    # behavioral pin would stall every run for the full 45 seconds).
    rm -rf "$out/fakeboot"
    _t0=$(date +%s)
    _rc=0
    BOOT_SECONDS=2 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/sleepboot.out" 2>"$out/sleepboot.err" || _rc=$?
    _t1=$(date +%s)
    if [ "$_rc" != 0 ] || [ $((_t1 - _t0)) -lt 2 ]; then
        echo "qemu-load: FAIL: a BOOT_SECONDS=2 run gave rc=$_rc in $((_t1 - _t0))s" >&2
        cat "$out/sleepboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: the monitor waits BOOT_SECONDS before dumping"
    # A monitor socket that closes mid-conversation ends the run at once:
    # without the EOF break the recv loop would stall to the socket
    # timeout (30 s, source-pinned below for the same stall reason).
    rm -rf "$out/fakeboot"
    _rc=0
    FAKE_QEMU_CLOSE=1 BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" timeout 20 "$here/boot.sh" \
        >"$out/eofboot.out" 2>"$out/eofboot.err" || _rc=$?
    if [ "$_rc" = 0 ] || [ "$_rc" = 124 ]; then
        echo "qemu-load: FAIL: a closed monitor socket gave rc=$_rc (want a fast failure)" >&2
        cat "$out/eofboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: a closed monitor socket fails the run at once"
    grep -qxF "sock.settimeout(30)" "$here/boot.sh" || {
        echo "qemu-load: FAIL: the monitor socket timeout pin is gone from boot.sh" >&2; exit 1; }
    grep -qxF 'boot_seconds=${BOOT_SECONDS:-45}' "$here/boot.sh" || {
        echo "qemu-load: FAIL: the BOOT_SECONDS=45 default pin is gone from boot.sh" >&2; exit 1; }
    grep -qxF 'cc=${CC:-cc}' "$here/boot.sh" || {
        echo "qemu-load: FAIL: the host-cc default pin is gone from boot.sh" >&2; exit 1; }
    echo "qemu-load: pass: monitor timeout, BOOT_SECONDS and CC defaults pinned"
    # The rest of boot.sh's env surface is pinned by its exact default
    # lines: a renamed variable or a :- weakened to - still boots the
    # default cases above, so only the line itself distinguishes them.
    # The same goes for set -eu, the tool check's silenced command -v,
    # the cpu-count strings (NUL included) and the monitor retry shape.
    for _line in 'set -eu' \
        'qemu=${QEMU:-qemu-system-aarch64}' \
        'smp=${SMP:-8}' \
        'adt_cpus=${ADT_CPUS:-$smp}' \
        'cmdline=${CMDLINE:-"-v serial=0 debug=0x14e"}' \
        'video_pa=${VIDEO_PA:-0x50000000}' \
        'panic_pa=${PANIC_PA:-0x51000000}' \
        'panic_size=0x80000' \
        'window_base=${WINDOW_BASE:-0x60000000}' \
        'window_size=${WINDOW_SIZE:-0x4000000}' \
        'qemu_mem=${QEMU_MEM:-1024}' \
        'unset NEED WINDOW_BASE ARGS_PA ENTRY_PA FB_BYTES' \
        'keep=${KEEP:-0}' \
        'nvram_size=${NVRAM_SIZE:-}' \
        '    command -v "$tool" >/dev/null 2>&1 || { echo "qemu-boot: missing $tool" >&2; exit 1; }' \
        'for _ in range(100):' \
        '        time.sleep(0.1)'
    do
        grep -qxF -- "$_line" "$here/boot.sh" || {
            echo "qemu-load: FAIL: boot.sh lost its exact line: $_line" >&2; exit 1; }
    done
    grep -qxF "running = raw.count(b'running\0')" "$here/boot.sh" || {
        echo "qemu-load: FAIL: the cpu-check running count lost its NUL" >&2; exit 1; }
    grep -qxF "waiting = raw.count(b'waiting\0')" "$here/boot.sh" || {
        echo "qemu-load: FAIL: the cpu-check waiting count lost its NUL" >&2; exit 1; }
    echo "qemu-load: pass: env defaults, set -eu, tool check, cpu counts and monitor retry pinned"
    # Signal traps: a stalled fake QEMU (monitor socket bound and closed,
    # process asleep) must not outlive boot.sh. The EXIT trap covers an
    # ordinary failure exit; INT/TERM exit 130/143. timeout signals only
    # boot.sh's pid, never the fake's, so a deleted trap shows up as a
    # leaked fake (or the wrong exit status), not a silent pass. The
    # signal lands 10s in — well past prepare/compile and the trap
    # installation — while the monitor still sleeps it off (15s), so the
    # shell's pending trap runs when the monitor child exits.
    expect_stall_dead() { # LABEL
        _label=$1
        if [ ! -f "$out/stall.pid" ]; then
            echo "qemu-load: FAIL: $_label case never spawned the fake QEMU" >&2
            exit 1
        fi
        _fake_pid=$(cat "$out/stall.pid")
        _i=0
        while kill -0 "$_fake_pid" 2>/dev/null; do
            _i=$((_i + 1))
            if [ "$_i" -gt 20 ]; then
                kill -9 "$_fake_pid" 2>/dev/null || true
                echo "qemu-load: FAIL: $_label left the fake QEMU running" >&2
                exit 1
            fi
            sleep 0.1
        done
        echo "qemu-load: pass: $_label kills the fake QEMU"
    }
    rm -rf "$out/fakeboot" "$out/stall.pid"
    _rc=0
    FAKE_QEMU_STALL="$out/stall.pid" BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/stall.out" 2>"$out/stall.err" || _rc=$?
    if [ "$_rc" != 1 ]; then
        echo "qemu-load: FAIL: a stalled monitor gave rc=$_rc, not 1" >&2
        cat "$out/stall.err" >&2
        exit 1
    fi
    expect_stall_dead "the EXIT trap after a failed monitor pass"
    # The refused connect surfaces by name at once: only
    # FileNotFoundError is retried, so a bound-then-closed socket
    # raises ConnectionRefusedError straight through (an except OSError
    # would retry it away and exhaust the loop instead).
    grep -qxF "ConnectionRefusedError: [Errno 111] Connection refused" "$out/stall.err" || {
        echo "qemu-load: FAIL: a refused monitor connect did not surface ConnectionRefusedError" >&2
        cat "$out/stall.err" >&2
        exit 1
    }
    echo "qemu-load: pass: a refused monitor connect surfaces ConnectionRefusedError at once"
    for _sig in "INT 130" "TERM 143"; do
        _signame=${_sig% *}; _want_rc=${_sig#* }
        rm -rf "$out/fakeboot" "$out/stall.pid"
        _rc=0
        FAKE_QEMU_STALL="$out/stall.pid" BOOT_SECONDS=15 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
            PA1Q_KERNEL="$kernel" timeout --preserve-status -s "$_signame" 10 "$here/boot.sh" \
            >"$out/stall.out" 2>"$out/stall.err" || _rc=$?
        if [ "$_rc" != "$_want_rc" ]; then
            echo "qemu-load: FAIL: SIG$_signame gave rc=$_rc, not $_want_rc" >&2
            cat "$out/stall.err" >&2
            exit 1
        fi
        expect_stall_dead "the SIG$_signame trap"
    done
    unset FAKE_QEMU_STALL
    # OUT unset: boot.sh works in harness/qemu/out by default.
    rm -rf "$here/out/boot"
    _rc=0
    env -u OUT BOOT_SECONDS=0 QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/defaultout.out" 2>"$out/defaultout.err" || _rc=$?
    if [ "$_rc" != 0 ] || [ ! -f "$here/out/boot/prepare.log" ]; then
        echo "qemu-load: FAIL: a default-OUT run gave rc=$_rc without harness/qemu/out/boot" >&2
        cat "$out/defaultout.err" >&2
        exit 1
    fi
    rm -rf "$here/out/boot"
    echo "qemu-load: pass: the default OUT is harness/qemu/out"
    # Round-5: OUT set-empty counts as unset (:-, not -): the run works
    # in the default out dir instead of a root-level /boot.
    rm -rf "$here/out/boot"
    _rc=0
    env OUT= BOOT_SECONDS=0 QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/emptyout.out" 2>"$out/emptyout.err" || _rc=$?
    if [ "$_rc" != 0 ] || ! grep -qF "pass: text console painted" "$out/emptyout.out" \
            || [ ! -f "$here/out/boot/prepare.log" ]; then
        echo "qemu-load: FAIL: an empty-OUT run gave rc=$_rc without harness/qemu/out/boot" >&2
        cat "$out/emptyout.err" >&2
        exit 1
    fi
    rm -rf "$here/out/boot"
    echo "qemu-load: pass: an empty OUT is the default OUT"
    # Round-7 pins. A deep fresh OUT is created (mkdir -p, not mkdir):
    # a plain mkdir refuses the missing parents.
    rm -rf "$out/deep"
    _rc=0
    BOOT_SECONDS=0 OUT="$out/deep/a/b/c" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/deepboot.out" 2>"$out/deepboot.err" || _rc=$?
    if [ "$_rc" != 0 ] || ! grep -qF "pass: text console painted" "$out/deepboot.out" \
            || [ ! -f "$out/deep/a/b/c/boot/prepare.log" ]; then
        echo "qemu-load: FAIL: a deep fresh OUT gave rc=$_rc" >&2
        cat "$out/deepboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: a deep fresh OUT is created"
    # A spaced NVRAM_SIZE reaches virt-dt as one argument: quoted, it
    # is refused as a bad value; unquoted, the split turns it into a
    # usage error instead.
    rm -rf "$out/fakeboot"
    _rc=0
    NVRAM_SIZE="0 4096" BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/nvramboot.out" 2>"$out/nvramboot.err" || _rc=$?
    if [ "$_rc" != 2 ] || ! grep -qxF "virt-dt: bad --nvram-size" "$out/nvramboot.err"; then
        echo "qemu-load: FAIL: a spaced NVRAM_SIZE gave rc=$_rc without the virt-dt refusal" >&2
        cat "$out/nvramboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: a spaced NVRAM_SIZE reaches virt-dt as one argument"
    # The EXIT trap kill stays silent on a happy boot: QEMU already
    # exited, so without its 2>/dev/null the shell reports the kill.
    rm -rf "$out/fakeboot"
    _rc=0
    BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/trapboot.out" 2>"$out/trapboot.err" || _rc=$?
    if [ "$_rc" != 0 ] || grep -qF "kill:" "$out/trapboot.err"; then
        echo "qemu-load: FAIL: a happy boot gave rc=$_rc or the EXIT trap kill leaked to stderr" >&2
        cat "$out/trapboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: the EXIT trap kill stays silent on a happy boot"
    # The EXIT trap sends SIGTERM, not SIGKILL: a trapping fake records
    # the signal it died on (15, and a markfile at all).
    rm -rf "$out/fakeboot" "$out/trap.pid" "$out/trap.mark"
    _rc=0
    FAKE_QEMU_TRAP_TERM="$out/trap.mark" FAKE_QEMU_PIDFILE="$out/trap.pid" \
        BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/trapboot.out" 2>"$out/trapboot.err" || _rc=$?
    _i=0
    while [ ! -f "$out/trap.mark" ] && [ "$_i" -lt 20 ]; do _i=$((_i + 1)); sleep 0.1; done
    if [ "$_rc" != 1 ] || [ "$(cat "$out/trap.mark" 2>/dev/null)" != "15" ]; then
        echo "qemu-load: FAIL: the EXIT trap gave rc=$_rc mark='$(cat "$out/trap.mark" 2>/dev/null)' (want rc1, mark 15)" >&2
        cat "$out/trapboot.err" >&2
        exit 1
    fi
    if [ -f "$out/trap.pid" ]; then
        _fake_pid=$(cat "$out/trap.pid")
        _i=0
        while kill -0 "$_fake_pid" 2>/dev/null; do
            _i=$((_i + 1))
            if [ "$_i" -gt 20 ]; then
                kill -9 "$_fake_pid" 2>/dev/null || true
                echo "qemu-load: FAIL: the trapped fake QEMU outlived boot.sh" >&2
                exit 1
            fi
            sleep 0.1
        done
    fi
    echo "qemu-load: pass: the EXIT trap sends SIGTERM to a live QEMU"
    # A monitor that never binds exhausts the retry loop and names the
    # missing socket itself (a bare raise in the for-else would die as
    # RuntimeError instead; dropping the else runs into the dead socket).
    rm -rf "$out/fakeboot" "$out/delay.pid"
    _rc=0
    FAKE_QEMU_DELAY_BIND=15 FAKE_QEMU_PIDFILE="$out/delay.pid" \
        BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/delayboot.out" 2>"$out/delayboot.err" || _rc=$?
    if [ "$_rc" != 1 ] || ! grep -qxF "FileNotFoundError: $out/fakeboot/boot/mon" "$out/delayboot.err"; then
        echo "qemu-load: FAIL: an exhausted monitor retry gave rc=$_rc without the FileNotFoundError" >&2
        cat "$out/delayboot.err" >&2
        exit 1
    fi
    if [ -f "$out/delay.pid" ]; then
        _fake_pid=$(cat "$out/delay.pid")
        _i=0
        while kill -0 "$_fake_pid" 2>/dev/null; do
            _i=$((_i + 1))
            if [ "$_i" -gt 20 ]; then
                kill -9 "$_fake_pid" 2>/dev/null || true
                echo "qemu-load: FAIL: the delay-bind fake QEMU outlived boot.sh" >&2
                exit 1
            fi
            sleep 0.1
        done
    fi
    echo "qemu-load: pass: an exhausted monitor retry names the missing socket"
    # The monitor client waits for the whole (qemu) prompt: a greeting
    # split across two chunks must not trigger an early command.
    rm -rf "$out/fakeboot" "$out/split.mark"
    _rc=0
    FAKE_QEMU_SPLIT_PROMPT="$out/split.mark" BOOT_SECONDS=0 OUT="$out/fakeboot" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/splitboot.out" 2>"$out/splitboot.err" || _rc=$?
    if [ "$_rc" != 0 ] || [ "$(cat "$out/split.mark" 2>/dev/null)" != "NO-EARLY" ]; then
        echo "qemu-load: FAIL: a split monitor prompt gave rc=$_rc mark='$(cat "$out/split.mark" 2>/dev/null)'" >&2
        cat "$out/splitboot.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: the monitor client waits for the whole prompt"
    unset FAKE_QEMU_ARGV FAKE_QEMU_CMDS FAKE_QEMU_EXIT FAKE_PANIC_MODE FAKE_VIDEO_MODE VIDEO_PA NVRAM_SIZE PA1Q_VIDEO FAKE_QEMU_CLOSE
    # load's diagnostics keep their channel: stdout goes to load.log,
    # stderr stays on boot.sh's stderr (an in-window VIDEO_PA makes
    # load refuse after layout.env is written).
    rm -rf "$out/bootprobe"
    _rc=0
    VIDEO_PA=0x61000000 OUT="$out/bootprobe" QEMU="$out/fake-qemu" \
        PA1Q_KERNEL="$kernel" "$here/boot.sh" >"$out/bootprobe.out" 2>"$out/bootprobe.err" || _rc=$?
    unset VIDEO_PA
    if [ "$_rc" != 1 ] || ! grep -qxF "load: the framebuffer overlaps the window" "$out/bootprobe.err" \
            || grep -qF "load: the framebuffer overlaps the window" "$out/bootprobe/boot/load.log"; then
        echo "qemu-load: FAIL: an in-window VIDEO_PA gave rc=$_rc or load diagnostics moved channel" >&2
        cat "$out/bootprobe.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: load stderr stays on boot.sh stderr, stdout in load.log"

    # PA1Q_MEM below 512 with no explicit PA1Q_DRAM refuses by name
    # rc 2 (the derivation floor is 512 MiB); the nested run exits at
    # the derivation, before any heavy section. A huge count refuses by
    # the same name instead of wrapping the derived dram-size small.
    _rc=0
    PA1Q_QEMU_PROBE_DONE=1 PA1Q_KERNEL="$kernel" PA1Q_MEM=256 PA1Q_DRAM= \
        "$here/test.sh" >"$out/probe-mem.out" 2>"$out/probe-mem.err" || _rc=$?
    if [ "$_rc" != 2 ] || ! grep -qxF "qemu-load: FAIL: PA1Q_MEM=256 is not a numeric MiB count in 512..16777215" "$out/probe-mem.err"; then
        echo "qemu-load: FAIL: PA1Q_MEM=256 (derived dram) gave rc=$_rc without the refusal line" >&2
        cat "$out/probe-mem.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: PA1Q_MEM below 512 refused by name when dram derives from it"
    _rc=0
    PA1Q_QEMU_PROBE_DONE=1 PA1Q_KERNEL="$kernel" PA1Q_MEM=17592186045440 PA1Q_DRAM= \
        "$here/test.sh" >"$out/probe-mem.out" 2>"$out/probe-mem.err" || _rc=$?
    if [ "$_rc" != 2 ] || ! grep -qxF "qemu-load: FAIL: PA1Q_MEM=17592186045440 is not a numeric MiB count in 512..16777215" "$out/probe-mem.err"; then
        echo "qemu-load: FAIL: a huge PA1Q_MEM (derived dram) gave rc=$_rc without the refusal line" >&2
        cat "$out/probe-mem.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: a huge PA1Q_MEM refused by name when dram derives from it"

    # The PA1Q_ADT/PA1Q_PANIC_LOG combination is refused by name (rc 2)
    # before anything boots, and a PA1Q_PANIC_LOG run boots with the
    # FUNK region the generated tree names.
    _rc=0
    PA1Q_QEMU_PROBE_DONE=1 PA1Q_KERNEL="$kernel" PA1Q_ADT="$out/virt.adt" PA1Q_PANIC_LOG=0x51000000 \
        "$here/test.sh" >"$out/probe-adt.out" 2>"$out/probe-adt.err" || _rc=$?
    if [ "$_rc" != 2 ] || ! grep -qxF "qemu-load: FAIL: PA1Q_ADT and PA1Q_PANIC_LOG both set; the override tree's pram PA is not PA1Q_PANIC_LOG by construction -- drop one" "$out/probe-adt.err"; then
        echo "qemu-load: FAIL: PA1Q_ADT+PA1Q_PANIC_LOG gave rc=$_rc without the refusal line" >&2
        cat "$out/probe-adt.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: PA1Q_ADT+PA1Q_PANIC_LOG refused by name"
    _rc=0
    PA1Q_QEMU_PROBE_DONE=1 PA1Q_KERNEL="$kernel" PA1Q_PANIC_LOG=0x51000000 PA1Q_WAIT=${PA1Q_WAIT:-12} \
        "$here/test.sh" >"$out/probe-panic.out" 2>"$out/probe-panic.err" || _rc=$?
    if [ "$_rc" != 0 ]; then
        echo "qemu-load: FAIL: the PA1Q_PANIC_LOG run gave rc=$_rc" >&2
        tail -20 "$out/probe-panic.err" >&2
        exit 1
    fi
    echo "qemu-load: pass: a PA1Q_PANIC_LOG run boots and reads the FUNK warning"
fi

rm -f "$out/window.bin" "$out/dump.bin" "$out/mon"
rm -rf "$out/loadprobe" "$out/fakeboot" "$out/bootprobe" "$out/checkprobe"
