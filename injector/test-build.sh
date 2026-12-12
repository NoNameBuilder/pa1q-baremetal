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
# A failing loader cc mimics the real truncation bug: it creates
# (partial) output at its -o path, then exits 1. On the pre-fix
# build.sh that -o is the final artifact, leaving a 0-byte loader
# that run.sh's freshness check accepts, so the absent-final
# assertions below FAIL by name when the fix is reverted.
case "${FAKE_CC_FAIL_LOADER:-0}" in
0) ;;
1) case "$*" in *load.c|*go.c) : > "$out"; exit 1 ;; esac ;;
load) case "$out" in */pa1qload|*/.pa1qload.tmp) : > "$out"; exit 1 ;; esac ;;
load-static) case "$out" in */pa1qload-static|*/.pa1qload-static.tmp) : > "$out"; exit 1 ;; esac ;;
go) case "$out" in */pa1qgo|*/.pa1qgo.tmp) : > "$out"; exit 1 ;; esac ;;
go-static) case "$out" in */pa1qgo-static|*/.pa1qgo-static.tmp) : > "$out"; exit 1 ;; esac ;;
esac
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
multibyte) printf '\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251\303\251' > "$out" ;;
*) printf 'stubblob-16bytes' > "$out" ;;
esac
EOF
cat > "$fakes/xxd" <<'EOF'
#!/bin/sh
printf 'xxd %s\n' "$*" >> "$FAKE_LOG"
name=
in=
for a in "$@"; do
    if [ "$prev" = -n ]; then name=$a; fi
    in=$a
    prev=$a
done
if [ "${FAKE_XXD_FAIL:-}" = "$name" ]; then printf 'partial-xxd\n'; exit 1; fi
len=$(wc -c < "$in" | tr -d ' ')
if [ "${FAKE_XXD_BADLEN:-}" = "$name" ]; then len=$((len + 1)); fi
arr=$name
if [ "${FAKE_XXD_BADNAME:-}" = "$name" ]; then arr=${name}WRONG; fi
hex=$(od -v -An -tx1 "$in" | tr -d ' \n')
body=
while [ "${#hex}" -ge 2 ]; do
    body="${body}0x${hex%"${hex#??}"},"
    hex=${hex#??}
done
if [ "${FAKE_XXD_TRUNC:-}" = "$name" ]; then body='0x00,'; fi
printf 'unsigned char %s[] = {%s};\nunsigned int %s_len = %s;\n' "$arr" "$body" "$name" "$len"
printf '/*input-hex:%s*/\n' "$(od -An -tx1 "$in" | tr -d ' \n')"
EOF
cat > "$fakes/strip" <<'EOF'
#!/bin/sh
printf 'strip %s\n' "$*" >> "$FAKE_LOG"
if [ "${FAKE_STRIP_FAIL:-0}" = 1 ]; then exit 3; fi
out=
prev=
for a in "$@"; do
    if [ "$prev" = -o ]; then out=$a; fi
    prev=$a
done
if [ "${FAKE_STRIP_EMPTY:-0}" = 1 ]; then : > "$out"; exit 0; fi
in=
for a in "$@"; do in=$a; done
cat "$in" > "$out"
EOF
cat > "$fakes/make" <<'EOF'
#!/bin/sh
printf 'make %s\n' "$*" >> "$FAKE_LOG"
printf 'make-env CC=%s\n' "${CC-UNSET}" >> "$FAKE_LOG"
if [ "${FAKE_MAKE_FAIL:-0}" = 1 ]; then exit 3; fi
dir=
for a in "$@"; do
    case $a in M=*) dir=${a#M=} ;; esac
done
case "${FAKE_MAKE_KO:-good}" in
good)
    printf '\177ELF-el1-ko-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' > "$dir/pa1q_el1.ko"
    printf '\177ELF-handoff-ko-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' > "$dir/pa1q_handoff.ko"
    ;;
nonelf)
    printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n' > "$dir/pa1q_el1.ko"
    printf '\177ELF-handoff-ko-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' > "$dir/pa1q_handoff.ko"
    ;;
shortelf)
    printf '\177ELFtiny\n' > "$dir/pa1q_el1.ko"
    printf '\177ELF-handoff-ko-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n' > "$dir/pa1q_handoff.ko"
    ;;
empty)
    : > "$dir/pa1q_el1.ko"
    : > "$dir/pa1q_handoff.ko"
    ;;
empty2)
    printf '\177ELF-el1-ko-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' > "$dir/pa1q_el1.ko"
    : > "$dir/pa1q_handoff.ko"
    ;;
none) ;;
esac
exit 0
EOF
chmod +x "$fakes/cc" "$fakes/ld.lld" "$fakes/objcopy" "$fakes/xxd" \
         "$fakes/strip" "$fakes/make"
ln -s cc "$fakes/aarch64-linux-android26-clang"
real_touch=$(command -v touch)
touchfakes=$work/touchfakes; mkdir -p "$touchfakes"
cat > "$touchfakes/touch" <<EOF
#!/bin/sh
printf 'touch %s\n' "\$*" >> "\$FAKE_LOG"
exec $real_touch "\$@"
EOF
chmod +x "$touchfakes/touch"
# A cmp that mutates the named victim after every successful compare:
# the symvers copy race (source rewritten between cmp and mv).
real_cmp=$(command -v cmp)
cmpfakes=$work/cmpfakes; mkdir -p "$cmpfakes"
cat > "$cmpfakes/cmp" <<EOF
#!/bin/sh
$real_cmp "\$@" || exit \$?
if [ -n "\${FAKE_CMP_MUTATE:-}" ]; then printf 'XXXX-crcs\n' > "\$FAKE_CMP_MUTATE"; fi
exit 0
EOF
chmod +x "$cmpfakes/cmp"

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
FAKE_XXD_FAIL=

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
    CASE_PATH=$touchfakes:$fakes:$PATH
    FAKE_STUB=good
    FAKE_MAKE_KO=good
    FAKE_CC_FAIL=0
    FAKE_CC_FAIL_LOADER=0
    FAKE_XXD_FAIL=
    FAKE_XXD_BADLEN=
    FAKE_XXD_BADNAME=
    FAKE_XXD_TRUNC=
    FAKE_CMP_MUTATE=
    FAKE_STRIP_FAIL=0
    FAKE_STRIP_EMPTY=0
    FAKE_MAKE_FAIL=0
}

run_build() {
    env PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
        OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
        KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
        FAKE_STUB="$FAKE_STUB" FAKE_MAKE_KO="$FAKE_MAKE_KO" \
        FAKE_CC_FAIL="$FAKE_CC_FAIL" FAKE_MAKE_FAIL="$FAKE_MAKE_FAIL" \
        FAKE_CC_FAIL_LOADER="$FAKE_CC_FAIL_LOADER" \
        FAKE_XXD_FAIL="${FAKE_XXD_FAIL:-}" FAKE_XXD_BADLEN="${FAKE_XXD_BADLEN:-}" \
        FAKE_XXD_BADNAME="${FAKE_XXD_BADNAME:-}" FAKE_XXD_TRUNC="${FAKE_XXD_TRUNC:-}" \
        FAKE_CMP_MUTATE="${FAKE_CMP_MUTATE:-}" \
        FAKE_STRIP_FAIL="$FAKE_STRIP_FAIL" FAKE_STRIP_EMPTY="$FAKE_STRIP_EMPTY" \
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
expect_log "-Wall -Wextra -Werror -c -nostdlib -ffreestanding -DPA1Q_BAR_COLOR=0xFF123456 -o $inj/stub.o $inj/../stub/entry.S" "stub compile argv"
expect_log "-T $inj/../stub/blob.ld -e pa1q_handoff" "stub link"
expect_log "-T $inj/../stub/blob.ld -e pa1q_handoff -o $inj/stub.elf $inj/stub.o" "stub link argv"
expect_log "--only-section=.stub" "stub extract"
expect_log "-O binary --only-section=.stub $inj/stub.elf $inj/stub.bin" "stub extract argv"
expect_log "-i -n stub_img" "stub header"
expect_log "-i -n stub_img $inj/stub.bin" "stub header input"
expect_log "-i -n ko_img" "el1 header"
expect_log "-i -n ko_img $inj/pa1q_el1.ko" "el1 header input"
expect_log "-i -n go_img" "handoff header"
expect_log "-i -n go_img $inj/pa1q_handoff.ko" "handoff header input"
expect_log "M=$inj" "make module dir"
expect_log "ARCH=arm64" "make arch"
expect_log "LLVM=1" "make llvm"
expect_log "CROSS_COMPILE=aarch64-linux-gnu-" "make cross"
expect_log "HOSTCC=gcc" "make hostcc"
expect_log "HOSTCXX=g++" "make hostcxx"
expect_log "-d -o $inj/.pa1q_el1.ko.tmp $inj/pa1q_el1.full.ko" "strip el1"
expect_log "-d -o $inj/.pa1q_handoff.ko.tmp $inj/pa1q_handoff.full.ko" "strip handoff"
expect_log "-o $inj/stub.o $inj/../stub/entry.S" "stub compile output"
expect_log "-C $kdir M=$inj ARCH=arm64 LLVM=1 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=gcc HOSTCXX=g++ modules" "make argv"
expect_log "-Os -Wall -Wextra -Werror -s -o $inj/.pa1qload.tmp $inj/load.c" "loader load"
expect_log "-static -Os -Wall -Wextra -Werror -s -o $inj/.pa1qload-static.tmp $inj/load.c" "loader load static"
expect_log "-Os -Wall -Wextra -Werror -s -o $inj/.pa1qgo.tmp $inj/go.c" "loader go"
expect_log "-static -Os -Wall -Wextra -Werror -s -o $inj/.pa1qgo-static.tmp $inj/go.c" "loader go static"
for f in .stub_img.h.tmp .ko_img.h.tmp .go_img.h.tmp \
         .pa1q_el1.ko.tmp .pa1q_handoff.ko.tmp \
         .pa1qload.tmp .pa1qload-static.tmp .pa1qgo.tmp .pa1qgo-static.tmp; do
    expect_absent "$inj/$f" "happy temp $f"
done
[ "$(grep -c -- '-static' "$log")" = 2 ] ||
    bad "static loader count is not exactly 2"
cmp -s "$sym" "$kdir/Module.symvers" ||
    bad "SYMVERS was not copied into KERNEL_DIR"
# The embedded headers carry their own source's bytes, not a swapped
# input's: the fake xxd stamps the input hex into each header.
stub_hex=$(od -An -tx1 "$inj/stub.bin" | tr -d ' \n')
el1_hex=$(od -An -tx1 "$inj/pa1q_el1.ko" | tr -d ' \n')
ho_hex=$(od -An -tx1 "$inj/pa1q_handoff.ko" | tr -d ' \n')
grep -qF "$stub_hex" "$inj/stub_img.h" ||
    bad "stub header does not carry the stub bytes"
grep -qF "$el1_hex" "$inj/ko_img.h" ||
    bad "el1 header does not carry the el1 bytes"
grep -qF "$ho_hex" "$inj/go_img.h" ||
    bad "handoff header does not carry the handoff bytes"
grep -qF "$ho_hex" "$inj/ko_img.h" &&
    bad "el1 header carries the handoff bytes"
grep -qF "$el1_hex" "$inj/go_img.h" &&
    bad "handoff header carries the el1 bytes"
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

# Both configured tools bogus: the preflight names cc first (loop order).
reset_case
rc=0
env PATH="$CASE_PATH" CC="$work/nope-cc" LD="$work/nope-ld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 1 "both tools missing"
expect_err "build.sh: missing $work/nope-cc" "both tools missing names cc first"
expect_absent "$inj/stub.o" "both tools missing stub object"
note "both tools missing names cc first"

# An empty exported CC takes the default WITHOUT rewriting the
# environment make sees: ${CC:-default} reads, ${CC:=default} would
# assign the default into the exported CC make inherits.
reset_case
rc=0
env PATH="$CASE_PATH" CC= LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 FAKE_STRIP_EMPTY=0 \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "empty CC takes the default tool"
grep -qxF "make-env CC=" "$log" || bad "empty CC rewrote the exported CC make sees"
note "empty CC defaults without rewriting the environment"

# The Module.symvers touch runs (modpost keys on its mtime).
reset_case
rc=0; run_build || rc=$?
expect_rc 0 "touch log happy path"
expect_log "touch $kdir/Module.symvers" "Module.symvers touched for modpost"
note "the Module.symvers touch runs"

# A loader compile failure: the fake cc creates partial output at
# its -o path then exits 1 (the real truncation bug). The up-front
# rm already cleared the stale pair, the handoff module built
# before the loaders stays, and no loader or temp is left behind
# (pa1qload builds before pa1qgo).
reset_case
printf 'stale\n' > "$inj/pa1qgo"
printf 'stale\n' > "$inj/pa1qload"
FAKE_CC_FAIL_LOADER=load
rc=0; run_build || rc=$?
expect_rc 1 "loader failure propagation"
expect_err "build.sh: cannot build pa1qload" "loader failure"
expect_absent "$inj/pa1qgo" "loader failure stale go removed"
expect_absent "$inj/pa1qload" "loader failure load absent"
expect_absent "$inj/.pa1qload.tmp" "loader failure load temp"
expect_present "$inj/pa1q_handoff.ko" "loader failure keeps the built handoff module"
note "a loader failure leaves no stale or partial pair"

# rm/dirname are preflighted before they are first used: with a PATH
# holding every other tool, a missing rm or dirname refuses rc1 by
# name, not a bare 127 at first use.
for missing in rm dirname; do
    reset_case
    rbin=$work/rbin-$missing; mkdir -p "$rbin"
    ln -s "$fakes/cc" "$rbin/aarch64-linux-android26-clang"
    ln -s "$fakes/ld.lld" "$rbin/ld.lld"
    ln -s "$fakes/objcopy" "$rbin/llvm-objcopy"
    ln -s "$fakes/xxd" "$rbin/xxd"
    ln -s "$fakes/strip" "$rbin/llvm-strip"
    ln -s "$fakes/make" "$rbin/make"
    for t in gcc g++ od grep wc cp touch cmp tr mkdir rmdir dirname rm mv cat ln; do
        [ "$t" = "$missing" ] || ln -s "$(command -v "$t")" "$rbin/$t"
    done
    printf 'stale\n' > "$inj/pa1qgo"
    rc=0
    env PATH="$rbin" KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
        FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
        FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 FAKE_STRIP_EMPTY=0 \
        "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
    expect_rc 1 "missing $missing preflight"
    expect_err "build.sh: missing $missing" "missing $missing preflight"
    expect_absent "$inj/stub.o" "missing $missing stub object"
done
note "missing rm/dirname refuse by name in preflight"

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

# Round-2: any other unexpected grep code takes the same catch-all
# refusal (the case is `*)`, not a literal 2).
reset_case
mkdir -p "$work/grepbin3"
printf '#!/bin/sh\nexit 3\n' > "$work/grepbin3/grep"
chmod +x "$work/grepbin3/grep"
CASE_PATH="$work/grepbin3:$fakes:$PATH"
rc=0; run_build || rc=$?
expect_rc 1 "grep exit 3"
expect_err "build.sh: cannot check the stub blob (grep exit 3)" "grep exit 3"
expect_absent "$inj/stub.dump" "grep exit 3 dump"
note "an unexpected grep code refuses by its exit code, dump removed"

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
expect_absent "$inj/pa1q_el1.ko" "empty ko final"
expect_absent "$inj/.pa1q_el1.ko.tmp" "empty ko temp"
expect_absent "$inj/go_img.h" "empty ko go header"
expect_absent "$inj/pa1qgo" "empty ko loader"
note "an empty .ko refuses by name before embedding"

reset_case
FAKE_STRIP_EMPTY=1
rc=0; run_build || rc=$?
expect_rc 1 "strip emptied ko"
expect_err "build.sh: pa1q_el1.ko is missing or empty after make/strip" "strip emptied ko"
expect_absent "$inj/pa1q_el1.ko" "strip emptied ko final"
expect_absent "$inj/.pa1q_el1.ko.tmp" "strip emptied ko temp"
expect_absent "$inj/go_img.h" "strip emptied ko go header"
expect_absent "$inj/pa1qgo" "strip emptied ko loader"
note "a strip that empties the .ko refuses by name (the full copy is not the guard)"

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

# B8 round-2 pins: every tool-loop entry, the full up-front rm list,
# the second module in the strip loop, and strip/loader failures.
farm=$work/farm
make_farm() { # <excluded tool or empty>
    rm -rf "$farm"
    mkdir -p "$farm"
    for t in dirname rm mv cp touch grep wc od gcc g++ cat tr cmp mkdir rmdir ln; do
        [ "$t" = "$1" ] || ln -s "$(command -v "$t")" "$farm/$t"
    done
}

for spec in "LD nope-ld" "OBJCOPY nope-objcopy" "XXD nope-xxd" "STRIP nope-strip"; do
    reset_case
    make_farm ""
    set -- $spec
    rc=0
    env PATH="$farm:$fakes" CC="$fakes/cc" LD="$fakes/ld.lld" \
        OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
        "$1=$work/nope-$2" \
        KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
        FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
        FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 \
        "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
    expect_rc 1 "missing $2"
    expect_err "build.sh: missing $work/nope-$2" "missing $2"
    expect_absent "$inj/stub.o" "missing $2 stub object"
done
note "missing ld/objcopy/xxd/strip refuse by name"

for tool in gcc g++ od grep wc ln; do
    reset_case
    make_farm "$tool"
    CASE_PATH="$farm:$fakes"
    rc=0; run_build || rc=$?
    expect_rc 1 "missing $tool"
    expect_err "build.sh: missing $tool" "missing $tool"
    expect_absent "$inj/stub.o" "missing $tool stub object"
done
note "missing gcc/g++/od/grep/wc/ln refuse by name"

reset_case
make_farm ""
CASE_PATH="$farm"
rc=0; run_build || rc=$?
expect_rc 1 "missing make"
expect_err "build.sh: missing make" "missing make"
expect_absent "$inj/stub.o" "missing make stub object"
note "missing make refuses by name"

# A missing touch/cp is in the tool loop now: the build refuses rc1
# by name in preflight, before the symvers touch/copy -- the mtime
# refresh (and the copy) must never be silently skipped, and never
# surface as a bare 127 halfway through.
reset_case
make_farm touch
CASE_PATH="$farm:$fakes"
rc=0; run_build || rc=$?
expect_rc 1 "missing touch"
expect_err "build.sh: missing touch" "missing touch preflight"
expect_absent "$inj/pa1qgo" "missing touch loader"
note "a missing touch refuses by name in preflight, never silently"

reset_case
make_farm cp
CASE_PATH="$farm:$fakes"
rc=0; run_build || rc=$?
expect_rc 1 "missing cp"
expect_err "build.sh: missing cp" "missing cp preflight"
expect_absent "$inj/pa1qgo" "missing cp loader"
grep -q "^make" "$log" &&
    bad "missing cp reached make (the copy was silently skipped)"
note "a missing cp refuses by name in preflight, never silently"

# Default tool names: with CC/LD/OBJCOPY/XXD/STRIP unset — or empty,
# which ${VAR:-default} also treats as unset — the aarch64 defaults
# resolve through PATH. The fake make rides along in the same dir.
reset_case
deffakes=$work/deffakes
mkdir -p "$deffakes"
cp "$fakes/cc" "$deffakes/aarch64-linux-android26-clang"
cp "$fakes/ld.lld" "$deffakes/ld.lld"
cp "$fakes/objcopy" "$deffakes/llvm-objcopy"
cp "$fakes/xxd" "$deffakes/xxd"
cp "$fakes/strip" "$deffakes/llvm-strip"
cp "$fakes/make" "$deffakes/make"
chmod +x "$deffakes"/*
make_farm ""
rc=0
env -u CC -u LD -u OBJCOPY -u XXD -u STRIP PATH="$deffakes:$farm" \
    KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "default tool names unset"
expect_present "$inj/pa1qgo" "default tool names loader"
rc=0
env CC= LD= OBJCOPY= XXD= STRIP= PATH="$deffakes:$farm" \
    KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "default tool names empty"
expect_present "$inj/pa1qgo" "empty tool vars loader"
note "default tool names resolve with the tool vars unset or empty"

# Each loader compile failure (fake cc truncates its -o output,
# then exits 1) exits 1 by name, leaves neither final nor temp,
# and builds nothing past the failed one.
for spec in "load pa1qload" "load-static pa1qload-static" "go pa1qgo" "go-static pa1qgo-static"; do
    reset_case
    set -- $spec
    FAKE_CC_FAIL_LOADER=$1
    rc=0; run_build || rc=$?
    expect_rc 1 "loader $1 failure"
    expect_err "build.sh: cannot build $2" "loader $1 failure"
    expect_absent "$inj/$2" "loader $1 output"
    expect_absent "$inj/.$2.tmp" "loader $1 temp"
    if [ "$1" = go-static ]; then
        expect_present "$inj/pa1qload" "loader go-static earlier load"
        expect_present "$inj/pa1qgo" "loader go-static earlier go"
    fi
done
note "each loader compile failure exits 1 by name, final and temp absent"

# Atomic regression (phonedeath): a failing cc that truncates its
# output must leave NO final artifact, even though a previous good
# loader was on disk. Semantics match the up-front rm: the stale
# final is invalidated, never preserved, so run.sh freshness
# cannot accept it. Reverting the temp+mv fix makes this FAIL.
reset_case
printf 'previous-good\n' > "$inj/pa1qgo-static"
printf 'previous-good\n' > "$inj/pa1qgo"
FAKE_CC_FAIL_LOADER=go-static
rc=0; run_build || rc=$?
expect_rc 1 "atomic cc truncation pa1qgo-static"
expect_err "build.sh: cannot build pa1qgo-static" "atomic cc truncation pa1qgo-static"
expect_absent "$inj/pa1qgo-static" "atomic cc truncation final"
expect_absent "$inj/.pa1qgo-static.tmp" "atomic cc truncation temp"
expect_present "$inj/pa1qgo" "atomic cc truncation earlier go"
note "a truncating failing cc leaves no final or temp loader"

# Atomic xxd: a failing xxd (partial stdout, exit 1) leaves neither
# the header nor its temp; earlier headers stay, later ones absent.
reset_case
printf 'previous-good\n' > "$inj/ko_img.h"
FAKE_XXD_FAIL=ko_img
rc=0; run_build || rc=$?
expect_rc 1 "atomic xxd failure ko_img"
expect_err "build.sh: cannot dump the module blob" "atomic xxd failure ko_img"
expect_absent "$inj/ko_img.h" "atomic xxd ko header"
expect_absent "$inj/.ko_img.h.tmp" "atomic xxd ko temp"
expect_absent "$inj/go_img.h" "atomic xxd go header"
expect_present "$inj/stub_img.h" "atomic xxd earlier stub header"
note "a failing xxd leaves no final or temp header"

# The up-front rm list, whole: every planted stale output is gone even
# when the very first compile fails.
reset_case
for f in stub.o stub.elf stub.bin stub.dump stub_img.h ko_img.h go_img.h \
         pa1q_el1.ko pa1q_el1.full.ko pa1q_handoff.ko pa1q_handoff.full.ko \
         pa1qload pa1qload-static pa1qgo pa1qgo-static; do
    printf 'stale\n' > "$inj/$f"
done
FAKE_CC_FAIL=1
rc=0; run_build || rc=$?
expect_rc 3 "full invalidation compile failure"
for f in stub.o stub.elf stub.bin stub.dump stub_img.h ko_img.h go_img.h \
         pa1q_el1.ko pa1q_el1.full.ko pa1q_handoff.ko pa1q_handoff.full.ko \
         pa1qload pa1qload-static pa1qgo pa1qgo-static; do
    expect_absent "$inj/$f" "invalidated $f"
done
note "a failed rebuild removes every listed stale output"

# Second module empty: the strip loop refuses on pa1q_handoff by name,
# after pa1q_el1 was already stripped.
reset_case
FAKE_MAKE_KO=empty2
rc=0; run_build || rc=$?
expect_rc 1 "handoff empty ko"
expect_err "build.sh: pa1q_handoff.ko is missing or empty after make/strip" "handoff empty ko"
expect_present "$inj/pa1q_el1.ko" "handoff empty el1 stripped first"
expect_absent "$inj/go_img.h" "handoff empty go header"
expect_absent "$inj/pa1qgo" "handoff empty loader"
note "an empty second module refuses by name"

reset_case
FAKE_STRIP_FAIL=1
rc=0; run_build || rc=$?
expect_rc 1 "strip failure propagation"
expect_err "build.sh: cannot strip pa1q_el1.ko" "strip failure"
expect_absent "$inj/ko_img.h" "strip failure header"
expect_absent "$inj/pa1qgo" "strip failure loader"
expect_absent "$inj/pa1q_el1.ko" "strip failure final ko"
expect_absent "$inj/.pa1q_el1.ko.tmp" "strip failure temp ko"
note "a failing strip exits 1 by name, final and temp absent"

# D1: a stripped module that is not a >=64-byte ELF is refused by name
# (size and head in the message), final and temp absent. Each disjunct
# isolated: non-ELF at full size, and ELF magic below the size floor.
for mode in nonelf shortelf; do
    reset_case
    FAKE_MAKE_KO=$mode
    rc=0; run_build || rc=$?
    expect_rc 1 "$mode ko"
    _kb=$(wc -c < "$inj/pa1q_el1.full.ko" | tr -d ' ')
    _kh=$(od -An -tx1 -N4 "$inj/pa1q_el1.full.ko" | tr -d ' \n')
    expect_err "build.sh: pa1q_el1.ko is $_kb bytes with head $_kh after strip, not an ELF module (>=64 bytes, ELF magic); refusing it" "$mode ko"
    expect_absent "$inj/pa1q_el1.ko" "$mode ko final"
    expect_absent "$inj/.pa1q_el1.ko.tmp" "$mode ko temp"
    expect_absent "$inj/pa1qgo" "$mode ko loader"
done
note "a non-ELF or short stripped .ko refuses by name (both disjuncts)"

# D3: an xxd stream declaring the wrong length refuses before publish.
reset_case
FAKE_XXD_BADLEN=stub_img
rc=0; run_build || rc=$?
expect_rc 1 "xxd wrong length"
expect_err "build.sh: stub_img.h does not declare the stub blob size" "xxd wrong length"
expect_absent "$inj/stub_img.h" "xxd wrong length header"
expect_absent "$inj/.stub_img.h.tmp" "xxd wrong length temp"
note "an xxd header with the wrong _len refuses by name"

# R4: _len correct but the array name wrong (consumers declare
# stub_img/ko_img/go_img) or the body short (one token under a true
# _len): both refuse by the same name before publish. Before the
# name/body verify these built rc0 -- a wrong name as a later
# undeclared-identifier compile error, a short body as silent garbage.
reset_case
FAKE_XXD_BADNAME=stub_img
rc=0; run_build || rc=$?
expect_rc 1 "xxd wrong array name"
expect_err "build.sh: stub_img.h does not declare the stub blob size" "xxd wrong array name"
expect_absent "$inj/stub_img.h" "xxd wrong array name header"
expect_absent "$inj/.stub_img.h.tmp" "xxd wrong array name temp"
note "an xxd header with a wrong array name refuses by name"

reset_case
FAKE_XXD_TRUNC=ko_img
rc=0; run_build || rc=$?
expect_rc 1 "xxd truncated body"
expect_err "build.sh: ko_img.h does not declare the module size" "xxd truncated body"
expect_absent "$inj/ko_img.h" "xxd truncated body header"
expect_absent "$inj/.ko_img.h.tmp" "xxd truncated body temp"
expect_present "$inj/stub_img.h" "xxd truncated body earlier header"
note "an xxd header with a short body under a true _len refuses by name"

reset_case
FAKE_XXD_BADNAME=go_img
rc=0; run_build || rc=$?
expect_rc 1 "xxd wrong go array name"
expect_err "build.sh: go_img.h does not declare the go blob size" "xxd wrong go array name"
expect_absent "$inj/go_img.h" "xxd wrong go array name header"
expect_absent "$inj/.go_img.h.tmp" "xxd wrong go array name temp"
expect_present "$inj/ko_img.h" "xxd wrong go array name earlier header"
note "a wrong go_img array name refuses by name"

# R4: SYMVERS rewritten (same size) between the copy cmp and the mv:
# the published tree copy no longer matches the named source, so the
# post-mv cmp refuses by name before make. The wc check alone passed
# this (same size) and the build silently used stale CRCs.
reset_case
CASE_PATH=$cmpfakes:$CASE_PATH
FAKE_CMP_MUTATE=$sym
rc=0; run_build || rc=$?
expect_rc 1 "symvers changed during copy"
expect_err "build.sh: $sym changed during the copy to $kdir/Module.symvers; refusing a stale copy (rerun the build)" "symvers changed during copy"
grep -q "^make" "$log" && bad "symvers changed during copy reached make"
note "a SYMVERS rewritten between cmp and mv refuses by name before make"

reset_case
FAKE_CC_FAIL_LOADER=1
rc=0; run_build || rc=$?
expect_rc 1 "loader compile failure propagation"
expect_present "$inj/go_img.h" "loader failure headers done"
expect_absent "$inj/pa1qgo" "loader failure go loader"
expect_absent "$inj/.pa1qload.tmp" "loader failure load temp"
note "a failing loader compile exits 1"

reset_case
printf 'x\n' > "$work/kfile"
kdir=$work/kfile
rc=0; run_build || rc=$?
expect_rc 1 "KERNEL_DIR is a file"
expect_err "build.sh: KERNEL_DIR $work/kfile is not a directory" "KERNEL_DIR file guard"
note "a regular file as KERNEL_DIR refuses by name"

reset_case
kdir=$work/kdir
sym=$kdir
rc=0; run_build || rc=$?
expect_rc 1 "SYMVERS is a directory"
expect_err "build.sh: SYMVERS $kdir is missing or empty" "SYMVERS directory guard"
note "a directory as SYMVERS refuses by name"

# injector/Makefile never runs here (make is faked above and no
# kernel tree is present), so a changed object list, a dropped
# -std=gnu11, a renamed CFLAGS_<obj> or a lost header dependency
# would only surface as a stale or broken module on the phone.
# Pin its exact lines: both obj-m entries, the flag and frame-size
# lines, the full handoff object list, and every dep edge.
for _line in \
    'obj-m := pa1q_el1.o' \
    'obj-m += pa1q_handoff.o' \
    'ccflags-y += -std=gnu11' \
    'pa1q_handoff-y := handoff.o window_kernel.o video_kernel.o screen_kernel.o dpu_kick.o enter.o' \
    'CFLAGS_window_kernel.o := -Wframe-larger-than=4096' \
    '$(obj)/window_kernel.o: $(src)/../window/pa1q_window.c $(src)/../window/pa1q_window.h' \
    '$(obj)/handoff.o: $(src)/stub_img.h $(src)/compat.h $(src)/dpu_kick.h $(src)/../window/pa1q_video.h $(src)/../window/pa1q_screen.h $(src)/../window/pa1q_window.h' \
    '$(obj)/dpu_kick.o: $(src)/dpu_kick.h'
do
    grep -qxF -- "$_line" "$here/Makefile" ||
        bad "Makefile lost its exact line: $_line"
done
note "Makefile object, flags and dependency lines pinned"

# Round-7 pins: empty env vars refuse at the colon guards before
# anything builds; a directory at stub.o is refused, never rm -rf'd;
# the stub dump runs od with its exact argv; an unresolved stub
# writes nothing to stdout; a happy build leaves stderr empty and
# no dump; a SYMVERS path aliasing the tree's own file is the same
# file; the stub size counts bytes.
sym=$work/Module.symvers
reset_case
rc=0; run_build || rc=$?
expect_rc 0 "round-7 happy build"
[ ! -s "$errlog" ] || bad "happy build wrote to stderr (trace creep)"
expect_absent "$inj/stub.dump" "happy build dump"
note "happy build leaves stderr empty and no dump"

reset_case
rc=0
env PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR= SYMVERS="$sym" FAKE_LOG="$log" \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 1 "empty KERNEL_DIR"
grep -qF "set KERNEL_DIR to the configured android15-6.6 tree" "$errlog" ||
    bad "empty KERNEL_DIR message"
expect_absent "$inj/stub.o" "empty KERNEL_DIR stub object"
note "an empty KERNEL_DIR refuses at the colon guard"

reset_case
rc=0
env PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR="$kdir" SYMVERS= FAKE_LOG="$log" \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 1 "empty SYMVERS"
grep -qF "set SYMVERS to the phone" "$errlog" ||
    bad "empty SYMVERS message"
expect_absent "$inj/stub.o" "empty SYMVERS stub object"
[ ! -s "$log" ] || bad "empty SYMVERS reached a tool"
note "an empty SYMVERS refuses before any tool runs"

reset_case
mkdir -p "$inj/stub.o"
printf 'inner\n' > "$inj/stub.o/inner"
rc=0; run_build || rc=$?
[ "$rc" != 0 ] || bad "a directory at stub.o built successfully"
[ "$(cat "$inj/stub.o/inner" 2>/dev/null)" = inner ] ||
    bad "a directory at stub.o was removed"
note "a directory where stub.o belongs is refused, never removed"

reset_case
mkdir -p "$work/odbin2"
printf '#!/bin/sh\necho "od $@" >> "$FAKE_LOG"\nexec %s "$@"\n' "$(command -v od)" > "$work/odbin2/od"
chmod +x "$work/odbin2/od"
CASE_PATH="$work/odbin2:$fakes:$PATH"
rc=0; run_build || rc=$?
expect_rc 0 "logging-od happy build"
grep -qxF "od -An -tx4 -v $inj/stub.bin" "$log" ||
    bad "stub dump od argv is not exactly -An -tx4 -v"
note "the stub dump runs od with the exact argv"

reset_case
FAKE_STUB=unresolved
rc=0; run_build || rc=$?
expect_rc 1 "unresolved stub stdout"
expect_err "build.sh: the stub has an unresolved branch (offset 0)" "unresolved stub stdout"
[ ! -s "$outlog" ] || bad "an unresolved stub wrote grep matches to stdout"
note "an unresolved stub leaves stdout empty"

reset_case
printf 'alias-crcs\n' > "$kdir/Module.symvers"
touch -d @1000000000 "$kdir/Module.symvers"
sym=$kdir/../kdir/Module.symvers
rc=0; run_build || rc=$?
expect_rc 0 "aliased SYMVERS path"
[ "$(cat "$kdir/Module.symvers")" = alias-crcs ] ||
    bad "aliased SYMVERS content changed"
[ "$(stat -c %Y "$kdir/Module.symvers")" -gt 1000000000 ] ||
    bad "aliased SYMVERS mtime was not refreshed"
sym=$work/Module.symvers
note "a SYMVERS path aliasing the tree file skips the copy"

reset_case
FAKE_STUB=multibyte
_save_lc=${LC_ALL:-}
export LC_ALL=C.UTF-8
rc=0; run_build || rc=$?
if [ -n "$_save_lc" ]; then export LC_ALL="$_save_lc"; else unset LC_ALL; fi
expect_rc 0 "multibyte stub"
printf 'injector: %s/pa1q_el1.ko\ninjector: %s/pa1q_handoff.ko (32 bytes of stub)\ninjector: %s/pa1qgo\n' \
    "$inj" "$inj" "$inj" >"$work/expected.out"
cmp -s "$work/expected.out" "$outlog" ||
    { bad "multibyte stub stdout is not the exact byte count"; cat "$outlog" >&2; }
note "the stub size in stdout counts bytes, not characters"

# One build at a time: a held .build.lock refuses a concurrent build by
# name before the up-front rm can interleave the two builds' outputs.
reset_case
mkdir "$inj/.build.lock"
rc=0; run_build || rc=$?
expect_rc 1 "concurrent build lock"
grep -qF "another build is running ($inj/.build.lock exists)" "$errlog" ||
    bad "concurrent build lock message"
expect_absent "$inj/stub.o" "concurrent build lock stub object"
rmdir "$inj/.build.lock"
note "a concurrent build refuses on the held lock"

# R4: a SIGKILLed build's lock names its dead pid; the next build
# breaks it (pid recorded, /proc/<pid> gone) and proceeds, dropping
# the lock on exit. A live pid or a garbled pid file proves nothing
# and keeps the manual refusal with the lock untouched.
reset_case
dead_pid=$(sh -c 'printf %s "$$"')
_i=0
while [ -e "/proc/$dead_pid" ] && [ "$_i" -lt 50 ]; do sleep 0.05; _i=$((_i + 1)); done
[ ! -e "/proc/$dead_pid" ] || bad "planted dead pid still has a /proc entry"
mkdir "$inj/.build.lock"
printf '%s\n' "$dead_pid" > "$inj/.build.lock/pid"
rc=0; run_build || rc=$?
expect_rc 0 "stale lock with dead pid breaks"
expect_present "$inj/pa1qgo" "stale lock break build output"
expect_absent "$inj/.build.lock" "stale lock removed after the build"
note "a lock whose recorded pid is dead breaks and the build proceeds"

reset_case
sleep 30 &
live_pid=$!
mkdir "$inj/.build.lock"
printf '%s\n' "$live_pid" > "$inj/.build.lock/pid"
rc=0; run_build || rc=$?
expect_rc 1 "lock with live pid"
grep -qF "another build is running ($inj/.build.lock exists)" "$errlog" ||
    bad "lock with live pid message"
[ "$(cat "$inj/.build.lock/pid")" = "$live_pid" ] ||
    bad "lock with live pid was broken or rewritten"
expect_absent "$inj/stub.o" "lock with live pid stub object"
kill "$live_pid" 2>/dev/null; wait "$live_pid" 2>/dev/null
rm -rf "$inj/.build.lock"
note "a lock whose recorded pid is alive refuses, untouched"

reset_case
mkdir "$inj/.build.lock"
printf 'hello\n' > "$inj/.build.lock/pid"
rc=0; run_build || rc=$?
expect_rc 1 "lock with garbled pid"
grep -qF "another build is running ($inj/.build.lock exists)" "$errlog" ||
    bad "lock with garbled pid message"
expect_absent "$inj/stub.o" "lock with garbled pid stub object"
rm -rf "$inj/.build.lock"
note "a lock with a garbled pid file refuses for manual removal"

# R5: a pid-less lock (killed between mkdir and the pid link) older
# than a minute breaks like a dead pid; a fresh pid-less lock is the
# first concurrent case above and still refuses untouched.
reset_case
mkdir "$inj/.build.lock"
touch -d '2 hours ago' "$inj/.build.lock"
rc=0; run_build || rc=$?
expect_rc 0 "pid-less stale lock breaks"
expect_present "$inj/pa1qgo" "pid-less stale lock break build output"
expect_absent "$inj/.build.lock" "pid-less stale lock removed after the build"
for _tmp in "$inj"/.build.lock.tmp.* "$inj"/.build.lock.ref.*; do
    [ -e "$_tmp" ] && bad "pid link temp left behind: $_tmp"
done
note "a pid-less lock older than a minute breaks and the build proceeds"

# R4 env spellings: a trailing slash on KERNEL_DIR, a symlink to the
# kernel dir, and a symlink to the SYMVERS file all build; the copy
# lands in the real tree.
reset_case
rc=0
env PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR="$kdir/" SYMVERS="$sym" FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 FAKE_STRIP_EMPTY=0 \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "KERNEL_DIR trailing slash"
cmp -s "$sym" "$kdir/Module.symvers" ||
    bad "KERNEL_DIR trailing slash symvers copy"
note "a trailing-slash KERNEL_DIR builds and copies"

reset_case
ln -s "$kdir" "$work/kdirlink"
rc=0
env PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR="$work/kdirlink" SYMVERS="$sym" FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 FAKE_STRIP_EMPTY=0 \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "KERNEL_DIR symlinked dir"
cmp -s "$sym" "$kdir/Module.symvers" ||
    bad "KERNEL_DIR symlinked dir symvers copy"
note "a symlinked KERNEL_DIR builds into the real tree"

reset_case
ln -s "$sym" "$work/symlink-symvers"
sym=$work/symlink-symvers
rc=0; run_build || rc=$?
expect_rc 0 "SYMVERS symlinked file"
cmp -s "$sym" "$kdir/Module.symvers" ||
    bad "SYMVERS symlinked file copy content"
note "a symlinked SYMVERS file copies its target's bytes"

# A symlinked KERNEL_DIR/Module.symvers must not be copied through: the
# refusal names it and the link target stays byte-identical.
reset_case
printf 'elsewhere-crcs\n' > "$work/symvers-target"
ln -s "$work/symvers-target" "$kdir/Module.symvers"
rc=0; run_build || rc=$?
expect_rc 1 "symlinked dest symvers"
expect_err "build.sh: $kdir/Module.symvers is a symlink; refusing to copy SYMVERS through it" "symlinked dest symvers"
[ "$(cat "$work/symvers-target")" = elsewhere-crcs ] ||
    bad "symlinked dest symvers target changed"
grep -q "^make" "$log" && bad "symlinked dest symvers reached make"
note "a symlinked dest Module.symvers refuses before make, target untouched"

# Round-7 lattice pins: tools named in the preflight loop that no
# earlier farm case excluded (cmp/tr/mkdir/rmdir/mv) refuse by name;
# KERNEL_DIR/SYMVERS with spaces and by relative path build; a
# symlinked KERNEL_DIR through a trailing slash with a symlinked
# SYMVERS copies into the real tree; of two clangs on PATH the first
# wins for both preflight and execution, an absolute CC beats PATH
# and is what make inherits, and NDK_BIN is not consulted at all (the
# PATH clang alone decides); a non-executable default clang is
# missing, by name.
for tool in cmp tr mkdir rmdir mv; do
    reset_case
    make_farm "$tool"
    CASE_PATH="$farm:$fakes"
    rc=0; run_build || rc=$?
    expect_rc 1 "round7 missing $tool"
    expect_err "build.sh: missing $tool" "round7 missing $tool"
    expect_absent "$inj/stub.o" "round7 missing $tool stub object"
done
note "missing cmp/tr/mkdir/rmdir/mv refuse by name in preflight"

reset_case
kdir="$work/kdir with space"
mkdir -p "$kdir"
sym="$work/sym vers"
printf 'space-crcs\n' > "$sym"
rc=0; run_build || rc=$?
expect_rc 0 "KERNEL_DIR/SYMVERS with spaces"
cmp -s "$sym" "$kdir/Module.symvers" ||
    bad "KERNEL_DIR with space symvers copy"
expect_log "with space M=$inj" "make argv carries the spaced KERNEL_DIR quoted"
kdir=$work/kdir
sym=$work/Module.symvers
note "spaced KERNEL_DIR/SYMVERS build and copy"

reset_case
mkdir -p "$work/relroot/kdir"
printf 'rel-crcs\n' > "$work/relroot/Module.symvers"
rc=0
( cd "$work/relroot" && env PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR=kdir SYMVERS=Module.symvers FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 FAKE_STRIP_EMPTY=0 \
    "$inj/build.sh" ) >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "relative KERNEL_DIR/SYMVERS"
cmp -s "$work/relroot/Module.symvers" "$work/relroot/kdir/Module.symvers" ||
    bad "relative paths symvers copy"
note "relative KERNEL_DIR/SYMVERS build and copy"

reset_case
ln -sf "$kdir" "$work/kdirlink"
ln -sf "$sym" "$work/symlink-symvers"
sym=$work/symlink-symvers
rc=0
env PATH="$CASE_PATH" CC="$fakes/cc" LD="$fakes/ld.lld" \
    OBJCOPY="$fakes/objcopy" XXD="$fakes/xxd" STRIP="$fakes/strip" \
    KERNEL_DIR="$work/kdirlink/" SYMVERS="$sym" FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 FAKE_STRIP_EMPTY=0 \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "symlinked KERNEL_DIR slash plus symlinked SYMVERS"
cmp -s "$sym" "$kdir/Module.symvers" ||
    bad "symlinked combo symvers copy lands in the real tree"
sym=$work/Module.symvers
note "a symlinked KERNEL_DIR/ plus symlinked SYMVERS combo builds"

reset_case
mkdir -p "$work/clangA" "$work/clangB"
for side in A B; do
    cp "$fakes/cc" "$work/clang$side/aarch64-linux-android26-clang"
    sed -i "s/printf 'cc %s/printf 'clang$side %s/" \
        "$work/clang$side/aarch64-linux-android26-clang"
    chmod +x "$work/clang$side/aarch64-linux-android26-clang"
done
make_farm ""
rc=0
env -u CC -u LD -u OBJCOPY -u XXD -u STRIP \
    PATH="$work/clangA:$work/clangB:$deffakes:$farm" \
    KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "two default clangs on PATH"
grep -q "^clangA " "$log" ||
    bad "the first PATH clang did not run the compiles"
grep -q "^clangB " "$log" &&
    bad "the second PATH clang ran despite PATH precedence"
note "of two PATH clangs the first wins preflight and execution"

reset_case
rc=0; run_build || rc=$?
expect_rc 0 "absolute CC happy build"
grep -qxF "make-env CC=$fakes/cc" "$log" ||
    bad "make did not inherit the absolute CC (a PATH clang could take the kernel build)"
note "an absolute CC is what make inherits, PATH order aside"

reset_case
make_farm ""
rc=0
env -u CC -u LD -u OBJCOPY -u XXD -u STRIP NDK_BIN="$work/no-such-ndk" \
    PATH="$deffakes:$farm" \
    KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
    FAKE_STUB=good FAKE_MAKE_KO=good FAKE_CC_FAIL=0 FAKE_MAKE_FAIL=0 \
    FAKE_CC_FAIL_LOADER=0 FAKE_STRIP_FAIL=0 \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 0 "bogus NDK_BIN with PATH defaults"
expect_present "$inj/pa1qgo" "bogus NDK_BIN loader"
note "NDK_BIN is not consulted; the PATH clang alone decides"

reset_case
mkdir -p "$work/noexec"
cp "$fakes/cc" "$work/noexec/aarch64-linux-android26-clang"
chmod 644 "$work/noexec/aarch64-linux-android26-clang"
make_farm ""
rc=0
env -u CC -u LD -u OBJCOPY -u XXD -u STRIP \
    PATH="$work/noexec:$farm" \
    KERNEL_DIR="$kdir" SYMVERS="$sym" FAKE_LOG="$log" \
    "$inj/build.sh" >"$outlog" 2>"$errlog" || rc=$?
expect_rc 1 "non-executable default clang"
expect_err "build.sh: missing aarch64-linux-android26-clang" "non-executable default clang"
expect_absent "$inj/stub.o" "non-executable clang stub object"
note "a non-executable default clang refuses by name"

if [ "$fail" = 0 ]; then
    echo "build: pass"
else
    echo "build: FAILURES" >&2
    exit 1
fi
