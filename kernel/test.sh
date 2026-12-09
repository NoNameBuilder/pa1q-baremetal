#!/bin/sh
# The image preparation step: kernel/prepare.py, on a synthetic Mach-O.
#
#   ./kernel/test.sh
#
# prepare.py is what turns a linked native-only kernel into one that survives
# kalloc_init and the source corecrypto POST, so its decisions are tested here
# rather than only on a 19 MB image.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
# Not a skip: prepare.py is a production step needing python3, and this is
# an unconditional host test in test-all.sh (payload/test.sh fails the same
# way without its cc). Missing python3 here must read red, not green.
command -v python3 >/dev/null 2>&1 || { echo "prepare: missing python3" >&2; exit 1; }

python3 "$here/test-prepare.py"
