#!/bin/sh
# Build and run the window-layout, framebuffer and stage-renderer harnesses.
#
#   window/test.sh
#
# Needs a host C compiler (CC, defaults to cc; OUT names the build directory).
# Nothing here touches a phone or QEMU: the layout,
# the framebuffer decision and the on-screen fill are pure arithmetic over a
# buffer, so they are tested as such.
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
"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/video-depth-check" "$here/pa1q_video.c" "$here/check-video-depth.c"
"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" \
    -o "$out/screen-check" "$here/pa1q_screen.c" "$here/check-screen.c"
"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" -I"$here/../adt" \
    -o "$out/boot-cpu-check" "$here/pa1q_window.c" "$here/check-boot-cpu.c" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"
"$cc" -std=c11 -O2 -Wall -Wextra -Werror -I"$here" -I"$here/../adt" \
    -o "$out/live-soc-check" "$here/pa1q_window.c" "$here/check-live-soc.c" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"

"$out/window-check"
"$out/map-check"
"$out/video-check"
"$out/video-depth-check"
"$out/screen-check"
"$out/boot-cpu-check"
"$out/live-soc-check"

# The same checks under ASan/UBSan. These parsers run in the kernel on the
# phone, where an out-of-bounds read is an oops, so a host build that can see
# one is worth the extra compile. Skipped only if the compiler has no runtime.
san="-O1 -g -fsanitize=address,undefined -fno-sanitize-recover=all"
printf 'int main(void){return 0;}\n' >"$out/san-probe.c"
# A probe that cannot build a plain program means the environment is broken,
# not that the sanitizer runtime is absent: failing here keeps an unrelated
# probe failure (disk full, bad flags) from silently skipping the sanitizer
# pass below. Only a plain program that builds while the sanitizer one does
# not is the documented missing-runtime skip.
if ! "$cc" -x c "$out/san-probe.c" -o "$out/san-probe-plain" 2>/dev/null; then
    echo "window: FAIL: $cc cannot build a plain program; the sanitizer probe cannot be trusted" >&2
    exit 1
fi
rm -f "$out/san-probe-plain"
if "$cc" -x c "$out/san-probe.c" $san -o "$out/san-probe" 2>"$out/san-probe.err"; then
    rm -f "$out/san-probe"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/window-check-san" "$here/pa1q_window.c" "$here/check.c"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/map-check-san" "$here/pa1q_window.c" "$here/check-map.c"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/video-check-san" "$here/pa1q_video.c" "$here/video-check.c"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/video-depth-check-san" "$here/pa1q_video.c" "$here/check-video-depth.c"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" \
        -o "$out/screen-check-san" "$here/pa1q_screen.c" "$here/check-screen.c"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" -I"$here/../adt" \
        -o "$out/live-soc-check-san" "$here/pa1q_window.c" "$here/check-live-soc.c" \
        "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"
    "$cc" -std=c11 $san -Wall -Wextra -Werror -I"$here" -I"$here/../adt" \
        -o "$out/boot-cpu-check-san" "$here/pa1q_window.c" "$here/check-boot-cpu.c" \
        "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c"
    "$out/window-check-san"
    "$out/map-check-san"
    "$out/video-check-san"
    "$out/video-depth-check-san"
    "$out/screen-check-san"
    "$out/live-soc-check-san"
    "$out/boot-cpu-check-san"
    echo "window: sanitizer pass clean"
else
    # Only a missing sanitizer runtime is the documented skip. Any other
    # probe failure (disk full, compiler crash) means the environment is
    # broken: skipping then would let the whole suite pass with no
    # sanitizer coverage, so fail by name instead. Named, not silent.
    if grep -qiE 'asan|ubsan|sanitizer' "$out/san-probe.err"; then
        echo "window: WARNING: sanitizer pass skipped (no runtime: $(sed -n '1p' "$out/san-probe.err"))" >&2
    else
        echo "window: FAIL: sanitizer probe failed for a non-runtime reason; refusing to skip the sanitizer pass" >&2
        cat "$out/san-probe.err" >&2
        exit 1
    fi
fi
