#!/bin/sh
# Host test of scanout/drm-uapi.h: sizes and ioctl numbers.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${TMPDIR:-/dev/shm}

mkdir -p "$out"
${CC:-cc} -std=c11 -Wall -Wextra -Werror -O2 \
    -o "$out/scanout-layout-test" "$here/layout-test.c"
"$out/scanout-layout-test"
rm -f "$out/scanout-layout-test"
