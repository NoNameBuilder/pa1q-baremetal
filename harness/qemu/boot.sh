#!/bin/sh
# Boot the real kernel through the real stub, under QEMU, and assert how far it
# gets. This is the firmware-faithful companion to test.sh:
#
#   test.sh   entry fixture -> kernel entry -> first fault through the kernel's
#             own vector table (proves the layout and the bootstrap pmap)
#   boot.sh   real stub/entry.S -> pa1q_enter -> kernel -> early boot log
#             (proves the kernel runs its own startup, kalloc, the source
#             corecrypto POST and BSD autoconf)
#
# The image is prepared the way the phone's must be: kernel/prepare.py clears
# the portable kalloc fallback's KT_DATA_ONLY and refills the corecrypto POST
# HMAC over the final text. A failure here is a failure the phone would hit.
#
# What it cannot model: the SM8750 GIC/UART, Gunyah, the watchdog and the
# phone's ADT. It runs at EL1 with PSCI serviced at EL2, which is what makes the
# kernel's own PSCI/SMC probe succeed. SMP is opt-in in the kernel: the
# synthetic ADT names eight CPUs, the phone's count, but the kernel brings a
# secondary up only with sheng-smp=1, so the default run still executes on one.
#
# Environment: BOOT_SECONDS (45), SMP (8), ADT_CPUS (SMP), CMDLINE
# ("-v serial=0 debug=0x14e"), ADT_FILE (boot a fixed tree instead of the
# generated one), VIDEO_PA (0x50000000; 0 disables the framebuffer
# test), PANIC_PA (0x51000000, the embedded panic log), WINDOW_BASE
# (0x60000000), WINDOW_SIZE (0x4000000), QEMU_MEM (1024), NVRAM_SIZE (unset;
# 0 makes the kernel panic on purpose, see below) and KEEP (0; 1 keeps the
# dump and the logs). OUT (out/) and CC/CROSS_CC/CROSS_LD/QEMU name the build
# output directory and the tools.
#
# Needs: python3, a host C compiler, an aarch64 cross compiler and linker,
# qemu-system-aarch64, PA1Q_KERNEL (or out/kernel/pa1q-kernel.macho) and
# injector/stub.bin (from injector/build.sh).
set -eu

command -v dirname >/dev/null 2>&1 || { echo "qemu-boot: missing dirname" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=${OUT:-"$here/out"}
# Every knob is environment; an argument used to be ignored entirely and
# the script booted anyway ("boot.sh --help" launched QEMU). Refuse by
# name up front, like the build scripts.
[ $# -eq 0 ] || { echo "qemu-boot: usage: boot.sh (no arguments; set BOOT_SECONDS/SMP/ADT_CPUS/CMDLINE/ADT_FILE/VIDEO_PA/PANIC_PA/WINDOW_BASE/WINDOW_SIZE/QEMU_MEM/NVRAM_SIZE/KEEP in the environment)" >&2; exit 2; }
cc=${CC:-cc}
cross_cc=${CROSS_CC:-aarch64-linux-gnu-gcc}
cross_ld=${CROSS_LD:-aarch64-linux-gnu-ld}
qemu=${QEMU:-qemu-system-aarch64}
kernel=${PA1Q_KERNEL:-"$root/out/kernel/pa1q-kernel.macho"}
# The dump is taken after the boot has settled. At 30 s the kernel is still
# waiting on its root media, and the console paints a line per kprintf, so
# the row check reads a half-painted screen; past that wait it keeps painting.
boot_seconds=${BOOT_SECONDS:-45}
smp=${SMP:-8}
adt_cpus=${ADT_CPUS:-$smp}
cmdline=${CMDLINE:-"-v serial=0 debug=0x14e"}
video_pa=${VIDEO_PA:-0x50000000}
keep=${KEEP:-0}
# Remember explicitness: with ADT_FILE the tree names its own pram PA, and
# an implicit PANIC_PA default would silently read the wrong region.
panic_explicit=0
[ -n "${PANIC_PA:-}" ] && panic_explicit=1
panic_pa=${PANIC_PA:-0x51000000}
panic_size=0x80000
# Where the window lands. The phone's window sits at 0xae0c00000, past the 32-bit
# boundary; QEMU RAM starts at 0x40000000 and is contiguous, so the default
# 0x60000000 window stays in 32 bits and WINDOW_BASE past 4 GiB (with QEMU_MEM
# to cover it) tests the same wide-PA arithmetic with WINDOW_SIZE as the claim.
window_base=${WINDOW_BASE:-0x60000000}
window_size=${WINDOW_SIZE:-0x4000000}
qemu_mem=${QEMU_MEM:-1024}
# The tree's DRAM must name the RAM QEMU actually gets: derive dram-size
# from QEMU_MEM instead of hardcoding a size the -m flag could outgrow.
case $qemu_mem in
    ''|*[!0-9]*)
        echo "qemu-boot: FAIL: QEMU_MEM=$qemu_mem is not a numeric MiB count in 512..16777215" >&2
        exit 2
        ;;
esac
while [ "${#qemu_mem}" -gt 1 ]; do
    case $qemu_mem in 0*) qemu_mem=${qemu_mem#0} ;; *) break ;; esac
done
# The digit-length bound runs before any arithmetic: a huge count used to
# wrap the 64-bit shift below (17592186045440 MiB became 0x40000000 bytes,
# the default tree) while -m still passed the raw string to QEMU. The
# ceiling keeps every later byte computation (dram top, RAM top) inside
# signed 64 bits and matches the pa_form_ok window ceiling.
if [ "${#qemu_mem}" -gt 8 ] || [ "$qemu_mem" -gt 16777215 ] || [ "$qemu_mem" -lt 512 ]; then
    echo "qemu-boot: FAIL: QEMU_MEM=$qemu_mem is not a numeric MiB count in 512..16777215" >&2
    exit 2
fi
dram_size=$(printf '0x%x' $((qemu_mem << 20)))
# NVRAM_SIZE=0 makes IONVRAM::initImageFormat panic (IONVRAM.cpp:1432) after
# boot_progress_start. With a framebuffer that paints the panic screen and
# halts inside boot_progress_panic before XNU writes the embedded log; with
# VIDEO_PA=0 it is headless and the embedded log is the only channel. The run
# is expected to panic, so the usual pass checks do not apply.
nvram_size=${NVRAM_SIZE:-}
# STUB_BIN overrides the stub blob (default: the injector's built stub);
# test.sh points it at oversized fixtures to pin the size gate below.
stub_file=${STUB_BIN:-"$root/injector/stub.bin"}

# Early rc2-by-name validation for the numeric knobs, mirroring the
# QEMU_MEM block above: BOOT_SECONDS reached the monitor's float()/
# time.sleep() only after QEMU launched (garbage/negative/nan tracebacks,
# a huge value sleeps effectively forever), SMP reached QEMU -smp and
# ADT_CPUS virt-dt/the checker's int(x, 0) late, and PANIC_PA reached
# virt-dt, the FUNK loader addr and the monitor's int(..., 0) late -- with
# ADT_FILE a garbage PANIC_PA was never re-checked by virt-dt at all and
# dumped/checksummed the wrong region. WINDOW_*/NVRAM_SIZE/VIDEO_PA
# spellings are the shared parse_size form every consumer accepts
# (decimal, or 0x/0X hex; no sign, space, octal trap or trailing junk);
# length caps keep the shell arithmetic below from wrapping.
pa_form_ok() {
    case $1 in
        0[xX]*)
            _hd=${1#0[xX]}
            case $_hd in ''|*[!0-9a-fA-F]*) return 1 ;; esac
            [ "${#_hd}" -le 10 ]
            ;;
        ''|*[!0-9]*|0[0-9]*)
            return 1
            ;;
        *)
            [ "${#1}" -le 13 ]
            ;;
    esac
}
count_ok() {
    case $1 in
        0[xX]*)
            _hd=${1#0[xX]}
            case $_hd in ''|*[!0-9a-fA-F]*) return 1 ;; esac
            [ "${#_hd}" -le 2 ] || return 1
            ;;
        ''|*[!0-9]*|0[0-9]*)
            return 1
            ;;
        *)
            [ "${#1}" -le 3 ] || return 1
            ;;
    esac
    # $1 is digits-only here (or 0x-hex), so the arithmetic cannot see
    # an operator; octal forms were refused above.
    _n=$((1 * $1))
    [ "$_n" -ge 1 ] && [ "$_n" -le 64 ]
}
_be_int=$boot_seconds
case $boot_seconds in *.*) _be_int=${boot_seconds%%.*} ;; esac
case $boot_seconds in
    ''|.|*[!0-9.]*|*.*.*)
        echo "qemu-boot: FAIL: BOOT_SECONDS=$boot_seconds is not a non-negative number of seconds" >&2
        exit 2
        ;;
esac
if [ "${#_be_int}" -gt 4 ]; then
    echo "qemu-boot: FAIL: BOOT_SECONDS=$boot_seconds is not a non-negative number of seconds" >&2
    exit 2
fi
count_ok "$smp" || { echo "qemu-boot: FAIL: SMP=$smp is not a CPU count in 1..64" >&2; exit 2; }
count_ok "$adt_cpus" || { echo "qemu-boot: FAIL: ADT_CPUS=$adt_cpus is not a CPU count in 1..64" >&2; exit 2; }
dram_top=$((0x40000000 + dram_size))
pa_form_ok "$panic_pa" || { echo "qemu-boot: FAIL: PANIC_PA=$panic_pa is not a page-aligned panic region inside guest RAM" >&2; exit 2; }
_panic_n=$((panic_pa + 0))
if [ "$_panic_n" -eq 0 ] || [ $((_panic_n & 4095)) -ne 0 ] ||
   [ "$_panic_n" -lt 1073741824 ] || [ $((_panic_n + panic_size)) -gt "$dram_top" ]; then
    echo "qemu-boot: FAIL: PANIC_PA=$panic_pa is not a page-aligned panic region inside guest RAM" >&2
    exit 2
fi
pa_form_ok "$window_base" || { echo "qemu-boot: FAIL: WINDOW_BASE=$window_base is not a valid window base" >&2; exit 2; }
pa_form_ok "$window_size" || { echo "qemu-boot: FAIL: WINDOW_SIZE=$window_size is not a valid window size" >&2; exit 2; }
if [ -n "$nvram_size" ]; then
    pa_form_ok "$nvram_size" || { echo "qemu-boot: FAIL: NVRAM_SIZE=$nvram_size is not a bank size in 0..4294967295" >&2; exit 2; }
    [ $((nvram_size + 0)) -le 4294967295 ] || { echo "qemu-boot: FAIL: NVRAM_SIZE=$nvram_size is not a bank size in 0..4294967295" >&2; exit 2; }
fi
# VIDEO_PA zero spellings (including the pinned bare 0x) disable and pass;
# anything else must be a parse_size-form address, refused here instead
# of by load after the kernel is prepared.
_vd=$video_pa
case $_vd in 0[xX]*) _vd=${_vd#0[xX]} ;; esac
while [ "${#_vd}" -gt 1 ]; do
    case $_vd in 0*) _vd=${_vd#0} ;; *) break ;; esac
done
case $_vd in
    0|'') ;;
    *)
        pa_form_ok "$video_pa" || { echo "qemu-boot: FAIL: VIDEO_PA=$video_pa is not a valid framebuffer address (0 disables)" >&2; exit 2; }
        ;;
esac

for tool in python3 "$cc" "$cross_cc" "$cross_ld" "$qemu" wc tr cp mkdir rm head; do
    command -v "$tool" >/dev/null 2>&1 || { echo "qemu-boot: missing $tool" >&2; exit 1; }
done
[ -f "$kernel" ] || { echo "qemu-boot: missing kernel $kernel" >&2; exit 1; }
[ -f "$stub_file" ] || { echo "qemu-boot: missing $stub_file (run injector/build.sh)" >&2; exit 1; }
# The stub lands on the claim's last page; the phone refuses a stub that
# does not fit one page (handoff.c), so a padded/oversized blob must
# refuse here by name instead of loading past the page into the harness.
stub_bytes=$(wc -c <"$stub_file" | tr -d ' ')
if [ "$stub_bytes" -lt 1 ] || [ "$stub_bytes" -gt 4096 ]; then
    echo "qemu-boot: FAIL: $stub_file is $stub_bytes bytes, not 1..4096 (one page)" >&2
    exit 1
fi

# --nvram-size exists only on the generated tree below. With ADT_FILE it
# would be dropped silently while the checker still took the deliberate-
# panic path from the env var alone, passing on any later panic that
# painted the bands. Refuse the combination by name instead. Both guards
# run before the kernel is prepared: a refused combination must not
# depend on a preparable kernel to be diagnosed.
if [ -n "${ADT_FILE:-}" ] && [ -n "$nvram_size" ]; then
    echo "qemu-boot: FAIL: NVRAM_SIZE=$nvram_size has no effect with ADT_FILE (the tree is fixed); unset NVRAM_SIZE or drop ADT_FILE" >&2
    exit 2
fi
# With a fixed tree the FUNK bytes must sit at the PA the tree names for
# pram. PANIC_PA is that assertion; an implicit default would silently
# dump (and load FUNK at) a region the tree may not name. Require the
# explicit setting, then hold the run to the warning like a generated tree.
if [ -n "${ADT_FILE:-}" ] && [ "$panic_explicit" != 1 ]; then
    echo "qemu-boot: FAIL: ADT_FILE with no explicit PANIC_PA; set PANIC_PA to the fixed tree's pram PA, or drop ADT_FILE" >&2
    exit 2
fi

# Every by-name refusal above (tools, kernel, stub, ADT guards) leaves a
# prior boot dir untouched, like test.sh purging only after its own tool
# checks. The clear runs here, after the last refusal, and still before
# anything consumes the dir: no stale file or monitor socket can be
# misread by a run that proceeds, and a refused run destroys nothing.
rm -rf "$out/boot"
mkdir -p "$out/boot"
work=$out/boot

# The artifact as pa1qgo should receive it.
cp "$kernel" "$work/kernel.macho"
python3 "$root/kernel/prepare.py" "$work/kernel.macho" > "$work/prepare.log"

flags="-std=c11 -O2 -Wall -Wextra -Werror -I$root/window -I$root/adt"
"$cc" $flags -o "$work/load" "$here/load.c" "$root/window/pa1q_window.c" \
    "$root/window/pa1q_video.c"
"$cc" $flags -o "$work/virt-dt" "$here/virt-dt.c" "$root/adt/adt.c"
# The embedded panic log is the read-back channel the phone lacks: XNU writes
# the panic text there, and the region survives a reboot.
if [ -n "${ADT_FILE:-}" ]; then
    cp "$ADT_FILE" "$work/virt.adt"
else
    "$work/virt-dt" --output "$work/virt.adt" --memory 0x10000000 --dram-size "$dram_size" \
        --cpus "$adt_cpus" --panic-log "$panic_pa" --panic-log-size "$panic_size" \
        ${nvram_size:+--nvram-size "$nvram_size"}
fi
# LE 0x46554E4B, so the kernel prints its previous-panic warning on read.
printf 'KNUF' > "$work/funk.bin"
python3 - "$work/virt.adt" "$adt_cpus" <<'PY'
import sys
raw = open(sys.argv[1], 'rb').read()
cpus = int(sys.argv[2], 0)
running = raw.count(b'running\0')
waiting = raw.count(b'waiting\0')
if running != 1 or waiting != cpus - 1:
    print('qemu-boot: FAIL: the ADT has %d running and %d waiting CPUs, want 1 and %d'
          % (running, waiting, cpus - 1), file=sys.stderr)
    sys.exit(1)
PY

# Any zero spelling (0, 0x0, 0x00, 00) disables: drop any inherited
# PA1Q_VIDEO too, or load would enable a framebuffer this script then
# never dumps or checks (and load.c refuses a numeric zero outright).
video_digits=$video_pa
case $video_digits in
    0[xX]*) video_digits=${video_digits#0[xX]} ;;
esac
while [ "${#video_digits}" -gt 1 ]; do
    case $video_digits in 0*) video_digits=${video_digits#0} ;; *) break ;; esac
done
case "$video_digits" in
    0|'')
        video_pa=0
        unset PA1Q_VIDEO
        ;;
    *)
        export PA1Q_VIDEO=$video_pa
        ;;
esac
"$work/load" "$work/kernel.macho" "$work/virt.adt" "$work" "$window_base" "$window_size" \
    "$cmdline" > "$work/load.log"
set -a
unset NEED WINDOW_BASE ARGS_PA ENTRY_PA FB_BYTES
. "$work/layout.env"
set +a

# QEMU virt RAM is 0x40000000..top; load.c knows no QEMU_MEM, so a
# framebuffer below RAM or ending past the top is refused here by
# name instead of being painted/dumped outside guest RAM.
if [ "$video_pa" != 0 ]; then
    ram_top=$((0x40000000 + qemu_mem * 1048576))
    if [ $((video_pa < 0x40000000 || video_pa + FB_BYTES > ram_top)) -ne 0 ]; then
        echo "qemu-boot: FAIL: framebuffer $video_pa+$FB_BYTES outside guest RAM (top $ram_top)" >&2
        exit 2
    fi
fi

# Only the used part of the claim is loaded; the stub is the claim's last page.
prefix=$((NEED - 0x1000))
stub_pa=$((WINDOW_BASE + NEED - 0x1000))
head -c "$prefix" "$work/window.bin" > "$work/window-prefix.bin"
cp "$stub_file" "$work/stub.bin"

"$cross_cc" -c -nostdlib -ffreestanding -fno-pic -fno-stack-protector \
    "-DBOOT_ARGS_PA=$ARGS_PA" "-DENTRY_PA=$ENTRY_PA" \
    "-DWINDOW_VA=$WINDOW_BASE" "-DSTUB_PA=$stub_pa" \
    "-DFB_PA=$video_pa" "-DFB_BYTES=$FB_BYTES" \
    -o "$work/host.o" "$here/host.S"
"$cross_ld" -T "$here/host.ld" -o "$work/host.elf" "$work/host.o"

# The monitor saves guest RAM after the boot has had time to reach BSD. QEMU
# writes the file relative to its own cwd, and its HMP parser trips over an
# unquoted path, so the path is absolute and quoted.
"$qemu" -M virt,virtualization=on,secure=off,gic-version=3 \
    -accel tcg -cpu cortex-a710 -m "$qemu_mem" -smp "$smp" \
    -display none -monitor "unix:$work/mon,server,nowait" -nic none -no-reboot \
    -serial "file:$work/serial.log" -d int -D "$work/trace.log" \
    -kernel "$work/host.elf" \
    -device "loader,file=$work/window-prefix.bin,addr=$WINDOW_BASE,force-raw=on" \
    -device "loader,file=$work/stub.bin,addr=$stub_pa,force-raw=on" \
    -device "loader,file=$work/funk.bin,addr=$panic_pa,force-raw=on" \
    > "$work/qemu.stderr" 2>&1 &
pid=$!
# A failed monitor pass (QEMU never came up, socket timeout) must not leave
# the guest running orphaned past this script's exit.
trap 'kill "$pid" 2>/dev/null || true' EXIT
trap 'kill "$pid" 2>/dev/null || true; exit 130' INT
trap 'kill "$pid" 2>/dev/null || true; exit 143' TERM

python3 - "$work" "$boot_seconds" "$NEED" "$video_pa" "$panic_pa" "$panic_size" \
    "$window_base" <<'PY'
import os, socket, sys, time
work, seconds, need, video_pa, panic_pa, panic_size, window_base = (sys.argv[1],
    float(sys.argv[2]), int(sys.argv[3], 0), int(sys.argv[4], 0), int(sys.argv[5], 0),
    int(sys.argv[6], 0), int(sys.argv[7], 0))
time.sleep(seconds)
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
# QEMU creates the socket asynchronously: at BOOT_SECONDS=0 the connect
# can beat it. Retry briefly instead of failing the boot on a race.
for _ in range(100):
    try:
        sock.connect(os.path.join(work, 'mon'))
        break
    except FileNotFoundError:
        time.sleep(0.1)
else:
    raise FileNotFoundError(os.path.join(work, 'mon'))
sock.settimeout(30)

def command(line):
    sock.sendall((line + '\n').encode())
    data = b''
    while not data.endswith(b'(qemu) '):
        chunk = sock.recv(65536)
        if not chunk:
            break
        data += chunk
    return data.decode('latin1', 'replace')

command('pmemsave %#x %#x "%s"' % (window_base, need, os.path.join(work, 'dump.bin')))
if video_pa:
    command('pmemsave %#x %#x "%s"' % (video_pa, 0x200000, os.path.join(work, 'video.bin')))
command('pmemsave %#x %#x "%s"' % (panic_pa, panic_size, os.path.join(work, 'panic.bin')))
command('quit')
PY
set +e
wait "$pid"
qemu_status=$?
set -e
if [ "$qemu_status" -ne 0 ]; then
    echo "qemu-boot: FAIL: qemu exited $qemu_status" >&2
    exit 1
fi

# The FUNK bytes sit exactly at the pram PA the tree names (generated
# tree, or ADT_FILE with the explicit PANIC_PA asserted above), so the
# kernel's previous-panic warning must appear in either case.
python3 "$here/check-boot.py" "$work" "$video_pa" "$nvram_size"

if [ "$keep" = 1 ]; then
    echo "qemu-boot: kept $work"
else
    rm -f "$work/window.bin" "$work/window-prefix.bin" "$work/dump.bin" \
        "$work/video.bin"
fi
