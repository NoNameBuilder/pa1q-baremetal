#!/bin/sh
# Build the harness's pa1q_handoff.ko against a kernel built by build-kernel.sh.
#
#   KERNEL_BUILD=harness/linux/out/kernel ./harness/linux/build-module.sh
#
# The phone's own module is linked against the DZIF kernel's symbol CRCs. This
# kernel is a different build, so the module must be rebuilt against this tree's
# Module.symvers; the source is the same injector/handoff.c. The build happens
# in out/module so the phone artifacts in injector/ are not overwritten.
#
# Environment: KERNEL_BUILD (out/kernel), OUT (harness/linux/out), NDK_BIN.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=${OUT:-"$here/out"}
build=${KERNEL_BUILD:-"$out/kernel"}
ndk=${NDK_BIN:-/home/signalss/android-ndk-r27/toolchains/llvm/prebuilt/linux-x86_64/bin}
# Absolutize NDK_BIN: the -x guard evaluates in the caller's cwd, but the
# PATH entry handed to injector/build.sh resolves under that script's cwd,
# so a relative NDK_BIN passed the guard and vanished inside the build.
case $ndk in
/*) ;;
*) ndk=$PWD/$ndk ;;
esac
scratch=$out/module

[ -f "$build/Module.symvers" ] ||
    { echo "build-module: $build has no Module.symvers; run build-kernel.sh first" >&2; exit 1; }
[ -f "$build/include/generated/autoconf.h" ] ||
    { echo "build-module: $build is not prepared; run build-kernel.sh first" >&2; exit 1; }
[ -x "$ndk/clang" ] || { echo "build-module: missing $ndk/clang" >&2; exit 1; }

# The scratch tree is wiped below, so the prepared kernel tree must not be
# it (or inside it): KERNEL_BUILD=$OUT/module would delete the tree --
# Module.symvers included -- before line 45 copies from it. Compare physical
# canonical paths: KERNEL_BUILD may be relative (documented above) while
# $scratch is absolute, and ./ or symlink spellings differ likewise; -ef
# caught only the exact same inode at the top level, never a nested tree.
mkdir -p "$out"
build_abs=$(cd "$build" && pwd -P)
scratch_abs=$(cd "$out" && pwd -P)/module
case $build_abs/ in
"$scratch_abs"/*)
    echo "build-module: KERNEL_BUILD $build is the scratch tree $scratch; refusing to delete the kernel tree" >&2
    exit 1
    ;;
esac

rm -rf "$scratch"
mkdir -p "$scratch"
# Invalidate the previous modules up front: a failed build must not leave
# a stale pair the gate can still pass on.
rm -f "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
cp -a "$root/injector" "$root/window" "$root/stub" "$scratch/"
rm -f "$scratch/injector/"*.o "$scratch/injector/"*.ko "$scratch/injector/"*.mod \
      "$scratch/injector/"*.mod.c "$scratch/injector/"*.cmd \
      "$scratch/injector/modules.order" "$scratch/injector/Module.symvers" \
      "$scratch/injector/stub_img.h" "$scratch/injector/ko_img.h" \
      "$scratch/injector/go_img.h" 2>/dev/null || true
# The *.cmd glob above misses kbuild's dotfile .cmd files (".handoff.o.cmd"
# and friends); copied with cp -a they still name the phone build's kernel
# tree, so the harness build could take deps/commands from the wrong tree.
find "$scratch/injector" -maxdepth 1 -name '.*.cmd' -exec rm -f {} +

# build.sh copies SYMVERS over $KERNEL_DIR/Module.symvers; passing the tree's
# own file would be a same-file copy, so stage a copy under out/ first.
symvers=$out/Module.symvers
# KERNEL_BUILD may be OUT itself; a same-file copy fails outright.
if [ ! "$build/Module.symvers" -ef "$symvers" ]; then
    cp "$build/Module.symvers" "$symvers"
fi

PATH=$ndk:$PATH KERNEL_DIR="$build" SYMVERS="$symvers" \
    "$scratch/injector/build.sh"

[ -s "$scratch/injector/pa1q_handoff.ko" ] ||
    { echo "build-module: build left no pa1q_handoff.ko" >&2; exit 1; }
[ -s "$scratch/injector/pa1q_handoff.full.ko" ] ||
    { echo "build-module: build left no pa1q_handoff.full.ko" >&2; exit 1; }
cp "$scratch/injector/pa1q_handoff.ko" "$out/pa1q_handoff.ko"
cp "$scratch/injector/pa1q_handoff.full.ko" "$out/pa1q_handoff.full.ko"
bytes=$(wc -c < "$out/pa1q_handoff.ko")
echo "build-module: $out/pa1q_handoff.ko ($bytes bytes)"
