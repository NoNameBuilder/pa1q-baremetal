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

# Existence is not architecture: CC=gcc built an x86-64 pa1qscan the phone
# cannot exec and reported success. The compiler must target
# aarch64-android: aarch64-linux-gnu also contains "aarch64" but links a
# dynamic glibc binary (ld-linux-aarch64.so.1) the Android phone has no
# interpreter for. The NDK clang prints aarch64-linux-android<api> here.
case $("$cc" -dumpmachine 2>/dev/null) in
*aarch64*android*) ;;
*)
    echo "scanout: $cc does not target aarch64-android (dumpmachine: $("$cc" -dumpmachine 2>/dev/null)); refusing to build a binary the phone cannot exec" >&2
    exit 1
    ;;
esac

"$cc" -Os -Wall -Wextra -Werror -s -o "$here/pa1qscan" "$here/scanout.c"
echo "scanout: $here/pa1qscan"
