#!/bin/sh
# Run every harness that does not need the phone.
#
#   ./test-all.sh
#
# window/  the Mach-O window layout, boot_args and ADT placeholders (host C)
# adt/     the pa1q Apple device tree, encoded and decoded back (host C)
# board/   the pa1q overlay compiles and its numbers are the ones measured (dtc)
# test.sh  the EL1 stub, under QEMU (skipped if qemu-system-aarch64 is absent)
set -eu

here=$(cd "$(dirname "$0")" && pwd)
fail=0

"$here/window/test.sh" || fail=1
"$here/adt/test.sh" || fail=1
"$here/board/check.sh" || fail=1

if command -v "${QEMU:-qemu-system-aarch64}" >/dev/null 2>&1; then
    "$here/test.sh" || fail=1
else
    echo "stub: skipped (no ${QEMU:-qemu-system-aarch64})"
fi

if [ "$fail" -ne 0 ]; then
    echo "all: FAIL" >&2
    exit 1
fi
echo "all: pass"
