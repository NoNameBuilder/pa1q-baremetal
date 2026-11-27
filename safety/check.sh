#!/bin/sh
# Mechanical safety scan over the code that runs on the phone.
#
# This is not a proof. It is a regression guard for the claims in
# docs/device-risk.md: the kernel-side code does not program a device register,
# does not touch a block device and does not write a file, and the only two
# memremap() calls are the window and a framebuffer named with fb=.
#
#   ./safety/check.sh
#
# A hit is not automatically a bug -- it is a reason to stop and read it. The
# test double (scanout/fake-drm.c) is host-only and excluded.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
fail=0

files=$(find "$root/injector" "$root/stub" "$root/window" "$root/scanout" \
             -name '*.c' -o -name '*.h' -o -name '*.S' | grep -v fake-drm.c)

# Device-register access, block I/O, file writes.
pattern='\b(ioremap|ioremap_wc|devm_ioremap)\s*\(|\b(readl|readw|readb|writel|writew|writeb|readl_relaxed|writel_relaxed)\s*\(|regmap_(read|write|update_bits)|\b(i2c_transfer|i2c_smbus_[a-z]+|spmi_[a-z_]+)\s*\(|\b(kernel_write|vfs_write|filp_open|blkdev_get|submit_bio)\s*\(|/dev/mem'
hits=$(grep -En "$pattern" $files 2>/dev/null || true)
if [ -n "$hits" ]; then
    echo "safety: FAIL: a device or file write primitive is present:" >&2
    echo "$hits" | sed 's/^/    | /' >&2
    fail=1
else
    echo "safety: pass: no register, block-device or file-write primitive"
fi

# The module maps exactly three physical regions: a framebuffer named with
# fb= in the bar path (WB), the claimed window (WB), and the same framebuffer
# in the jump path (WB for System RAM, WC for a device mapping). Anything else
# would be a new blast radius.
count=$(grep -c 'memremap(' "$root/injector/handoff.c" || true)
if [ "$count" != "3" ]; then
    echo "safety: FAIL: injector/handoff.c has $count memremap() calls, wanted 3" >&2
    fail=1
elif ! grep -q 'memremap(base, size, MEMREMAP_WB)' "$root/injector/handoff.c" ||
     ! grep -q 'memremap(fb_pa, fb_bytes, MEMREMAP_WB)' "$root/injector/handoff.c" ||
     ! grep -q 'memremap(fb_pa, fb_bytes, fb_ram ? MEMREMAP_WB : MEMREMAP_WC)' \
           "$root/injector/handoff.c"; then
    echo "safety: FAIL: the memremap() calls are not the window and fb=" >&2
    fail=1
else
    echo "safety: pass: memremap is the window and fb= only"
fi

# The tool opens four things: the card, the heaps directory, a heap, and
# pagemap. A literal path outside that set would be a new target.
paths=$(grep -Eo '"(/[a-z0-9_./,-]+)"' $root/scanout/scanout.c |
        sed 's/"//g' | sort -u)
bad=$(echo "$paths" | grep -vE '^/(proc/self/pagemap|dev/dri/card0|dev/dma_heap)$' || true)
if [ -n "$bad" ]; then
    echo "safety: FAIL: scanout.c names an unexpected path:" >&2
    echo "$bad" | sed 's/^/    | /' >&2
    fail=1
else
    echo "safety: pass: the tool names only the card, the heaps and pagemap"
fi

if [ "$fail" -ne 0 ]; then
    echo "safety: FAIL" >&2
    exit 1
fi
echo "safety: pass"
