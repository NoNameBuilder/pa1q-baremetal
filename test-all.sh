#!/bin/sh
# Run every harness that does not need the phone.
#
#   ./test-all.sh
#
# window/  the Mach-O window layout, boot_args and ADT placeholders (host C)
# adt/     the pa1q Apple device tree, encoded and decoded back (host C)
# board/   the pa1q overlay compiles and its numbers are the ones measured (dtc)
#          with PA1Q_DEVICE set, also that the kernel's board header agrees
# payload/ the first-jump Mach-O payload and the window it lays out (aarch64 asm, host C)
# injector/test-params.sh  the module parameter string pa1qgo builds (host C)
# kernel/  the image fixes a native-only build needs (kalloc views, POST seal)
# test.sh  the EL1 stub, under QEMU (skipped if qemu-system-aarch64 is absent)
# harness/qemu/test.sh  the real kernel through pa1q_layout(), under QEMU
#          (needs PA1Q_KERNEL and an aarch64 cross compiler; skipped otherwise)
# harness/qemu/boot.sh  the real kernel through the real stub, to BSD autoconf
#          (same switches; needs python3 too)
set -eu

here=$(cd "$(dirname "$0")" && pwd)
fail=0

"$here/window/test.sh" || fail=1
"$here/adt/test.sh" || fail=1
"$here/board/check.sh" || fail=1
"$here/injector/test-params.sh" || fail=1
"$here/kernel/test.sh" || fail=1

if command -v "${CC:-clang}" >/dev/null 2>&1 && command -v "${LD:-ld.lld}" >/dev/null 2>&1 &&
   command -v "${OBJCOPY:-llvm-objcopy}" >/dev/null 2>&1; then
    "$here/payload/test.sh" || fail=1
else
    echo "payload: skipped (needs clang, ld.lld and llvm-objcopy)"
fi

if [ -n "${PA1Q_DEVICE:-}" ]; then
    "$here/board/check-kernel.sh" || fail=1
else
    echo "board: kernel constants skipped (set PA1Q_DEVICE to the kernel device repo)"
fi

if [ -n "${PA1Q_KERNEL:-}" ]; then
    "$here/window/check-real.sh" "$PA1Q_KERNEL" "${PA1Q_ADT:-$here/adt/out/pa1q.adt}" || fail=1
    "$here/window/check-bootstrap.sh" "$PA1Q_KERNEL" "${PA1Q_ADT:-$here/adt/out/pa1q.adt}" || fail=1
    "$here/window/check-args.sh" "$PA1Q_KERNEL" "${PA1Q_ADT:-$here/adt/out/pa1q.adt}" || fail=1
else
    echo "window: real kernel skipped (set PA1Q_KERNEL to kernel.macho)"
fi

if command -v "${QEMU:-qemu-system-aarch64}" >/dev/null 2>&1; then
    "$here/test.sh" || fail=1
else
    echo "stub: skipped (no ${QEMU:-qemu-system-aarch64})"
fi

# The real kernel, laid out by the injector's own code and booted on QEMU virt.
# It needs the kernel image and an aarch64 cross compiler, so it is skipped
# unless both are present; PA1Q_KERNEL is the same switch the real-layout
# checks above use.
if [ -n "${PA1Q_KERNEL:-}" ] && command -v "${QEMU:-qemu-system-aarch64}" >/dev/null 2>&1 &&
   command -v "${CROSS_CC:-aarch64-linux-gnu-gcc}" >/dev/null 2>&1; then
    "$here/harness/qemu/test.sh" || fail=1
    if command -v python3 >/dev/null 2>&1; then
        "$here/harness/qemu/boot.sh" || fail=1
    else
        echo "qemu-boot: skipped (no python3)"
    fi
else
    echo "qemu-load: skipped (needs PA1Q_KERNEL, qemu-system-aarch64 and aarch64-linux-gnu-gcc)"
    echo "qemu-boot: skipped (needs PA1Q_KERNEL, qemu-system-aarch64 and aarch64-linux-gnu-gcc)"
fi

if [ "$fail" -ne 0 ]; then
    echo "all: FAIL" >&2
    exit 1
fi
echo "all: pass"
