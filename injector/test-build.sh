#!/bin/sh
# Fake-tools regression driver for injector/build.sh: no real kernel
# build runs. A copied build.sh runs under fake cc/ld/objcopy/xxd/strip/
# make (plus per-case fake od/grep) that record argv and create fake
# outputs, so every guard, refusal and output of the real script is
# pinned by name. Scratch lives under tmp/ and is removed.
set -u
here=$(cd "$(dirname "$0")" && pwd)
work=$here/../tmp/injector-build-test
trap 'rm -rf "$work"' EXIT INT TERM
rm -rf "$work"
mkdir -p "$work"
work=$(cd "$work" && pwd)
fail=0
note() { echo "build: pass: $*"; }
bad() { echo "build: FAIL: $*" >&2; fail=1; }

fakes=$work/fakes
mkdir -p "$fakes"

cat > "$fakes/cc" <<'EOF'
#!/bin/sh
printf 'cc %s\n' "$*" >> "$FAKE_LOG"
if [ "${FAKE_CC_FAIL:-0}" = 1 ]; then exit 3; fi
out=
prev=
for a in "$@"; do
    if [ "$prev" = -o ]; then out=$a; fi
    prev=$a
done
printf 'fake-cc-output\n' > "$out"
EOF
cat > "$fakes/ld.lld" <<'EOF'
#!/bin/sh
printf 'ld %s\n' "$*" >> "$FAKE_LOG"
out=
prev=
for a in "$@"; do
    if [ "$prev" = -o ]; then out=$a; fi
    prev=$a
done
printf 'fake-stub-elf\n' > "$out"
EOF
cat > "$fakes/objcopy" <<'EOF'
#!/bin/sh
printf 'objcopy %s\n' "$*" >> "$FAKE_LOG"
out=
for a in "$@"; do out=$a; done
case "${FAKE_STUB:-good}" in
empty) : > "$out" ;;
unresolved) printf '\000\000\000\224stubblobxx' > "$out" ;;
unresolved2) printf '\000\000\000\024stubblobxx' > "$out" ;;
*) printf 'stubblob-16bytes' > "$out" ;;
esac
EOF
cat > "$fakes/xxd" <<'EOF'
#!/bin/sh
printf 'xxd %s\n' "$*" >> "$FAKE_LOG"
name=
prev=
for a in "$@"; do
    if [ "$prev" = -n ]; then name=$a; fi
    prev=$a
done
printf 'unsigned char %s[] = {0};\nunsigned int %s_len = 0;\n' "$name" "$name"
EOF
cat > "$fakes/strip" <<'EOF'
#!/bin/sh
printf 'strip %s\n' "$*" >> "$FAKE_LOG"
out=
prev=
for a in "$@"; do
    if [ "$prev" = -o ]; then out=$a; fi
    prev=$a
done
in=
for a in "$@"; do in=$a; done
cat "$in" > "$out"
EOF
cat > "$fakes/make" <<'EOF'
#!/bin/sh
printf 'make %s\n' "$*" >> "$FAKE_LOG"
if [ "${FAKE_MAKE_FAIL:-0}" = 1 ]; then exit 3; fi
dir=
for a in "$@"; do
    case $a in M=*) dir=${a#M=} ;; esac
done
case "${FAKE_MAKE_KO:-good}" in
good)
    printf 'el1-ko-bytes\n' > "$dir/pa1q_el1.ko"
    printf 'handoff-ko-bytes\n' > "$dir/pa1q_handoff.ko"
    ;;
empty)
    : > "$dir/pa1q_el1.ko"
    : > "$dir/pa1q_handoff.ko"
    ;;
none) ;;
esac
exit 0
EOF
chmod +x "$fakes/cc" "$fakes/ld.lld" "$fakes/objcopy" "$fakes/xxd" \
         "$fakes/strip" "$fakes/make"

root=$work/root
inj=$root/injector
kdir=$work/kdir
sym=$work/Module.symvers
log=$work/tools.log
outlog=$work/build.out
errlog=$work/build.err
CASE_PATH=
FAKE_STUB=good
FAKE_MAKE_KO=good
FAKE_CC_FAIL=0
FAKE_MAKE_FAIL=0

reset_case() {
    rm -rf "$root" "$kdir"
    mkdir -p "$inj" "$root/stub" "$kdir"
    cp "$here/build.sh" "$inj/build.sh"
    chmod +x "$inj/build.sh"
    printf 'int main(void){return 0;}\n' > "$inj/load.c"
    printf 'int main(void){return 0;}\n' > "$inj/go.c"
    printf 'fake entry\n' > "$root/stub/entry.S"
    printf 'fake script\n' > "$root/stub/blob.ld"
    printf 'fake-crcs\n' > "$sym"
    : > "$log"
    CASE_PATH=$fakes:$PATH
    FAKE_STUB=good
    FAKE_MAKE_KO=good
    FAKE_CC_FAIL=0
    FAKE_MAKE_FAIL=0
}

run_build() {
    env PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
        OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
        KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
        FAKE_STUB="$FAKE_STUB" FAKE_MAKE_KO="$FAKE_MAKE_KO" \
        FAKE_CC_FAIL="$FAKE_CC_FAIL" FAKE_MAKE_FAIL="$FAKE_MAKE_FAIL" \
        "$inj/build.sh" >"$outlog" 2>"$errlog"
}

expect_rc() { # want, label
    if [ "$rc" != "$1" ]; then
        bad "$2 rc=$rc want $1"; sed -n '1,5p' "$errlog" >&2
    fi
}

expect_err() { # exact line, label
    if ! grep -qxF "$1" "$errlog"; then
        bad "$2 stderr is not exactly: $1"; sed -n '1,5p' "$errlog" >&2
    fi
}

expect_log() { # needle, label
    grep -qF -- "$1" "$log" || bad "$2 missing from tool argv: $1"
}

expect_absent() {
    [ ! -e "$1" ] || bad "$2 exists: $1"
}

expect_present() {
    [ -s "$1" ] || bad "$2 missing or empty: $1"
}

# B1 happy path, twice (the up-front rm makes a rerun clean): outputs,
# exact stdout, tool argv, symvers copy.
reset_case
rc=0; run_build || rc=$?
expect_rc 0 "happy build"
for f in stub.bin stub_img.h ko_img.h go_img.h pa1q_el1.ko \
         pa1q_el1.full.ko pa1q_handoff.ko pa1q_handoff.full.ko \
         pa1qload pa1qload-static pa1qgo pa1qgo-static; do
    expect_present "$inj/$f" "happy output $f"
done
printf 'injector: %s/pa1q_el1.ko\ninjector: %s/pa1q_handoff.ko (16 bytes of stub)\ninjector: %s/pa1qgo\n' \
    "$inj" "$inj" "$inj" >"$work/expected.out"
cmp -s "$work/expected.out" "$outlog" ||
    { bad "happy stdout is not the exact 3 lines"; cat "$outlog" >&2; }
expect_log "-DPA1Q_BAR_COLOR=0xFF123456" "stub compile"
expect_log "-nostdlib -ffreestanding" "stub compile"
expect_log "-T $inj/../stub/blob.ld -e pa1q_handoff" "stub link"
expect_log "--only-section=.stub" "stub extract"
expect_log "-i -n stub_img" "stub header"
expect_log "-i -n ko_img" "el1 header"
expect_log "-i -n go_img" "handoff header"
expect_log "M=$inj" "make module dir"
expect_log "ARCH=arm64" "make arch"
expect_log "LLVM=1" "make llvm"
expect_log "CROSS_COMPILE=aarch64-linux-gnu-" "make cross"
expect_log "HOSTCC=gcc" "make hostcc"
expect_log "HOSTCXX=g++" "make hostcxx"
expect_log "-d -o $inj/pa1q_el1.ko $inj/pa1q_el1.full.ko" "strip el1"
expect_log "-d -o $inj/pa1q_handoff.ko $inj/pa1q_handoff.full.ko" "strip handoff"
[ "$(grep -c -- '-static' "$log")" = 2 ] ||
    bad "static loader count is not exactly 2"
cmp -s "$sym" "$kdir/Module.symvers" ||
    bad "SYMVERS was not copied into KERNEL_DIR"
rc=0; run_build || rc=$?
expect_rc 0 "happy rebuild"
note "happy build rc0 twice, exact stdout, argv and symvers copy pinned"

# B2 same-file SYMVERS: cp skipped (a same-file cp would fail), touch
# still refreshes the mtime modpost keys on.
reset_case
sym=$kdir/Module.symvers
printf 'same-file-crcs\n' > "$sym"
touch -d @1000000000 "$sym"
rc=0; run_build || rc=$?
expect_rc 0 "same-file symvers"
[ "$(cat "$sym")" = same-file-crcs ] || bad "same-file symvers content changed"
[ "$(stat -c %Y "$sym")" -gt 1000000000 ] ||
    bad "same-file symvers mtime was not refreshed"
note "same-file SYMVERS skipped copy, mtime touched"

# B3 env guards refuse before any tool runs.
reset_case
rc=0
env -u KERNEL_DIR PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    SYMVERS="$sym" FAKE_LOG="$log" "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 1 "unset KERNEL_DIR"
grep -qF "set KERNEL_DIR to the configured android15-6.6 tree" "$errlog" ||
    bad "unset KERNEL_DIR message"
expect_absent "$inj/stub.o" "unset KERNEL_DIR stub object"
rc=0
env -u SYMVERS PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR="$kdir" FAKE_LOG="$log" "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 1 "unset SYMVERS"
grep -qF "set SYMVERS to the phone" "$errlog" ||
    bad "unset SYMVERS message"
note "unset KERNEL_DIR/SYMVERS refuse by name"

reset_case
kdir=$work/no-such-dir
rc=0; run_build || rc=$?
expect_rc 1 "KERNEL_DIR not a directory"
expect_err "build.sh: KERNEL_DIR $kdir is not a directory" "KERNEL_DIR guard"
expect_absent "$inj/stub.o" "KERNEL_DIR guard stub object"
note "a missing KERNEL_DIR refuses by name before building"

reset_case
rc=0
env PATH="$CASE_PATH" CC="$work/nope-cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 1 "missing cc tool"
expect_err "build.sh: missing $work/nope-cc" "missing tool"
expect_absent "$inj/stub.o" "missing tool stub object"
note "a missing tool refuses by name"

# B4 stub failures: compile, empty blob, unresolved branches, dump and
# grep failures. The dump file never survives a refusal.
reset_case
FAKE_CC_FAIL=1
rc=0; run_build || rc=$?
expect_rc 3 "cc failure propagation"
expect_absent "$inj/stub.elf" "cc failure link output"
note "a failing stub compile exits with the tool's status"
reset_case

FAKE_STUB=empty
rc=0; run_build || rc=$?
expect_rc 1 "empty stub"
expect_err "build.sh: the stub blob is empty" "empty stub"
expect_absent "$inj/stub.dump" "empty stub dump"
grep -q "xxd" "$log" && bad "empty stub reached xxd"
note "an empty stub blob refuses by name"

for mode in unresolved unresolved2; do
    reset_case
    FAKE_STUB=$mode
    rc=0; run_build || rc=$?
    expect_rc 1 "$mode stub"
    expect_err "build.sh: the stub has an unresolved branch (offset 0)" "$mode stub"
    expect_absent "$inj/stub.dump" "$mode stub dump"
done
note "unresolved-branch stubs (both patterns) refuse, dump removed"

reset_case
mkdir -p "$work/odbin"
printf '#!/bin/sh\nexit 1\n' > "$work/odbin/od"
chmod +x "$work/odbin/od"
CASE_PATH="$work/odbin:$fakes:$PATH"
rc=0; run_build || rc=$?
expect_rc 1 "od failure"
expect_err "build.sh: cannot dump the stub blob" "od failure"
expect_absent "$inj/stub.dump" "od failure dump"
note "a failing od refuses by name and removes the dump"

reset_case
mkdir -p "$work/grepbin"
printf '#!/bin/sh\nexit 2\n' > "$work/grepbin/grep"
chmod +x "$work/grepbin/grep"
CASE_PATH="$work/grepbin:$fakes:$PATH"
rc=0; run_build || rc=$?
expect_rc 1 "grep failure"
expect_err "build.sh: cannot check the stub blob (grep exit 2)" "grep failure"
expect_absent "$inj/stub.dump" "grep failure dump"
note "a failing grep refuses by its exit code, dump removed"

# B5 symvers refusals happen before make and leave no copied file.
reset_case
: > "$sym"
rc=0; run_build || rc=$?
expect_rc 1 "empty SYMVERS"
expect_err "build.sh: SYMVERS $sym is missing or empty" "empty SYMVERS"
expect_absent "$kdir/Module.symvers" "empty SYMVERS copy"
grep -q "^make" "$log" && bad "empty SYMVERS reached make"
note "an empty SYMVERS refuses before make"

reset_case
sym=$work/nope-symvers
rc=0; run_build || rc=$?
expect_rc 1 "missing SYMVERS"
expect_err "build.sh: SYMVERS $sym is missing or empty" "missing SYMVERS"
note "a missing SYMVERS refuses by name"

# B6 make/module failures: make status propagates, an empty .ko is
# refused by name, a missing .ko fails at cp; loaders never appear.
reset_case
FAKE_MAKE_FAIL=1
rc=0; run_build || rc=$?
expect_rc 3 "make failure propagation"
expect_absent "$inj/pa1qgo" "make failure loader"
note "a failing make exits with its status"

reset_case
FAKE_MAKE_KO=empty
rc=0; run_build || rc=$?
expect_rc 1 "empty ko"
expect_err "build.sh: pa1q_el1.ko is missing or empty after make/strip" "empty ko"
expect_absent "$inj/go_img.h" "empty ko go header"
expect_absent "$inj/pa1qgo" "empty ko loader"
note "an empty .ko refuses by name before embedding"

reset_case
FAKE_MAKE_KO=none
rc=0; run_build || rc=$?
expect_rc 1 "missing ko"
expect_absent "$inj/pa1qgo" "missing ko loader"
note "a missing .ko fails at the copy"

# B7 stale outputs from a previous build do not survive a failed one.
reset_case
printf 'stale\n' > "$inj/pa1qgo"
printf 'stale\n' > "$inj/pa1qload-static"
printf 'stale\n' > "$inj/ko_img.h"
printf 'stale\n' > "$inj/stub_img.h"
FAKE_STUB=unresolved
rc=0; run_build || rc=$?
expect_rc 1 "stale invalidation"
expect_absent "$inj/pa1qgo" "stale pa1qgo"
expect_absent "$inj/pa1qload-static" "stale pa1qload-static"
expect_absent "$inj/ko_img.h" "stale ko header"
expect_absent "$inj/stub_img.h" "stale stub header"
note "a failed rebuild removes the previous outputs"

if [ "$fail" = 0 ]; then
    echo "build: pass"
else
    echo "build: FAILURES" >&2
    exit 1
fi
