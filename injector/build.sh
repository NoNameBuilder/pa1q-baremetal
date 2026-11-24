#!/bin/sh
# Build pa1q_el1.ko against the phone's kernel tree, embed it in the loader.
#
#   KERNEL_DIR=/path/android15-6.6 SYMVERS=/path/Module.symvers ./build.sh
#
# KERNEL_DIR is the android15-6.6 tree after `make modules_prepare`.
# SYMVERS is the phone's own vmlinux CRCs:
#
#   extract_target_symvers.py Image.elf Module.symvers
#
# The tree is copied into KERNEL_DIR/Module.symvers because that is where
# modpost reads it; nothing else in the kernel tree is written.
set -eu

: "${KERNEL_DIR:?set KERNEL_DIR to the configured android15-6.6 tree}"
: "${SYMVERS:?set SYMVERS to the phone's extracted Module.symvers}"

here=$(cd "$(dirname "$0")" && pwd)
cc=${CC:-aarch64-linux-android26-clang}

cp "$SYMVERS" "$KERNEL_DIR/Module.symvers"
make -C "$KERNEL_DIR" M="$here" ARCH=arm64 LLVM=1 \
     CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=gcc HOSTCXX=g++ modules

# The module is linked with debug sections; they are not needed on the phone.
cp "$here/pa1q_el1.ko" "$here/pa1q_el1.full.ko"
llvm-strip -d -o "$here/pa1q_el1.ko" "$here/pa1q_el1.full.ko"

xxd -i -n ko_img "$here/pa1q_el1.ko" > "$here/ko_img.h"
"$cc" -Os -s -o "$here/pa1qload" "$here/load.c"
"$cc" -static -Os -s -o "$here/pa1qload-static" "$here/load.c"

echo "injector: $here/pa1q_el1.ko"
echo "injector: $here/pa1qload"
