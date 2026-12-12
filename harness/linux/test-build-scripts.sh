#!/bin/sh
# Fake-tree regression driver for build-kernel.sh/build-module.sh: a tiny
# git repo, a stub scripts/config, a fake make/NDK and a truncating cp,
# so no real kernel build runs. Scratch lives under tmp/ and is removed.
set -u
command -v dirname >/dev/null 2>&1 || { echo "verify: FAIL: missing dirname" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work=$root/tmp/build-scripts-test
trap 'rm -rf "$work"' EXIT INT TERM
rm -rf "$work"
mkdir -p "$work"
fail=0
note() { echo "verify: $*"; }
bad() { echo "verify: FAIL: $*" >&2; fail=1; }

# --- fake kernel source repo ---
src=$work/src
mkdir -p "$src/scripts"
cat > "$src/scripts/config" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_CONFIG_LOG:-/dev/null}"
[ -z "${FAKE_CONFIG_FAIL:-}" ] || exit 1
# Round-11: the --file target must already exist (the .config copy
# lands before config runs) and receives a stamp, so swapping the
# two copies above loses the stamp instead of passing silently.
file=
while [ $# -gt 0 ]; do
    if [ "$1" = "--file" ]; then file=$2; fi
    shift
done
[ -n "$file" ] && [ -f "$file" ] || exit 1
printf 'CONFIG_STAMP=y\n' >> "$file"
exit 0
EOF
chmod +x "$src/scripts/config"
# Fake merge_config.sh (-m only): appends the fragment to
# KCONFIG_CONFIG (else the base), logging cwd+argv so a pin can prove
# build-kernel runs it inside the build tree. FAKE_MERGE_DROP=CONFIG_X
# makes it omit that symbol, simulating an olddefconfig drop.
mkdir -p "$src/scripts/kconfig"
cat > "$src/scripts/kconfig/merge_config.sh" <<'EOF'
#!/bin/sh
printf '%s %s\n' "$PWD" "$*" >> "${FAKE_MERGE_LOG:-/dev/null}"
[ "$1" = "-m" ] && shift
base=$1
frag=$2
target=${KCONFIG_CONFIG:-$base}
while IFS= read -r line || [ -n "$line" ]; do
    case $line in
    "CONFIG_${FAKE_MERGE_DROP}=y") continue ;;
    esac
    printf '%s\n' "$line" >> "$target"
done < "$frag"
EOF
chmod +x "$src/scripts/kconfig/merge_config.sh"
printf 'fake kernel\n' > "$src/README"
git -C "$src" init -q
git -C "$src" add -A
git -C "$src" -c user.email=t@t -c user.name=t commit -qm init
printf 'CONFIG_FAKE=y\n' > "$src/.config"

# --- fake NDK + make ---
ndk=$work/ndk
mkdir -p "$ndk"
for t in clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-strip aarch64-linux-android26-clang; do
    printf '#!/bin/sh\nexit 0\n' > "$ndk/$t"; chmod +x "$ndk/$t"
done
cat > "$ndk/make" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_MAKE_LOG:-/dev/null}"
if [ -n "${FAKE_MAKE_ARGC_LOG:-}" ]; then
    printf 'argc=%s\n' "$#" >> "$FAKE_MAKE_ARGC_LOG"
    for a in "$@"; do printf 'arg:%s\n' "$a" >> "$FAKE_MAKE_ARGC_LOG"; done
fi
if [ -n "${FAKE_PATH_LOG:-}" ]; then
    _p0=$(printf '%s' "$PATH" | cut -d: -f1)
    if [ -x "$_p0/clang" ]; then echo yes >> "$FAKE_PATH_LOG"; else echo no >> "$FAKE_PATH_LOG"; fi
fi
if [ -n "${FAKE_MAKE_ENV_LOG:-}" ]; then
    printf 'MAKEFLAGS=[%s] HOSTCFLAGS=[%s] HOSTCXXFLAGS=[%s] USERCFLAGS=[%s] KCFLAGS=[%s] KAFLAGS=[%s] HOSTLDFLAGS=[%s] USERLDFLAGS=[%s] HOSTLDLIBS=[%s] HOSTRUSTFLAGS=[%s] CROSS_COMPILE=[%s] KBUILD_OUTPUT=[%s] KBUILD_EXTMOD=[%s] GIT_DIR=[%s] CPATH=[%s] C_INCLUDE_PATH=[%s] LIBRARY_PATH=[%s] KCONFIG_CONFIG=[%s] KCONFIG_AUTOCONFIG=[%s] KCONFIG_AUTOHEADER=[%s] KCONFIG_RUSTCCFG=[%s]\n' \
        "${MAKEFLAGS-unset}" "${HOSTCFLAGS-unset}" "${HOSTCXXFLAGS-unset}" "${USERCFLAGS-unset}" "${KCFLAGS-unset}" "${KAFLAGS-unset}" "${HOSTLDFLAGS-unset}" "${USERLDFLAGS-unset}" "${HOSTLDLIBS-unset}" "${HOSTRUSTFLAGS-unset}" "${CROSS_COMPILE-unset}" "${KBUILD_OUTPUT-unset}" "${KBUILD_EXTMOD-unset}" "${GIT_DIR-unset}" "${CPATH-unset}" "${C_INCLUDE_PATH-unset}" "${LIBRARY_PATH-unset}" "${KCONFIG_CONFIG-unset}" "${KCONFIG_AUTOCONFIG-unset}" "${KCONFIG_AUTOHEADER-unset}" "${KCONFIG_RUSTCCFG-unset}" >> "$FAKE_MAKE_ENV_LOG"
fi
dir=
for a in "$@"; do case $prev in -C) dir=$a;; esac; prev=$a; done
case " $* " in *" Image "*) ;;
*) [ -n "${FAKE_MAKE_FAIL_OLD:-}" ] && exit 3; exit 0;; esac
if [ -n "${FAKE_MAKE_SLEEP:-}" ]; then touch "${FAKE_SIG_MARKER}"; sleep "$FAKE_MAKE_SLEEP"; fi
[ -n "${FAKE_MAKE_NOIMAGE:-}" ] && exit 0
[ -n "${FAKE_MAKE_FAIL:-}" ] && exit 3
mkdir -p "$dir/arch/arm64/boot"
dd if=/dev/zero of="$dir/arch/arm64/boot/Image" bs=1 count="${FAKE_IMAGE_BYTES:-1049600}" 2>/dev/null
[ -z "${FAKE_IMAGE_MULTIBYTE:-}" ] || perl -e 'print "\xC3\xA9" x 600000' > "$dir/arch/arm64/boot/Image"
[ -n "${FAKE_IMAGE_BADMAGIC:-}" ] || printf 'ARMd' | dd of="$dir/arch/arm64/boot/Image" bs=1 seek=56 conv=notrunc 2>/dev/null
[ -n "${FAKE_IMAGE_CHMOD0:-}" ] && chmod 000 "$dir/arch/arm64/boot/Image"
[ -n "${FAKE_MAKE_FAIL_AFTER:-}" ] && exit 3
exit 0
EOF
chmod +x "$ndk/make"

run_kernel() { # outdir, extra env assignment string
    _out=$1; shift
    env PA1Q_KERNEL_SRC="$src" OUT="$_out" NDK_BIN="$ndk" JOBS=2 "$@" \
        "$root/harness/linux/build-kernel.sh"
}

# K1 happy path
out=$work/out1
if run_kernel "$out" env >"$work/k1.log" 2>&1; then note "K1 happy rc0"; else bad "K1 happy rc=$?"; cat "$work/k1.log" >&2; fi
[ -s "$out/Image" ] || bad "K1 Image missing"
[ ! -e "$out/.Image.tmp" ] || bad "K1 temp Image left behind after publish"

# K2 truncating cp
fcp=$work/fcp; mkdir -p "$fcp"
cat > "$fcp/cp" <<'EOF'
#!/bin/sh
case "$1" in
*arch/arm64/boot/Image) head -c 100 "$1" > "$2"; exit 0 ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$fcp/cp"
out=$work/out2
rc=0
PATH="$fcp:$PATH" run_kernel "$out" env >"$work/k2.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K2 truncating cp rc=$rc want 1"
grep -q "refusing a truncated copy" "$work/k2.log" || { bad "K2 wrong refusal"; cat "$work/k2.log" >&2; }
[ ! -e "$out/Image" ] || bad "K2 left truncated Image behind"
[ ! -e "$out/.Image.tmp" ] || bad "K2 left truncated temp Image behind"
note "K2 done rc=$rc"

# K3 plain non-git dir with valuable file at build path
out=$work/out3
mkdir -p "$out/kernel"
printf 'valuable\n' > "$out/kernel/valuable.txt"
printf 'old image\n' > "$out/Image"
rc=0; run_kernel "$out" env >"$work/k3.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K3 plain dir rc=$rc want 1"
grep -q "refusing to delete it" "$work/k3.log" || { bad "K3 wrong refusal"; cat "$work/k3.log" >&2; }
[ "$(cat "$out/kernel/valuable.txt")" = valuable ] || bad "K3 valuable.txt destroyed"
[ -s "$out/Image" ] || bad "K3 previous Image deleted on refusal"
note "K3 done rc=$rc"

# K4 OUT inside src: containment refusal preserves pre-existing Image there
out=$src/evilout
mkdir -p "$out"
printf 'sentinel image\n' > "$out/Image"
rc=0; run_kernel "$out" env >"$work/k4.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K4 containment rc=$rc want 1"
grep -q "inside the source tree" "$work/k4.log" || { bad "K4 wrong refusal"; cat "$work/k4.log" >&2; }
[ "$(cat "$out/Image")" = "sentinel image" ] || bad "K4 sentinel Image deleted"
note "K4 done rc=$rc"

# K5 empty plain dir at build path builds fine
out=$work/out5
mkdir -p "$out/kernel"
if run_kernel "$out" env >"$work/k5.log" 2>&1; then note "K5 empty dir happy rc0"; else bad "K5 rc=$?"; cat "$work/k5.log" >&2; fi

# K6 empty .config refuses by name (an existence-only -f gate would let
# olddefconfig expand it to a generic kernel and report success)
printf '' > "$src/.config"
rc=0; run_kernel "$work/out6" env >"$work/k6.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K6 empty config rc=$rc want 1"
grep -q "has no .config" "$work/k6.log" || { bad "K6 wrong refusal"; cat "$work/k6.log" >&2; }
printf 'CONFIG_FAKE=y\n' > "$src/.config"
note "K6 done rc=$rc"

# K7 dirty tracked edit refuses by name and keeps the previous Image
printf 'edited\n' > "$src/README"
out=$work/out7; mkdir -p "$out"; printf 'old image\n' > "$out/Image"
rc=0; run_kernel "$out" env >"$work/k7.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K7 dirty rc=$rc want 1"
grep -q "dirty tracked edits" "$work/k7.log" || { bad "K7 wrong refusal"; cat "$work/k7.log" >&2; }
grep -q "README" "$work/k7.log" || bad "K7 dirty list does not name the file"
[ "$(cat "$out/Image")" = "old image" ] || bad "K7 previous Image deleted on refusal"
git -C "$src" checkout -- README
note "K7 done rc=$rc"

# K8 assume-unchanged / skip-worktree edits hide from status but must
# still refuse: the worktree would silently build the HEAD content
printf 'edited\n' > "$src/README"
git -C "$src" update-index --assume-unchanged README
out=$work/out8; mkdir -p "$out"; printf 'old image\n' > "$out/Image"
rc=0; run_kernel "$out" env >"$work/k8.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K8 assume-unchanged rc=$rc want 1"
grep -q "assume-unchanged/skip-worktree" "$work/k8.log" || { bad "K8 wrong refusal"; cat "$work/k8.log" >&2; }
[ "$(sed -n '2p' "$work/k8.log")" = "h README" ] || bad "K8 hidden list line 2 is not exactly 'h README'"
[ "$(cat "$out/Image")" = "old image" ] || bad "K8 previous Image deleted on refusal"
git -C "$src" update-index --no-assume-unchanged README
git -C "$src" checkout -- README
printf 'edited\n' > "$src/README"
git -C "$src" update-index --skip-worktree README
rc=0; run_kernel "$out" env >"$work/k8b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K8b skip-worktree rc=$rc want 1"
grep -q "assume-unchanged/skip-worktree" "$work/k8b.log" || { bad "K8b wrong refusal"; cat "$work/k8b.log" >&2; }
[ "$(sed -n '2p' "$work/k8b.log")" = "S README" ] || bad "K8b hidden list line 2 is not exactly 'S README'"
git -C "$src" update-index --no-skip-worktree README
git -C "$src" checkout -- README
note "K8 done rc=$rc"

# K9 OUT inside src that does not exist yet: refused without creating it
out=$src/newout
rc=0; run_kernel "$out" env >"$work/k9.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K9 containment rc=$rc want 1"
grep -q "inside the source tree" "$work/k9.log" || { bad "K9 wrong refusal"; cat "$work/k9.log" >&2; }
[ ! -e "$out" ] || bad "K9 refused run created $out inside the source tree"
note "K9 done rc=$rc"

# K10 Image gates: bad magic, sub-1MiB, and exactly 1 MiB at the boundary
out=$work/out10
rc=0; run_kernel "$out" env FAKE_IMAGE_BADMAGIC=1 >"$work/k10a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K10a bad magic rc=$rc want 1"
grep -q "not an arm64 Image (bad magic" "$work/k10a.log" || { bad "K10a wrong refusal"; cat "$work/k10a.log" >&2; }
[ ! -e "$out/Image" ] || bad "K10a left a bad-magic Image behind"
rc=0; run_kernel "$out" env FAKE_IMAGE_BYTES=100000 >"$work/k10b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K10b small Image rc=$rc want 1"
grep -q "only 100000 bytes; refusing a truncated Image" "$work/k10b.log" || { bad "K10b wrong refusal"; cat "$work/k10b.log" >&2; }
[ ! -e "$out/Image" ] || bad "K10b left a truncated Image behind"
rc=0; run_kernel "$out" env FAKE_IMAGE_BYTES=1048576 >"$work/k10c.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K10c exact-1MiB rc=$rc"; cat "$work/k10c.log" >&2; }
[ "$(wc -c <"$out/Image" | tr -d ' ')" = 1048576 ] || bad "K10c Image size wrong"
note "K10 done"

# K11 make/config argv and the copied .config, recorded by the fakes
out=$work/out11
rm -f "$work/make.log" "$work/config.log"
rc=0; run_kernel "$out" env FAKE_MAKE_LOG="$work/make.log" FAKE_CONFIG_LOG="$work/config.log" >"$work/k11.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K11 rc=$rc"; cat "$work/k11.log" >&2; }
grep -qF "ARCH=arm64 LLVM=1 olddefconfig" "$work/make.log" || bad "K11 olddefconfig argv drifted"
grep -qF -- "-j2 Image modules" "$work/make.log" || bad "K11 Image/modules argv drifted"
sed -n '1p' "$work/make.log" | grep -qF "LLVM=1" || bad "K11 first make lacks LLVM=1"
sed -n '2p' "$work/make.log" | grep -qF "ARCH=arm64" || bad "K11 second make lacks ARCH=arm64"
for flag in MODULE_SIG_PROTECT MODULE_SIG_ALL SYSTEM_TRUSTED_KEYRING SYSTEM_REVOCATION_LIST TRIM_UNUSED_KSYMS; do
    grep -qF -- "-d $flag" "$work/config.log" || bad "K11 config lacks -d $flag"
done
grep -qF -- "--set-str UNUSED_KSYMS_WHITELIST" "$work/config.log" || bad "K11 config lacks the whitelist set-str"
# Exact argv lines, not substrings: `-d MODULE_SIG` hides inside
# `-d MODULE_SIG_ALL`, and a dropped -C/LLVM=1/--file passes every
# substring grep above while building the wrong tree.
[ "$(sed -n '1p' "$work/make.log")" = "-C $out/kernel ARCH=arm64 LLVM=1 olddefconfig" ] || bad "K11 make line 1 is not exact"
[ "$(sed -n '2p' "$work/make.log")" = "-C $out/kernel ARCH=arm64 LLVM=1 -j2 Image modules" ] || bad "K11 make line 2 is not exact"
grep -qxF -- "--file $out/kernel/.config -d MODULE_SIG_PROTECT -d MODULE_SIG -d MODULE_SIG_ALL -d SYSTEM_TRUSTED_KEYRING -d SYSTEM_REVOCATION_LIST -d TRIM_UNUSED_KSYMS --set-str UNUSED_KSYMS_WHITELIST " "$work/config.log" || bad "K11 config argv line is not exact"
grep -q "CONFIG_FAKE=y" "$out/kernel/.config" || bad "K11 .config was not copied into the build tree"
grep -qxF "CONFIG_STAMP=y" "$out/kernel/.config" || bad "K11 config stamp missing (config ran before the .config copy)"
note "K11 done"

# K12 a failing make invalidates the previous Image instead of leaving
# a stale artifact the gate could still pass on
out=$work/out12; mkdir -p "$out"; printf 'stale\n' > "$out/Image"
rc=0; run_kernel "$out" env FAKE_MAKE_FAIL=1 >"$work/k12.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "K12 failing make rc=0"
[ ! -e "$out/Image" ] || bad "K12 stale Image survived a failed build"
note "K12 done rc=$rc"

# K13 relative OUT and NDK_BIN resolve under the caller's cwd
mkdir -p "$work/relcwd"
cp -a "$ndk" "$work/relcwd/relnk"
rc=0
( cd "$work/relcwd" && env PA1Q_KERNEL_SRC="$src" OUT=relout NDK_BIN=relnk JOBS=2 \
    FAKE_PATH_LOG="$work/k13paths.log" \
    "$root/harness/linux/build-kernel.sh" >"$work/k13.log" 2>&1 ) || rc=$?
[ "$rc" = 0 ] || { bad "K13 relative rc=$rc"; cat "$work/k13.log" >&2; }
# The NDK on make's PATH must resolve under make -C's cwd (the build
# tree), so every recorded PATH0 must hold an executable clang there.
[ -s "$work/k13paths.log" ] && ! grep -qx "no" "$work/k13paths.log" || bad "K13 relative NDK does not resolve inside make"
[ -s "$work/relcwd/relout/Image" ] || bad "K13 relative OUT Image missing"
[ ! -e "$src/relout" ] || bad "K13 relative OUT landed inside the source tree"
note "K13 done rc=$rc"

# K14 JOBS unset defaults to -j10 in the make argv
rm -f "$work/make14.log"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out14" NDK_BIN="$ndk" FAKE_MAKE_LOG="$work/make14.log" \
    "$root/harness/linux/build-kernel.sh" >"$work/k14.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K14 rc=$rc"; cat "$work/k14.log" >&2; }
grep -qF -- "-j10 Image" "$work/make14.log" || bad "K14 default jobs is not -j10"
note "K14 done"

# K15 missing make/git and each missing kernel NDK tool refuse by name,
# before any worktree is created or deleted
fbin=$work/fakebin; mkdir -p "$fbin"
ln -s "$(command -v dirname)" "$fbin/dirname"
ln -s "$(command -v basename)" "$fbin/basename"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out15" NDK_BIN="$ndk" PATH="$fbin" \
    "$root/harness/linux/build-kernel.sh" >"$work/k15a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K15a missing make rc=$rc want 1"
grep -qxF "build-kernel: missing make" "$work/k15a.log" || { bad "K15a wrong refusal"; cat "$work/k15a.log" >&2; }
ln -s "$(command -v make)" "$fbin/make"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out15" NDK_BIN="$ndk" PATH="$fbin" \
    "$root/harness/linux/build-kernel.sh" >"$work/k15b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K15b missing git rc=$rc want 1"
grep -qxF "build-kernel: missing git" "$work/k15b.log" || { bad "K15b wrong refusal"; cat "$work/k15b.log" >&2; }
for t in clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-strip; do
    ndkx=$work/ndkx; rm -rf "$ndkx"; cp -a "$ndk" "$ndkx"; rm -f "$ndkx/$t"
    rc=0
    env PA1Q_KERNEL_SRC="$src" OUT="$work/out15" NDK_BIN="$ndkx" \
        "$root/harness/linux/build-kernel.sh" >"$work/k15c.log" 2>&1 || rc=$?
    [ "$rc" = 1 ] || bad "K15c missing $t rc=$rc want 1"
    grep -qxF "build-kernel: missing $ndkx/$t" "$work/k15c.log" || { bad "K15c wrong refusal for $t"; cat "$work/k15c.log" >&2; }
done
[ ! -e "$work/out15/kernel" ] || bad "K15 created a build tree on a refused run"
note "K15 done"

# K55 round-10: with llvm-ar AND llvm-nm both missing, the kernel NDK
# guard names llvm-ar first (guard-loop order), exactly, and creates
# no build tree; K15c removes them only singly.
ndk55=$work/ndk55; cp -a "$ndk" "$ndk55"; rm -f "$ndk55/llvm-ar" "$ndk55/llvm-nm"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out55" NDK_BIN="$ndk55" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k55.out" 2>"$work/k55.err" || rc=$?
[ "$rc" = 1 ] || bad "K55 ar+nm missing rc=$rc want 1"
printf '%s\n' "build-kernel: missing $ndk55/llvm-ar" > "$work/k55want"
cmp -s "$work/k55want" "$work/k55.err" || { bad "K55 stderr is not exactly the llvm-ar line"; cat "$work/k55.err" >&2; }
[ ! -s "$work/k55.out" ] || bad "K55 wrote to stdout"
[ ! -e "$work/out55/kernel" ] || bad "K55 created a build tree on a refused run"
note "K55 done rc=$rc"

# K56 round-10: a failing olddefconfig stops the build (no ||true):
# only the olddefconfig make runs, and the stale Image is invalidated
rm -f "$work/k56make.log"
out=$work/out56; mkdir -p "$out"; printf 'stale\n' > "$out/Image"
rc=0; run_kernel "$out" env FAKE_MAKE_FAIL_OLD=1 FAKE_MAKE_LOG="$work/k56make.log" >"$work/k56.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "K56 olddefconfig-fail rc=$rc want nonzero"
[ "$(sed -n '1p' "$work/k56make.log")" = "-C $out/kernel ARCH=arm64 LLVM=1 olddefconfig" ] || bad "K56 olddefconfig argv drifted"
[ "$(wc -l <"$work/k56make.log" | tr -d ' ')" = 1 ] || bad "K56 Image make ran after a failed olddefconfig"
[ ! -e "$out/Image" ] || bad "K56 stale Image survived a failed olddefconfig"
note "K56 done rc=$rc"

# K57 audit G4: find (and every other later-used tool) is in the guard
# loop before any destructive step: each missing tool refuses by its
# exact name, alone on stderr, keeping the previous Image and
# creating no build tree. make/git-first order is pinned by K15.
out=$work/out57; mkdir -p "$out"; printf 'old image\n' > "$out/Image"
for missing_tool in find cp wc dd od tr rm grep mkdir mv basename; do
    fbin57=$work/fbin57; rm -rf "$fbin57"; mkdir -p "$fbin57"
    for t in dirname basename make git find cp wc dd od tr rm grep mkdir mv; do
        [ "$t" = "$missing_tool" ] && continue
        _tp=$(command -v "$t") || { bad "K57 cannot locate $t to stub the PATH farm"; continue; }
        ln -s "$_tp" "$fbin57/$t"
    done
    rc=0
    env PA1Q_KERNEL_SRC="$src" OUT="$out" NDK_BIN="$ndk" JOBS=2 PATH="$fbin57" \
        "$root/harness/linux/build-kernel.sh" >"$work/k57.out" 2>"$work/k57.err" || rc=$?
    [ "$rc" = 1 ] || bad "K57 missing $missing_tool rc=$rc want 1"
    printf '%s\n' "build-kernel: missing $missing_tool" > "$work/k57want"
    cmp -s "$work/k57want" "$work/k57.err" || { bad "K57 missing $missing_tool wrong refusal"; cat "$work/k57.err" >&2; }
    [ ! -s "$work/k57.out" ] || bad "K57 missing $missing_tool wrote to stdout"
    [ "$(cat "$out/Image")" = "old image" ] || bad "K57 missing $missing_tool deleted the previous Image"
done
[ ! -e "$out/kernel" ] || bad "K57 created a build tree on a refused run"
note "K57 done"

# K60 round-3: dirname is used before the guard loop (here= at the
# top): an empty PATH refuses it by name rc1 in both scripts, never
# a bare 127 on the first line.
emptybin=$work/emptybin; mkdir -p "$emptybin"
rc=0
PATH="$emptybin" "$root/harness/linux/build-kernel.sh" >"$work/k60.out" 2>"$work/k60.err" || rc=$?
[ "$rc" = 1 ] || bad "K60 build-kernel missing dirname rc=$rc want 1"
printf '%s\n' "build-kernel: missing dirname" > "$work/k60want"
cmp -s "$work/k60want" "$work/k60.err" || { bad "K60 build-kernel wrong refusal"; cat "$work/k60.err" >&2; }
rc=0
PATH="$emptybin" "$root/harness/linux/build-module.sh" >"$work/m60.out" 2>"$work/m60.err" || rc=$?
[ "$rc" = 1 ] || bad "K60 build-module missing dirname rc=$rc want 1"
printf '%s\n' "build-module: missing dirname" > "$work/m60want"
cmp -s "$work/m60want" "$work/m60.err" || { bad "K60 build-module wrong refusal"; cat "$work/m60.err" >&2; }
note "K60 done"

# K58 audit G5: caller MAKEFLAGS/HOSTCFLAGS/HOSTCXXFLAGS/USERCFLAGS/
# KCFLAGS/KAFLAGS/HOSTLDFLAGS/USERLDFLAGS/HOSTLDLIBS/HOSTRUSTFLAGS/
# CROSS_COMPILE/CPATH/C_INCLUDE_PATH/LIBRARY_PATH reach neither make
# invocation (both log the empty-clearing prefix), while ARCH/LLVM
# argv is unaffected (K11 pins the argv). Round 5: KBUILD_OUTPUT/
# KBUILD_EXTMOD are cleared the same way, and GIT_DIR (bogus path: a
# leak would fail the script's own git reads, so rc0 plus the [unset]
# log pin both) is unset before any git call.
rm -f "$work/k58.log" "$work/k58make.log"
rc=0
run_kernel "$work/out58" env MAKEFLAGS=-j99 HOSTCFLAGS=caller HOSTCXXFLAGS=caller USERCFLAGS=caller KCFLAGS=caller KAFLAGS=caller HOSTLDFLAGS=caller USERLDFLAGS=caller HOSTLDLIBS=caller HOSTRUSTFLAGS=caller CROSS_COMPILE=caller- KBUILD_OUTPUT=caller-out KBUILD_EXTMOD=caller-ext GIT_DIR="$work/no-such-repo" CPATH=caller C_INCLUDE_PATH=caller LIBRARY_PATH=caller KCONFIG_CONFIG=caller KCONFIG_AUTOCONFIG=caller KCONFIG_AUTOHEADER=caller KCONFIG_RUSTCCFG=caller \
    FAKE_MAKE_ENV_LOG="$work/k58.log" FAKE_MAKE_LOG="$work/k58make.log" >"$work/k58run.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K58 rc=$rc"; cat "$work/k58run.log" >&2; }
[ "$(grep -cxF 'MAKEFLAGS=[] HOSTCFLAGS=[] HOSTCXXFLAGS=[] USERCFLAGS=[] KCFLAGS=[] KAFLAGS=[] HOSTLDFLAGS=[] USERLDFLAGS=[] HOSTLDLIBS=[] HOSTRUSTFLAGS=[] CROSS_COMPILE=[] KBUILD_OUTPUT=[] KBUILD_EXTMOD=[] GIT_DIR=[unset] CPATH=[] C_INCLUDE_PATH=[] LIBRARY_PATH=[] KCONFIG_CONFIG=[unset] KCONFIG_AUTOCONFIG=[unset] KCONFIG_AUTOHEADER=[unset] KCONFIG_RUSTCCFG=[unset]' "$work/k58.log" 2>/dev/null)" = 2 ] || bad "K58 caller make variables leaked into a make invocation"
grep -qF "ARCH=arm64 LLVM=1 olddefconfig" "$work/k58make.log" || bad "K58 olddefconfig lost ARCH/LLVM"
note "K58 done"

# K59 audit G1: a kill mid-copy of the Image temp publishes nothing:
# the final is absent (invalidate-first removed the previous one),
# only the ignored partial temp remains; a rerun then publishes a
# complete Image and consumes the temp.
kcpkill=$work/kcpkill; mkdir -p "$kcpkill"
cat > "$kcpkill/cp" <<'EOF'
#!/bin/sh
case "$2" in
*/.Image.tmp) head -c 100 "$1" > "$2"; kill -9 "$PPID"; exit 0 ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$kcpkill/cp"
out=$work/out59; mkdir -p "$out"; printf 'previous complete image\n' > "$out/Image"
rc=0
PATH="$kcpkill:$PATH" run_kernel "$out" env >"$work/k59.log" 2>&1 &
k59pid=$!
wait "$k59pid" || rc=$?
[ "$rc" != 0 ] || bad "K59 kill-mid-cp rc=0"
[ ! -e "$out/Image" ] || bad "K59 partial Image was published as the final"
[ "$(wc -c <"$out/.Image.tmp" 2>/dev/null | tr -d ' ')" = 100 ] || bad "K59 ignored partial temp is missing or not 100 bytes"
! grep -qF "module tree" "$work/k59.log" || bad "K59 reported success after the kill"
rc=0; run_kernel "$out" env >"$work/k59b.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K59 rerun rc=$rc"; cat "$work/k59b.log" >&2; }
[ "$(wc -c <"$out/Image" | tr -d ' ')" = 1049600 ] || bad "K59 rerun Image is incomplete"
[ ! -e "$out/.Image.tmp" ] || bad "K59 rerun left the temp behind"
note "K59 done rc=$rc"

# K16 rerun over the registered K1 worktree removes and recreates it
rc=0; run_kernel "$work/out1" env >"$work/k16.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K16 rerun rc=$rc"; cat "$work/k16.log" >&2; }
note "K16 done"

# K17 a .git file at the build path that is not our worktree refuses
out=$work/out17; mkdir -p "$out/kernel"
printf 'gitdir: elsewhere\n' > "$out/kernel/.git"
printf 'valuable\n' > "$out/kernel/valuable.txt"
rc=0; run_kernel "$out" env >"$work/k17.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K17 foreign .git rc=$rc want 1"
grep -q "is a checkout that is not a worktree of" "$work/k17.log" || { bad "K17 wrong refusal"; cat "$work/k17.log" >&2; }
[ "$(cat "$out/kernel/valuable.txt")" = valuable ] || bad "K17 valuable.txt destroyed"
note "K17 done rc=$rc"

# K19 the documented default NDK path refuses by name where it is absent
default_ndk=/home/signalss/android-ndk-r27/toolchains/llvm/prebuilt/linux-x86_64/bin
if [ ! -x "$default_ndk/clang" ]; then
    rc=0
    env -u NDK_BIN PA1Q_KERNEL_SRC="$src" OUT="$work/out19" \
        "$root/harness/linux/build-kernel.sh" >"$work/k19.log" 2>&1 || rc=$?
    [ "$rc" = 1 ] || bad "K19 default NDK rc=$rc want 1"
    grep -qxF "build-kernel: missing $default_ndk/clang" "$work/k19.log" || { bad "K19 wrong refusal"; cat "$work/k19.log" >&2; }
    note "K19 done rc=$rc"
else
    note "K19 skipped: the default NDK exists on this machine"
fi

# K20 a failing config/make/cp stops the build: no downstream step
# runs and no Image lands (set -e and no ||true on any of the three)
rm -f "$work/k20make.log"
out=$work/out20
rc=0; run_kernel "$out" env FAKE_CONFIG_FAIL=1 FAKE_MAKE_LOG="$work/k20make.log" >"$work/k20a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K20a config-fail rc=$rc want 1"
[ ! -s "$work/k20make.log" ] || bad "K20a make ran after a failed config"
[ ! -e "$out/Image" ] || bad "K20a Image landed after a failed config"
rc=0; run_kernel "$out" env FAKE_MAKE_FAIL_AFTER=1 >"$work/k20b.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "K20b fail-after-Image make rc=0"
[ ! -e "$out/Image" ] || bad "K20b Image landed after a failed make"
kcpf=$work/kcpf; mkdir -p "$kcpf"
cat > "$kcpf/cp" <<'EOF'
#!/bin/sh
case "$2" in
*.config) exit 1 ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$kcpf/cp"
rc=0; PATH="$kcpf:$PATH" run_kernel "$out" env >"$work/k20c.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "K20c failing .config copy rc=0"
[ ! -e "$out/Image" ] || bad "K20c Image landed after a failed copy"
note "K20 done"

# K21 src refusals by exact name: unset, empty and missing
rc=0
env -u PA1Q_KERNEL_SRC OUT="$work/out21" NDK_BIN="$ndk" "$root/harness/linux/build-kernel.sh" >"$work/k21a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K21a unset src rc=$rc want 1"
grep -qxF "build-kernel: set PA1Q_KERNEL_SRC to the android15-6.6 tree" "$work/k21a.log" || { bad "K21a wrong refusal"; cat "$work/k21a.log" >&2; }
rc=0; run_kernel "$work/out21" env PA1Q_KERNEL_SRC= >"$work/k21b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K21b empty src rc=$rc want 1"
grep -qxF "build-kernel: set PA1Q_KERNEL_SRC to the android15-6.6 tree" "$work/k21b.log" || bad "K21b wrong refusal"
rc=0
env PA1Q_KERNEL_SRC="$work/no-such-src" OUT="$work/out21" NDK_BIN="$ndk" "$root/harness/linux/build-kernel.sh" >"$work/k21c.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K21c missing src rc=$rc want 1"
grep -qxF "build-kernel: missing $work/no-such-src" "$work/k21c.log" || { bad "K21c wrong refusal"; cat "$work/k21c.log" >&2; }
note "K21 done"

# K22 empty-string defaults behave like unset (`:-`, not `-`): JOBS,
# NDK_BIN, and OUT (the last on a copied script so the default lands
# in scratch, asserted at the documented consumer path)
rm -f "$work/k22.log"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out22" NDK_BIN="$ndk" JOBS= FAKE_MAKE_LOG="$work/k22.log" \
    "$root/harness/linux/build-kernel.sh" >"$work/k22a.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K22a empty JOBS rc=$rc"; cat "$work/k22a.log" >&2; }
grep -qF -- "-j10 Image" "$work/k22.log" || bad "K22a empty JOBS is not -j10"
if [ ! -x "$default_ndk/clang" ]; then
    rc=0
    env PA1Q_KERNEL_SRC="$src" OUT="$work/out22" NDK_BIN= "$root/harness/linux/build-kernel.sh" >"$work/k22b.log" 2>&1 || rc=$?
    [ "$rc" = 1 ] || bad "K22b empty NDK_BIN rc=$rc want 1"
    grep -qxF "build-kernel: missing $default_ndk/clang" "$work/k22b.log" || bad "K22b empty NDK_BIN is not the default"
fi
kroot=$work/kroot; mkdir -p "$kroot/harness/linux"
cp "$root/harness/linux/build-kernel.sh" "$kroot/harness/linux/build-kernel.sh"
rc=0
env -u OUT PA1Q_KERNEL_SRC="$src" NDK_BIN="$ndk" "$kroot/harness/linux/build-kernel.sh" >"$work/k22c.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K22c unset OUT rc=$rc"; cat "$work/k22c.log" >&2; }
[ -s "$kroot/harness/linux/out/Image" ] || bad "K22c default OUT Image missing at the documented path"
rc=0
env OUT= PA1Q_KERNEL_SRC="$src" NDK_BIN="$ndk" "$kroot/harness/linux/build-kernel.sh" >"$work/k22d.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K22d empty OUT rc=$rc"; cat "$work/k22d.log" >&2; }
[ -s "$kroot/harness/linux/out/Image" ] || bad "K22d empty OUT is not the default"
note "K22 done"

# K23 a tool that exists but is not executable refuses by name (-x, not -e)
ndkx=$work/ndknx; rm -rf "$ndkx"; cp -a "$ndk" "$ndkx"; chmod 644 "$ndkx/clang"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out23" NDK_BIN="$ndkx" "$root/harness/linux/build-kernel.sh" >"$work/k23.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K23 non-executable clang rc=$rc want 1"
grep -qxF "build-kernel: missing $ndkx/clang" "$work/k23.log" || { bad "K23 wrong refusal"; cat "$work/k23.log" >&2; }
note "K23 done"

# K24 make rc0 with no Image, and 1048575 bytes, refuse by exact name
out=$work/out24
rc=0; run_kernel "$out" env FAKE_MAKE_NOIMAGE=1 >"$work/k24a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K24a no-Image rc=$rc want 1"
grep -qxF "build-kernel: make left no Image at $out/kernel/arch/arm64/boot/Image" "$work/k24a.log" || { bad "K24a wrong refusal"; cat "$work/k24a.log" >&2; }
rc=0; run_kernel "$out" env FAKE_IMAGE_BYTES=1048575 >"$work/k24b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K24b 1048575-byte rc=$rc want 1"
grep -qxF "build-kernel: $out/kernel/arch/arm64/boot/Image is only 1048575 bytes; refusing a truncated Image" "$work/k24b.log" || { bad "K24b wrong refusal"; cat "$work/k24b.log" >&2; }
note "K24 done"

# K25 copy checks: an appended byte (same magic, larger size) and a
# same-size magic corruption both refuse and remove the copy
kcp2=$work/kcp2; mkdir -p "$kcp2"
cat > "$kcp2/cp" <<'EOF'
#!/bin/sh
case "$2" in
*/.Image.tmp)
    /bin/cp "$1" "$2" || exit 1
    if [ -n "${FAKE_CP_APPEND:-}" ]; then printf '\0' >> "$2"; exit 0; fi
    if [ -n "${FAKE_CP_BADMAGIC:-}" ]; then printf 'XXXX' | dd of="$2" bs=1 seek=56 conv=notrunc 2>/dev/null; exit 0; fi
    ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$kcp2/cp"
out=$work/out25
rc=0; PATH="$kcp2:$PATH" run_kernel "$out" env FAKE_CP_APPEND=1 >"$work/k25a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K25a appended-byte copy rc=$rc want 1"
grep -q "refusing a truncated copy" "$work/k25a.log" || { bad "K25a wrong refusal"; cat "$work/k25a.log" >&2; }
grep -qxF "build-kernel: copied $out/.Image.tmp is 1049601 bytes, expected 1049600; refusing a truncated copy" "$work/k25a.log" || { bad "K25a truncated-copy line is not exact"; cat "$work/k25a.log" >&2; }
[ ! -e "$out/Image" ] || bad "K25a appended copy left behind"
[ ! -e "$out/.Image.tmp" ] || bad "K25a appended temp left behind"
rc=0; PATH="$kcp2:$PATH" run_kernel "$out" env FAKE_CP_BADMAGIC=1 >"$work/k25b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K25b magic-corrupt copy rc=$rc want 1"
grep -qxF "build-kernel: copied $out/.Image.tmp is not an arm64 Image (bad magic at offset 56)" "$work/k25b.log" || { bad "K25b wrong refusal"; cat "$work/k25b.log" >&2; }
[ ! -e "$out/Image" ] || bad "K25b corrupt copy left behind"
[ ! -e "$out/.Image.tmp" ] || bad "K25b corrupt temp left behind"
note "K25 done"

# K26 build-path types: a regular file refuses with the Image kept; a
# symlink is unlinked as a link and its target is never entered
out=$work/out26; mkdir -p "$out"; printf 'valuable\n' > "$out/kernel"
printf 'old image\n' > "$out/Image"
rc=0; run_kernel "$out" env >"$work/k26a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K26a file-at-build rc=$rc want 1"
grep -q "exists and is neither an empty directory nor a worktree of" "$work/k26a.log" || { bad "K26a wrong refusal"; cat "$work/k26a.log" >&2; }
[ "$(cat "$out/kernel")" = valuable ] || bad "K26a build-path file destroyed"
[ -s "$out/Image" ] || bad "K26a previous Image deleted on refusal"
rm -f "$out/kernel"
mkdir -p "$work/elsewhere"; printf 'valuable\n' > "$work/elsewhere/valuable.txt"
ln -s "$work/elsewhere" "$out/kernel"
rc=0; run_kernel "$out" env >"$work/k26b.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K26b symlink-at-build rc=$rc"; cat "$work/k26b.log" >&2; }
[ "$(cat "$work/elsewhere/valuable.txt")" = valuable ] || bad "K26b symlink target was entered or deleted"
note "K26 done"

# K27 containment spellings: a sibling sharing the src prefix string
# builds; the same tree through a symlinked spelling refuses
out=$work/src-evil
rc=0; run_kernel "$out" env >"$work/k27a.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K27a sibling OUT rc=$rc"; cat "$work/k27a.log" >&2; }
[ -s "$out/Image" ] || bad "K27a sibling Image missing"
ln -s "$src" "$work/srclink"
rc=0; run_kernel "$work/srclink/evil3" env >"$work/k27b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K27b symlinked containment rc=$rc want 1"
grep -q "inside the source tree" "$work/k27b.log" || { bad "K27b wrong refusal"; cat "$work/k27b.log" >&2; }
[ ! -e "$src/evil3" ] || bad "K27b created a tree inside the source"
note "K27 done"

# K28 exact success lines with byte counts, and a bracketed OUT path
# whose rerun must match its worktree literally (grep -qxF)
out=$work/out28
rc=0; run_kernel "$out" env >"$work/k28.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K28 rc=$rc"; cat "$work/k28.log" >&2; }
grep -qxF "build-kernel: $out/Image (1049600 bytes)" "$work/k28.log" || bad "K28 Image success line wrong"
grep -qxF "build-kernel: module tree $out/kernel" "$work/k28.log" || bad "K28 module-tree line wrong"
out="$work/out[br]"
rc=0; run_kernel "$out" env >"$work/k28a.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K28a bracketed OUT rc=$rc"; cat "$work/k28a.log" >&2; }
rc=0; run_kernel "$out" env >"$work/k28b.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K28b bracketed rerun rc=$rc"; cat "$work/k28b.log" >&2; }
note "K28 done"

# K29 git read failures refuse by the name of the read that failed;
# a non-git src with a .config refuses as not a git tree
real_git=$(command -v git)
fakeg=$work/fakegit; mkdir -p "$fakeg"
cat > "$fakeg/git" <<EOF
#!/bin/sh
case "\$*" in *"\${FAKE_GIT_FAIL:-__never__}"*) exit 1;; esac
exec $real_git "\$@"
EOF
chmod +x "$fakeg/git"
rc=0; PATH="$fakeg:$PATH" run_kernel "$work/out29" env FAKE_GIT_FAIL='status --porcelain' >"$work/k29a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K29a status-fail rc=$rc want 1"
grep -qxF "build-kernel: cannot read the status of $src" "$work/k29a.log" || { bad "K29a wrong refusal"; cat "$work/k29a.log" >&2; }
# (a real non-git dir under $work would discover the enclosing repo
# instead, so the rev-parse refusal is driven through the fake git)
rc=0; PATH="$fakeg:$PATH" run_kernel "$work/out29b" env FAKE_GIT_FAIL='rev-parse' >"$work/k29b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K29b rev-parse rc=$rc want 1"
grep -qxF "build-kernel: $src is not a git tree" "$work/k29b.log" || { bad "K29b wrong refusal"; cat "$work/k29b.log" >&2; }
rc=0; PATH="$fakeg:$PATH" run_kernel "$work/out1" env FAKE_GIT_FAIL='worktree list' >"$work/k29c.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K29c worktree-list rc=$rc want 1"
grep -qxF "build-kernel: cannot list worktrees of $src" "$work/k29c.log" || { bad "K29c wrong refusal"; cat "$work/k29c.log" >&2; }
# ls-files failure refuses by name too: the grep pipeline must not
# swallow the git exit code and build HEAD over hidden edits
rc=0; PATH="$fakeg:$PATH" run_kernel "$work/out29d" env FAKE_GIT_FAIL='ls-files -v' >"$work/k29d.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K29d ls-files rc=$rc want 1"
grep -qxF "build-kernel: cannot list the tracked files of $src" "$work/k29d.log" || { bad "K29d wrong refusal"; cat "$work/k29d.log" >&2; }
note "K29 done"

# K55 round-12: a failed worktree add still invalidates the stale
# Image first (rm before add), leaving no stale artifact behind.
mkdir -p "$work/out55"; printf 'stale image\n' > "$work/out55/Image"
rc=0; PATH="$fakeg:$PATH" run_kernel "$work/out55" env FAKE_GIT_FAIL='worktree add' >"$work/k55.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "K55 worktree-add failure rc=0"
[ ! -e "$work/out55/Image" ] || bad "K55 stale Image survived a failed worktree add"
note "K55 done rc=$rc"

# K30 round-4: happy stdout is exactly the worktree HEAD line and
# the two success lines, first run and rerun alike (an unsilenced
# rev-parse leaks a bare `.git` line; an unquiet worktree grep
# prints its match on the rerun)
out=$work/out30
rc=0; run_kernel "$out" env >"$work/k30a.out" 2>"$work/k30a.err" || rc=$?
[ "$rc" = 0 ] || { bad "K30a rc=$rc"; cat "$work/k30a.out" "$work/k30a.err" >&2; }
[ "$(wc -l <"$work/k30a.out" | tr -d ' ')" = 3 ] || bad "K30a stdout is not exactly three lines"
[ "$(sed -n '2p' "$work/k30a.out")" = "build-kernel: $out/Image (1049600 bytes)" ] || bad "K30a stdout line 2 wrong"
[ "$(sed -n '3p' "$work/k30a.out")" = "build-kernel: module tree $out/kernel" ] || bad "K30a stdout line 3 wrong"
rc=0; run_kernel "$out" env >"$work/k30b.out" 2>"$work/k30b.err" || rc=$?
[ "$rc" = 0 ] || { bad "K30b rerun rc=$rc"; cat "$work/k30b.out" "$work/k30b.err" >&2; }
[ "$(wc -l <"$work/k30b.out" | tr -d ' ')" = 3 ] || bad "K30b rerun stdout is not exactly three lines"
note "K30 done"

# K31 round-4: the source spelled through a symlink still refuses an
# OUT physically inside the real source tree (src_abs is physical)
ln -s "$src" "$work/srclink31"
rc=0
env PA1Q_KERNEL_SRC="$work/srclink31" OUT="$src/evil31" NDK_BIN="$ndk" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k31.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K31 symlinked-src containment rc=$rc want 1"
grep -qF "inside the source tree" "$work/k31.log" || { bad "K31 wrong refusal"; cat "$work/k31.log" >&2; }
[ ! -e "$src/evil31" ] || bad "K31 created a tree inside the source"
note "K31 done rc=$rc"

# K32 round-4: an OUT spelled through a symlink builds twice (the
# registered-worktree match is on the physical build path)
mkdir -p "$work/real32"
ln -s "$work/real32" "$work/link32"
out=$work/link32/out32
rc=0; run_kernel "$out" env >"$work/k32a.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K32a symlinked OUT rc=$rc"; cat "$work/k32a.log" >&2; }
rc=0; run_kernel "$out" env >"$work/k32b.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K32b symlinked OUT rerun rc=$rc"; cat "$work/k32b.log" >&2; }
note "K32 done"

# K33 round-4: JOBS is one quoted make argument, spaces and all
rm -f "$work/k33.log"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out33" NDK_BIN="$ndk" JOBS='2 3' \
    FAKE_MAKE_ARGC_LOG="$work/k33.log" \
    "$root/harness/linux/build-kernel.sh" >"$work/k33run.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K33 spaced JOBS rc=$rc"; cat "$work/k33run.log" >&2; }
grep -qxF 'arg:-j2 3' "$work/k33.log" || bad "K33 -j argument was split at the space"
note "K33 done"

# K34 round-4: an empty Image refuses as no Image (-s, not -e), by the
# no-Image name rather than the bad-magic one (BADMAGIC keeps the
# zero-byte write truly empty instead of magic-padded to 60 bytes)
out=$work/out34
rc=0; run_kernel "$out" env FAKE_IMAGE_BYTES=0 FAKE_IMAGE_BADMAGIC=1 >"$work/k34.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K34 empty Image rc=$rc want 1"
grep -qxF "build-kernel: make left no Image at $out/kernel/arch/arm64/boot/Image" "$work/k34.log" || { bad "K34 wrong refusal"; cat "$work/k34.log" >&2; }
note "K34 done rc=$rc"

# K35 round-5: a spaced OUT builds and reports the spaced paths
out="$work/out with space"
rc=0; run_kernel "$out" env >"$work/k35.out" 2>"$work/k35.err" || rc=$?
[ "$rc" = 0 ] || { bad "K35 spaced OUT rc=$rc"; cat "$work/k35.out" "$work/k35.err" >&2; }
[ "$(sed -n '2p' "$work/k35.out")" = "build-kernel: $out/Image (1049600 bytes)" ] || bad "K35 stdout line 2 wrong"
[ "$(sed -n '3p' "$work/k35.out")" = "build-kernel: module tree $out/kernel" ] || bad "K35 stdout line 3 wrong"
[ -s "$out/Image" ] || bad "K35 Image missing"
note "K35 done"

# K36 round-5: a spaced source tree builds
cp -a "$src" "$work/src space"
rc=0
env PA1Q_KERNEL_SRC="$work/src space" OUT="$work/out36" NDK_BIN="$ndk" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k36.out" 2>"$work/k36.err" || rc=$?
[ "$rc" = 0 ] || { bad "K36 spaced SRC rc=$rc"; cat "$work/k36.out" "$work/k36.err" >&2; }
[ -s "$work/out36/Image" ] || bad "K36 Image missing"
note "K36 done"

# K37 round-5: a spaced NDK_BIN builds
cp -a "$ndk" "$work/ndk space"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out37" NDK_BIN="$work/ndk space" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k37.out" 2>"$work/k37.err" || rc=$?
[ "$rc" = 0 ] || { bad "K37 spaced NDK rc=$rc"; cat "$work/k37.out" "$work/k37.err" >&2; }
[ -s "$work/out37/Image" ] || bad "K37 Image missing"
note "K37 done"

# K38 round-5: the script itself living under a spaced directory builds
mkdir -p "$work/script dir"
cp "$root/harness/linux/build-kernel.sh" "$work/script dir/build-kernel.sh"
chmod +x "$work/script dir/build-kernel.sh"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/out38" NDK_BIN="$ndk" JOBS=2 \
    "$work/script dir/build-kernel.sh" >"$work/k38.out" 2>"$work/k38.err" || rc=$?
[ "$rc" = 0 ] || { bad "K38 spaced script dir rc=$rc"; cat "$work/k38.out" "$work/k38.err" >&2; }
[ -s "$work/out38/Image" ] || bad "K38 Image missing"
note "K38 done"

# K39 round-5: the default OUT follows the logical (symlinked) script
# directory, so stdout names the link path, not the physical one
mkdir -p "$work/real39"
cp "$root/harness/linux/build-kernel.sh" "$work/real39/build-kernel.sh"
chmod +x "$work/real39/build-kernel.sh"
ln -s "$work/real39" "$work/link39"
rc=0
env -u OUT PA1Q_KERNEL_SRC="$src" NDK_BIN="$ndk" JOBS=2 \
    "$work/link39/build-kernel.sh" >"$work/k39.out" 2>"$work/k39.err" || rc=$?
[ "$rc" = 0 ] || { bad "K39 symlinked script dir rc=$rc"; cat "$work/k39.out" "$work/k39.err" >&2; }
[ "$(sed -n '2p' "$work/k39.out")" = "build-kernel: $work/link39/out/Image (1049600 bytes)" ] || bad "K39 stdout line 2 is not the symlinked default OUT"
[ "$(sed -n '3p' "$work/k39.out")" = "build-kernel: module tree $work/link39/out/kernel" ] || bad "K39 stdout line 3 is not the symlinked default OUT"
note "K39 done"

# K40 round-5: a regular file as the source refuses by the missing
# name, alone on stderr, nothing on stdout
printf 'x\n' > "$work/srcfile"
rc=0
env PA1Q_KERNEL_SRC="$work/srcfile" OUT="$work/out40" NDK_BIN="$ndk" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k40.out" 2>"$work/k40.err" || rc=$?
[ "$rc" = 1 ] || bad "K40 file-as-src rc=$rc want 1"
printf '%s\n' "build-kernel: missing $work/srcfile" > "$work/k40want"
cmp -s "$work/k40want" "$work/k40.err" || { bad "K40 stderr is not exactly the missing line"; cat "$work/k40.err" >&2; }
[ ! -s "$work/k40.out" ] || bad "K40 wrote to stdout"
note "K40 done rc=$rc"

# K41 round-5: an unreadable Image refuses as bad magic with no dd
# noise leaking onto stderr (check_image silences dd)
out=$work/out41
rc=0; run_kernel "$out" env FAKE_IMAGE_CHMOD0=1 >"$work/k41.out" 2>"$work/k41.err" || rc=$?
[ "$rc" = 1 ] || bad "K41 unreadable Image rc=$rc want 1"
[ "$(wc -l <"$work/k41.err" | tr -d ' ')" = 2 ] || { bad "K41 stderr is not exactly two lines"; cat "$work/k41.err" >&2; }
[ "$(sed -n '2p' "$work/k41.err")" = "build-kernel: $out/kernel/arch/arm64/boot/Image is not an arm64 Image (bad magic at offset 56)" ] || bad "K41 refusal line wrong"
grep -q '^dd:' "$work/k41.err" && bad "K41 leaked dd diagnostics"
grep -q '^HEAD is now at ' "$work/k41.out" || bad "K41 stdout lacks the worktree line"
note "K41 done rc=$rc"

# K42 round-5: an OUT under a regular file dies at mkdir naming the
# file, creates nothing, writes nothing to stdout
printf 'x\n' > "$work/afile42"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$work/afile42/sub" NDK_BIN="$ndk" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k42.out" 2>"$work/k42.err" || rc=$?
[ "$rc" = 1 ] || bad "K42 ancestor-file OUT rc=$rc want 1"
grep -qF "mkdir: cannot create directory" "$work/k42.err" || { bad "K42 refusal is not the mkdir failure"; cat "$work/k42.err" >&2; }
grep -qF "$work/afile42" "$work/k42.err" || bad "K42 mkdir did not name the ancestor file"
grep -qF "Not a directory" "$work/k42.err" || bad "K42 mkdir failure is not ENOTDIR"
[ ! -s "$work/k42.out" ] || bad "K42 wrote to stdout"
note "K42 done rc=$rc"

# K43 round-5: a deep OUT inside the source refuses by the exact
# containment line without creating the first missing component
srcabs=$(cd "$src" && pwd -P)
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$src/a/b/c" NDK_BIN="$ndk" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k43.out" 2>"$work/k43.err" || rc=$?
[ "$rc" = 1 ] || bad "K43 deep-inside OUT rc=$rc want 1"
printf '%s\n' "build-kernel: build tree $srcabs/a/b/c/kernel is inside the source tree $srcabs; refusing to delete it" > "$work/k43want"
cmp -s "$work/k43want" "$work/k43.err" || { bad "K43 stderr is not exactly the containment line"; cat "$work/k43.err" >&2; }
[ ! -s "$work/k43.out" ] || bad "K43 wrote to stdout"
[ ! -e "$src/a" ] || bad "K43 created a directory inside the source"
note "K43 done rc=$rc"

# K44 round-5: a .git DIRECTORY at the build path refuses by the
# exact not-a-worktree line and keeps its files
out=$work/out44; mkdir -p "$out/kernel/.git"
printf 'valuable\n' > "$out/kernel/valuable.txt"
rc=0; run_kernel "$out" env >"$work/k44.out" 2>"$work/k44.err" || rc=$?
[ "$rc" = 1 ] || bad "K44 dotgit-dir rc=$rc want 1"
printf '%s\n' "build-kernel: $out/kernel is a checkout that is not a worktree of $src; refusing to delete it" > "$work/k44want"
cmp -s "$work/k44want" "$work/k44.err" || { bad "K44 stderr is not exactly the not-a-worktree line"; cat "$work/k44.err" >&2; }
[ "$(cat "$out/kernel/valuable.txt")" = valuable ] || bad "K44 valuable.txt destroyed"
note "K44 done rc=$rc"

# K45 round-5: an NDK tool that exists but is not executable refuses
# by the missing name (-x, not -e), keeping the previous Image
ndk45=$work/ndk45; cp -a "$ndk" "$ndk45"; chmod 644 "$ndk45/clang"
out=$work/out45; mkdir -p "$out"; printf 'old image\n' > "$out/Image"
rc=0
env PA1Q_KERNEL_SRC="$src" OUT="$out" NDK_BIN="$ndk45" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k45.out" 2>"$work/k45.err" || rc=$?
[ "$rc" = 1 ] || bad "K45 nonexecutable clang rc=$rc want 1"
printf '%s\n' "build-kernel: missing $ndk45/clang" > "$work/k45want"
cmp -s "$work/k45want" "$work/k45.err" || { bad "K45 stderr is not exactly the missing line"; cat "$work/k45.err" >&2; }
[ ! -s "$work/k45.out" ] || bad "K45 wrote to stdout"
[ "$(cat "$out/Image")" = "old image" ] || bad "K45 previous Image deleted"
note "K45 done rc=$rc"

# K46 round-5: a failing worktree remove refuses by that name alone
out=$work/out46
rc=0; run_kernel "$out" env >"$work/k46a.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K46 first build rc=$rc"; cat "$work/k46a.log" >&2; }
rc=0; PATH="$fakeg:$PATH" run_kernel "$out" env FAKE_GIT_FAIL='worktree remove' >"$work/k46.out" 2>"$work/k46.err" || rc=$?
[ "$rc" = 1 ] || bad "K46 remove-fail rc=$rc want 1"
grep -qxF "build-kernel: cannot remove the old worktree at $out/kernel" "$work/k46.err" || { bad "K46 wrong refusal"; cat "$work/k46.err" >&2; }
[ ! -s "$work/k46.out" ] || bad "K46 wrote to stdout"
note "K46 done rc=$rc"

# K47 round-5: an empty plain build dir in a read-only parent is
# left in place and built in; only the publish copy (to the Image
# temp in the parent) refuses
out=$work/out47; mkdir -p "$out/kernel"
chmod 555 "$out"
rc=0; run_kernel "$out" env >"$work/k47.out" 2>"$work/k47.err" || rc=$?
chmod 755 "$out"
[ "$rc" = 1 ] || bad "K47 read-only parent rc=$rc want 1"
grep -q '^HEAD is now at ' "$work/k47.out" || bad "K47 never built in the empty dir"
grep -qF "cp: cannot create regular file" "$work/k47.err" || { bad "K47 refusal is not the final copy"; cat "$work/k47.err" >&2; }
grep -qF "$out/.Image.tmp" "$work/k47.err" || bad "K47 copy did not name the Image temp"
grep -qF "Permission denied" "$work/k47.err" || bad "K47 copy failure is not EACCES"
grep -q "module tree" "$work/k47.out" && bad "K47 reported success"
note "K47 done rc=$rc"

# K48 round-5: under env -i the NDK is make's PATH head on both
# make invocations (the PATH export, not the ambient environment)
rm -f "$work/k48.log"
rc=0
env -i PATH="/usr/bin:/bin" PA1Q_KERNEL_SRC="$src" OUT="$work/out48" NDK_BIN="$ndk" JOBS=2 \
    FAKE_PATH_LOG="$work/k48.log" \
    "$root/harness/linux/build-kernel.sh" >"$work/k48.out" 2>"$work/k48.err" || rc=$?
[ "$rc" = 0 ] || { bad "K48 env-i rc=$rc"; cat "$work/k48.out" "$work/k48.err" >&2; }
[ "$(grep -c '^yes$' "$work/k48.log" 2>/dev/null)" = 2 ] || bad "K48 PATH head is not the NDK on both makes"
! grep -qx no "$work/k48.log" 2>/dev/null || bad "K48 PATH head lacks clang"
note "K48 done"

# K49 round-5: the K17 .git-file case pinned by the exact whole
# stderr line on the split stream
out=$work/out49; mkdir -p "$out/kernel"
printf 'gitdir: elsewhere\n' > "$out/kernel/.git"
printf 'valuable\n' > "$out/kernel/valuable.txt"
rc=0; run_kernel "$out" env >"$work/k49.out" 2>"$work/k49.err" || rc=$?
[ "$rc" = 1 ] || bad "K49 dotgit-file rc=$rc want 1"
printf '%s\n' "build-kernel: $out/kernel is a checkout that is not a worktree of $src; refusing to delete it" > "$work/k49want"
cmp -s "$work/k49want" "$work/k49.err" || { bad "K49 stderr is not exactly the not-a-worktree line"; cat "$work/k49.err" >&2; }
[ "$(cat "$out/kernel/valuable.txt")" = valuable ] || bad "K49 valuable.txt destroyed"
note "K49 done rc=$rc"

# K50 round-5: the K7 dirty refusal pinned by exact stderr lines
# (the refusal, then the porcelain line naming the file)
printf 'edited\n' > "$src/README"
out=$work/out50; mkdir -p "$out"; printf 'old image\n' > "$out/Image"
rc=0; run_kernel "$out" env >"$work/k50.out" 2>"$work/k50.err" || rc=$?
git -C "$src" checkout -- README
[ "$rc" = 1 ] || bad "K50 dirty rc=$rc want 1"
[ "$(wc -l <"$work/k50.err" | tr -d ' ')" = 2 ] || { bad "K50 stderr is not exactly two lines"; cat "$work/k50.err" >&2; }
[ "$(sed -n '1p' "$work/k50.err")" = "build-kernel: $src has dirty tracked edits; commit or stash them first (the worktree build would exclude them)" ] || bad "K50 refusal line is not exact"
grep -qF "README" "$work/k50.err" || bad "K50 dirty list does not name the file"
[ "$(cat "$out/Image")" = "old image" ] || bad "K50 previous Image deleted on refusal"
note "K50 done rc=$rc"

# K51 round-5: rev-parse failure is silent on stderr (the fatal
# git diagnostic is suppressed, only the refusal line remains)
mkdir -p "$work/nogit51"
printf 'CONFIG_FAKE=y\n' > "$work/nogit51/.config"
rc=0
env PA1Q_KERNEL_SRC="$work/nogit51" OUT="$work/out51" NDK_BIN="$ndk" JOBS=2 \
    GIT_CEILING_DIRECTORIES="$work" \
    "$root/harness/linux/build-kernel.sh" >"$work/k51.out" 2>"$work/k51.err" || rc=$?
[ "$rc" = 1 ] || bad "K51 non-git rc=$rc want 1"
printf '%s\n' "build-kernel: $work/nogit51 is not a git tree" > "$work/k51want"
cmp -s "$work/k51want" "$work/k51.err" || { bad "K51 stderr is not exactly the not-a-git line"; cat "$work/k51.err" >&2; }
[ ! -s "$work/k51.out" ] || bad "K51 wrote to stdout"
note "K51 done rc=$rc"

# K52 round-6: OUT such that the build tree IS the source tree
# (build_abs == src_abs) refuses by the exact containment line,
# source intact (the $build_abs/ pattern must match equality too)
mkdir -p "$work/eq"
cp -a "$src" "$work/eq/kernel"
srcabs52=$(cd "$work/eq/kernel" && pwd -P)
rc=0
env PA1Q_KERNEL_SRC="$work/eq/kernel" OUT="$work/eq" NDK_BIN="$ndk" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k52.out" 2>"$work/k52.err" || rc=$?
[ "$rc" = 1 ] || bad "K52 equal-trees rc=$rc want 1"
printf '%s\n' "build-kernel: build tree $srcabs52 is inside the source tree $srcabs52; refusing to delete it" > "$work/k52want"
cmp -s "$work/k52want" "$work/k52.err" || { bad "K52 stderr is not exactly the containment line"; cat "$work/k52.err" >&2; }
[ ! -s "$work/k52.out" ] || bad "K52 wrote to stdout"
[ -f "$work/eq/kernel/README" ] && [ -s "$work/eq/kernel/.config" ] || bad "K52 source tree damaged"
note "K52 done rc=$rc"

# K53 round-6: a registered worktree at a path with our build path as
# a prefix ($out/kernel2) must not satisfy the exact-line match for
# $out/kernel (grep -qxF, not -qF): the unregistered checkout refuses
# by the exact not-a-worktree line and kernel2 stays registered
out=$work/out53; mkdir -p "$out/kernel"
printf 'valuable\n' > "$out/kernel/valuable.txt"
printf 'gitdir: elsewhere\n' > "$out/kernel/.git"
git -C "$src" worktree add -q "$out/kernel2" HEAD >/dev/null 2>&1
rc=0; run_kernel "$out" env >"$work/k53.out" 2>"$work/k53.err" || rc=$?
[ "$rc" = 1 ] || bad "K53 prefix-worktree rc=$rc want 1"
printf '%s\n' "build-kernel: $out/kernel is a checkout that is not a worktree of $src; refusing to delete it" > "$work/k53want"
cmp -s "$work/k53want" "$work/k53.err" || { bad "K53 stderr is not exactly the not-a-worktree line"; cat "$work/k53.err" >&2; }
[ ! -s "$work/k53.out" ] || bad "K53 wrote to stdout"
[ "$(cat "$out/kernel/valuable.txt")" = valuable ] || bad "K53 valuable.txt destroyed"
git -C "$src" worktree list --porcelain | grep -qxF "worktree $out/kernel2" || bad "K53 kernel2 registration lost"
note "K53 done rc=$rc"

# K54 round-6: the Image size counts bytes (wc -c), not characters:
# 600000 2-byte characters (1200000 bytes, magic at 56) report and
# gate as 1200000 under LC_ALL=C.UTF-8
out=$work/out54
rc=0; run_kernel "$out" env LC_ALL=C.UTF-8 FAKE_IMAGE_MULTIBYTE=1 >"$work/k54.out" 2>"$work/k54.err" || rc=$?
[ "$rc" = 0 ] || { bad "K54 multibyte Image rc=$rc"; cat "$work/k54.out" "$work/k54.err" >&2; }
[ "$(sed -n '2p' "$work/k54.out")" = "build-kernel: $out/Image (1200000 bytes)" ] || bad "K54 Image success line does not count bytes"
# Round-12: the truncated-copy refusal names both sizes exactly.
grep -qxF "build-kernel: copied $work/out2/.Image.tmp is 100 bytes, expected 1049600; refusing a truncated copy" "$work/k2.log" || { bad "K2 truncated-copy line is not exact"; cat "$work/k2.log" >&2; }
note "K54 done"

# --- module script under a fake root ---
mroot=$work/mroot
mkdir -p "$mroot/harness/linux" "$mroot/injector" "$mroot/window" "$mroot/stub"
cp "$root/harness/linux/build-module.sh" "$mroot/harness/linux/build-module.sh"
cat > "$mroot/injector/build.sh" <<'EOF'
#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
{
printf 'KERNEL_DIR=%s\n' "${KERNEL_DIR:-}"
printf 'SYMVERS=%s\n' "${SYMVERS:-}"
printf 'PATH0=%s\n' "$(printf '%s' "$PATH" | cut -d: -f1)"
printf 'HOSTCFLAGS=[%s] HOSTCXXFLAGS=[%s] USERCFLAGS=[%s] HOSTLDFLAGS=[%s] USERLDFLAGS=[%s] HOSTLDLIBS=[%s] HOSTRUSTFLAGS=[%s] KBUILD_OUTPUT=[%s] KBUILD_EXTMOD=[%s] KCONFIG_CONFIG=[%s] KCONFIG_AUTOCONFIG=[%s] KCONFIG_AUTOHEADER=[%s] KCONFIG_RUSTCCFG=[%s]\n' "${HOSTCFLAGS-unset}" "${HOSTCXXFLAGS-unset}" "${USERCFLAGS-unset}" "${HOSTLDFLAGS-unset}" "${USERLDFLAGS-unset}" "${HOSTLDLIBS-unset}" "${HOSTRUSTFLAGS-unset}" "${KBUILD_OUTPUT-unset}" "${KBUILD_EXTMOD-unset}" "${KCONFIG_CONFIG-unset}" "${KCONFIG_AUTOCONFIG-unset}" "${KCONFIG_AUTOHEADER-unset}" "${KCONFIG_RUSTCCFG-unset}"
} >> "${FAKE_BUILD_ENV_LOG:-/dev/null}"
[ -z "${FAKE_BUILD_FAIL:-}" ] || exit 1
if [ -n "${FAKE_BUILD_SLEEP:-}" ]; then touch "${FAKE_SIG_MARKER}"; sleep "$FAKE_BUILD_SLEEP"; fi
if [ "${FAKE_BUILD_EMPTY:-}" = handoff ] || [ "${FAKE_BUILD_EMPTY:-}" = both ]; then : > "$here/pa1q_handoff.ko"; elif [ -n "${FAKE_BUILD_TINYELF:-}" ]; then printf '\177ELF' > "$here/pa1q_handoff.ko"; elif [ "${FAKE_BUILD_NONELF:-}" = handoff ]; then head -c 5000 /dev/zero > "$here/pa1q_handoff.ko"; elif [ -n "${FAKE_BUILD_MULTIBYTE:-}" ]; then printf '\177ELF' > "$here/pa1q_handoff.ko"; i=0; while [ $i -lt 2498 ]; do printf '\303\251' >> "$here/pa1q_handoff.ko"; i=$((i+1)); done; else printf '\177ELF' > "$here/pa1q_handoff.ko"; head -c 4996 /dev/zero >> "$here/pa1q_handoff.ko"; fi
if [ "${FAKE_BUILD_EMPTY:-}" = full ] || [ "${FAKE_BUILD_EMPTY:-}" = both ]; then : > "$here/pa1q_handoff.full.ko"; elif [ "${FAKE_BUILD_NONELF:-}" = full ]; then head -c 9000 /dev/zero > "$here/pa1q_handoff.full.ko"; elif [ "${FAKE_BUILD_MULTIBYTE:-}" = full ]; then printf '\177ELF' > "$here/pa1q_handoff.full.ko"; i=0; while [ $i -lt 2498 ]; do printf '\303\251' >> "$here/pa1q_handoff.full.ko"; i=$((i+1)); done; else printf '\177ELF' > "$here/pa1q_handoff.full.ko"; head -c 8996 /dev/zero >> "$here/pa1q_handoff.full.ko"; fi
[ -z "${FAKE_BUILD_FAIL_AFTER:-}" ] || exit 1
EOF
chmod +x "$mroot/injector/build.sh"
printf 'x\n' > "$mroot/window/w"
printf 'x\n' > "$mroot/stub/s"
kbuild=$work/kbuild
mkdir -p "$kbuild/include/generated"
printf 'symvers\n' > "$kbuild/Module.symvers"
printf 'autoconf\n' > "$kbuild/include/generated/autoconf.h"

run_module() { # outdir
    env OUT="$1" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh"
}

# M1 happy path, twice (marker allows second wipe)
out=$work/mout1
rc=0; run_module "$out" >"$work/m1.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M1 happy rc=$rc"; cat "$work/m1.log" >&2; }
[ -s "$out/pa1q_handoff.ko" ] && [ -s "$out/pa1q_handoff.full.ko" ] || bad "M1 outputs missing"
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M1 temp .ko left behind after publish"
rc=0; run_module "$out" >"$work/m1b.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M1 rerun rc=$rc"; cat "$work/m1b.log" >&2; }
note "M1 done"

# M2 unmarked non-empty scratch refused, intact
out=$work/mout2
mkdir -p "$out/module"
printf 'valuable\n' > "$out/module/valuable.txt"
rc=0; run_module "$out" >"$work/m2.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M2 unmarked scratch rc=$rc want 1"
grep -q "refusing to delete it" "$work/m2.log" || { bad "M2 wrong refusal"; cat "$work/m2.log" >&2; }
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M2 valuable.txt destroyed"
note "M2 done rc=$rc"

# M3 empty symvers refuses before any wipe
printf '' > "$kbuild/Module.symvers"
out=$work/mout3
mkdir -p "$out/module"
printf 'valuable\n' > "$out/module/valuable.txt"
rc=0; run_module "$out" >"$work/m3.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M3 empty symvers rc=$rc want 1"
grep -q "Module.symvers (missing or empty)" "$work/m3.log" || { bad "M3 wrong refusal"; cat "$work/m3.log" >&2; }
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M3 scratch wiped before refusal"
printf 'symvers\n' > "$kbuild/Module.symvers"
note "M3 done rc=$rc"

# M4 empty autoconf refuses before any wipe
printf '' > "$kbuild/include/generated/autoconf.h"
rc=0; run_module "$out" >"$work/m4.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M4 empty autoconf rc=$rc want 1"
grep -q "autoconf.h missing or empty" "$work/m4.log" || { bad "M4 wrong refusal"; cat "$work/m4.log" >&2; }
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M4 scratch wiped before refusal"
printf 'autoconf\n' > "$kbuild/include/generated/autoconf.h"
note "M4 done rc=$rc"

# M5 clang-only NDK refused by name before wipe
ndkc=$work/ndkclang; mkdir -p "$ndkc"
printf '#!/bin/sh\nexit 0\n' > "$ndkc/clang"; chmod +x "$ndkc/clang"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndkc" "$mroot/harness/linux/build-module.sh" >"$work/m5.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M5 clang-only NDK rc=$rc want 1"
grep -q "missing $ndkc/ld.lld" "$work/m5.log" || { bad "M5 wrong refusal"; cat "$work/m5.log" >&2; }
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M5 scratch wiped before refusal"
note "M5 done rc=$rc"

# M6 truncating cp on .ko outputs
fcp2=$work/fcp2; mkdir -p "$fcp2"
cat > "$fcp2/cp" <<'EOF'
#!/bin/sh
if [ $# -eq 2 ]; then
    case "$2" in
    *.ko.tmp) head -c 10 "$1" > "$2"; exit 0 ;;
    esac
fi
exec /bin/cp "$@"
EOF
chmod +x "$fcp2/cp"
out=$work/mout6
rc=0
PATH="$fcp2:$PATH" run_module "$out" >"$work/m6.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || { bad "M6 truncating cp rc=$rc want 1"; cat "$work/m6.log" >&2; }
grep -q "refusing a truncated copy" "$work/m6.log" || { bad "M6 wrong refusal"; cat "$work/m6.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] || bad "M6 left truncated .ko behind"
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M6 left truncated temp .ko behind"
note "M6 done rc=$rc"

# M7 each missing module NDK tool refuses by name before any wipe
for t in clang ld.lld llvm-ar llvm-nm llvm-objcopy llvm-strip aarch64-linux-android26-clang; do
    ndkx=$work/ndkx; rm -rf "$ndkx"; cp -a "$ndk" "$ndkx"; rm -f "$ndkx/$t"
    rc=0
    env OUT="$work/mout2" KERNEL_BUILD="$kbuild" NDK_BIN="$ndkx" "$mroot/harness/linux/build-module.sh" >"$work/m7.log" 2>&1 || rc=$?
    [ "$rc" = 1 ] || bad "M7 missing $t rc=$rc want 1"
    grep -qxF "build-module: missing $ndkx/$t" "$work/m7.log" || { bad "M7 wrong refusal for $t"; cat "$work/m7.log" >&2; }
done
[ "$(cat "$work/mout2/module/valuable.txt")" = valuable ] || bad "M7 scratch wiped on a refused run"
note "M7 done"

# M8 a failed build invalidates the stale .ko pair up front
out=$work/mout8; mkdir -p "$out"
printf 'stale\n' > "$out/pa1q_handoff.ko"; printf 'stale\n' > "$out/pa1q_handoff.full.ko"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_FAIL=1 "$mroot/harness/linux/build-module.sh" >"$work/m8.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "M8 failing build rc=0"
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M8 stale pair survived a failed build"
note "M8 done rc=$rc"

# M9 truncating only one copy refuses in its own branch and removes both
fcp3=$work/fcp3; mkdir -p "$fcp3"
cat > "$fcp3/cp" <<'EOF'
#!/bin/sh
if [ $# -eq 2 ]; then
    case "$2" in
    *.full.ko.tmp)
        [ "${FAKE_TRUNC:-}" = full ] && { head -c 10 "$1" > "$2"; exit 0; }
        [ "${FAKE_TRUNC:-}" = full-empty ] && { : > "$2"; exit 0; }
        [ "${FAKE_APPEND:-}" = full ] && { /bin/cp "$1" "$2" && printf '\0' >> "$2"; exit 0; } ;;
    *.ko.tmp)
        [ "${FAKE_TRUNC:-}" = handoff ] && { head -c 10 "$1" > "$2"; exit 0; }
        [ "${FAKE_TRUNC:-}" = ko-empty ] && { : > "$2"; exit 0; }
        [ "${FAKE_APPEND:-}" = handoff ] && { /bin/cp "$1" "$2" && printf '\0' >> "$2"; exit 0; } ;;
    esac
fi
exec /bin/cp "$@"
EOF
chmod +x "$fcp3/cp"
out=$work/mout9
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_TRUNC=handoff PATH="$fcp3:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m9a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M9a handoff-trunc rc=$rc want 1"
grep -q "copied $out/.pa1q_handoff.ko.tmp is 10 bytes, expected 5000" "$work/m9a.log" || { bad "M9a wrong branch"; cat "$work/m9a.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M9a left a truncated copy behind"
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M9a left a truncated temp behind"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_TRUNC=full PATH="$fcp3:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m9b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M9b full-trunc rc=$rc want 1"
grep -q "copied $out/.pa1q_handoff.full.ko.tmp is 10 bytes, expected 9000" "$work/m9b.log" || { bad "M9b wrong branch"; cat "$work/m9b.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M9b left a truncated copy behind"
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M9b left a truncated temp behind"
note "M9 done"

# M10 a regular file at the scratch path refuses and survives
out=$work/mout10; mkdir -p "$out"; printf 'valuable\n' > "$out/module"
rc=0; run_module "$out" >"$work/m10.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M10 file-at-scratch rc=$rc want 1"
grep -q "refusing to delete it" "$work/m10.log" || { bad "M10 wrong refusal"; cat "$work/m10.log" >&2; }
[ "$(cat "$out/module")" = valuable ] || bad "M10 scratch file destroyed"
note "M10 done rc=$rc"

# M11 a marker that is a directory is not our marker: refuse and keep
out=$work/mout11; mkdir -p "$out/module/.pa1q-scratch-marker"
printf 'valuable\n' > "$out/module/valuable.txt"
rc=0; run_module "$out" >"$work/m11.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M11 marker-dir rc=$rc want 1"
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M11 scratch wiped over a directory marker"
note "M11 done rc=$rc"

# M12 an empty unmarked scratch directory is ours to take
out=$work/mout12; mkdir -p "$out/module"
rc=0; run_module "$out" >"$work/m12.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M12 empty scratch rc=$rc"; cat "$work/m12.log" >&2; }
note "M12 done"

# M13 KERNEL_BUILD inside the scratch tree refuses, tree intact
out=$work/mout13; kb=$out/module/kernel
mkdir -p "$kb/include/generated"
printf 'symvers\n' > "$kb/Module.symvers"
printf 'autoconf\n' > "$kb/include/generated/autoconf.h"
rc=0
env OUT="$out" KERNEL_BUILD="$kb" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m13.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M13 containment rc=$rc want 1"
grep -q "refusing to delete the kernel tree" "$work/m13.log" || { bad "M13 wrong refusal"; cat "$work/m13.log" >&2; }
[ "$(cat "$kb/Module.symvers")" = symvers ] || bad "M13 kernel tree destroyed"
note "M13 done rc=$rc"

# M14 a marked scratch is wiped: stale contents do not survive a build
out=$work/mout14; mkdir -p "$out/module"
printf 'marker\n' > "$out/module/.pa1q-scratch-marker"
printf 'stale\n' > "$out/module/stale.txt"
rc=0; run_module "$out" >"$work/m14.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M14 rc=$rc"; cat "$work/m14.log" >&2; }
[ ! -e "$out/module/stale.txt" ] || bad "M14 stale scratch file survived the wipe"
note "M14 done"

# M15 stale injector artifacts are cleaned from the copied tree, other
# files are not
for f in stale.o stale.ko stale.mod stale.mod.c stale.cmd .handoff.o.cmd modules.order Module.symvers stub_img.h ko_img.h go_img.h; do
    printf 'stale\n' > "$mroot/injector/$f"
done
printf 'keep\n' > "$mroot/injector/keep.txt"
out=$work/mout15
rc=0; run_module "$out" >"$work/m15.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M15 rc=$rc"; cat "$work/m15.log" >&2; }
for f in stale.o stale.ko stale.mod stale.mod.c stale.cmd .handoff.o.cmd modules.order Module.symvers stub_img.h ko_img.h go_img.h; do
    [ ! -e "$out/module/injector/$f" ] || bad "M15 stale injector/$f survived into the scratch tree"
done
[ "$(cat "$out/module/injector/keep.txt")" = keep ] || bad "M15 keep.txt was cleaned away"
rm -f "$mroot/injector"/stale.o "$mroot/injector"/stale.ko "$mroot/injector"/stale.mod "$mroot/injector"/stale.mod.c \
      "$mroot/injector"/stale.cmd "$mroot/injector"/.handoff.o.cmd "$mroot/injector"/modules.order \
      "$mroot/injector"/Module.symvers "$mroot/injector"/stub_img.h "$mroot/injector"/ko_img.h \
      "$mroot/injector"/go_img.h "$mroot/injector"/keep.txt
note "M15 done"

# M16 KERNEL_BUILD == OUT builds (the staged symvers is the same file)
kb2=$work/kbeq; mkdir -p "$kb2/include/generated"
printf 'symvers\n' > "$kb2/Module.symvers"
printf 'autoconf\n' > "$kb2/include/generated/autoconf.h"
rc=0
env OUT="$kb2" KERNEL_BUILD="$kb2" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m16.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M16 KERNEL_BUILD==OUT rc=$rc"; cat "$work/m16.log" >&2; }
[ "$(cat "$kb2/Module.symvers")" = symvers ] || bad "M16 symvers clobbered"
note "M16 done"

# M17 the build env: KERNEL_DIR, staged SYMVERS and $ndk first on PATH
rm -f "$work/build-env.log"
out=$work/mout17
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" HOSTCFLAGS=caller HOSTCXXFLAGS=caller USERCFLAGS=caller HOSTLDFLAGS=caller USERLDFLAGS=caller HOSTLDLIBS=caller HOSTRUSTFLAGS=caller KBUILD_OUTPUT=caller-out KBUILD_EXTMOD=caller-ext KCONFIG_CONFIG=caller KCONFIG_AUTOCONFIG=caller KCONFIG_AUTOHEADER=caller KCONFIG_RUSTCCFG=caller FAKE_BUILD_ENV_LOG="$work/build-env.log" "$mroot/harness/linux/build-module.sh" >"$work/m17.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M17 rc=$rc"; cat "$work/m17.log" >&2; }
grep -qxF "KERNEL_DIR=$kbuild" "$work/build-env.log" || bad "M17 KERNEL_DIR wrong"
grep -qxF "SYMVERS=$out/Module.symvers" "$work/build-env.log" || bad "M17 SYMVERS wrong"
grep -qxF "PATH0=$ndk" "$work/build-env.log" || bad "M17 PATH0 is not the NDK"
grep -qxF 'HOSTCFLAGS=[] HOSTCXXFLAGS=[] USERCFLAGS=[] HOSTLDFLAGS=[] USERLDFLAGS=[] HOSTLDLIBS=[] HOSTRUSTFLAGS=[] KBUILD_OUTPUT=[] KBUILD_EXTMOD=[] KCONFIG_CONFIG=[unset] KCONFIG_AUTOCONFIG=[unset] KCONFIG_AUTOHEADER=[unset] KCONFIG_RUSTCCFG=[unset]' "$work/build-env.log" || bad "M17 caller host/user flag variables leaked into injector build"
note "M17 done"

# M18 KERNEL_BUILD unset defaults to $OUT/kernel
out=$work/mout18; mkdir -p "$out/kernel/include/generated"
printf 'symvers\n' > "$out/kernel/Module.symvers"
printf 'autoconf\n' > "$out/kernel/include/generated/autoconf.h"
rc=0
env OUT="$out" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m18.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M18 default KERNEL_BUILD rc=$rc"; cat "$work/m18.log" >&2; }
note "M18 done"

# M19 relative NDK_BIN resolves under the caller's cwd
rc=0
( cd "$work/relcwd" && env OUT="$work/mout19" KERNEL_BUILD="$kbuild" NDK_BIN=relnk \
    "$mroot/harness/linux/build-module.sh" >"$work/m19.log" 2>&1 ) || rc=$?
[ "$rc" = 0 ] || { bad "M19 relative NDK rc=$rc"; cat "$work/m19.log" >&2; }
note "M19 done"

# M20 the window/stub trees are really copied into the scratch tree
# (injector/build.sh reads both from there): seed contents survive
out=$work/mout20
rc=0; run_module "$out" >"$work/m20.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M20 rc=$rc"; cat "$work/m20.log" >&2; }
[ "$(cat "$out/module/window/w")" = x ] || bad "M20 window/w not copied into the scratch tree"
[ "$(cat "$out/module/stub/s")" = x ] || bad "M20 stub/s not copied into the scratch tree"
grep -qxF "build-module: $out/pa1q_handoff.ko (5000 bytes)" "$work/m20.log" || bad "M20 success line wrong"
note "M20 done"

# M21 a build that writes valid outputs and then fails still fails
# the run (set -e; the build call carries no ||true): nothing lands
out=$work/mout21
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_FAIL_AFTER=1 \
    "$mroot/harness/linux/build-module.sh" >"$work/m21.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "M21 fail-after-output build rc=0"
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M21 outputs landed after a failed build"
note "M21 done rc=$rc"

# M22 empty scratch outputs refuse by each output's own name (-s, not -e)
out=$work/mout22
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_EMPTY=handoff \
    "$mroot/harness/linux/build-module.sh" >"$work/m22a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M22a empty handoff rc=$rc want 1"
grep -qxF "build-module: build left no pa1q_handoff.ko" "$work/m22a.log" || { bad "M22a wrong refusal"; cat "$work/m22a.log" >&2; }
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_EMPTY=full \
    "$mroot/harness/linux/build-module.sh" >"$work/m22b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M22b empty full rc=$rc want 1"
grep -qxF "build-module: build left no pa1q_handoff.full.ko" "$work/m22b.log" || { bad "M22b wrong refusal"; cat "$work/m22b.log" >&2; }
note "M22 done"

# M23 empty copies refuse at the copied-pair guard (its own message,
# not the truncated-copy branch) and remove both outputs
out=$work/mout23
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_TRUNC=ko-empty PATH="$fcp3:$PATH" \
    "$mroot/harness/linux/build-module.sh" >"$work/m23a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M23a empty ko copy rc=$rc want 1"
grep -qxF "build-module: a copied .ko is missing or empty in $out" "$work/m23a.log" || { bad "M23a wrong refusal"; cat "$work/m23a.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M23a left a copy behind"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_TRUNC=full-empty PATH="$fcp3:$PATH" \
    "$mroot/harness/linux/build-module.sh" >"$work/m23b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M23b empty full copy rc=$rc want 1"
grep -qxF "build-module: a copied .ko is missing or empty in $out" "$work/m23b.log" || { bad "M23b wrong refusal"; cat "$work/m23b.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M23b left a copy behind"
# An appended byte (same magic, larger size) refuses in the size
# branch: the check is -ne, not -lt.
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_APPEND=handoff PATH="$fcp3:$PATH" \
    "$mroot/harness/linux/build-module.sh" >"$work/m23c.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M23c appended-byte copy rc=$rc want 1"
grep -qxF "build-module: copied $out/.pa1q_handoff.ko.tmp is 5001 bytes, expected 5000; refusing a truncated copy" "$work/m23c.log" || { bad "M23c wrong refusal"; cat "$work/m23c.log" >&2; }
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M23c left a temp behind"
note "M23 done"

# M24 a tool that exists but is not executable refuses by name (-x)
ndkx=$work/ndknx; rm -rf "$ndkx"; cp -a "$ndk" "$ndkx"; chmod 644 "$ndkx/clang"
rc=0
env OUT="$work/mout24" KERNEL_BUILD="$kbuild" NDK_BIN="$ndkx" "$mroot/harness/linux/build-module.sh" >"$work/m24.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M24 non-executable clang rc=$rc want 1"
grep -qxF "build-module: missing $ndkx/clang" "$work/m24.log" || { bad "M24 wrong refusal"; cat "$work/m24.log" >&2; }
note "M24 done"

# M25 both prepared-tree inputs bad: symvers refuses first, by name,
# and the scratch is untouched
printf '' > "$kbuild/Module.symvers"
printf '' > "$kbuild/include/generated/autoconf.h"
out=$work/mout25; mkdir -p "$out/module"; printf 'valuable\n' > "$out/module/valuable.txt"
rc=0; run_module "$out" >"$work/m25.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M25 both-bad rc=$rc want 1"
grep -q "Module.symvers (missing or empty)" "$work/m25.log" || { bad "M25 wrong refusal"; cat "$work/m25.log" >&2; }
grep -q "autoconf.h missing or empty" "$work/m25.log" && bad "M25 autoconf refused before symvers"
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M25 scratch wiped on a refused run"
printf 'symvers\n' > "$kbuild/Module.symvers"
printf 'autoconf\n' > "$kbuild/include/generated/autoconf.h"
note "M25 done"

# M26 default OUT (unset and empty) on the copied script, and empty
# KERNEL_BUILD defaulting to $OUT/kernel
dout=$mroot/harness/linux/out
mkdir -p "$dout/kernel/include/generated"
printf 'symvers\n' > "$dout/kernel/Module.symvers"
printf 'autoconf\n' > "$dout/kernel/include/generated/autoconf.h"
rc=0
env -u OUT -u KERNEL_BUILD NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m26a.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M26a unset OUT rc=$rc"; cat "$work/m26a.log" >&2; }
[ -s "$dout/pa1q_handoff.ko" ] || bad "M26a default-OUT .ko missing at the documented path"
rc=0
env OUT= KERNEL_BUILD= NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m26b.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M26b empty OUT/KERNEL_BUILD rc=$rc"; cat "$work/m26b.log" >&2; }
[ -s "$dout/pa1q_handoff.ko" ] || bad "M26b empty OUT is not the default"
if [ ! -x "$default_ndk/clang" ]; then
    rc=0
    env OUT="$work/mout26" KERNEL_BUILD="$kbuild" NDK_BIN= "$mroot/harness/linux/build-module.sh" >"$work/m26c.log" 2>&1 || rc=$?
    [ "$rc" = 1 ] || bad "M26c empty NDK_BIN rc=$rc want 1"
    grep -qxF "build-module: missing $default_ndk/clang" "$work/m26c.log" || bad "M26c empty NDK_BIN is not the default"
fi
note "M26 done"

# M27 KERNEL_BUILD equal to the scratch tree itself refuses (the
# trailing-slash containment catches equality, not just nesting)
out=$work/mout27; kb=$out/module
mkdir -p "$kb/include/generated"
printf 'symvers\n' > "$kb/Module.symvers"
printf 'autoconf\n' > "$kb/include/generated/autoconf.h"
rc=0
env OUT="$out" KERNEL_BUILD="$kb" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m27.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M27 KERNEL_BUILD==scratch rc=$rc want 1"
grep -q "refusing to delete the kernel tree" "$work/m27.log" || { bad "M27 wrong refusal"; cat "$work/m27.log" >&2; }
[ "$(cat "$kb/Module.symvers")" = symvers ] || bad "M27 kernel tree destroyed"
# The same tree spelled $OUT/. still builds (M16's -ef same-file case)
rc=0
env OUT="$kb2" KERNEL_BUILD="$kb2/." NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m27b.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M27b KERNEL_BUILD=OUT/. rc=$rc"; cat "$work/m27b.log" >&2; }
[ "$(cat "$kb2/Module.symvers")" = symvers ] || bad "M27b symvers clobbered"
note "M27 done"

# M28 KERNEL_BUILD reaching the scratch tree through a symlink refuses
out=$work/mout28; kb=$out/module/kernel
mkdir -p "$kb/include/generated"
printf 'symvers\n' > "$kb/Module.symvers"
printf 'autoconf\n' > "$kb/include/generated/autoconf.h"
ln -s "$kb" "$work/kblink"
rc=0
env OUT="$out" KERNEL_BUILD="$work/kblink" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m28.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M28 symlinked containment rc=$rc want 1"
grep -q "refusing to delete the kernel tree" "$work/m28.log" || { bad "M28 wrong refusal"; cat "$work/m28.log" >&2; }
[ "$(cat "$kb/Module.symvers")" = symvers ] || bad "M28 kernel tree destroyed"
note "M28 done"

# M29 a relative NDK_BIN hands injector/build.sh the absolutized path
rm -f "$work/m29.log"
rc=0
( cd "$work/relcwd" && env OUT="$work/mout29" KERNEL_BUILD="$kbuild" NDK_BIN=relnk \
    FAKE_BUILD_ENV_LOG="$work/m29.log" \
    "$mroot/harness/linux/build-module.sh" >"$work/m29run.log" 2>&1 ) || rc=$?
[ "$rc" = 0 ] || { bad "M29 relative NDK rc=$rc"; cat "$work/m29run.log" >&2; }
grep -qxF "PATH0=$work/relcwd/relnk" "$work/m29.log" || bad "M29 PATH0 is not the absolutized NDK"
note "M29 done"

# M30a round-4: OUT spelled through a symlink still refuses a
# KERNEL_BUILD physically inside the real module scratch tree
# (scratch_abs is physical)
out=$work/mout30real; kb=$out/module/kernel
mkdir -p "$kb/include/generated"
printf 'symvers\n' > "$kb/Module.symvers"
printf 'autoconf\n' > "$kb/include/generated/autoconf.h"
ln -s "$out" "$work/mlink30"
rc=0
env OUT="$work/mlink30" KERNEL_BUILD="$kb" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m30a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M30a symlinked-OUT containment rc=$rc want 1"
grep -qF "refusing to delete the kernel tree" "$work/m30a.log" || { bad "M30a wrong refusal"; cat "$work/m30a.log" >&2; }
[ "$(cat "$kb/Module.symvers")" = symvers ] || bad "M30a kernel tree destroyed"
note "M30a done rc=$rc"

# M30b round-4: a KERNEL_BUILD in the sibling module-evil directory
# is outside the scratch tree and builds (the containment pattern
# needs the slash after the scratch name)
out=$work/mout31; kb=$out/module-evil
mkdir -p "$kb/include/generated"
printf 'symvers\n' > "$kb/Module.symvers"
printf 'autoconf\n' > "$kb/include/generated/autoconf.h"
rc=0
env OUT="$out" KERNEL_BUILD="$kb" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m30b.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M30b sibling kernel tree rc=$rc"; cat "$work/m30b.log" >&2; }
[ -s "$out/pa1q_handoff.ko" ] || bad "M30b outputs missing"
note "M30b done"

# M30c round-4: the tree copy preserves mtimes (cp -a, not cp -r)
printf 'keep\n' > "$mroot/injector/keepmtime.txt"
touch -d @123456789 "$mroot/injector/keepmtime.txt"
out=$work/mout32
rc=0; run_module "$out" >"$work/m30c.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M30c rc=$rc"; cat "$work/m30c.log" >&2; }
[ "$(stat -c %Y "$out/module/injector/keepmtime.txt")" = 123456789 ] || bad "M30c copied mtime was not preserved"
rm -f "$mroot/injector/keepmtime.txt"
note "M30c done"

# M47 round-10: the tree copy is cp -a: a hardlinked pair in the
# injector tree stays one inode in the scratch tree (cp -rp breaks it)
printf 'keep\n' > "$mroot/injector/keephard-a.txt"
ln "$mroot/injector/keephard-a.txt" "$mroot/injector/keephard-b.txt"
out=$work/mout47
rc=0; run_module "$out" >"$work/m47.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M47 rc=$rc"; cat "$work/m47.log" >&2; }
[ "$out/module/injector/keephard-a.txt" -ef "$out/module/injector/keephard-b.txt" ] || bad "M47 hardlinked pair was split by the tree copy"
rm -f "$mroot/injector/keephard-a.txt" "$mroot/injector/keephard-b.txt"
note "M47 done"

# M48 round-11: a symlink to a regular file at the scratch path is
# unlinked (the link, not its target) and the build proceeds there.
out=$work/mout48; mkdir -p "$out"
printf 'valuable\n' > "$work/victim48"
ln -s "$work/victim48" "$out/module"
rc=0; run_module "$out" >"$work/m48.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M48 symlink-to-file rc=$rc"; cat "$work/m48.log" >&2; }
[ "$(cat "$work/victim48")" = valuable ] || bad "M48 symlink target was destroyed"
[ ! -L "$out/module" ] || bad "M48 scratch path is still a symlink"
[ -f "$out/module/.pa1q-scratch-marker" ] || bad "M48 scratch marker missing"
[ -s "$out/pa1q_handoff.ko" ] || bad "M48 .ko missing"
note "M48 done"

# M30d round-4: a directory named like a stale object does not stop
# the cleanup (the rm list is silenced and tolerated)
mkdir -p "$mroot/injector/stale.o"
out=$work/mout33
rc=0; run_module "$out" >"$work/m30d.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M30d directory stale.o rc=$rc"; cat "$work/m30d.log" >&2; }
[ -s "$out/pa1q_handoff.ko" ] || bad "M30d outputs missing"
rmdir "$mroot/injector/stale.o"
note "M30d done"

# M30e round-4: the .cmd sweep is depth 1 only; a dotfile .cmd in a
# subdirectory of the copied tree survives it
mkdir -p "$mroot/injector/subdir"
printf 'stale\n' > "$mroot/injector/subdir/.deep.cmd"
out=$work/mout34
rc=0; run_module "$out" >"$work/m30e.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M30e rc=$rc"; cat "$work/m30e.log" >&2; }
[ -e "$out/module/injector/subdir/.deep.cmd" ] || bad "M30e depth-2 .cmd was swept"
rm -rf "$mroot/injector/subdir"
note "M30e done"

# M30f round-4: the staged symvers tracks the kernel tree's: a second
# build with different symvers content refreshes the staged copy
printf 'symvers-one\n' > "$kbuild/Module.symvers"
out=$work/mout35
rc=0; run_module "$out" >"$work/m30f.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M30f first rc=$rc"; cat "$work/m30f.log" >&2; }
[ "$(cat "$out/Module.symvers")" = symvers-one ] || bad "M30f staged symvers is not the first content"
printf 'symvers-two\n' > "$kbuild/Module.symvers"
rc=0; run_module "$out" >"$work/m30f2.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M30f second rc=$rc"; cat "$work/m30f2.log" >&2; }
[ "$(cat "$out/Module.symvers")" = symvers-two ] || bad "M30f staged symvers was not refreshed"
printf 'symvers\n' > "$kbuild/Module.symvers"
note "M30f done"

# M30g round-4: the handoff .ko copies to its temp first: a cp
# failure on it leaves neither output (nor a temp) in OUT
fcp4=$work/fcp4; mkdir -p "$fcp4"
cat > "$fcp4/cp" <<'EOF'
#!/bin/sh
case "$2" in
*/.pa1q_handoff.ko.tmp) exit 1 ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$fcp4/cp"
out=$work/mout36
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" PATH="$fcp4:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m30g.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "M30g failing handoff cp rc=0"
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M30g a half pair landed in OUT"
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M30g a temp was left in OUT"
note "M30g done rc=$rc"

# M49 round-12: a cp failure on the FULL .ko temp (after the handoff
# temp copy succeeded) also leaves neither output in OUT, not a lone
# handoff temp.
fcp5=$work/fcp5; mkdir -p "$fcp5"
cat > "$fcp5/cp" <<'EOF'
#!/bin/sh
case "$2" in
*/.pa1q_handoff.full.ko.tmp) exit 1 ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$fcp5/cp"
out=$work/mout49
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" PATH="$fcp5:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m49.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "M49 failing full cp rc=0"
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M49 a lone handoff was left in OUT"
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M49 a temp was left in OUT"
note "M49 done rc=$rc"

# M50 round-12: the dotfile sweep removes a depth-1 symlink
# .cmd in the copied injector tree unlinking the link, not its target.
printf 'victim50\n' > "$work/victim50"
ln -s "$work/victim50" "$mroot/injector/.link.cmd"
out=$work/mout50
rc=0; run_module "$out" >"$work/m50.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M50 happy rc=$rc"; cat "$work/m50.log" >&2; }
[ ! -e "$out/module/injector/.link.cmd" ] || bad "M50 copied .link.cmd symlink survived the sweep"
[ "$(cat "$work/victim50")" = victim50 ] || bad "M50 symlink target was destroyed"
rm -f "$mroot/injector/.link.cmd"
note "M50 done rc=$rc"

# M51 round-12: stale outputs are invalidated before the tree copy:
# a cp -a failure leaves neither output behind.
fcp6=$work/fcp6; mkdir -p "$fcp6"
cat > "$fcp6/cp" <<'EOF'
#!/bin/sh
case "$1" in
-a) exit 1 ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$fcp6/cp"
out=$work/mout51; mkdir -p "$out"
printf 'stale handoff\n' > "$out/pa1q_handoff.ko"
printf 'stale full\n' > "$out/pa1q_handoff.full.ko"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" PATH="$fcp6:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m51.log" 2>&1 || rc=$?
[ "$rc" != 0 ] || bad "M51 failing tree cp rc=0"
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M51 stale pair survived a failed tree copy"
note "M51 done rc=$rc"

# M52 round-12: KERNEL_BUILD with a trailing /. is handed to the
# injector build verbatim as KERNEL_DIR, not canonicalized.
rm -f "$work/m52.log"
out=$work/mout52
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild/." NDK_BIN="$ndk" FAKE_BUILD_ENV_LOG="$work/m52.log" \
    "$mroot/harness/linux/build-module.sh" >"$work/m52.out" 2>"$work/m52.err" || rc=$?
[ "$rc" = 0 ] || { bad "M52 KERNEL_BUILD/. rc=$rc"; cat "$work/m52.out" "$work/m52.err" >&2; }
grep -qxF "KERNEL_DIR=$kbuild/." "$work/m52.log" || bad "M52 KERNEL_DIR is not the verbatim /. path"
note "M52 done"

# M53 round-12: invoked through a symlinked script dir, the trees
# copied come from the logical invoked root, not the physical one.
cp -a "$mroot" "$work/logroot"
rm -rf "$work/logroot/harness/linux"
ln -s "$mroot/harness/linux" "$work/logroot/harness/linux"
sed -i 's/head -c 4996/head -c 5996/' "$work/logroot/injector/build.sh"
out=$work/mout53
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" "$work/logroot/harness/linux/build-module.sh" >"$work/m53.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M53 logical-root rc=$rc"; cat "$work/m53.log" >&2; }
[ "$(wc -c < "$out/pa1q_handoff.ko")" = 6000 ] || bad "M53 copied the physical root's injector tree, not the logical one"
note "M53 done rc=$rc"

# M31 round-5: the happy run's stdout is exactly the one success
# line and stderr is empty (split streams)
out=$work/mout31r
rc=0; run_module "$out" >"$work/m31.out" 2>"$work/m31.err" || rc=$?
[ "$rc" = 0 ] || { bad "M31 happy rc=$rc"; cat "$work/m31.out" "$work/m31.err" >&2; }
printf '%s\n' "build-module: $out/pa1q_handoff.ko (5000 bytes)" > "$work/m31want"
cmp -s "$work/m31want" "$work/m31.out" || { bad "M31 stdout is not exactly the success line"; cat "$work/m31.out" >&2; }
[ ! -s "$work/m31.err" ] || bad "M31 wrote to stderr"
note "M31 done"

# M32 round-5: the empty-symvers refusal is exactly one stderr
# line and nothing on stdout (split streams)
printf '' > "$kbuild/Module.symvers"
out=$work/mout32
rc=0; run_module "$out" >"$work/m32.out" 2>"$work/m32.err" || rc=$?
printf 'symvers\n' > "$kbuild/Module.symvers"
[ "$rc" = 1 ] || bad "M32 empty symvers rc=$rc want 1"
printf '%s\n' "build-module: $kbuild has no Module.symvers (missing or empty); run build-kernel.sh first" > "$work/m32want"
cmp -s "$work/m32want" "$work/m32.err" || { bad "M32 stderr is not exactly the symvers line"; cat "$work/m32.err" >&2; }
[ ! -s "$work/m32.out" ] || bad "M32 wrote to stdout"
note "M32 done rc=$rc"

# M33 round-5: the missing-autoconf refusal is exactly one stderr
# line and nothing on stdout (split streams)
printf '' > "$kbuild/include/generated/autoconf.h"
out=$work/mout33
rc=0; run_module "$out" >"$work/m33.out" 2>"$work/m33.err" || rc=$?
printf 'autoconf\n' > "$kbuild/include/generated/autoconf.h"
[ "$rc" = 1 ] || bad "M33 empty autoconf rc=$rc want 1"
printf '%s\n' "build-module: $kbuild is not prepared (autoconf.h missing or empty); run build-kernel.sh first" > "$work/m33want"
cmp -s "$work/m33want" "$work/m33.err" || { bad "M33 stderr is not exactly the autoconf line"; cat "$work/m33.err" >&2; }
[ ! -s "$work/m33.out" ] || bad "M33 wrote to stdout"
note "M33 done rc=$rc"

# M34 round-5: a missing NDK tool refuses by its exact line on
# the split stderr, nothing on stdout
ndk34=$work/ndk34; cp -a "$ndk" "$ndk34"; rm -f "$ndk34/llvm-nm"
rc=0
env OUT="$work/mout34" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk34" "$mroot/harness/linux/build-module.sh" >"$work/m34.out" 2>"$work/m34.err" || rc=$?
[ "$rc" = 1 ] || bad "M34 missing-tool rc=$rc want 1"
printf '%s\n' "build-module: missing $ndk34/llvm-nm" > "$work/m34want"
cmp -s "$work/m34want" "$work/m34.err" || { bad "M34 stderr is not exactly the missing line"; cat "$work/m34.err" >&2; }
[ ! -s "$work/m34.out" ] || bad "M34 wrote to stdout"
note "M34 done rc=$rc"

# M35 round-5: the containment refusal is exactly one stderr line
out=$work/mout35r; kb=$out/module/kernel
mkdir -p "$kb/include/generated"
printf 'symvers\n' > "$kb/Module.symvers"
printf 'autoconf\n' > "$kb/include/generated/autoconf.h"
rc=0
env OUT="$out" KERNEL_BUILD="$kb" NDK_BIN="$ndk" "$mroot/harness/linux/build-module.sh" >"$work/m35.out" 2>"$work/m35.err" || rc=$?
[ "$rc" = 1 ] || bad "M35 containment rc=$rc want 1"
printf '%s\n' "build-module: KERNEL_BUILD $kb is the scratch tree $out/module; refusing to delete the kernel tree" > "$work/m35want"
cmp -s "$work/m35want" "$work/m35.err" || { bad "M35 stderr is not exactly the containment line"; cat "$work/m35.err" >&2; }
[ ! -s "$work/m35.out" ] || bad "M35 wrote to stdout"
[ "$(cat "$kb/Module.symvers")" = symvers ] || bad "M35 kernel tree destroyed"
note "M35 done rc=$rc"

# M36 round-5: the unmarked-scratch refusal is exactly one stderr
# line and the tree is intact
out=$work/mout36r; mkdir -p "$out/module"
printf 'valuable\n' > "$out/module/valuable.txt"
rc=0; run_module "$out" >"$work/m36.out" 2>"$work/m36.err" || rc=$?
[ "$rc" = 1 ] || bad "M36 unmarked scratch rc=$rc want 1"
printf '%s\n' "build-module: scratch $out/module was not created by this script (no marker) and is not empty; refusing to delete it" > "$work/m36want"
cmp -s "$work/m36want" "$work/m36.err" || { bad "M36 stderr is not exactly the scratch line"; cat "$work/m36.err" >&2; }
[ ! -s "$work/m36.out" ] || bad "M36 wrote to stdout"
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M36 valuable.txt destroyed"
note "M36 done rc=$rc"

# M37 round-5: a symlinked scratch path is removed as a link only:
# the victim directory behind it survives untouched and the build
# proceeds into a fresh real scratch tree
out=$work/mout37r; mkdir -p "$out" "$work/victim37"
printf 'valuable\n' > "$work/victim37/valuable.txt"
ln -s "$work/victim37" "$out/module"
rc=0; run_module "$out" >"$work/m37.out" 2>"$work/m37.err" || rc=$?
[ "$rc" = 0 ] || { bad "M37 symlinked scratch rc=$rc"; cat "$work/m37.out" "$work/m37.err" >&2; }
[ "$(cat "$work/victim37/valuable.txt")" = valuable ] || bad "M37 victim behind the symlink was wiped"
[ ! -L "$out/module" ] && [ -f "$out/module/.pa1q-scratch-marker" ] || bad "M37 scratch is not a fresh real tree"
[ "$(cat "$out/module/.pa1q-scratch-marker")" = "pa1q build-module scratch tree" ] || bad "M37 marker text is not exact"
[ -s "$out/pa1q_handoff.ko" ] || bad "M37 outputs missing"
note "M37 done"

# M38 round-5: a spaced KERNEL_BUILD builds and is handed to the
# injector build as KERNEL_DIR verbatim
cp -a "$kbuild" "$work/kbuild space"
rm -f "$work/m38.log"
out=$work/mout38
rc=0
env OUT="$out" KERNEL_BUILD="$work/kbuild space" NDK_BIN="$ndk" FAKE_BUILD_ENV_LOG="$work/m38.log" \
    "$mroot/harness/linux/build-module.sh" >"$work/m38.out" 2>"$work/m38.err" || rc=$?
[ "$rc" = 0 ] || { bad "M38 spaced KERNEL_BUILD rc=$rc"; cat "$work/m38.out" "$work/m38.err" >&2; }
grep -qxF "KERNEL_DIR=$work/kbuild space" "$work/m38.log" || bad "M38 KERNEL_DIR is not the spaced path"
[ -s "$out/pa1q_handoff.ko" ] || bad "M38 outputs missing"
note "M38 done"

# M39 round-5: both outputs empty refuses by the handoff name
# first (line order), exactly, on the split stderr
out=$work/mout39
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_EMPTY=both \
    "$mroot/harness/linux/build-module.sh" >"$work/m39.out" 2>"$work/m39.err" || rc=$?
[ "$rc" = 1 ] || bad "M39 both-empty rc=$rc want 1"
printf '%s\n' "build-module: build left no pa1q_handoff.ko" > "$work/m39want"
cmp -s "$work/m39want" "$work/m39.err" || { bad "M39 stderr is not exactly the handoff line"; cat "$work/m39.err" >&2; }
[ ! -s "$work/m39.out" ] || bad "M39 wrote to stdout"
note "M39 done rc=$rc"

# M40 round-5: the reported size counts bytes (wc -c), not
# characters: 2500 copies of a 2-byte character report 5000
out=$work/mout40
_save_lc=${LC_ALL:-}
export LC_ALL=C.UTF-8
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_MULTIBYTE=1 \
    "$mroot/harness/linux/build-module.sh" >"$work/m40.out" 2>"$work/m40.err" || rc=$?
if [ -n "$_save_lc" ]; then export LC_ALL="$_save_lc"; else unset LC_ALL; fi
[ "$rc" = 0 ] || { bad "M40 multibyte rc=$rc"; cat "$work/m40.out" "$work/m40.err" >&2; }
printf '%s\n' "build-module: $out/pa1q_handoff.ko (5000 bytes)" > "$work/m40want"
cmp -s "$work/m40want" "$work/m40.out" || { bad "M40 stdout does not count bytes"; cat "$work/m40.out" >&2; }
note "M40 done"

# M41 round-5: a spaced OUT builds and reports the spaced paths
out="$work/mout with space"
rc=0; run_module "$out" >"$work/m41.out" 2>"$work/m41.err" || rc=$?
[ "$rc" = 0 ] || { bad "M41 spaced OUT rc=$rc"; cat "$work/m41.out" "$work/m41.err" >&2; }
printf '%s\n' "build-module: $out/pa1q_handoff.ko (5000 bytes)" > "$work/m41want"
cmp -s "$work/m41want" "$work/m41.out" || { bad "M41 stdout is not the spaced success line"; cat "$work/m41.out" >&2; }
[ -s "$out/pa1q_handoff.ko" ] || bad "M41 outputs missing"
note "M41 done"

# M42 round-5: an appended byte on the full copy refuses in the
# full-size branch by its exact line (is 9001, expected 9000)
out=$work/mout42
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_APPEND=full PATH="$fcp3:$PATH" \
    "$mroot/harness/linux/build-module.sh" >"$work/m42.out" 2>"$work/m42.err" || rc=$?
[ "$rc" = 1 ] || bad "M42 appended-full rc=$rc want 1"
printf '%s\n' "build-module: copied $out/.pa1q_handoff.full.ko.tmp is 9001 bytes, expected 9000; refusing a truncated copy" > "$work/m42want"
cmp -s "$work/m42want" "$work/m42.err" || { bad "M42 stderr is not exactly the full-size line"; cat "$work/m42.err" >&2; }
[ ! -s "$work/m42.out" ] || bad "M42 wrote to stdout"
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M42 left a copy behind"
note "M42 done rc=$rc"

# M43 round-6: with llvm-ar AND llvm-nm both missing, the refusal
# names llvm-ar first (the tool order in the guard loop), exactly,
# and the scratch tree is untouched
ndk43=$work/ndk43; cp -a "$ndk" "$ndk43"; rm -f "$ndk43/llvm-ar" "$ndk43/llvm-nm"
out=$work/mout43; mkdir -p "$out/module"
printf 'valuable\n' > "$out/module/valuable.txt"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk43" "$mroot/harness/linux/build-module.sh" >"$work/m43.out" 2>"$work/m43.err" || rc=$?
[ "$rc" = 1 ] || bad "M43 ar+nm missing rc=$rc want 1"
printf '%s\n' "build-module: missing $ndk43/llvm-ar" > "$work/m43want"
cmp -s "$work/m43want" "$work/m43.err" || { bad "M43 stderr is not exactly the llvm-ar line"; cat "$work/m43.err" >&2; }
[ ! -s "$work/m43.out" ] || bad "M43 wrote to stdout"
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M43 scratch wiped on a refused run"
note "M43 done rc=$rc"

# M44 round-6: the full .ko size counts bytes (wc -c), not
# characters: 2500 copies of a 2-byte character report and gate as
# 5000 copied bytes under LC_ALL=C.UTF-8
out=$work/mout44
_save_lc=${LC_ALL:-}
export LC_ALL=C.UTF-8
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_MULTIBYTE=full \
    "$mroot/harness/linux/build-module.sh" >"$work/m44.out" 2>"$work/m44.err" || rc=$?
if [ -n "$_save_lc" ]; then export LC_ALL="$_save_lc"; else unset LC_ALL; fi
[ "$rc" = 0 ] || { bad "M44 multibyte full rc=$rc"; cat "$work/m44.out" "$work/m44.err" >&2; }
[ -s "$out/pa1q_handoff.ko" ] && [ -s "$out/pa1q_handoff.full.ko" ] || bad "M44 outputs missing"
note "M44 done"

# M45 round-6: the default OUT follows the logical (symlinked)
# script directory, so stdout names the link path, not the physical
# one (here is pwd, not pwd -P; root still resolves through ../..)
ln -s linux "$mroot/harness/linklinux"
rc=0
env -u OUT KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" \
    "$mroot/harness/linklinux/build-module.sh" >"$work/m45.out" 2>"$work/m45.err" || rc=$?
[ "$rc" = 0 ] || { bad "M45 symlinked script dir rc=$rc"; cat "$work/m45.out" "$work/m45.err" >&2; }
printf '%s\n' "build-module: $mroot/harness/linklinux/out/pa1q_handoff.ko (5000 bytes)" > "$work/m45want"
cmp -s "$work/m45want" "$work/m45.out" || { bad "M45 stdout is not the symlinked default OUT line"; cat "$work/m45.out" >&2; }
[ ! -s "$work/m45.err" ] || bad "M45 wrote to stderr"
note "M45 done"

# M46 round-6: a DIRECTORY named .* .cmd in the injector tree does
# not kill the sweep (find only removes files/links; rm -f on a
# directory exits 1 and set -e would abort the build)
mkdir -p "$mroot/injector/.dir.cmd"
out=$work/mout46
rc=0; run_module "$out" >"$work/m46.out" 2>"$work/m46.err" || rc=$?
[ "$rc" = 0 ] || { bad "M46 dotcmd-directory rc=$rc"; cat "$work/m46.out" "$work/m46.err" >&2; }
[ -s "$out/pa1q_handoff.ko" ] && [ -s "$out/pa1q_handoff.full.ko" ] || bad "M46 outputs missing"
note "M46 done"

# M54 audit G3: a truncated staged Module.symvers copy leaves the
# staged file absent (not partial-fresh) and no temp behind.
fcp7=$work/fcp7; mkdir -p "$fcp7"
cat > "$fcp7/cp" <<'EOF'
#!/bin/sh
case "$2" in
*/.Module.symvers.tmp)
    if [ -n "${FAKE_SYMVERS_CPFAIL:-}" ]; then exit 1; fi
    head -c 3 "$1" > "$2"; exit 0 ;;
esac
exec /bin/cp "$@"
EOF
chmod +x "$fcp7/cp"
printf 'symvers\n' > "$kbuild/Module.symvers"
out=$work/mout54; mkdir -p "$out"
printf 'previous staged symvers\n' > "$out/Module.symvers"
printf 'stale\n' > "$out/pa1q_handoff.ko"; printf 'stale\n' > "$out/pa1q_handoff.full.ko"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" PATH="$fcp7:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m54.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M54 symvers-trunc rc=$rc want 1"
grep -qxF "build-module: staged $out/.Module.symvers.tmp is 3 bytes, expected 8; refusing a truncated copy" "$work/m54.log" || { bad "M54 wrong refusal"; cat "$work/m54.log" >&2; }
[ ! -e "$out/Module.symvers" ] || bad "M54 partial-fresh staged symvers left behind"
[ ! -e "$out/.Module.symvers.tmp" ] || bad "M54 symvers temp left behind"
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M54 stale pair survived"
note "M54 done rc=$rc"

# M55 audit G3: a cp failure staging Module.symvers also leaves the
# staged file absent and no temp behind.
printf 'previous staged symvers\n' > "$out/Module.symvers"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_SYMVERS_CPFAIL=1 PATH="$fcp7:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m55.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M55 symvers-cpfail rc=$rc want 1"
grep -qxF "build-module: cannot copy $kbuild/Module.symvers to $out/.Module.symvers.tmp" "$work/m55.log" || { bad "M55 wrong refusal"; cat "$work/m55.log" >&2; }
[ ! -e "$out/Module.symvers" ] || bad "M55 staged symvers left behind after cp failure"
[ ! -e "$out/.Module.symvers.tmp" ] || bad "M55 symvers temp left behind after cp failure"
note "M55 done rc=$rc"

# M56 audit G6: a magic-only 4-byte ELF .ko is not a module and is
# refused before any copy (finals and temps absent).
out=$work/mout56
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_TINYELF=1 "$mroot/harness/linux/build-module.sh" >"$work/m56.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M56 tiny-ELF rc=$rc want 1"
grep -qxF "build-module: $out/module/injector/pa1q_handoff.ko is not an ELF binary" "$work/m56.log" || { bad "M56 wrong refusal"; cat "$work/m56.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M56 tiny ELF pair landed in OUT"
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M56 temp landed in OUT"
note "M56 done rc=$rc"

# M57 audit G6: a non-ELF .ko is refused by its own name, for each
# pair member, before any copy.
out=$work/mout57
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_NONELF=handoff "$mroot/harness/linux/build-module.sh" >"$work/m57a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M57a non-ELF handoff rc=$rc want 1"
grep -qxF "build-module: $out/module/injector/pa1q_handoff.ko is not an ELF binary" "$work/m57a.log" || { bad "M57a wrong refusal"; cat "$work/m57a.log" >&2; }
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_NONELF=full "$mroot/harness/linux/build-module.sh" >"$work/m57b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M57b non-ELF full rc=$rc want 1"
grep -qxF "build-module: $out/module/injector/pa1q_handoff.full.ko is not an ELF binary" "$work/m57b.log" || { bad "M57b wrong refusal"; cat "$work/m57b.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M57 non-ELF pair landed in OUT"
[ ! -e "$out/.pa1q_handoff.ko.tmp" ] && [ ! -e "$out/.pa1q_handoff.full.ko.tmp" ] || bad "M57 temp landed in OUT"
note "M57 done"

# M58 audit G4 (module guard loop): a missing find refuses by name
# before the scratch wipe, keeping the unmarked scratch intact.
fbin58=$work/fbin58; mkdir -p "$fbin58"
for t in dirname basename mkdir cp wc dd od tr rm mv; do
    ln -s "$(command -v "$t")" "$fbin58/$t"
done
out=$work/mout58; mkdir -p "$out/module"; printf 'valuable\n' > "$out/module/valuable.txt"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" PATH="$fbin58" "$mroot/harness/linux/build-module.sh" >"$work/m58.out" 2>"$work/m58.err" || rc=$?
[ "$rc" = 1 ] || bad "M58 missing find rc=$rc want 1"
printf '%s\n' "build-module: missing find" > "$work/m58want"
cmp -s "$work/m58want" "$work/m58.err" || { bad "M58 wrong refusal"; cat "$work/m58.err" >&2; }
[ ! -s "$work/m58.out" ] || bad "M58 wrote to stdout"
[ "$(cat "$out/module/valuable.txt")" = valuable ] || bad "M58 scratch wiped on a refused run"
note "M58 done rc=$rc"

# K61/K62/M59 round-4 signal matrix: a pid-only SIGINT during the
# build must stop it (rc 130/143) before publish. Without the traps
# dash deferred INT until the fake make/injector exited 0, then
# resumed and published with rc 0 (proven in scratch).
sig_pin() { # NAME SIGNAL WANT_RC KIND
    _name=$1; _sig=$2; _want=$3; _kind=$4
    _out=$work/sig$_name
    rm -f "$work/sig$_name.marker"
    # --default-signal=INT: a sh background launch inherits SIGINT
    # ignored, which no shell script can trap (POSIX); reset it so the
    # pin launches the way a terminal/supervisor launch does.
    if [ "$_kind" = kernel ]; then
        env --default-signal=INT PA1Q_KERNEL_SRC="$src" OUT="$_out" NDK_BIN="$ndk" JOBS=2 \
            FAKE_MAKE_SLEEP=2 FAKE_SIG_MARKER="$work/sig$_name.marker" \
            "$root/harness/linux/build-kernel.sh" >"$work/$_name.log" 2>&1 &
    else
        env --default-signal=INT OUT="$_out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" \
            FAKE_BUILD_SLEEP=2 FAKE_SIG_MARKER="$work/sig$_name.marker" \
            "$mroot/harness/linux/build-module.sh" >"$work/$_name.log" 2>&1 &
    fi
    _pid=$!
    _i=0
    while [ ! -e "$work/sig$_name.marker" ] && [ "$_i" -lt 100 ]; do sleep 0.1; _i=$((_i + 1)); done
    [ -e "$work/sig$_name.marker" ] || bad "$_name marker never appeared"
    kill -s "$_sig" "$_pid" 2>/dev/null || true
    rc=0; wait "$_pid" || rc=$?
    [ "$rc" = "$_want" ] || { bad "$_name pid-only $_sig rc=$rc want $_want"; cat "$work/$_name.log" >&2; }
    if [ "$_kind" = kernel ]; then
        [ ! -e "$_out/Image" ] || bad "$_name Image published after $_sig"
    else
        [ ! -e "$_out/pa1q_handoff.ko" ] && [ ! -e "$_out/pa1q_handoff.full.ko" ] ||
            bad "$_name .ko pair published after $_sig"
    fi
    note "$_name done rc=$rc"
}
sig_pin K61 INT 130 kernel
sig_pin K62 TERM 143 kernel
sig_pin M59 INT 130 module

# K63 round-6: arguments refuse rc2 by name before anything builds --
# --help and a positional SRC used to be ignored while the env tree
# built instead. Exact stderr, and no Image in a fresh OUT.
for _arg in --help /nonexistent-src; do
    out=$work/k63out
    rm -rf "$out"
    rc=0
    env PA1Q_KERNEL_SRC="$src" OUT="$out" NDK_BIN="$ndk" JOBS=2 \
        "$root/harness/linux/build-kernel.sh" "$_arg" >"$work/k63.out" 2>"$work/k63.err" || rc=$?
    [ "$rc" = 2 ] || { bad "K63 arg [$_arg] rc=$rc want 2"; cat "$work/k63.err" >&2; }
    printf '%s\n' "build-kernel: usage: build-kernel.sh (no arguments; set PA1Q_KERNEL_SRC/PA1Q_FRAGMENT/OUT/JOBS/NDK_BIN in the environment)" > "$work/k63want"
    cmp -s "$work/k63want" "$work/k63.err" || { bad "K63 arg [$_arg] stderr is not exactly the usage line"; cat "$work/k63.err" >&2; }
    [ ! -s "$work/k63.out" ] || bad "K63 arg [$_arg] wrote to stdout"
    [ ! -e "$out/Image" ] || bad "K63 arg [$_arg] published an Image"
done
note "K63 done"

# K64 round-6: a spaced source path with a trailing slash builds
cp -a "$src" "$work/src space"
out=$work/out64
rc=0
env PA1Q_KERNEL_SRC="$work/src space/" OUT="$out" NDK_BIN="$ndk" JOBS=2 \
    "$root/harness/linux/build-kernel.sh" >"$work/k64.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K64 spaced/trailing-slash SRC rc=$rc"; cat "$work/k64.log" >&2; }
[ -s "$out/Image" ] || bad "K64 Image missing"
note "K64 done"

# M60 round-6: arguments refuse rc2 by name before anything builds --
# --help and a positional KERNEL_BUILD used to be ignored while the
# env/default tree built instead.
for _arg in --help /nonexistent-kbuild; do
    out=$work/mout60
    rm -rf "$out"
    rc=0
    env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" \
        "$mroot/harness/linux/build-module.sh" "$_arg" >"$work/m60.out" 2>"$work/m60.err" || rc=$?
    [ "$rc" = 2 ] || { bad "M60 arg [$_arg] rc=$rc want 2"; cat "$work/m60.err" >&2; }
    printf '%s\n' "build-module: usage: build-module.sh (no arguments; set KERNEL_BUILD/OUT/NDK_BIN in the environment)" > "$work/m60want"
    cmp -s "$work/m60want" "$work/m60.err" || { bad "M60 arg [$_arg] stderr is not exactly the usage line"; cat "$work/m60.err" >&2; }
    [ ! -s "$work/m60.out" ] || bad "M60 arg [$_arg] wrote to stdout"
    [ ! -e "$out/pa1q_handoff.ko" ] || bad "M60 arg [$_arg] published a .ko"
done
note "M60 done"

# M61 round-6: a relative OUT and KERNEL_BUILD resolve under the
# caller's cwd and are handed to the injector build absolutized:
# KERNEL_DIR/SYMVERS resolve under that build's cwd, not the caller's.
mkdir -p "$work/relcwd61"
cp -a "$kbuild" "$work/relcwd61/relkbuild61"
rm -f "$work/m61.log"
rc=0
( cd "$work/relcwd61" && env OUT=relout61 KERNEL_BUILD=relkbuild61 NDK_BIN="$ndk" \
    FAKE_BUILD_ENV_LOG="$work/m61.log" \
    "$mroot/harness/linux/build-module.sh" >"$work/m61.out" 2>"$work/m61.err" ) || rc=$?
[ "$rc" = 0 ] || { bad "M61 relative OUT/KERNEL_BUILD rc=$rc"; cat "$work/m61.out" "$work/m61.err" >&2; }
grep -qxF "KERNEL_DIR=$work/relcwd61/relkbuild61" "$work/m61.log" ||
    { bad "M61 KERNEL_DIR is not the absolutized relative path"; cat "$work/m61.log" >&2; }
grep -qxF "SYMVERS=$work/relcwd61/relout61/Module.symvers" "$work/m61.log" ||
    { bad "M61 SYMVERS is not under the absolutized OUT"; cat "$work/m61.log" >&2; }
[ -s "$work/relcwd61/relout61/pa1q_handoff.ko" ] || bad "M61 outputs missing under the relative OUT"
printf '%s\n' "build-module: $work/relcwd61/relout61/pa1q_handoff.ko (5000 bytes)" > "$work/m61want"
cmp -s "$work/m61want" "$work/m61.out" || { bad "M61 stdout is not the absolutized success line"; cat "$work/m61.out" >&2; }
note "M61 done"

# K65 linux-1: PA1Q_FRAGMENT merges over the copied .config inside the
# build tree (merge_config.sh -m), and the requested lines survive
# olddefconfig verbatim in the final .config.
frag=$work/pa1q-frag.config
printf 'CONFIG_DRM_MSM=y\nCONFIG_ATH12K=y\n' > "$frag"
out=$work/out65
rm -f "$work/merge65.log"
rc=0
run_kernel "$out" env PA1Q_FRAGMENT="$frag" FAKE_MERGE_LOG="$work/merge65.log" >"$work/k65.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "K65 fragment happy rc=$rc"; cat "$work/k65.log" >&2; }
[ -s "$out/Image" ] || bad "K65 Image missing"
grep -qxF "CONFIG_DRM_MSM=y" "$out/kernel/.config" || bad "K65 CONFIG_DRM_MSM=y not in final .config"
grep -qxF "CONFIG_ATH12K=y" "$out/kernel/.config" || bad "K65 CONFIG_ATH12K=y not in final .config"
grep -qF "$out/kernel -m $out/kernel/.config $frag" "$work/merge65.log" || { bad "K65 merge_config.sh did not run in the build tree with -m/base/fragment"; cat "$work/merge65.log" >&2; }
note "K65 done rc=$rc"

# K66 linux-1: a fragment symbol olddefconfig drops/clamps refuses rc1
# naming the line, before any Image publishes.
printf 'CONFIG_KEEPME=y\nCONFIG_DROPTEST=y\n' > "$frag"
out=$work/out66
rc=0
run_kernel "$out" env PA1Q_FRAGMENT="$frag" FAKE_MERGE_DROP=DROPTEST >"$work/k66.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || { bad "K66 dropped-symbol rc=$rc want 1"; cat "$work/k66.log" >&2; }
grep -qF "symbols did not survive olddefconfig" "$work/k66.log" || { bad "K66 wrong refusal"; cat "$work/k66.log" >&2; }
grep -qF "CONFIG_DROPTEST=y" "$work/k66.log" || { bad "K66 refusal does not name the dropped line"; cat "$work/k66.log" >&2; }
grep -qF "CONFIG_KEEPME=y" "$work/k66.log" && bad "K66 refusal names a surviving line"
[ ! -e "$out/Image" ] || bad "K66 published an Image despite the drop"
note "K66 done rc=$rc"

# K67 linux-1: an unreadable fragment refuses rc1 by name BEFORE the
# worktree/Image invalidate, so the previous Image survives a typo.
out=$work/out67; mkdir -p "$out"; printf 'old image\n' > "$out/Image"
rc=0
run_kernel "$out" env PA1Q_FRAGMENT="$work/no-such.config" >"$work/k67.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || { bad "K67 missing-fragment rc=$rc want 1"; cat "$work/k67.log" >&2; }
grep -qF "PA1Q_FRAGMENT=$work/no-such.config is not a readable file" "$work/k67.log" || { bad "K67 wrong refusal"; cat "$work/k67.log" >&2; }
[ "$(cat "$out/Image")" = "old image" ] || bad "K67 previous Image deleted on refusal"
note "K67 done rc=$rc"

# K68 linux-1: a relative PA1Q_FRAGMENT resolves under the caller's cwd,
# not the build tree merge_config.sh runs in.
mkdir -p "$work/relcwd68"
printf 'CONFIG_RELMERGE=y\n' > "$work/relcwd68/relfrag.config"
out=$work/out68
rc=0
( cd "$work/relcwd68" && env PA1Q_KERNEL_SRC="$src" OUT="$out" NDK_BIN="$ndk" JOBS=2 \
    PA1Q_FRAGMENT=relfrag.config \
    "$root/harness/linux/build-kernel.sh" >"$work/k68.log" 2>&1 ) || rc=$?
[ "$rc" = 0 ] || { bad "K68 relative-fragment rc=$rc"; cat "$work/k68.log" >&2; }
grep -qxF "CONFIG_RELMERGE=y" "$out/kernel/.config" || bad "K68 relative fragment did not merge"
note "K68 done rc=$rc"

# K69 linux-1: a tree without merge_config.sh refuses rc1 by name
# instead of silently skipping the fragment.
cp -a "$src" "$work/src-nomerge"
git -C "$work/src-nomerge" rm -q scripts/kconfig/merge_config.sh
git -C "$work/src-nomerge" -c user.email=t@t -c user.name=t commit -qm nomerge
printf 'CONFIG_X=y\n' > "$frag"
out=$work/out69
rc=0
env PA1Q_KERNEL_SRC="$work/src-nomerge" OUT="$out" NDK_BIN="$ndk" JOBS=2 \
    PA1Q_FRAGMENT="$frag" "$root/harness/linux/build-kernel.sh" >"$work/k69.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || { bad "K69 no-merge-script rc=$rc want 1"; cat "$work/k69.log" >&2; }
grep -qF "merge_config.sh is missing; cannot merge PA1Q_FRAGMENT" "$work/k69.log" || { bad "K69 wrong refusal"; cat "$work/k69.log" >&2; }
[ ! -e "$out/Image" ] || bad "K69 published an Image without merging"
note "K69 done rc=$rc"

# K70 linux-1: the shipped pa1q fragment is all built-in (=y) CONFIG
# lines -- a first Image needs no module loader, and a stray =m/not-set
# line would silently change that contract.
realfrag=$root/harness/linux/pa1q.config
[ -s "$realfrag" ] || bad "K70 shipped pa1q.config missing or empty"
n70=0
while IFS= read -r line || [ -n "$line" ]; do
    case $line in
    ''|'#'*) continue ;;
    CONFIG_*'=y') n70=$((n70 + 1)) ;;
    *) bad "K70 pa1q.config line is not a =y CONFIG line: $line" ;;
    esac
done < "$realfrag"
[ "$n70" -ge 20 ] || bad "K70 pa1q.config has only $n70 =y lines, want >= 20"
note "K70 done lines=$n70"

rm -rf "$work"
if [ "$fail" = 0 ]; then echo "verify: ALL PASS"; else echo "verify: FAILURES" >&2; exit 1; fi
