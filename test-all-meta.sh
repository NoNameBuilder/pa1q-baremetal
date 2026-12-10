#!/bin/sh
# Meta-test for test-all.sh itself: run a copy of it over stub suites that
# only log their argv-relevant env, in a PATH with controlled tool presence.
# Pins order, failure aggregation, explicit-tool refusals, the kernel and
# linux partial/explicit gates, and the env pinning test-all applies to the
# qemu and linux runs (ambient opposite values must not leak through).
# Standalone: ./test-all.sh does not invoke this (it would recurse).
#
#   ./test-all-meta.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
work=$here/tmp/test-all-meta
rm -rf "$work"
mkdir -p "$work"
trap 'if [ "${KEEP_META:-}" != 1 ]; then rm -rf "$work"; fi' EXIT INT TERM
fail=0
bad() { echo "test-all-meta: FAIL: $*" >&2; fail=1; }
note() { echo "test-all-meta: $*"; }

stub_root=$work/root
make_stub() {
    d=$(dirname "$stub_root/$1")
    mkdir -p "$d"
    cat > "$stub_root/$1" <<EOF
#!/bin/sh
printf '%s CC=%s HOSTCC=%s CROSS_CC=%s CROSS_LD=%s OBJCOPY=%s LD=%s argc=%s a1=%s a2=%s BAR=%s GO=%s SMP=%s MEM=%s PATCH=%s CPUS=%s DRAM=%s PANICLOG=%s ADT=%s MOD=%s\n' \\
    "$1" "\${CC:-}" "\${HOSTCC:-}" "\${CROSS_CC:-}" "\${CROSS_LD:-}" "\${OBJCOPY:-}" "\${LD:-}" "\$#" "\${1:-}" "\${2:-}" \\
    "\${PA1Q_BAR-unset}" "\${PA1Q_GO-unset}" "\${PA1Q_SMP-unset}" "\${PA1Q_MEM-unset}" "\${PA1Q_LINUX_PATCH-unset}" \\
    "\${PA1Q_CPUS-unset}" "\${PA1Q_DRAM-unset}" "\${PA1Q_PANIC_LOG-unset}" "\${PA1Q_ADT-unset}" "\${PA1Q_MODULE-unset}" >> "\$STUB_LOG"
if [ "\${STUB_FAIL:-}" = "$1" ]; then exit 3; fi
exit 0
EOF
    chmod +x "$stub_root/$1"
}
build_root() {
    rm -rf "$stub_root"
    mkdir -p "$stub_root"
    cp "$here/test-all.sh" "$stub_root/test-all.sh"
    chmod +x "$stub_root/test-all.sh"
    for s in window/test.sh window/check-real.sh window/check-bootstrap.sh window/check-args.sh \
        adt/test.sh board/check.sh board/test-kernel-args.sh board/test-check.sh board/check-kernel.sh \
        injector/test-params.sh injector/test-fetch.sh injector/test-panic-log.sh injector/test-run.sh \
        injector/test-live-dt.sh injector/check-live-dt.sh scanout/test.sh safety/check.sh \
        kernel/test.sh payload/test.sh test.sh harness/qemu/test.sh harness/qemu/boot.sh \
        harness/linux/run.sh; do
        make_stub "$s"
    done
}
# Controlled PATH: dirname/env always; other tools linked only when named.
bin=$work/bin
link_tool() {
    # $1 name, $2 present(1/0)
    [ "$2" = 1 ] || return 0
    ln -sf /bin/true "$bin/$1"
}
make_bin() {
    rm -rf "$bin"; mkdir -p "$bin"
    ln -sf "$(command -v dirname)" "$bin/dirname"
    ln -sf "$(command -v env)" "$bin/env"
    # defaults: everything present
    for t in cc clang ld.lld llvm-objcopy dtc python3 cpio gzip xxd timeout \
        qemu-system-aarch64 aarch64-linux-gnu-gcc aarch64-linux-gnu-ld aarch64-linux-gnu-objcopy; do
        link_tool "$t" "${2:-1}"
    done
    # $1 = space list of tool names to DROP
    for t in $1; do rm -f "$bin/$t"; done
}
run_meta() {
    # $1 log suffix; env already set by caller via prefix assignments on this fn
    # (dash exports those into the function). PATH is restricted to the
    # controlled bin dir in a subshell so dropped tools stay dropped.
    log=$work/$1.log
    : > "$log"
    ( PATH="$bin" STUB_LOG="$log" "$stub_root/test-all.sh" >"$work/$1.out" 2>"$work/$1.err" )
}
grep_line() { grep -F -- "$2" "$1" >/dev/null 2>&1; }

# --- Case 1: order, aggregation, CC scoping, gated skips all off ----------
build_root
make_bin "" 
mkdir -p "$stub_root/injector"
printf 'x\n' > "$stub_root/injector/stub.bin"
rc=0; STUB_FAIL=window/test.sh run_meta c1 || rc=$?
[ "$rc" = 1 ] || bad "c1 aggregate rc=$rc want 1"
grep_line "$work/c1.err" "all: FAIL" || { bad "c1 no all: FAIL"; cat "$work/c1.err" >&2; }
# window failed but later suites still ran (aggregation, not abort)
grep_line "$work/c1.log" "kernel/test.sh" || bad "c1 stopped at first failure"
grep_line "$work/c1.log" "safety/check.sh" || bad "c1 safety never ran"
# order: window < adt < scanout < kernel < payload lines increasing
l() { grep -n -F -- "$1" "$work/c1.log" | head -n 1 | cut -d: -f1; }
lw=$(l "window/test.sh"); la=$(l "adt/test.sh"); ls=$(l "scanout/test.sh"); lk=$(l "kernel/test.sh"); lp=$(l "payload/test.sh")
if [ -n "$lw" ] && [ -n "$la" ] && [ -n "$ls" ] && [ -n "$lk" ] && [ -n "$lp" ]; then
    [ "$lw" -lt "$la" ] && [ "$la" -lt "$ls" ] && [ "$ls" -lt "$lk" ] && [ "$lk" -lt "$lp" ] || bad "c1 suite order wrong: $lw $la $ls $lk $lp"
else
    bad "c1 missing order lines: $lw $la $ls $lk $lp"
fi
# CC scoping: host suites get cc, payload gets clang, stub gets cross gcc
grep_line "$work/c1.log" "window/test.sh CC=cc" || bad "c1 window CC not host cc"
grep_line "$work/c1.log" "payload/test.sh CC=clang HOSTCC=cc" || bad "c1 payload CC/HOSTCC wrong"
grep_line "$work/c1.log" "test.sh CC=aarch64-linux-gnu-gcc" || bad "c1 stub CC not cross"
# no PA1Q_KERNEL -> real checks skipped; no PA1Q_DEVICE -> check-kernel skipped;
# no PA1Q_LIVE_DTB -> check-live-dt skipped; dtc present -> board/check ran
grep -F "check-real.sh" "$work/c1.log" >/dev/null && bad "c1 check-real ran without PA1Q_KERNEL"
grep -F "check-kernel.sh" "$work/c1.log" >/dev/null && bad "c1 check-kernel ran without PA1Q_DEVICE"
grep -F "check-live-dt.sh" "$work/c1.log" >/dev/null && bad "c1 check-live-dt ran without PA1Q_LIVE_DTB"
grep_line "$work/c1.log" "board/check.sh" || bad "c1 board/check skipped despite dtc"
grep_line "$work/c1.out" "live-dt: skipped" || bad "c1 live-dt skip line missing"
note "c1 done"

# --- Case 2: explicit_missing names the tool and fails the run ------------
build_root; make_bin ""
rc=0; HOSTCC=no-such-hostcc-xyz run_meta c2 || rc=$?
[ "$rc" = 1 ] || bad "c2 HOSTCC=nope rc=$rc want 1"
grep_line "$work/c2.err" "all: FAIL: HOSTCC=no-such-hostcc-xyz names no tool" || { bad "c2 explicit_missing silent/wrong"; cat "$work/c2.err" >&2; }
rc=0; QEMU=no-such-qemu-xyz run_meta c2b || rc=$?
[ "$rc" = 1 ] || bad "c2b QEMU=nope rc=$rc want 1"
grep_line "$work/c2b.err" "all: FAIL: QEMU=no-such-qemu-xyz names no tool" || bad "c2b explicit_missing wrong"
note "c2 done"

# --- Case 3: kernel_explicit -- PA1Q_KERNEL named, qemu absent ------------
build_root; make_bin "qemu-system-aarch64"
rc=0; PA1Q_KERNEL=$work/fake.macho run_meta c3 || rc=$?
[ "$rc" = 1 ] || bad "c3 kernel_explicit rc=$rc want 1"
grep_line "$work/c3.err" "qemu-load: FAIL: PA1Q_KERNEL=$work/fake.macho named but" || { bad "c3 wrong refusal"; cat "$work/c3.err" >&2; }
grep_line "$work/c3.err" "all: FAIL" || bad "c3 no all: FAIL"
grep -F "harness/qemu/test.sh" "$work/c3.log" >/dev/null && bad "c3 qemu suite ran without qemu"
note "c3 done"

# --- Case 4: qemu env pinning (ambient opposite values must not leak) -----
build_root; make_bin ""
mkdir -p "$stub_root/injector"; printf 'x\n' > "$stub_root/injector/stub.bin"
rc=0
PA1Q_KERNEL=$work/fake.macho PA1Q_CPUS=8 PA1Q_MEM=999 PA1Q_DRAM=0xdead PA1Q_PANIC_LOG=ambient PA1Q_ADT=ambient.adt run_meta c4 || rc=$?
[ "$rc" = 0 ] || { bad "c4 rc=$rc"; cat "$work/c4.err" >&2; }
for s in harness/qemu/test.sh harness/qemu/boot.sh; do
    grep_line "$work/c4.log" "$s CC=cc HOSTCC= CROSS_CC=aarch64-linux-gnu-gcc CROSS_LD=aarch64-linux-gnu-ld" || bad "c4 $s CC scoping wrong"
    grep -F -- "$s" "$work/c4.log" | grep -q "CPUS=1" || bad "c4 $s CPUS not pinned to 1"
    grep -F -- "$s" "$work/c4.log" | grep -q "MEM=1024" || bad "c4 $s MEM not pinned to 1024"
    grep -F -- "$s" "$work/c4.log" | grep -q "DRAM=0x20000000" || bad "c4 $s DRAM not pinned"
    grep -F -- "$s" "$work/c4.log" | grep -q "PANICLOG=unset" || bad "c4 $s PANIC_LOG leaked"
    grep -F -- "$s" "$work/c4.log" | grep -q "ADT=unset" || bad "c4 $s PA1Q_ADT leaked into qemu suite"
done
grep_line "$work/c4.log" "window/check-real.sh CC=cc" || bad "c4 check-real CC wrong"
grep -F -- "window/check-real.sh" "$work/c4.log" | grep -q "argc=2" || bad "c4 check-real argv wrong"
grep_line "$work/c4.log" "a1=$work/fake.macho" || bad "c4 check-real a1 wrong"
note "c4 done"

# --- Case 5: linux gate passes, phone image -- PATCH pinned to 1 ------------
build_root; make_bin ""
printf 'img\n' > "$work/phone.img"
printf 'ko\n' > "$work/mod.ko"
rc=0
PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img PA1Q_MODULE=$work/mod.ko \
    PA1Q_LINUX_PATCH=0 PA1Q_BAR=9 PA1Q_GO=9 PA1Q_SMP=1 PA1Q_MEM=999 run_meta c5 || rc=$?
[ "$rc" = 0 ] || { bad "c5 rc=$rc"; cat "$work/c5.err" >&2; }
n=$(grep -c "harness/linux/run.sh" "$work/c5.log")
[ "$n" = 8 ] || bad "c5 linux runs=$n want 8 (plain+bar1-6+go)"
grep -F -- "harness/linux/run.sh" "$work/c5.log" | grep -q "BAR=0 GO=0 SMP=8 MEM=2048 PATCH=1" || bad "c5 first tuple wrong (ambient leaked?)"
grep -F -- "harness/linux/run.sh" "$work/c5.log" | grep -q "BAR=5 GO=0" || bad "c5 BAR=5 run missing"
grep -F -- "harness/linux/run.sh" "$work/c5.log" | grep -q "BAR=0 GO=1" || bad "c5 GO run missing"
grep -F -- "harness/linux/run.sh" "$work/c5.log" | grep -q "MOD=$work/mod.ko" || bad "c5 module not pinned"
grep -F -- "harness/linux/run.sh" "$work/c5.log" | grep -q "ADT=$stub_root/adt/out/pa1q.adt" || bad "c5 ADT not resolved adt_path"
note "c5 done"

# --- Case 6: linux gate passes, built image -- PATCH pinned to 0, 1 run ----
build_root; make_bin ""
mkdir -p "$stub_root/harness/linux/out"
printf 'img\n' > "$stub_root/harness/linux/out/Image"
printf 'ko\n' > "$stub_root/harness/linux/out/pa1q_handoff.ko"
rc=0
PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_PATCH=1 PA1Q_BAR=9 run_meta c6 || rc=$?
[ "$rc" = 0 ] || { bad "c6 rc=$rc"; cat "$work/c6.err" >&2; }
n=$(grep -c "harness/linux/run.sh" "$work/c6.log")
[ "$n" = 1 ] || bad "c6 linux runs=$n want 1 (no phone-image extras)"
grep -F -- "harness/linux/run.sh" "$work/c6.log" | grep -q "BAR=0 GO=0 SMP=8 MEM=2048 PATCH=0" || bad "c6 tuple wrong (ambient PATCH=1 leaked?)"
grep -F -- "harness/linux/run.sh" "$work/c6.log" | grep -q "MOD=$stub_root/harness/linux/out/pa1q_handoff.ko" || bad "c6 built module not picked"
note "c6 done"

# --- Case 7: explicit linux image naming no file fails by name ------------
build_root; make_bin ""
rc=0
PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/no-such.img run_meta c7 || rc=$?
[ "$rc" = 1 ] || bad "c7 rc=$rc want 1"
grep_line "$work/c7.err" "linux-boot: FAIL: PA1Q_LINUX_IMAGE=$work/no-such.img is not a file" || { bad "c7 wrong refusal"; cat "$work/c7.err" >&2; }
printf 'img\n' > "$work/phone.img"
rc=0
PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img PA1Q_MODULE=$work/no-such.ko run_meta c7b || rc=$?
[ "$rc" = 1 ] || bad "c7b rc=$rc want 1"
grep_line "$work/c7b.err" "linux-boot: FAIL: PA1Q_MODULE=$work/no-such.ko is not a file" || { bad "c7b wrong refusal"; cat "$work/c7b.err" >&2; }
note "c7 done"

# --- Case 8: explicit linux config, files exist, decoy tools missing -------
# linux_missing must name only the actually missing conjuncts.
build_root; make_bin "qemu-system-aarch64 cpio"
printf 'img\n' > "$work/phone.img"; printf 'ko\n' > "$work/mod.ko"
rc=0
PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img PA1Q_MODULE=$work/mod.ko run_meta c8 || rc=$?
[ "$rc" = 1 ] || bad "c8 rc=$rc want 1"
line=$(grep "linux-boot: FAIL: PA1Q_LINUX_IMAGE/PA1Q_MODULE configured but missing:" "$work/c8.err" || true)
[ -n "$line" ] || { bad "c8 wrong refusal shape"; cat "$work/c8.err" >&2; }
case "$line" in *"qemu-system-aarch64"*) ;; *) bad "c8 missing list lacks qemu: $line";; esac
case "$line" in *"cpio"*) ;; *) bad "c8 missing list lacks cpio: $line";; esac
for present in python3 gzip xxd timeout "$work/phone.img" "$work/mod.ko" "PA1Q_KERNEL"; do
    case "$line" in *"$present"*) bad "c8 missing list wrongly names present $present: $line";; esac
done
note "c8 done"

# --- Case 9: partial default setup fails, naming present + missing ---------
build_root; make_bin "qemu-system-aarch64"
mkdir -p "$stub_root/harness/linux/out/kernel"
rc=0; run_meta c9 || rc=$?
[ "$rc" = 1 ] || bad "c9 rc=$rc want 1"
line=$(grep "linux-boot: FAIL: partial default setup:" "$work/c9.err" || true)
[ -n "$line" ] || { bad "c9 wrong refusal shape"; cat "$work/c9.err" >&2; }
case "$line" in *"harness/linux/out/kernel present"*) ;; *) bad "c9 present list wrong: $line";; esac
case "$line" in *"missing: "*"qemu-system-aarch64"*) ;; *) bad "c9 missing lacks qemu: $line";; esac
case "$line" in *"missing: "*"python3"*) bad "c9 missing wrongly names present python3: $line";; esac
note "c9 done"

# --- Case 10: clean default skip (nothing configured, nothing built) -------
build_root; make_bin "qemu-system-aarch64"
rc=0; run_meta c10 || rc=$?
[ "$rc" = 0 ] || { bad "c10 rc=$rc"; cat "$work/c10.err" >&2; }
grep_line "$work/c10.out" "linux-boot: skipped" || bad "c10 linux skip line missing"
grep_line "$work/c10.out" "all: pass" || bad "c10 no all: pass"
note "c10 done"

if [ "${KEEP_META:-}" != 1 ]; then rm -rf "$work"; fi
if [ "$fail" = 0 ]; then echo "test-all-meta: pass"; else echo "test-all-meta: FAIL" >&2; exit 1; fi
