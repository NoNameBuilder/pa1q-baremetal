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

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=${OUT:-"$here/out"}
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
# Where the window lands. The phone's window sits at 0xae0c4000, past the 32-bit
# boundary; QEMU RAM starts at 0x40000000 and is contiguous, so the default
# 0x60000000 window stays in 32 bits and WINDOW_BASE past 4 GiB (with QEMU_MEM
# to cover it) tests the same wide-PA arithmetic with WINDOW_SIZE as the claim.
window_base=${WINDOW_BASE:-0x60000000}
window_size=${WINDOW_SIZE:-0x4000000}
qemu_mem=${QEMU_MEM:-1024}
# NVRAM_SIZE=0 makes IONVRAM::initImageFormat panic (IONVRAM.cpp:1432) after
# boot_progress_start. With a framebuffer that paints the panic screen and
# halts inside boot_progress_panic before XNU writes the embedded log; with
# VIDEO_PA=0 it is headless and the embedded log is the only channel. The run
# is expected to panic, so the usual pass checks do not apply.
nvram_size=${NVRAM_SIZE:-}

for tool in python3 "$cc" "$cross_cc" "$cross_ld" "$qemu"; do
    command -v "$tool" >/dev/null 2>&1 || { echo "qemu-boot: missing $tool" >&2; exit 1; }
done
[ -f "$kernel" ] || { echo "qemu-boot: missing kernel $kernel" >&2; exit 1; }
[ -f "$root/injector/stub.bin" ] || { echo "qemu-boot: missing $root/injector/stub.bin (run injector/build.sh)" >&2; exit 1; }
# The stub lands on the claim's last page; the phone refuses a stub that
# does not fit one page (handoff.c), so a padded/oversized blob must
# refuse here by name instead of loading past the page into the harness.
stub_bytes=$(wc -c <"$root/injector/stub.bin" | tr -d ' ')
if [ "$stub_bytes" -lt 1 ] || [ "$stub_bytes" -gt 4096 ]; then
    echo "qemu-boot: FAIL: $root/injector/stub.bin is $stub_bytes bytes, not 1..4096 (one page)" >&2
    exit 1
fi

mkdir -p "$out"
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
# --nvram-size exists only on the generated tree below. With ADT_FILE it
# would be dropped silently while the checker still took the deliberate-
# panic path from the env var alone, passing on any later panic that
# painted the bands. Refuse the combination by name instead.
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
# The embedded panic log is the read-back channel the phone lacks: XNU writes
# the panic text there, and the region survives a reboot.
if [ -n "${ADT_FILE:-}" ]; then
    cp "$ADT_FILE" "$work/virt.adt"
else
    "$work/virt-dt" --output "$work/virt.adt" --memory 0x10000000 --dram-size 0x20000000 \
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
. "$work/layout.env"
set +a

# Only the used part of the claim is loaded; the stub is the claim's last page.
prefix=$((NEED - 0x1000))
stub_pa=$((WINDOW_BASE + NEED - 0x1000))
head -c "$prefix" "$work/window.bin" > "$work/window-prefix.bin"
cp "$root/injector/stub.bin" "$work/stub.bin"

"$cross_cc" -c -nostdlib -ffreestanding -fno-pic -fno-stack-protector \
    "-DBOOT_ARGS_PA=$ARGS_PA" "-DENTRY_PA=$ENTRY_PA" \
    "-DWINDOW_VA=$WINDOW_BASE" "-DSTUB_PA=$stub_pa" \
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
funk_expected=1
python3 - "$work" "$video_pa" "$nvram_size" "$funk_expected" <<'PY'
import array, os, re, sys
work, video_pa = sys.argv[1], int(sys.argv[2], 0)
nvram_size, funk_expected = sys.argv[3], sys.argv[4] == '1'
raw = open(work + '/dump.bin', 'rb').read()
starts = [m.start() for m in re.finditer(rb'\[ +[0-9]+\.[0-9]{6}\]: ', raw)]
if not starts:
    print('qemu-boot: FAIL: no kernel early log in the dump', file=sys.stderr)
    sys.exit(1)
start = starts[0]
end = raw.find(b'\0' * 64, start)
if end < 0:
    end = len(raw)
log = raw[start:end].decode('latin1', 'replace')
open(work + '/early.log', 'w').write(log)
print(log)

# A panic writes its text into the embedded log; when this run panicked, print
# what the phone-side readback would return.
region = open(work + '/panic.bin', 'rb').read()
region_panic = False
for needle in (b'Assertion failed', b'panic('):
    if needle in region:
        region_panic = True
        text = region[region.find(needle):]
        end = text.find(b'\0')
        if end >= 0:
            text = text[:end]
        text = text.decode('latin1', 'replace')
        open(work + '/panic.log', 'w').write(text)
        print('qemu-boot: panic log read back from the embedded region:')
        print(text[:4000])
        break

# The FUNK magic at the pram PA only matters if pe_init read it there: the
# warning it prints proves the kernel consumed the pram node at all.
if "didn't extract panic log" not in log:
    if funk_expected:
        print('qemu-boot: FAIL: the kernel never read the FUNK panic region '
              '(no previous-panic warning in the early log)', file=sys.stderr)
        sys.exit(1)
    print('qemu-boot: WARNING: no previous-panic warning with ADT_FILE; the '
          'FUNK bytes may not be at the PA the fixed tree names for pram')

# NVRAM_SIZE=0 is the deliberate panic: the two readback channels are exclusive
# because a framebuffer makes BootProgress paint and halt, while no framebuffer
# lets XNU's own panic path fill the log. Assert whichever channel this run has.
# Parsed as a number, not compared as a string: virt-dt accepts 0x0 too, and
# the string test sent that run down the normal-boot checks to a false fail.
deliberate_panic = nvram_size != '' and int(nvram_size, 0) == 0
if deliberate_panic:
    if video_pa:
        # With a framebuffer the panic paints and halts before the text
        # reaches either serial or the embedded log, so the bands are all
        # this channel can prove. The same deliberate panic headless (no
        # VIDEO_PA) pins its identity in the embedded log below; run that
        # twin to prove which panic painted.
        words = array.array('I')
        words.frombytes(open(work + '/video.bin', 'rb').read())
        bands = sum(1 for word in words if word in (0xffff4040, 0xff40ff40, 0xff4080ff))
        if bands < 12000:
            print('qemu-boot: FAIL: the deliberate panic did not paint the screen '
                  '(%d band words)' % bands, file=sys.stderr)
            sys.exit(1)
        print('qemu-boot: pass: deliberate panic painted the screen (%d band words)'
              % bands)
    else:
        if b'NVRAM size is 0 bytes' not in region:
            print('qemu-boot: FAIL: the deliberate panic did not reach the embedded log',
                  file=sys.stderr)
            sys.exit(1)
        print('qemu-boot: pass: deliberate panic text in the embedded log')
    sys.exit(0)

required = [
    ('Darwin Kernel Version', 'the kernel printed its banner'),
    ('corecrypto_kext_start completed successfully', 'the source corecrypto bootstrap finished'),
    ('all tests PASSED', 'the FIPS POST passed every KAT'),
    ('bsd_autoconf: calling kminit', 'BSD autoconf ran'),
]
for needle, why in required:
    if needle not in log:
        print('qemu-boot: FAIL: missing %r (%s)' % (needle, why), file=sys.stderr)
        sys.exit(1)

for needle in ('Assertion failed', 'panic(', 'FIPSPOST_KEXT'):
    for line in log.splitlines():
        if needle in line and (needle != 'FIPSPOST_KEXT' or 'FAILED' in line):
            print('qemu-boot: FAIL: %s' % line, file=sys.stderr)
            sys.exit(1)
# A panic that reached the embedded region but not the extracted early-log
# segment (printed above) fails the normal run too; printing it is not a
# verdict. The deliberate-panic branch already exited on its own channel.
if region_panic:
    print('qemu-boot: FAIL: a panic is present in the embedded region '
          '(see panic log read back above)', file=sys.stderr)
    sys.exit(1)
# The boot_args Video block is the simple-framebuffer path: XNU maps the
# physical address the module hands it and paints its console there. The guest
# RAM starts zero, so white glyph pixels (0xffffffff) on an opaque black
# background (0xff000000) can only come from the kernel's console.
#
# The row check is what proves text mode. On arm64 PE_create_console() runs
# before kernel_map exists, so initialize_screen() maps the framebuffer whether
# or not bit 0 marks it physical, and this harness cannot tell the two
# encodings apart. But v_display is decisive: graphics mode turns the text
# console off at kPEAcquireScreen (startup.c), so it stops painting after the
# early lines, while text mode keeps painting every later kprintf. The dump is
# the first 2 MiB, i.e. 485 rows of the 1080-wide frame; text mode runs off
# the end of it, graphics mode stops far short.
if video_pa:
    words = array.array('I')
    words.frombytes(open(work + '/video.bin', 'rb').read())
    white = sum(1 for word in words if word == 0xffffffff)
    black = sum(1 for word in words if word == 0xff000000)
    last_row = max((index // 1080 for index, word in enumerate(words)
                    if word == 0xffffffff), default=-1)
    if white < 1000 or black < 10000 or last_row < 400:
        print('qemu-boot: FAIL: the text console stopped painting '
              '(%d white glyph words on %d background words, last row %d)'
              % (white, black, last_row), file=sys.stderr)
        sys.exit(1)
    print('qemu-boot: pass: text console painted %d white glyph words '
          'on %d background words, through row %d' % (white, black, last_row))

print('qemu-boot: pass: kalloc, FIPS POST and BSD autoconf reached')
PY

if [ "$keep" = 1 ]; then
    echo "qemu-boot: kept $work"
else
    rm -f "$work/window.bin" "$work/window-prefix.bin" "$work/dump.bin" \
        "$work/video.bin"
fi
