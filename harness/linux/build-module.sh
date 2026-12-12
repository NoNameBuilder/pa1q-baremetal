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

# dash defers SIGINT while a foreground child runs and resumes the
# script when the child exits 0: a pid-only INT during the injector
# build still published the .ko pair with rc 0 (signal-matrix demo).
# The traps run after the child wait, so INT/TERM stop the build
# before publish.
trap 'exit 130' INT
trap 'exit 143' TERM

# Same kconfig path knobs as build-kernel.sh: the injector make can
# run syncconfig, which honors KCONFIG_CONFIG & friends from the
# environment (confdata.c getenv, no empty check; Makefile ?= cannot
# override a defined empty). Unset, not cleared.
unset KCONFIG_CONFIG KCONFIG_AUTOCONFIG KCONFIG_AUTOHEADER KCONFIG_RUSTCCFG

command -v dirname >/dev/null 2>&1 || { echo "build-module: missing dirname" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# No arguments: a positional KERNEL_BUILD or --help used to be ignored
# while the env/default tree built instead.
[ $# -eq 0 ] || { echo "build-module: usage: build-module.sh (no arguments; set KERNEL_BUILD/OUT/NDK_BIN in the environment)" >&2; exit 2; }
out=${OUT:-"$here/out"}
# Absolutize OUT and KERNEL_BUILD under the caller's cwd, like
# build-kernel.sh's OUT and the NDK_BIN block below: both are handed
# onward (KERNEL_DIR/SYMVERS to injector/build.sh), and a relative
# spelling resolves under whatever cwd that build runs in, not the
# caller's -- the guards here proved the caller's-cwd path only.
case $out in
/*) ;;
*) out=$PWD/$out ;;
esac
build=${KERNEL_BUILD:-"$out/kernel"}
case $build in
/*) ;;
*) build=$PWD/$build ;;
esac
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

for tool in dirname find cp wc dd od tr rm mkdir mv; do
    command -v "$tool" >/dev/null 2>&1 || { echo "build-module: missing $tool" >&2; exit 1; }
done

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
rm -f "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko" \
      "$out/.pa1q_handoff.ko.tmp" "$out/.pa1q_handoff.full.ko.tmp" \
      "$out/.Module.symvers.tmp"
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
symvers_tmp=$out/.Module.symvers.tmp
# KERNEL_BUILD may be OUT itself; a same-file copy fails outright.
# Stage to a same-directory temp and mv into place only after the size
# check passes (injector/build.sh idiom): a truncated copy then leaves
# no partial-fresh staged file, instead of replacing the previous one.
if [ ! "$build/Module.symvers" -ef "$symvers" ]; then
    cp "$build/Module.symvers" "$symvers_tmp" ||
        { echo "build-module: cannot copy $build/Module.symvers to $symvers_tmp" >&2
          rm -f "$symvers_tmp" "$symvers"; exit 1; }
    staged=$symvers_tmp
else
    staged=$symvers
fi
symvers_bytes=$(wc -c < "$build/Module.symvers")
staged_bytes=$(wc -c < "$staged")
if [ "$staged_bytes" -ne "$symvers_bytes" ]; then
    echo "build-module: staged $staged is $staged_bytes bytes, expected $symvers_bytes; refusing a truncated copy" >&2
    rm -f "$symvers_tmp" "$symvers"
    exit 1
fi
if [ "$staged" != "$symvers" ]; then
    mv "$symvers_tmp" "$symvers"
fi

# Caller CC/LD/OBJCOPY/XXD/STRIP would bypass the NDK guard above:
# injector/build.sh takes env tools first, so clear them (empty
# triggers its ${VAR:-default} NDK resolution). KBUILD_OUTPUT/
# KBUILD_EXTMOD ride along: the kernel Makefile honors them from the
# environment and would redirect the external-module build.
PATH=$ndk:$PATH CC= LD= OBJCOPY= XXD= STRIP= MAKEFLAGS= KCFLAGS= KAFLAGS= EXTRA_CFLAGS= HOSTCFLAGS= HOSTCXXFLAGS= USERCFLAGS= HOSTLDFLAGS= USERLDFLAGS= HOSTLDLIBS= HOSTRUSTFLAGS= KBUILD_OUTPUT= KBUILD_EXTMOD= CPATH= C_INCLUDE_PATH= LIBRARY_PATH= KERNEL_DIR="$build" SYMVERS="$symvers" \
    "$scratch/injector/build.sh"

[ -s "$scratch/injector/pa1q_handoff.ko" ] ||
    { echo "build-module: build left no pa1q_handoff.ko" >&2; exit 1; }
[ -s "$scratch/injector/pa1q_handoff.full.ko" ] ||
    { echo "build-module: build left no pa1q_handoff.full.ko" >&2; exit 1; }
handoff_bytes=$(wc -c < "$scratch/injector/pa1q_handoff.ko")
full_bytes=$(wc -c < "$scratch/injector/pa1q_handoff.full.ko")
head4() {
    dd if="$1" bs=1 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n'
}
# ELF gate before any copy (mirror injector/run.sh): a .ko whose first
# bytes are not the ELF magic is not a module, however long it is. A
# valid ELF64 module is also at least a 64-byte Elf64_Ehdr, so a
# magic-only 4-byte file is refused here too.
check_elf() {
    [ "$(wc -c < "$1")" -ge 64 ] && [ "$(head4 "$1")" = "7f454c46" ]
}
if ! check_elf "$scratch/injector/pa1q_handoff.ko"; then
    echo "build-module: $scratch/injector/pa1q_handoff.ko is not an ELF binary" >&2
    exit 1
fi
if ! check_elf "$scratch/injector/pa1q_handoff.full.ko"; then
    echo "build-module: $scratch/injector/pa1q_handoff.full.ko is not an ELF binary" >&2
    exit 1
fi
# Publish atomically (same temp+mv idiom as injector/build.sh): copy
# both to same-directory temps, verify size and head4 there, then mv
# the full module first and the handoff module last (the commit point).
# Any failure removes both temps and both finals.
handoff_tmp=$out/.pa1q_handoff.ko.tmp
full_tmp=$out/.pa1q_handoff.full.ko.tmp
cp "$scratch/injector/pa1q_handoff.ko" "$handoff_tmp" ||
    { echo "build-module: cannot copy $scratch/injector/pa1q_handoff.ko to $handoff_tmp" >&2
      rm -f "$handoff_tmp" "$full_tmp" "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"; exit 1; }
cp "$scratch/injector/pa1q_handoff.full.ko" "$full_tmp" ||
    { echo "build-module: cannot copy $scratch/injector/pa1q_handoff.full.ko to $full_tmp" >&2
      rm -f "$handoff_tmp" "$full_tmp" "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"; exit 1; }
if ! [ -s "$handoff_tmp" ] || ! [ -s "$full_tmp" ]; then
    echo "build-module: a copied .ko is missing or empty in $out" >&2
    rm -f "$handoff_tmp" "$full_tmp" "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
    exit 1
fi
bytes=$(wc -c < "$handoff_tmp")
if [ "$bytes" -ne "$handoff_bytes" ]; then
    echo "build-module: copied $handoff_tmp is $bytes bytes, expected $handoff_bytes; refusing a truncated copy" >&2
    rm -f "$handoff_tmp" "$full_tmp" "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
    exit 1
fi
full_out_bytes=$(wc -c < "$full_tmp")
if [ "$full_out_bytes" -ne "$full_bytes" ]; then
    echo "build-module: copied $full_tmp is $full_out_bytes bytes, expected $full_bytes; refusing a truncated copy" >&2
    rm -f "$handoff_tmp" "$full_tmp" "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
    exit 1
fi
if [ "$(head4 "$handoff_tmp")" != "$(head4 "$scratch/injector/pa1q_handoff.ko")" ] ||
   [ "$(head4 "$full_tmp")" != "$(head4 "$scratch/injector/pa1q_handoff.full.ko")" ]; then
    echo "build-module: a copied .ko in $out differs from the built module in its first bytes" >&2
    rm -f "$handoff_tmp" "$full_tmp" "$out/pa1q_handoff.ko" "$out/pa1q_handoff.full.ko"
    exit 1
fi
mv "$full_tmp" "$out/pa1q_handoff.full.ko"
mv "$handoff_tmp" "$out/pa1q_handoff.ko"
echo "build-module: $out/pa1q_handoff.ko ($bytes bytes)"
