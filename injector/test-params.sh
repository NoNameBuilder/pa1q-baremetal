#!/bin/sh
# Host test of the module parameter string pa1qgo builds (test-params.c,
# params.h). It needs a host C compiler (CC, defaults to cc; OUT names the
# build directory) only: no kernel, no NDK, no phone.
#
#   ./test-params.sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
cc=${CC:-cc}
out=${OUT:-"$here/out"}
mkdir -p "$out"

# -Wno-format-truncation: the test calls the formatter with an 8-byte buffer on
# purpose; a cut string is refused by the return value, and GCC's inlined
# truncation warning would make that check a build error.
"$cc" -std=c99 -Wall -Wextra -Werror -Wno-format-truncation -O2 \
    -o "$out/test-params" "$here/test-params.c"
"$out/test-params"
rm -f "$out/test-params"
