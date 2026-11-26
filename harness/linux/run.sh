#!/bin/sh
# Boot the phone's own Linux kernel under QEMU and run the real module's dry
# run in it.
#
#   PA1Q_LINUX_IMAGE=/path/to/Image ./harness/linux/run.sh
#
# This is the companion to harness/qemu/: that one boots the *XNU* side, this
# one boots the *Linux* side the module is loaded into. It answers the question
# the phone could not: does pa1q_handoff's dry-run path survive in the exact
# kernel build the module is loaded against?
#
# The image is the phone's DZIF Image (the one dzif_vmlinux.elf was extracted
# from). It is copied and patched with harness/linux/patch-image.sh; QEMU has no
# Gunyah, RKP, KDP or DEFEX, and those stubs are the difference. The phone image
# and the phone's partitions are never touched.
#
# Inputs (environment):
#   PA1Q_LINUX_IMAGE  the phone's Image (required)
#   PA1Q_KERNEL       out/kernel/pa1q-kernel.macho
#   PA1Q_ADT          adt/out/pa1q.adt
#   PA1Q_MODULE       injector/pa1q_handoff.ko
#   PA1Q_MEM          guest RAM in MiB (2048)
#   LINUX_BOOT_SECONDS  wall clock limit (180)
#   KEEP              1 keeps out/boot for inspection
#
# Needs: qemu-system-aarch64, aarch64-linux-gnu-gcc, cpio, gzip, xxd, timeout.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
image=${PA1Q_LINUX_IMAGE:-}
kernel=${PA1Q_KERNEL:-"$root/out/kernel/pa1q-kernel.macho"}
adt=${PA1Q_ADT:-"$root/adt/out/pa1q.adt"}
module=${PA1Q_MODULE:-"$root/injector/pa1q_handoff.ko"}
qemu=${QEMU:-qemu-system-aarch64}
cross_cc=${CROSS_CC:-aarch64-linux-gnu-gcc}
mem=${PA1Q_MEM:-2048}
seconds=${LINUX_BOOT_SECONDS:-180}
keep=${KEEP:-0}
out=${OUT:-"$here/out"}
work=$out/boot

[ -n "$image" ] || { echo "linux-boot: set PA1Q_LINUX_IMAGE to the phone's Image" >&2; exit 1; }
for tool in "$qemu" "$cross_cc" cpio gzip xxd timeout; do
    command -v "$tool" >/dev/null 2>&1 || { echo "linux-boot: missing $tool" >&2; exit 1; }
done
for file in "$image" "$kernel" "$adt" "$module" "$root/injector/go.c"; do
    [ -f "$file" ] || { echo "linux-boot: missing $file" >&2; exit 1; }
done

mkdir -p "$out"
rm -rf "$work"
mkdir -p "$work/rootfs/data/local/tmp"

# A static glibc loader from the same source as the phone's pa1qgo. The NDK's
# static bionic binary is rejected by a mainline kernel ("TLS segment is
# underaligned"), and the dynamic one needs Android's linker, so the harness
# rebuilds the loader for the host ABI. go.c is copied next to its generated
# go_img.h so the quoted include resolves to this module, not a stale one.
cp "$root/injector/go.c" "$work/go.c"
xxd -i -n go_img "$module" > "$work/go_img.h"
"$cross_cc" -static -Os -s -I"$work" -I"$root/injector" -o "$work/pa1qgo" "$work/go.c"
"$cross_cc" -static -Os -s -o "$work/init" "$here/init.c"

cp "$work/init" "$work/rootfs/init"
cp "$work/pa1qgo" "$work/rootfs/pa1qgo"
cp "$kernel" "$work/rootfs/kernel.macho"
cp "$adt" "$work/rootfs/pa1q.adt"
cp "$module" "$work/rootfs/data/local/tmp/pa1q_handoff.ko"
chmod 0755 "$work/rootfs/init" "$work/rootfs/pa1qgo"

( cd "$work/rootfs" && find . | cpio -o -H newc --quiet 2>/dev/null | gzip -9 ) \
    > "$work/initramfs.cpio.gz"

"$here/patch-image.sh" "$image" "$work/kernel.qemu"

set +e
timeout "$seconds" "$qemu" \
    -M virt,gic-version=3 -cpu max -smp 4 -m "$mem" \
    -kernel "$work/kernel.qemu" -initrd "$work/initramfs.cpio.gz" \
    -nographic -no-reboot \
    -append "console=ttyAMA0 earlycon=pl011,0x9000000 nokaslr rdinit=/init panic=-1" \
    > "$work/qemu.log" 2>&1
set -e

fail()
{
    echo "linux-boot: FAIL: $*" >&2
    echo "linux-boot: log kept at $work/qemu.log" >&2
    tail -60 "$work/qemu.log" >&2 || true
    exit 1
}

grep -q 'harness: pa1qgo rc=0' "$work/qemu.log" ||
    fail "the loader did not return 0"
grep -q 'pa1q: go=0:' "$work/qemu.log" ||
    fail "the module did not reach its dry-run return"
grep -q 'nothing written, no CPU parked' "$work/qemu.log" ||
    fail "the dry run did not report a clean return"
grep -q 'pa1q: window ' "$work/qemu.log" ||
    fail "the module did not claim a window"
if grep -Eq 'Kernel panic|Internal error|BUG:|KASAN:|Call trace:' "$work/qemu.log"; then
    fail "the kernel reported a fault"
fi

window=$(grep -m1 'pa1q: window ' "$work/qemu.log")
echo "linux-boot: pass: $window"

if [ "$keep" = 1 ]; then
    echo "linux-boot: kept $work"
else
    rm -rf "$work"
fi
