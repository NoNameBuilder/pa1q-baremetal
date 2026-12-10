#!/bin/sh
# Fake-tree regression driver for build-kernel.sh/build-module.sh: a tiny
# git repo, a stub scripts/config, a fake make/NDK and a truncating cp,
# so no real kernel build runs. Scratch lives under tmp/ and is removed.
set -u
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
exit 0
EOF
chmod +x "$src/scripts/config"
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
dir=
for a in "$@"; do case $prev in -C) dir=$a;; esac; prev=$a; done
case " $* " in *" Image "*) ;;
*) exit 0;; esac
[ -n "${FAKE_MAKE_FAIL:-}" ] && exit 3
mkdir -p "$dir/arch/arm64/boot"
dd if=/dev/zero of="$dir/arch/arm64/boot/Image" bs=1 count="${FAKE_IMAGE_BYTES:-1049600}" 2>/dev/null
[ -n "${FAKE_IMAGE_BADMAGIC:-}" ] || printf 'ARMd' | dd of="$dir/arch/arm64/boot/Image" bs=1 seek=56 conv=notrunc 2>/dev/null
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
[ "$(cat "$out/Image")" = "old image" ] || bad "K8 previous Image deleted on refusal"
git -C "$src" update-index --no-assume-unchanged README
git -C "$src" checkout -- README
printf 'edited\n' > "$src/README"
git -C "$src" update-index --skip-worktree README
rc=0; run_kernel "$out" env >"$work/k8b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "K8b skip-worktree rc=$rc want 1"
grep -q "assume-unchanged/skip-worktree" "$work/k8b.log" || { bad "K8b wrong refusal"; cat "$work/k8b.log" >&2; }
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
grep -q "CONFIG_FAKE=y" "$out/kernel/.config" || bad "K11 .config was not copied into the build tree"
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
    "$root/harness/linux/build-kernel.sh" >"$work/k13.log" 2>&1 ) || rc=$?
[ "$rc" = 0 ] || { bad "K13 relative rc=$rc"; cat "$work/k13.log" >&2; }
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
} >> "${FAKE_BUILD_ENV_LOG:-/dev/null}"
[ -z "${FAKE_BUILD_FAIL:-}" ] || exit 1
head -c 5000 /dev/zero > "$here/pa1q_handoff.ko"
head -c 9000 /dev/zero > "$here/pa1q_handoff.full.ko"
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
    *.ko) head -c 10 "$1" > "$2"; exit 0 ;;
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
    *.full.ko) [ "${FAKE_TRUNC:-}" = full ] && { head -c 10 "$1" > "$2"; exit 0; } ;;
    *.ko) [ "${FAKE_TRUNC:-}" = handoff ] && { head -c 10 "$1" > "$2"; exit 0; } ;;
    esac
fi
exec /bin/cp "$@"
EOF
chmod +x "$fcp3/cp"
out=$work/mout9
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_TRUNC=handoff PATH="$fcp3:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m9a.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M9a handoff-trunc rc=$rc want 1"
grep -q "copied $out/pa1q_handoff.ko is 10 bytes, expected 5000" "$work/m9a.log" || { bad "M9a wrong branch"; cat "$work/m9a.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M9a left a truncated copy behind"
rc=0
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_TRUNC=full PATH="$fcp3:$PATH" "$mroot/harness/linux/build-module.sh" >"$work/m9b.log" 2>&1 || rc=$?
[ "$rc" = 1 ] || bad "M9b full-trunc rc=$rc want 1"
grep -q "copied $out/pa1q_handoff.full.ko is 10 bytes, expected 9000" "$work/m9b.log" || { bad "M9b wrong branch"; cat "$work/m9b.log" >&2; }
[ ! -e "$out/pa1q_handoff.ko" ] && [ ! -e "$out/pa1q_handoff.full.ko" ] || bad "M9b left a truncated copy behind"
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
env OUT="$out" KERNEL_BUILD="$kbuild" NDK_BIN="$ndk" FAKE_BUILD_ENV_LOG="$work/build-env.log" "$mroot/harness/linux/build-module.sh" >"$work/m17.log" 2>&1 || rc=$?
[ "$rc" = 0 ] || { bad "M17 rc=$rc"; cat "$work/m17.log" >&2; }
grep -qxF "KERNEL_DIR=$kbuild" "$work/build-env.log" || bad "M17 KERNEL_DIR wrong"
grep -qxF "SYMVERS=$out/Module.symvers" "$work/build-env.log" || bad "M17 SYMVERS wrong"
grep -qxF "PATH0=$ndk" "$work/build-env.log" || bad "M17 PATH0 is not the NDK"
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

rm -rf "$work"
if [ "$fail" = 0 ]; then echo "verify: ALL PASS"; else echo "verify: FAILURES" >&2; exit 1; fi
