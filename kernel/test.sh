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
command -v python3 >/dev/null 2>&1 || { echo "prepare: skipped (no python3)"; exit 0; }

python3 "$here/test-prepare.py"
