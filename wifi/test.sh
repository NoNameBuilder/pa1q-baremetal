#!/bin/sh
# Host checks for wifi/fwparse.py on synthetic ELF32 firmware fixtures.
#
#   wifi/test.sh
#
# Needs python3 only. Nothing here touches a phone or a firmware file.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
python3=${PYTHON3:-python3}

command -v "$python3" >/dev/null 2>&1 || {
    echo "wifi: missing $python3" >&2; exit 1; }

"$python3" "$here/test-fwparse.py"
echo "wifi: pass"
