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
for tool in "$cc" "$ld" "$objcopy" "$xxd" "$strip" make gcc g++ od grep wc cp touch cmp tr mkdir rmdir dirname rm mv ln; do
    command -v "$tool" >/dev/null 2>&1 || { echo "build.sh: missing $tool" >&2; exit 1; }
done

here=$(cd "$(dirname "$0")" && pwd)

# One build at a time in this directory: the outputs share fixed names, so
# two concurrent builds interleave the up-front rm, the strip/header temps
# and the loader temps and can publish a pair mixed from both. mkdir is the
# atomic test-and-set. The EXIT trap drops the lock on every exit, INT/TERM
# included (they re-exit through EXIT); a SIGKILLed build leaves it behind
# with its pid recorded, and the next build breaks it only on proof
# that pid is dead (below) -- otherwise remove "$here/.build.lock" by hand.
lockdir=$here/.build.lock
# The pid is written to a sibling temp BEFORE the mkdir and hardlinked
# into the lock after it: the link is one atomic syscall, so a holder
# that dies in the mkdir-to-link gap is the only way to leave a pid-less
# lock, and that gap holds nothing else. A pid-less lock older than a
# minute therefore has no live owner mid-link and breaks like a dead
# pid (below); a fresh pid-less lock still refuses.
locktmp=$here/.build.lock.tmp.$$
lock_refused() {
    rm -f "$locktmp"
    echo "build.sh: another build is running ($here/.build.lock exists); refusing a concurrent build. If no build is running (a SIGKILLed build leaves the lock), remove that directory first" >&2
    exit 1
}
printf '%s\n' "$$" > "$locktmp" ||
    { echo "build.sh: cannot record the build pid in $lockdir" >&2; exit 1; }
if ! mkdir "$lockdir" 2>/dev/null; then
    # Stale break, only on proof the recorded owner is dead: the pid
    # file names a decimal pid whose /proc entry is gone (a reused pid
    # would have one; a zombie keeps one, so a just-killed builder
    # still refuses until reaped), or the lock is pid-less and older
    # than a minute (above). A garbled pid file proves nothing and
    # keeps the manual refusal. One breaker at a time: mkdir
    # .breaking inside the lock is the atomic claim, and the lock
    # cannot be recreated until the claimer removes it, so the
    # claimer can never remove a successor's fresh lock.
    lock_pid=
    [ -f "$lockdir/pid" ] && read -r lock_pid < "$lockdir/pid" || lock_pid=
    case "$lock_pid" in
    ''|*[!0-9]*|0) lock_pid= ;;
    esac
    lock_stale=
    if [ -n "$lock_pid" ] && [ "$lock_pid" != "$$" ] &&
       [ -d /proc ] && [ ! -e "/proc/$lock_pid" ]; then
        lock_stale=1
    elif [ -z "$lock_pid" ] && [ ! -s "$lockdir/pid" ]; then
        lock_ref=$here/.build.lock.ref.$$
        if touch -d '60 seconds ago' "$lock_ref" 2>/dev/null &&
           [ ! "$lockdir" -nt "$lock_ref" ]; then
            lock_stale=1
        fi
        rm -f "$lock_ref"
    fi
    if [ -n "$lock_stale" ] && mkdir "$lockdir/.breaking" 2>/dev/null; then
        rm -f "$lockdir/pid"
        rmdir "$lockdir/.breaking"
        rmdir "$lockdir"
        mkdir "$lockdir" 2>/dev/null || lock_refused
    else
        lock_refused
    fi
fi
ln "$locktmp" "$lockdir/pid" ||
    { rm -f "$locktmp"; echo "build.sh: cannot record the build pid in $lockdir" >&2; rmdir "$lockdir"; exit 1; }
rm -f "$locktmp"
trap 'rm -f "$lockdir/pid" 2>/dev/null; rmdir "$lockdir" 2>/dev/null || true' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
      "$here/.pa1qgo.tmp" "$here/.pa1qgo-static.tmp" \
      "$here/.pa1q_el1.ko.tmp" "$here/.pa1q_handoff.ko.tmp"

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
# A truncated xxd stream can still exit 0 with a short array: the header
# must declare the input's real size (xxd -i emits
# "unsigned int <name>_len = <bytes>;") before it is published. The
# _len line alone does not prove the body: a renamed array fails only
# later as an undeclared-name compile error in handoff.c/load.c/go.c,
# and a short body under a true _len silently loads garbage. Verify
# all three: the `unsigned char <name>[] = {` line, the _len line for
# the input's real byte count, and one 0xNN token per input byte.
verify_header() { # tmpfile name bytes
    grep -Fq "unsigned char $2[] = {" "$1" &&
    grep -Fq "unsigned int $2_len = $3;" "$1" &&
    [ "$(grep -o '0x[0-9a-f][0-9a-f]' "$1" | wc -l | tr -d ' ')" = "$3" ]
}
grep_rc=0
verify_header "$here/.stub_img.h.tmp" stub_img "$(wc -c < "$here/stub.bin" | tr -d ' ')" || grep_rc=$?
if [ "$grep_rc" != 0 ]; then
    echo "build.sh: stub_img.h does not declare the stub blob size" >&2
    rm -f "$here/.stub_img.h.tmp" "$here/stub_img.h"; exit 1
fi
mv "$here/.stub_img.h.tmp" "$here/stub_img.h"

# Same-file copy would fail outright; the tree's own Module.symvers is
# already where modpost reads it. An empty SYMVERS is never valid (modpost
# then fails on every symbol as undefined, without naming this file).
[ -f "$SYMVERS" ] && [ -s "$SYMVERS" ] ||
    { echo "build.sh: SYMVERS $SYMVERS is missing or empty" >&2; exit 1; }
# A symlinked dest would send the copy (and the touch below) outside the
# tree modpost reads; refuse it instead of following it.
if [ -L "$KERNEL_DIR/Module.symvers" ]; then
    echo "build.sh: $KERNEL_DIR/Module.symvers is a symlink; refusing to copy SYMVERS through it" >&2
    exit 1
fi
if [ ! "$SYMVERS" -ef "$KERNEL_DIR/Module.symvers" ]; then
    cp "$SYMVERS" "$KERNEL_DIR/.Module.symvers.tmp" ||
        { echo "build.sh: cannot copy SYMVERS to $KERNEL_DIR/.Module.symvers.tmp" >&2; rm -f "$KERNEL_DIR/.Module.symvers.tmp"; exit 1; }
    cmp -s "$SYMVERS" "$KERNEL_DIR/.Module.symvers.tmp" ||
        { echo "build.sh: copied $KERNEL_DIR/.Module.symvers.tmp differs from $SYMVERS; refusing a corrupt copy" >&2; rm -f "$KERNEL_DIR/.Module.symvers.tmp"; exit 1; }
    mv "$KERNEL_DIR/.Module.symvers.tmp" "$KERNEL_DIR/Module.symvers"
    # cmp above verified the temp against SYMVERS at copy time; a
    # source rewritten between that cmp and the mv (same size, so
    # the wc check below cannot see it) would leave the tree with
    # CRCs the named SYMVERS no longer holds. Re-compare the
    # published file and refuse by name; the next build recopies.
    cmp -s "$SYMVERS" "$KERNEL_DIR/Module.symvers" ||
        { echo "build.sh: $SYMVERS changed during the copy to $KERNEL_DIR/Module.symvers; refusing a stale copy (rerun the build)" >&2; exit 1; }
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
# Strip to a temp and verify before publishing: in place, a strip that
# truncates or empties the output leaves a fresh-looking final module
# behind that run.sh's freshness check would accept. A valid ELF64 module
# is at least a 64-byte Elf64_Ehdr with the ELF magic.
for module in pa1q_el1 pa1q_handoff; do
    cp "$here/$module.ko" "$here/$module.full.ko"
    "$strip" -d -o "$here/.$module.ko.tmp" "$here/$module.full.ko" ||
        { echo "build.sh: cannot strip $module.ko" >&2; rm -f "$here/.$module.ko.tmp" "$here/$module.ko"; exit 1; }
    [ -s "$here/.$module.ko.tmp" ] ||
        { echo "build.sh: $module.ko is missing or empty after make/strip" >&2; rm -f "$here/.$module.ko.tmp" "$here/$module.ko"; exit 1; }
    stripped_bytes=$(wc -c < "$here/.$module.ko.tmp")
    head4=$(od -An -tx1 -N4 "$here/.$module.ko.tmp" | tr -d ' \n')
    if [ "$stripped_bytes" -lt 64 ] || [ "$head4" != 7f454c46 ]; then
        echo "build.sh: $module.ko is $stripped_bytes bytes with head $head4 after strip, not an ELF module (>=64 bytes, ELF magic); refusing it" >&2
        rm -f "$here/.$module.ko.tmp" "$here/$module.ko"
        exit 1
    fi
    mv "$here/.$module.ko.tmp" "$here/$module.ko"
done

"$xxd" -i -n ko_img "$here/pa1q_el1.ko" > "$here/.ko_img.h.tmp" ||
    { echo "build.sh: cannot dump the module blob" >&2; rm -f "$here/.ko_img.h.tmp" "$here/ko_img.h"; exit 1; }
verify_header "$here/.ko_img.h.tmp" ko_img "$(wc -c < "$here/pa1q_el1.ko" | tr -d ' ')" ||
    { echo "build.sh: ko_img.h does not declare the module size" >&2; rm -f "$here/.ko_img.h.tmp" "$here/ko_img.h"; exit 1; }
mv "$here/.ko_img.h.tmp" "$here/ko_img.h"
"$xxd" -i -n go_img "$here/pa1q_handoff.ko" > "$here/.go_img.h.tmp" ||
    { echo "build.sh: cannot dump the go blob" >&2; rm -f "$here/.go_img.h.tmp" "$here/go_img.h"; exit 1; }
verify_header "$here/.go_img.h.tmp" go_img "$(wc -c < "$here/pa1q_handoff.ko" | tr -d ' ')" ||
    { echo "build.sh: go_img.h does not declare the go blob size" >&2; rm -f "$here/.go_img.h.tmp" "$here/go_img.h"; exit 1; }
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
