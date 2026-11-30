#!/bin/sh
# One phone session: push, jump, wait for the reset, read back both channels.
#
#   ./run.sh            jump with the screen band and the panic log
#   ./run.sh --plan     print the commands without touching the phone
#
# The readback is the whole point. XNU prints its panic to the framebuffer in
# drivers/BootProgress and writes the text to the embedded log at --panic-log;
# neither survives a second jump, so every run has to fetch both before the next
# one. Addresses and geometry come from the probe work and are overridable:
#
#   FB (0xa1500000), PANIC (0xa1b80000)  reserved pages in sec_debug_region
#   FB_ROW 4352 is --fb-row: the frame's pitch in bytes, 1088 * 4, not a row
#   W 1088, H 1470, DEPTH 32               the panic screen's frame, 35 rows
#   CMDLINE                                boot-args handed to XNU
#
# H=1470 reaches the MESSAGE line (row 11/12) and the register block (rows
# 21-24); the panic log does not overlap the frame below 0xa1b80000.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)

adb=${ADB:-adb}
su=${SU:-su}
device=/data/local/tmp

loader=${LOADER:-$here/pa1qgo-gnu}
kernel=${KERNEL:-$root/out/kernel/pa1q-kernel.macho}
adt=${ADT:-$root/adt/out/pa1q.adt}
module=${MODULE:-$here/pa1q_handoff.ko}
out=${OUT:-$here/out/phone}

fb=${FB:-0xa1500000}
fb_row=${FB_ROW:-4352}
width=${W:-1088}
height=${H:-1470}
depth=${DEPTH:-32}
panic=${PANIC:-0xa1b80000}
panic_size=${PANIC_SIZE:-0x80000}
cmdline=${CMDLINE:--v pagani-ramoops=1 pagani-ramoops-pa=0xa1340000 pagani-ramoops-console=0x40000 pagani-ramoops-pmsg=0x40000}
wait=${WAIT:-150}

plan=0
[ "${1:-}" = --plan ] && plan=1

jump="$device/pa1qgo --image $device/pa1q-kernel.macho --adt $device/pa1q.adt \
--fb $fb --fb-row $fb_row --fb-width $width --fb-height $height --fb-depth $depth \
--wdt 0 --cmdline \"$cmdline\" --go"

fetch_panic="$here/fetch.sh $panic $panic_size $out/panic.bin"
fetch_screen="$here/fetch.sh $fb $((height * fb_row)) $out/screen.bin"

if [ "$plan" = 1 ]; then
    echo "adb push $loader $device/pa1qgo"
    echo "adb push $module $device/pa1q_handoff.ko"
    echo "adb push $kernel $device/pa1q-kernel.macho"
    echo "adb push $adt $device/pa1q.adt"
    echo "adb shell $su -c '$jump'"
    echo "$fetch_panic"
    echo "$fetch_screen"
    echo "magick -size ${width}x$height -depth 8 bgra:$out/screen.bin $out/screen.png"
    exit 0
fi

for file in "$loader" "$module" "$kernel" "$adt"; do
    [ -f "$file" ] || { echo "run: missing $file" >&2; exit 1; }
done
mkdir -p "$out"

"$adb" get-state >/dev/null 2>&1 ||
    { echo "run: no device on adb" >&2; exit 1; }
"$adb" shell "$su -c id" >/dev/null 2>&1 ||
    { echo "run: no root shell; boot the phone and let Magisk come up" >&2; exit 1; }

"$adb" push "$loader" "$device/pa1qgo" >/dev/null
"$adb" push "$module" "$device/pa1q_handoff.ko" >/dev/null
"$adb" push "$kernel" "$device/pa1q-kernel.macho" >/dev/null
"$adb" push "$adt" "$device/pa1q.adt" >/dev/null
"$adb" shell "chmod 755 $device/pa1qgo"

# The jump parks every other CPU and branches into XNU; the Gunyah watchdog
# resets the phone about 25 s later if nothing reboots it first.
"$adb" shell "$su -c '$jump'" >/dev/null 2>&1 || true

# adb comes back roughly 27-42 s after the jump. WAIT is a ceiling, and the
# loop stops as soon as a root shell answers, so a clean reboot costs one
# round trip.
waited=0
while [ "$waited" -lt "$wait" ]; do
    sleep 3
    waited=$((waited + 3))
    if "$adb" shell "$su -c id" >/dev/null 2>&1; then
        break
    fi
done
if [ "$waited" -ge "$wait" ]; then
    echo "run: adb did not come back with a root shell in ${wait}s" >&2
    exit 1
fi
echo "run: phone back after ${waited}s"

"$fetch_panic"
"$fetch_screen"

# The panic log sits at the offset its header names, and the header is also the
# only thing that says whether XNU panicked at all.
if "$here/panic-log.sh" "$out/panic.bin" >"$out/panic.txt" 2>"$out/panic.err"; then
    echo "--- panic text ($out/panic.txt)"
    head -40 "$out/panic.txt"
else
    cat "$out/panic.err"
    echo "run: the region holds no panic; kept $out/panic.bin"
fi

if command -v magick >/dev/null 2>&1; then
    magick -size "${width}x$height" -depth 8 bgra:"$out/screen.bin" "$out/screen.png"
    echo "run: screen -> $out/screen.png"
else
    echo "run: no magick; decode with  magick -size ${width}x$height -depth 8 bgra:$out/screen.bin $out/screen.png"
fi

"$adb" shell "$su -c 'rm -f $device/fb*.hex $device/fb*.bin'" >/dev/null 2>&1 || true
echo "run: done"
