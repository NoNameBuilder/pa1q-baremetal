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
# Environment: JOBS (10), OUT (harness/linux/out), NDK_BIN,
# PA1Q_FRAGMENT (optional config fragment merged over the copied
# .config, e.g. harness/linux/pa1q.config; every requested line must
# survive olddefconfig verbatim or the build refuses rc1).
set -eu

# dash defers SIGINT while a foreground child runs and resumes the
# script when the child exits 0: a pid-only INT during make still
# published the Image with rc 0 (signal-matrix demo). The traps run
# after the child wait, so INT/TERM stop the build before publish.
trap 'exit 130' INT
trap 'exit 143' TERM

# kconfig honors these path knobs straight from the environment
# (scripts/kconfig/confdata.c conf_get_*name: getenv with no empty
# check), and Makefile's KCONFIG_CONFIG ?= .config cannot override a
# defined-but-empty value -- so they must be unset, not cleared to
# empty, or a caller value redirects the config/autoconf paths away
# from the tree copied and size-checked below.
unset KCONFIG_CONFIG KCONFIG_AUTOCONFIG KCONFIG_AUTOHEADER KCONFIG_RUSTCCFG

# Git identity variables: GIT_DIR and friends override -C "$src" for
# every read below (rev-parse, status, ls-files, worktree), so a caller
# value silently points the dirty checks and the worktree at another
# repository while the config copy still comes from the phone tree.
# GIT_CEILING_DIRECTORIES stays: it only narrows discovery, and the
# test suite relies on it.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE

command -v dirname >/dev/null 2>&1 || { echo "build-kernel: missing dirname" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
# No arguments: a positional SRC/OUT or --help used to be ignored while
# the env tree built instead (or the env refusal named the wrong knob).
[ $# -eq 0 ] || { echo "build-kernel: usage: build-kernel.sh (no arguments; set PA1Q_KERNEL_SRC/PA1Q_FRAGMENT/OUT/JOBS/NDK_BIN in the environment)" >&2; exit 2; }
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
# Absolutize NDK_BIN too: the -x guard below runs in the caller's cwd, but
# the exported PATH entry resolves under make -C's cwd (the build tree), so
# a relative NDK_BIN passed the guard and vanished inside make, after the
# old worktree was already deleted.
case $ndk in
/*) ;;
*) ndk=$PWD/$ndk ;;
esac
# Optional config fragment merged over the copied .config (see the
# merge below). Absolutized like NDK_BIN: merge_config.sh runs under
# the build tree, so a relative spelling would resolve there instead
# of the caller's cwd.
fragment=${PA1Q_FRAGMENT:-}
case $fragment in
/*|'') ;;
*) fragment=$PWD/$fragment ;;
esac
build=$out/kernel

[ -n "$src" ] || { echo "build-kernel: set PA1Q_KERNEL_SRC to the android15-6.6 tree" >&2; exit 1; }
[ -d "$src" ] || { echo "build-kernel: missing $src" >&2; exit 1; }
# -s, not -f: an empty .config passed existence, olddefconfig expanded it to
# defaults, and the script reported success for a generic kernel.
[ -s "$src/.config" ] || { echo "build-kernel: $src has no .config" >&2; exit 1; }
# A fragment that cannot be read refuses here, with the other input
# refusals: after the worktree/Image invalidate below, a refusal would
# destroy the previous Image for a caller typo.
if [ -n "$fragment" ] && { [ ! -f "$fragment" ] || [ ! -r "$fragment" ]; }; then
    echo "build-kernel: PA1Q_FRAGMENT=$fragment is not a readable file" >&2
    exit 1
fi
for tool in dirname make git find cp wc dd od tr rm grep mkdir mv basename; do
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
# The worktree below is built from HEAD, so uncommitted edits to tracked
# files would be silently excluded while .config (untracked) is copied in:
# success would be reported for a kernel that never saw the edits. Refuse
# dirty tracked files; untracked .config/artifacts stay allowed.
dirty=$(git -C "$src" status --porcelain --untracked-files=no) ||
    { echo "build-kernel: cannot read the status of $src" >&2; exit 1; }
if [ -n "$dirty" ]; then
    echo "build-kernel: $src has dirty tracked edits; commit or stash them first (the worktree build would exclude them)" >&2
    printf '%s\n' "$dirty" >&2
    exit 1
fi
# status --porcelain hides edits to files flagged --assume-unchanged
# (shown lowercase by ls-files -v) or --skip-worktree (shown 'S'): on disk
# they may differ from HEAD while git reports clean, and the worktree
# below would silently build the HEAD copy. Refuse those too.
hidden_files=$(git -C "$src" ls-files -v) ||
    { echo "build-kernel: cannot list the tracked files of $src" >&2; exit 1; }
grep_rc=0
hidden=$(printf '%s\n' "$hidden_files" | grep -E '^[a-zS]') || grep_rc=$?
case $grep_rc in
1) hidden= ;;
0) ;;
*) echo "build-kernel: cannot check hidden files of $src (grep exit $grep_rc)" >&2; exit 1 ;;
esac
if [ -n "$hidden" ]; then
    echo "build-kernel: $src has assume-unchanged/skip-worktree tracked files; their edits would be silently excluded from the worktree build" >&2
    printf '%s\n' "$hidden" >&2
    exit 1
fi

# arm64 Image magic ("ARM\x64") at offset 56 (0x38), checked before and
# after the copy: -s alone passed a 1-byte or truncated Image.
check_image() {
    magic=$(dd if="$1" bs=1 skip=56 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
    [ "$magic" = "41524d64" ]
}

# The build tree is deleted and recreated below, so it must be provably ours
# before anything removes it: a build path inside the source tree (OUT=$src)
# would rm -rf a tracked subdirectory of the phone tree, and an unrelated
# checkout sitting at the build path must never be deleted for being in the
# way. OUT is absolutized above; canonicalize both sides before comparing.
# Physical (pwd -P): a logical pwd keeps a symlinked spelling of $src, and
# an OUT spelled through the real path then slips past the prefix check and
# the plain-directory branch rm -rf's inside the source tree.
src_abs=$(cd "$src" && pwd -P)
# Canonicalize $out without creating it: mkdir first would leave an empty
# directory inside $src on exactly the refused runs below. Resolve the
# nearest existing ancestor and re-append the missing suffix.
out_existing=$out
out_suffix=
while [ ! -d "$out_existing" ]; do
    out_suffix=/$(basename "$out_existing")$out_suffix
    out_existing=$(dirname "$out_existing")
done
out_abs=$(cd "$out_existing" && pwd -P)$out_suffix
build_abs=$out_abs/kernel
case $build_abs/ in
"$src_abs"/*)
    echo "build-kernel: build tree $build_abs is inside the source tree $src_abs; refusing to delete it" >&2
    exit 1
    ;;
esac
mkdir -p "$out"
if [ -e "$build/.git" ]; then
    # Only a worktree registered to $src may be removed, and by git itself:
    # no prune (it would clear unrelated stale registrations) and no rm -rf
    # fallback (it would delete somebody else's checkout).
    # Capture the list first: in a pipeline only grep's status survives, so
    # a failed git read fell through to the not-registered refusal, and the
    # unanchored regex pattern could miss (or false-match) a build path
    # holding regex metacharacters. -F makes the path literal.
    worktrees=$(git -C "$src" worktree list --porcelain) ||
        { echo "build-kernel: cannot list worktrees of $src" >&2; exit 1; }
    if printf '%s\n' "$worktrees" | grep -qxF "worktree $build_abs"; then
        git -C "$src" worktree remove --force "$build" ||
            { echo "build-kernel: cannot remove the old worktree at $build" >&2; exit 1; }
    else
        echo "build-kernel: $build is a checkout that is not a worktree of $src; refusing to delete it" >&2
        exit 1
    fi
elif [ -L "$build" ]; then
    # A symlink is removed as a link only; its target is never entered.
    rm -f "$build"
elif [ -e "$build" ]; then
    # A plain directory is provably ours only when empty (a finished
    # worktree carries .git, handled above). Anything in it predates us:
    # refuse by name instead of rm -rf'ing somebody else's files.
    if [ ! -d "$build" ] || [ -n "$(find "$build" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
        echo "build-kernel: $build exists and is neither an empty directory nor a worktree of $src; refusing to delete it" >&2
        exit 1
    fi
    # An empty plain directory is left in place: worktree add accepts it.
    :
fi
# Invalidate the previous Image only after every refusal above: a failed
# build must not leave a stale artifact the gate can still pass on, but
# a refused run must not delete the previous Image either.
rm -f "$out/Image" "$out/.Image.tmp"
git -C "$src" worktree add "$build" HEAD
cp "$src/.config" "$build/.config"
config_bytes=$(wc -c < "$src/.config")
copied_bytes=$(wc -c < "$build/.config")
if [ "$copied_bytes" -ne "$config_bytes" ]; then
    echo "build-kernel: copied $build/.config is $copied_bytes bytes, expected $config_bytes; refusing a truncated copy" >&2
    exit 1
fi

# The phone config enables GKI module signing and trims unused ksymtab entries
# against Kleaf's abi_symbollist.raw. A plain `make Image` generates neither,
# and its host extract-cert uses OpenSSL ENGINE calls that OpenSSL 4 removed.
# None of it affects the exported symbol CRCs, so the harness kernel turns
# signing off, keeps every ksymtab entry, and loads the rebuilt module unsigned.
"$build/scripts/config" --file "$build/.config" \
    -d MODULE_SIG_PROTECT -d MODULE_SIG -d MODULE_SIG_ALL \
    -d SYSTEM_TRUSTED_KEYRING -d SYSTEM_REVOCATION_LIST \
    -d TRIM_UNUSED_KSYMS --set-str UNUSED_KSYMS_WHITELIST ""

# Optional fragment (PA1Q_FRAGMENT, e.g. harness/linux/pa1q.config): merge
# -m only (no make) over the copied .config with the in-tree
# merge_config.sh, the same tool the top Makefile uses for kselftest
# merges. It must run in the build tree: its temp files and default
# .config are relative. KCONFIG_CONFIG is set for this command only --
# it was unset above so a caller value cannot redirect the build.
merge_script=$build/scripts/kconfig/merge_config.sh
if [ -n "$fragment" ]; then
    [ -f "$merge_script" ] || { echo "build-kernel: $merge_script is missing; cannot merge PA1Q_FRAGMENT" >&2; exit 1; }
    if ! ( cd "$build" && KCONFIG_CONFIG="$build/.config" sh "$merge_script" -m "$build/.config" "$fragment" ); then
        echo "build-kernel: cannot merge PA1Q_FRAGMENT=$fragment into $build/.config" >&2
        exit 1
    fi
fi

export PATH=$ndk:$PATH
# Clear every caller variable the kernel Makefile folds into flags by
# origin-environment value (KAFLAGS, HOSTLDFLAGS, USERLDFLAGS,
# HOSTLDLIBS, HOSTRUSTFLAGS) plus CROSS_COMPILE (scripts/Makefile.clang
# builds the clang --prefix from it) and the CPATH include/lib trio
# clang/gcc honor for host tools. KBUILD_OUTPUT/KBUILD_EXTMOD are
# cleared (empty reads as unset) because the top Makefile honors them
# from the environment and would redirect the object tree or turn
# this build into an external-module build in another tree.
MAKEFLAGS= HOSTCFLAGS= HOSTCXXFLAGS= USERCFLAGS= KCFLAGS= KAFLAGS= HOSTLDFLAGS= USERLDFLAGS= HOSTLDLIBS= HOSTRUSTFLAGS= CROSS_COMPILE= KBUILD_OUTPUT= KBUILD_EXTMOD= CPATH= C_INCLUDE_PATH= LIBRARY_PATH= make -C "$build" ARCH=arm64 LLVM=1 olddefconfig
# A fragment symbol olddefconfig dropped or clamped (unmet deps, =y to
# =m) must refuse by name here, before any Image builds: rc0 on a kernel
# missing the requested drivers is the silent-drop failure this guards.
# Every requested CONFIG_ line must appear verbatim in the final .config.
if [ -n "$fragment" ]; then
    dropped=
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in
        CONFIG_*=*) ;;
        '# CONFIG_'*' is not set') ;;
        *) continue ;;
        esac
        grep -qxF "$line" "$build/.config" || dropped="$dropped $line"
    done < "$fragment"
    if [ -n "$dropped" ]; then
        echo "build-kernel: PA1Q_FRAGMENT=$fragment symbols did not survive olddefconfig (dropped or clamped):$dropped" >&2
        exit 1
    fi
fi
# `modules` is not for the modules: it is what writes the complete
# Module.symvers, including the built-in exports a module links against.
MAKEFLAGS= HOSTCFLAGS= HOSTCXXFLAGS= USERCFLAGS= KCFLAGS= KAFLAGS= HOSTLDFLAGS= USERLDFLAGS= HOSTLDLIBS= HOSTRUSTFLAGS= CROSS_COMPILE= KBUILD_OUTPUT= KBUILD_EXTMOD= CPATH= C_INCLUDE_PATH= LIBRARY_PATH= make -C "$build" ARCH=arm64 LLVM=1 -j"$jobs" Image modules
[ -s "$build/arch/arm64/boot/Image" ] ||
    { echo "build-kernel: make left no Image at $build/arch/arm64/boot/Image" >&2; exit 1; }
check_image "$build/arch/arm64/boot/Image" ||
    { echo "build-kernel: $build/arch/arm64/boot/Image is not an arm64 Image (bad magic at offset 56)" >&2; exit 1; }
src_bytes=$(wc -c < "$build/arch/arm64/boot/Image")
[ "$src_bytes" -ge 1048576 ] ||
    { echo "build-kernel: $build/arch/arm64/boot/Image is only $src_bytes bytes; refusing a truncated Image" >&2; exit 1; }
# Publish atomically (same temp+mv idiom as injector/build.sh): copy to
# a same-directory temp, verify there, then mv into place. A kill
# mid-copy leaves only the ignored temp; the invalidate-first rm above
# already removed any previous Image, so no partial-fresh Image can be
# mistaken for a complete one.
cp "$build/arch/arm64/boot/Image" "$out/.Image.tmp" ||
    { echo "build-kernel: cannot copy $build/arch/arm64/boot/Image to $out/.Image.tmp" >&2
      rm -f "$out/.Image.tmp" "$out/Image"; exit 1; }
if ! check_image "$out/.Image.tmp"; then
    echo "build-kernel: copied $out/.Image.tmp is not an arm64 Image (bad magic at offset 56)" >&2
    rm -f "$out/.Image.tmp" "$out/Image"
    exit 1
fi

bytes=$(wc -c < "$out/.Image.tmp")
# -s and magic both pass a copy truncated after the magic: the copied
# size must equal the pre-copy size exactly.
if [ "$bytes" -ne "$src_bytes" ]; then
    echo "build-kernel: copied $out/.Image.tmp is $bytes bytes, expected $src_bytes; refusing a truncated copy" >&2
    rm -f "$out/.Image.tmp" "$out/Image"
    exit 1
fi
mv "$out/.Image.tmp" "$out/Image"
echo "build-kernel: $out/Image ($bytes bytes)"
echo "build-kernel: module tree $build"
