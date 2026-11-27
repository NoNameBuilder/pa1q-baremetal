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
#   PA1Q_LINUX_IMAGE  the kernel Image; defaults to out/Image from build-kernel.sh
#   PA1Q_LINUX_PATCH  1 applies patch-image.sh to a phone DZIF image (default
#                     when PA1Q_LINUX_IMAGE is set), 0 boots the image as built
#                     (default for out/Image)
#   PA1Q_KERNEL       out/kernel/pa1q-kernel.macho
#   PA1Q_ADT          adt/out/pa1q.adt
#   PA1Q_MODULE       injector/pa1q_handoff.ko with the phone image, else
#                     out/pa1q_handoff.ko from build-module.sh
#   PA1Q_MEM          guest RAM in MiB (2048)
#   PA1Q_SMP          guest CPUs (8, the phone's count)
#   PA1Q_BAR          0 dry run (default), 1 paint the bar at --fb, 2 --bar
#                     with no address (must report and write nothing),
#                     3 geometry that wraps 64 bits (must be refused),
#                     4 a stride shorter than the row (must be refused),
#                     5 fb_pid/fb_va on a normal anonymous mapping (must
#                     resolve through get_user_pages_remote),
#                     6 fb_pid/fb_va on a dma-buf PFNMAP mapping (must
#                     resolve through follow_pfn)
#   LINUX_BOOT_SECONDS  wall clock limit (180)
#   KEEP              1 keeps out/boot for inspection
#
# Needs: qemu-system-aarch64, aarch64-linux-gnu-gcc, cpio, gzip, xxd, timeout.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
if [ -n "${PA1Q_LINUX_IMAGE:-}" ]; then
    image=$PA1Q_LINUX_IMAGE
    patch=${PA1Q_LINUX_PATCH:-1}
    phone=1
else
    image=$here/out/Image
    patch=${PA1Q_LINUX_PATCH:-0}
    phone=0
fi
kernel=${PA1Q_KERNEL:-"$root/out/kernel/pa1q-kernel.macho"}
adt=${PA1Q_ADT:-"$root/adt/out/pa1q.adt"}
module=${PA1Q_MODULE:-}
if [ -z "$module" ]; then
    # The phone image is the fidelity check, so pair it with the shipped
    # module. A built image is a different build, so pair it with the module
    # built against it.
    if [ "$phone" = 0 ] && [ -f "$here/out/pa1q_handoff.ko" ]; then
        module=$here/out/pa1q_handoff.ko
    else
        module=$root/injector/pa1q_handoff.ko
    fi
fi
qemu=${QEMU:-qemu-system-aarch64}
cross_cc=${CROSS_CC:-aarch64-linux-gnu-gcc}
mem=${PA1Q_MEM:-2048}
smp=${PA1Q_SMP:-8}
bar=${PA1Q_BAR:-0}
seconds=${LINUX_BOOT_SECONDS:-180}
keep=${KEEP:-0}
out=${OUT:-"$here/out"}
work=$out/boot

[ -n "$image" ] || { echo "linux-boot: missing $image; run build-kernel.sh or set PA1Q_LINUX_IMAGE" >&2; exit 1; }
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

if [ "$patch" = 1 ]; then
    "$here/patch-image.sh" "$image" "$work/kernel.qemu"
else
    cp "$image" "$work/kernel.qemu"
fi
echo "linux-boot: image $image (patched=$patch)"

append="console=ttyAMA0 earlycon=pl011,0x9000000 nokaslr rdinit=/init panic=-1"
if [ "$bar" != 0 ]; then
    append="$append pa1q_bar=$bar"
fi
set +e
timeout "$seconds" "$qemu" \
    -M virt,gic-version=3 -cpu max -smp "$smp" -m "$mem" \
    -kernel "$work/kernel.qemu" -initrd "$work/initramfs.cpio.gz" \
    -nographic -no-reboot \
    -append "$append" \
    > "$work/qemu.log" 2>&1
set -e

fail()
{
    echo "linux-boot: FAIL: $*" >&2
    echo "linux-boot: log kept at $work/qemu.log" >&2
    tail -60 "$work/qemu.log" >&2 || true
    exit 1
}

if [ "$bar" = 3 ] || [ "$bar" = 4 ]; then
    if grep -q 'harness: pa1qgo rc=0' "$work/qemu.log"; then
        fail "the loader accepted a bad geometry"
    fi
    grep -q 'pa1q: framebuffer geometry is inconsistent' "$work/qemu.log" ||
        fail "the module did not refuse the geometry"
    if grep -q 'pa1q: bar=1: painted ' "$work/qemu.log"; then
        fail "the bar was painted with a bad geometry"
    fi
else
    grep -q 'harness: pa1qgo rc=0' "$work/qemu.log" ||
        fail "the loader did not return 0"
fi
if [ "$bar" = 1 ]; then
    grep -q 'pa1q: bar=1: painted ' "$work/qemu.log" ||
        fail "the module did not paint the bar"
    grep -q 'nothing else written, no CPU parked' "$work/qemu.log" ||
        fail "the bar path did not report a clean return"
    if grep -q 'pa1q: window ' "$work/qemu.log"; then
        fail "the bar path claimed a window"
    fi
elif [ "$bar" = 2 ]; then
    grep -q 'pa1q: bar=1: no framebuffer named, nothing painted' "$work/qemu.log" ||
        fail "the bar path did not refuse to paint without an address"
    if grep -q 'pa1q: bar=1: painted ' "$work/qemu.log"; then
        fail "the bar path painted with no framebuffer named"
    fi
    if grep -q 'pa1q: window ' "$work/qemu.log"; then
        fail "the bar path claimed a window"
    fi
elif [ "$bar" = 0 ]; then
    grep -q 'pa1q: go=0:' "$work/qemu.log" ||
        fail "the module did not reach its dry-run return"
    grep -q 'nothing written, no CPU parked' "$work/qemu.log" ||
        fail "the dry run did not report a clean return"
    grep -q 'pa1q: window ' "$work/qemu.log" ||
        fail "the module did not claim a window"
elif [ "$bar" = 5 ] || [ "$bar" = 6 ]; then
    if [ "$bar" = 5 ]; then
        grep -q 'normal mapping, using get_user_pages' "$work/qemu.log" ||
            fail "the module did not take the get_user_pages path"
    else
        grep -q 'PFNMAP, walking the page tables' "$work/qemu.log" ||
            fail "the module did not take the follow_pfn path"
    fi
    grep -q 'pa1q: fb pid .* one run' "$work/qemu.log" ||
        fail "the module did not resolve the framebuffer mapping"
    grep -q 'excluded from the window search' "$work/qemu.log" ||
        fail "the module did not exclude the framebuffer from the window"
    if grep -q 'overlaps the window: no bar' "$work/qemu.log"; then
        fail "the window still overlapped the framebuffer"
    fi
    grep -q 'handoff entry .* fb [1-9a-f]' "$work/qemu.log" ||
        fail "the framebuffer was dropped from the boot args"
    grep -q 'pa1q: go=0:' "$work/qemu.log" ||
        fail "the module did not reach its dry-run return after resolving"
    grep -q 'pa1q: window ' "$work/qemu.log" ||
        fail "the module did not claim a window after resolving"
fi
if grep -Eq 'Kernel panic|Internal error|BUG:|KASAN:|Call trace:' "$work/qemu.log"; then
    fail "the kernel reported a fault"
fi

if [ "$bar" = 1 ]; then
    line=$(grep -m1 'pa1q: bar=1: painted ' "$work/qemu.log")
elif [ "$bar" = 2 ]; then
    line=$(grep -m1 'pa1q: bar=1: no framebuffer named' "$work/qemu.log")
elif [ "$bar" = 3 ] || [ "$bar" = 4 ]; then
    line=$(grep -m1 'pa1q: framebuffer geometry is inconsistent' "$work/qemu.log")
elif [ "$bar" = 5 ] || [ "$bar" = 6 ]; then
    line=$(grep -m1 'pa1q: fb pid ' "$work/qemu.log")
else
    line=$(grep -m1 'pa1q: window ' "$work/qemu.log")
fi
echo "linux-boot: pass: $line"

if [ "$keep" = 1 ]; then
    echo "linux-boot: kept $work"
else
    rm -rf "$work"
fi
