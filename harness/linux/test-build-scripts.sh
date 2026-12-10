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
printf '#!/bin/sh\nexit 0\n' > "$src/scripts/config"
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
dir=
for a in "$@"; do case $prev in -C) dir=$a;; esac; prev=$a; done
case " $* " in *" Image "*) ;;
*) exit 0;; esac
mkdir -p "$dir/arch/arm64/boot"
dd if=/dev/zero of="$dir/arch/arm64/boot/Image" bs=1024 count=1025 2>/dev/null
printf 'ARMd' | dd of="$dir/arch/arm64/boot/Image" bs=1 seek=56 conv=notrunc 2>/dev/null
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

# --- module script under a fake root ---
mroot=$work/mroot
mkdir -p "$mroot/harness/linux" "$mroot/injector" "$mroot/window" "$mroot/stub"
cp "$root/harness/linux/build-module.sh" "$mroot/harness/linux/build-module.sh"
cat > "$mroot/injector/build.sh" <<'EOF'
#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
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

rm -rf "$work"
if [ "$fail" = 0 ]; then echo "verify: ALL PASS"; else echo "verify: FAILURES" >&2; exit 1; fi
