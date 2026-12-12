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

# -s, not -f: an empty Module.symvers/autoconf.h passed existence and was
# refused only later, after the scratch wipe below had already run.
[ -s "$build/Module.symvers" ] ||
    { echo "build-module: $build has no Module.symvers (missing or empty); run build-kernel.sh first" >&2; exit 1; }
[ -s "$build/include/generated/autoconf.h" ] ||
    { echo "build-module: $build is not prepared (autoconf.h missing or empty); run build-kernel.sh first" >&2; exit 1; }
# Guard the tools the build actually resolves: injector/build.sh takes
# aarch64-linux-android26-clang/ld.lld/llvm-objcopy/llvm-strip from PATH
# (this script prepends $ndk) and make LLVM=1 takes the clang suite.
# Guarding only $ndk/clang let system-PATH substitutes pass silently.
for tool in clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-strip aarch64-linux-android26-clang; do
    [ -x "$ndk/$tool" ] || { echo "build-module: missing $ndk/$tool" >&2; exit 1; }
done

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

command -v find >/dev/null 2>&1 ||
    { echo "build-module: missing find" >&2; exit 1; }

# The scratch wipe is allowed only over a tree this script made (marker
# written at creation below) or an empty directory: an unrelated tree at
# the scratch path must never be deleted for being in the way.
if [ -L "$scratch" ]; then
    rm -f "$scratch"
elif [ -e "$scratch" ] && [ ! -f "$scratch/.pa1q-scratch-marker" ]; then
    if [ ! -d "$scratch" ] || [ -n "$(find "$scratch" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
        echo "build-module: scratch $scratch was not created by this script (no marker) and is not empty; refusing to delete it" >&2
        exit 1
    fi
fi
rm -rf "$scratch"
mkdir -p "$scratch"
printf 'pa1q build-module scratch tree\n' > "$scratch/.pa1q-scratch-marker"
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
# Files and links only: rm -f on a directory named *.cmd exits 1 and
# set -e would abort the build over a name kbuild never reads as a file.
find "$scratch/injector" -maxdepth 1 \( -type f -o -type l \) -name '.*.cmd' -exec rm -f {} +

# build.sh copies SYMVERS over $KERNEL_DIR/Module.symvers; passing the tree's
# own file would be a same-file copy, so stage a copy under out/ first.
symvers=$out/Module.symvers
# KERNEL_BUILD may be OUT itself; a same-file copy fails outright.
if [ ! "$build/Module.symvers" -ef "$symvers" ]; then
    cp "$build/Module.symvers" "$symvers"
fi
symvers_bytes=$(wc -c < "$build/Module.symvers")
staged_bytes=$(wc -c < "$symvers")
if [ "$staged_bytes" -ne "$symvers_bytes" ]; then
    echo "build-module: staged $symvers is $staged_bytes bytes, expected $symvers_bytes; refusing a truncated copy" >&2
    exit 1
fi

# Caller CC/LD/OBJCOPY/XXD/STRIP would bypass the NDK guard above:
# injector/build.sh takes env tools first, so clear them (empty
# triggers its ${VAR:-default} NDK resolution).
PATH=$ndk:$PATH CC= LD= OBJCOPY= XXD= STRIP= KERNEL_DIR="$build" SYMVERS="$symvers" \
    "$scratch/injector/build.sh"

[ -s "$scratch/injector/pa1q_handoff.ko" ] ||
    { echo "build-module: build left no pa1q_handoff.ko" >&2; exit 1; }
[ -s "$scratch/injector/pa1q_handoff.full.ko" ] ||
    { echo "build-module: build left no pa1q_handoff.full.ko" >&2; exit 1; }
handoff_bytes=$(wc -c < "$scratch/injector/pa1q_handoff.ko")
full_bytes=$(wc -c < "$scratch/injector/pa1q_handoff.full.ko")
cp "$scratch/injector/pa1q_handoff.ko" "$out/pa1q_handoff.ko" ||
    { echo "build-module: cannot copy $scratch/injector/pa1q_handoff.ko to $out/pa1q_handoff.ko" >&2
      rm -f "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"; exit 1; }
cp "$scratch/injector/pa1q_handoff.full.ko" "$out/pa1q_handoff.full.ko" ||
    { echo "build-module: cannot copy $scratch/injector/pa1q_handoff.full.ko to $out/pa1q_handoff.full.ko" >&2
      rm -f "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"; exit 1; }
if ! [ -s "$out/pa1q_handoff.ko" ] || ! [ -s "$out/pa1q_handoff.full.ko" ]; then
    echo "build-module: a copied .ko is missing or empty in $out" >&2
    rm -f "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
    exit 1
fi
bytes=$(wc -c < "$out/pa1q_handoff.ko")
if [ "$bytes" -ne "$handoff_bytes" ]; then
    echo "build-module: copied $out/pa1q_handoff.ko is $bytes bytes, expected $handoff_bytes; refusing a truncated copy" >&2
    rm -f "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
    exit 1
fi
full_out_bytes=$(wc -c < "$out/pa1q_handoff.full.ko")
if [ "$full_out_bytes" -ne "$full_bytes" ]; then
    echo "build-module: copied $out/pa1q_handoff.full.ko is $full_out_bytes bytes, expected $full_bytes; refusing a truncated copy" >&2
    rm -f "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
    exit 1
fi
head4() {
    dd if="$1" bs=1 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n'
}
if [ "$(head4 "$out/pa1q_handoff.ko")" != "$(head4 "$scratch/injector/pa1q_handoff.ko")" ] ||
   [ "$(head4 "$out/pa1q_handoff.full.ko")" != "$(head4 "$scratch/injector/pa1q_handoff.full.ko")" ]; then
    echo "build-module: a copied .ko in $out differs from the built module in its first bytes" >&2
    rm -f "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
    exit 1
fi
echo "build-module: $out/pa1q_handoff.ko ($bytes bytes)"
