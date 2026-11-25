#!/bin/sh
# Build and run the window-layout and framebuffer harnesses.
#
#   window/test.sh
#
# Needs a host C compiler. Nothing here touches a phone or QEMU: the layout and
# the framebuffer decision are pure arithmetic over a buffer, so they are tested
# as such.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-cc}

command -v "$cc" >/dev/null 2>&1 || { echo "window: missing $cc" >&2; exit 1; }
mkdir -p "$out"

"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/window-check" "$here/pa1q_window.c" "$here/check.c"
"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/map-check" "$here/pa1q_window.c" "$here/check-map.c"
"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/video-check" "$here/pa1q_video.c" "$here/video-check.c"

"$out/window-check"
"$out/map-check"
"$out/video-check"
