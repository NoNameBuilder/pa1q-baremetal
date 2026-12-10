#!/bin/sh
# Build a QEMU-bootable Image from the module's kernel source tree.
#
#   PA1Q_KERNEL_SRC=/path/android15-6.6 ./harness/linux/build-kernel.sh
#
# The source tree on this machine already carries a .config and module-build
# artifacts, and kbuild refuses O= for a tree with a .config. Build in a
# throwaway git worktree at the same commit instead: the phone tree and its
# Module.symvers (the DZIF one the phone module is linked against) stay
# untouched, and the build tree is left at out/kernel for build-module.sh.
#
# Environment: JOBS (10), OUT (harness/linux/out), NDK_BIN.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
src=${PA1Q_KERNEL_SRC:-}
out=${OUT:-"$here/out"}
# Absolutize OUT: git -C "$src" resolves a relative worktree path under $src,
# while the shell resolves it under the caller's cwd -- the tree would be
# created in one place and copied from another.
case $out in
/*) ;;
*) out=$PWD/$out ;;
esac
jobs=${JOBS:-10}
ndk=${NDK_BIN:-/home/signalss/android-ndk-r27/toolchains/llvm/prebuilt/linux-x86_64/bin}
build=$out/kernel

[ -n "$src" ] || { echo "build-kernel: set PA1Q_KERNEL_SRC to the android15-6.6 tree" >&2; exit 1; }
[ -d "$src" ] || { echo "build-kernel: missing $src" >&2; exit 1; }
[ -f "$src/.config" ] || { echo "build-kernel: $src has no .config" >&2; exit 1; }
for tool in make git; do
    command -v "$tool" >/dev/null 2>&1 || { echo "build-kernel: missing $tool" >&2; exit 1; }
done
# LLVM=1 makes kbuild use the whole NDK LLVM suite, not clang alone: a
# clang-only NDK_BIN used to pass this guard, delete the old build tree,
# then fail inside make.
for tool in clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-strip; do
    [ -x "$ndk/$tool" ] || { echo "build-kernel: missing $ndk/$tool" >&2; exit 1; }
done

git -C "$src" rev-parse --git-dir >/dev/null 2>&1 ||
    { echo "build-kernel: $src is not a git tree" >&2; exit 1; }

mkdir -p "$out"
if [ -e "$build/.git" ]; then
    git -C "$src" worktree remove --force "$build" 2>/dev/null || rm -rf "$build"
fi
rm -rf "$build"
# If the remove above failed and the rm -rf fallback ran instead, the tree is
# still registered as a worktree of $src; re-adding the same path then fails
# with "already registered". Prune clears exactly that stale registration.
git -C "$src" worktree prune
git -C "$src" worktree add --detach "$build" HEAD
cp "$src/.config" "$build/.config"

# The phone config enables GKI module signing and trims unused ksymtab entries
# against Kleaf's abi_symbollist.raw. A plain `make Image` generates neither,
# and its host extract-cert uses OpenSSL ENGINE calls that OpenSSL 4 removed.
# None of it affects the exported symbol CRCs, so the harness kernel turns
# signing off, keeps every ksymtab entry, and loads the rebuilt module unsigned.
"$build/scripts/config" --file "$build/.config" \
    -d MODULE_SIG_PROTECT -d MODULE_SIG -d MODULE_SIG_ALL \
    -d SYSTEM_TRUSTED_KEYRING -d SYSTEM_REVOCATION_LIST \
    -d TRIM_UNUSED_KSYMS --set-str UNUSED_KSYMS_WHITELIST ""

export PATH=$ndk:$PATH
make -C "$build" ARCH=arm64 LLVM=1 olddefconfig
# `modules` is not for the modules: it is what writes the complete
# Module.symvers, including the built-in exports a module links against.
make -C "$build" ARCH=arm64 LLVM=1 -j"$jobs" Image modules
cp "$build/arch/arm64/boot/Image" "$out/Image"

bytes=$(wc -c < "$out/Image")
echo "build-kernel: $out/Image ($bytes bytes)"
echo "build-kernel: module tree $build"
