#!/bin/sh
# Build the phone's modules against its own kernel, and embed them in the loaders.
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
#
# CC/LD/OBJCOPY/XXD/STRIP default to aarch64-linux-android26-clang, ld.lld,
# llvm-objcopy, xxd and llvm-strip.
#
# Outputs: pa1q_el1.ko (the EL1 probe), pa1q_handoff.ko (the late load),
# pa1qload (the probe's loader) and pa1qgo (the handoff's loader).
set -eu

: "${KERNEL_DIR:?set KERNEL_DIR to the configured android15-6.6 tree}"
: "${SYMVERS:?set SYMVERS to the phone's extracted Module.symvers}"
[ -d "$KERNEL_DIR" ] || { echo "build.sh: KERNEL_DIR $KERNEL_DIR is not a directory" >&2; exit 1; }

cc=${CC:-aarch64-linux-android26-clang}
ld=${LD:-ld.lld}
objcopy=${OBJCOPY:-llvm-objcopy}
xxd=${XXD:-xxd}
strip=${STRIP:-llvm-strip}

# Every external this script runs is checked here, before `here` needs
# dirname and the stale-pair rm needs rm: a missing tool must refuse by
# name (rc 1), not as a bare 127 halfway through with stale outputs.
for tool in "$cc" "$ld" "$objcopy" "$xxd" "$strip" make gcc g++ od grep wc cp touch dirname rm mv; do
    command -v "$tool" >/dev/null 2>&1 || { echo "build.sh: missing $tool" >&2; exit 1; }
done

here=$(cd "$(dirname "$0")" && pwd)

# A failed rebuild must not leave the previous pair behind: run.sh's
# freshness check would accept a stale loader built from older sources.
# Temp paths for the atomic xxd/loader steps below are removed too, so
# a killed build leaves no temp that a later failure could mistake.
rm -f "$here/stub.o" "$here/stub.elf" "$here/stub.bin" "$here/stub.dump" \
      "$here/stub_img.h" "$here/ko_img.h" "$here/go_img.h" \
      "$here/.stub_img.h.tmp" "$here/.ko_img.h.tmp" "$here/.go_img.h.tmp" \
      "$here/pa1q_el1.ko" "$here/pa1q_el1.full.ko" \
      "$here/pa1q_handoff.ko" "$here/pa1q_handoff.full.ko" \
      "$here/pa1qload" "$here/pa1qload-static" \
      "$here/pa1qgo" "$here/pa1qgo-static" \
      "$here/.pa1qload.tmp" "$here/.pa1qload-static.tmp" \
      "$here/.pa1qgo.tmp" "$here/.pa1qgo-static.tmp"

# The stub the module copies into the window: the .stub section alone, as a
# position-independent blob. It has to be linked first: the section is
# relocated by the linker (the two calls to pa1q_clean), and objcopy on the
# relocatable object would leave them as branch-to-self, an endless loop that looks
# like a hung phone. stub/blob.ld keeps the section name and puts it at 0, so
# the displacements stay valid wherever the module copies the blob.
"$cc" -Wall -Wextra -Werror -c -nostdlib -ffreestanding -DPA1Q_BAR_COLOR=0xFF123456 -o "$here/stub.o" "$here/../stub/entry.S"
"$ld" -T "$here/../stub/blob.ld" -e pa1q_handoff -o "$here/stub.elf" "$here/stub.o"
"$objcopy" -O binary --only-section=.stub "$here/stub.elf" "$here/stub.bin"

# A `bl` or `b` with offset 0 is the signature of an unresolved relocation:
# it branches to itself (the stub's clean calls are `b`). An empty blob would
# pass every later check, so it is a failure too.
if [ ! -s "$here/stub.bin" ]; then
    echo "build.sh: the stub blob is empty" >&2
    exit 1
fi
# Dump to a file first: in a pipeline the status is grep's alone, so a
# failing od would look like "no unresolved branch" and skip the check.
od -An -tx4 -v "$here/stub.bin" > "$here/stub.dump" ||
    { echo "build.sh: cannot dump the stub blob" >&2; rm -f "$here/stub.dump"; exit 1; }
grep_rc=0
grep -qwE '94000000|14000000' "$here/stub.dump" || grep_rc=$?
case $grep_rc in
0)
    echo "build.sh: the stub has an unresolved branch (offset 0)" >&2
    rm -f "$here/stub.dump"
    exit 1
    ;;
1) ;;
*)
    echo "build.sh: cannot check the stub blob (grep exit $grep_rc)" >&2
    rm -f "$here/stub.dump"
    exit 1
    ;;
esac
rm -f "$here/stub.dump"

"$xxd" -i -n stub_img "$here/stub.bin" > "$here/.stub_img.h.tmp" ||
    { echo "build.sh: cannot dump the stub blob" >&2; rm -f "$here/.stub_img.h.tmp" "$here/stub_img.h"; exit 1; }
mv "$here/.stub_img.h.tmp" "$here/stub_img.h"

# Same-file copy would fail outright; the tree's own Module.symvers is
# already where modpost reads it. An empty SYMVERS is never valid (modpost
# then fails on every symbol as undefined, without naming this file).
[ -f "$SYMVERS" ] && [ -s "$SYMVERS" ] ||
    { echo "build.sh: SYMVERS $SYMVERS is missing or empty" >&2; exit 1; }
if [ ! "$SYMVERS" -ef "$KERNEL_DIR/Module.symvers" ]; then
    cp "$SYMVERS" "$KERNEL_DIR/Module.symvers"
fi
symvers_bytes=$(wc -c < "$SYMVERS")
copied_bytes=$(wc -c < "$KERNEL_DIR/Module.symvers")
if [ "$copied_bytes" -ne "$symvers_bytes" ]; then
    echo "build.sh: copied $KERNEL_DIR/Module.symvers is $copied_bytes bytes, expected $symvers_bytes; refusing a truncated copy" >&2
    exit 1
fi
# Always touch it: modpost is an if_changed target keyed on this file's
# mtime (scripts/Makefile.modpost), so switching KERNEL_DIR to a tree whose
# Module.symvers predates injector/Module.symvers would skip modpost and
# keep the previous tree's CRCs.
touch "$KERNEL_DIR/Module.symvers"
make -C "$KERNEL_DIR" M="$here" ARCH=arm64 LLVM=1 \
     CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=gcc HOSTCXX=g++ modules

# The modules are linked with debug sections; they are not needed on the phone.
for module in pa1q_el1 pa1q_handoff; do
    cp "$here/$module.ko" "$here/$module.full.ko"
    "$strip" -d -o "$here/$module.ko" "$here/$module.full.ko"
    [ -s "$here/$module.ko" ] ||
        { echo "build.sh: $module.ko is missing or empty after make/strip" >&2; exit 1; }
done

"$xxd" -i -n ko_img "$here/pa1q_el1.ko" > "$here/.ko_img.h.tmp" ||
    { echo "build.sh: cannot dump the module blob" >&2; rm -f "$here/.ko_img.h.tmp" "$here/ko_img.h"; exit 1; }
mv "$here/.ko_img.h.tmp" "$here/ko_img.h"
"$xxd" -i -n go_img "$here/pa1q_handoff.ko" > "$here/.go_img.h.tmp" ||
    { echo "build.sh: cannot dump the go blob" >&2; rm -f "$here/.go_img.h.tmp" "$here/go_img.h"; exit 1; }
mv "$here/.go_img.h.tmp" "$here/go_img.h"

# Atomic loaders: $cc -o final truncates final in place on failure,
# leaving a 0-byte file newer than the sources that run.sh's -f/-nt
# freshness check accepts. Compile to a same-directory temp and mv
# into place only on success. On failure remove the temp and the
# final: the previous good build is already gone via the up-front rm
# above, so preserving it is not an option and a stale final must go.
"$cc" -Os -Wall -Wextra -Werror -s -o "$here/.pa1qload.tmp" "$here/load.c" ||
    { echo "build.sh: cannot build pa1qload" >&2; rm -f "$here/.pa1qload.tmp" "$here/pa1qload"; exit 1; }
mv "$here/.pa1qload.tmp" "$here/pa1qload"
"$cc" -static -Os -Wall -Wextra -Werror -s -o "$here/.pa1qload-static.tmp" "$here/load.c" ||
    { echo "build.sh: cannot build pa1qload-static" >&2; rm -f "$here/.pa1qload-static.tmp" "$here/pa1qload-static"; exit 1; }
mv "$here/.pa1qload-static.tmp" "$here/pa1qload-static"
"$cc" -Os -Wall -Wextra -Werror -s -o "$here/.pa1qgo.tmp" "$here/go.c" ||
    { echo "build.sh: cannot build pa1qgo" >&2; rm -f "$here/.pa1qgo.tmp" "$here/pa1qgo"; exit 1; }
mv "$here/.pa1qgo.tmp" "$here/pa1qgo"
"$cc" -static -Os -Wall -Wextra -Werror -s -o "$here/.pa1qgo-static.tmp" "$here/go.c" ||
    { echo "build.sh: cannot build pa1qgo-static" >&2; rm -f "$here/.pa1qgo-static.tmp" "$here/pa1qgo-static"; exit 1; }
mv "$here/.pa1qgo-static.tmp" "$here/pa1qgo-static"

echo "injector: $here/pa1q_el1.ko"
stub_bytes=$(wc -c < "$here/stub.bin")
echo "injector: $here/pa1q_handoff.ko ($stub_bytes bytes of stub)"
echo "injector: $here/pa1qgo"
