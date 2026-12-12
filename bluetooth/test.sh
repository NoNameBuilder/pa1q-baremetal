#!/bin/sh
# Host checks for bluetooth/btparse.py on synthetic TLV fixtures.
#
#   bluetooth/test.sh
#
# Needs python3 only. Nothing here touches a phone or a firmware file.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
python3=${PYTHON3:-python3}

command -v "$python3" >/dev/null 2>&1 || {
    echo "bluetooth: missing $python3" >&2; exit 1; }

"$python3" "$here/test-btparse.py"
echo "bluetooth: pass"
