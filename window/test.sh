#!/bin/sh
# Build and run the window-layout harness.
#
#   window/test.sh
#
# Needs a host C compiler. Nothing here touches a phone or QEMU: the layout is
# pure arithmetic over a buffer, so it is tested as one.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}

command -v "$cc" >/dev/null 2>&1 || { echo "window: missing $cc" >&2; exit 1; }
mkdir -p "$out"

"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/window-check" "$here/pa1q_window.c" "$here/check.c"

"$out/window-check"
