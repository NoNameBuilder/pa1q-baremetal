#!/bin/sh
# Build pa1qscan, the tool that puts a linear buffer on the phone's panel.
#
#   aarch64-linux-android26-clang must be on PATH (the NDK's
#   toolchains/llvm/prebuilt/linux-x86_64/bin), the same compiler injector/
#   uses for pa1qgo. CC overrides it.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
cc=${CC:-aarch64-linux-android26-clang}

command -v "$cc" >/dev/null 2>&1 || { echo "scanout: missing $cc" >&2; exit 1; }

"$cc" -Os -Wall -Wextra -Werror -s -o "$here/pa1qscan" "$here/scanout.c"
echo "scanout: $here/pa1qscan"
