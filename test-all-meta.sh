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
# Unique work dir: a fixed tmp/test-all-meta clobbers parallel runs.
mkdir -p "$here/tmp"
work=$(mktemp -d "$here/tmp/test-all-meta.XXXXXX") || exit 1
trap 'if [ "${KEEP_META:-}" != 1 ]; then rm -rf "$work"; fi' EXIT
trap 'if [ "${KEEP_META:-}" != 1 ]; then rm -rf "$work"; fi; exit 130' INT TERM
fail=0
bad() { echo "test-all-meta: FAIL: $*" >&2; fail=1; }
note() { echo "test-all-meta: $*"; }

# Every suite build_root stubs for test-all.sh. The c1/full sequences and
# the agg loop below pin the same set again by name, on purpose: a stale
# stub list is caught here, a dropped invocation there.
stub_suites="window/test.sh window/check-real.sh window/check-bootstrap.sh window/check-args.sh adt/test.sh board/check.sh board/test-kernel-args.sh board/test-check.sh board/check-kernel.sh injector/test-params.sh injector/test-fetch.sh injector/test-panic-log.sh injector/test-run.sh injector/test-live-dt.sh injector/test-build.sh injector/test-go.sh injector/test-load.sh injector/check-live-dt.sh scanout/test.sh safety/check.sh kernel/test.sh payload/test.sh test.sh harness/qemu/test.sh harness/qemu/boot.sh harness/linux/test-build-scripts.sh harness/linux/run.sh"

# Inventory guard, both directions, before any case runs:
#  forward: every stubbed path exists in the real tree (a renamed or
#           deleted suite must not stub silently);
#  reverse: every repo test-*.sh/test.sh outside out/ and tmp/ is
#           stubbed, else a suite test-all never exercises (or meta
#           never stubs) passes unnoticed -- the four host suites
#           test-all used to skip were found exactly this way.
# Explicit exclusions, with reasons:
#  test-all.sh       the runner under test; build_root copies it into
#                    the stub root, it is not itself stubbed.
#  test-all-meta.sh  this script; standalone by design (invoking it
#                    from test-all.sh would recurse).
# QEMU/phone-gated suites are NOT excluded: test.sh, payload/test.sh
# and harness/qemu/test.sh are stubbed here regardless of their gates
# in test-all.sh -- gating is the thing under test, so excluding them
# would blind the guard.
# Non-test suites (check-*.sh, boot.sh, run.sh, build-*.sh) sit
# outside the test-*.sh/test.sh pattern and are covered by the
# forward check only.
# Skipped in the signal probe: that copy is a two-file tree built only
# to pin the TERM trap, so the real-tree inventory cannot hold there.
if [ "${META_SIGNAL_PROBE:-}" != 1 ]; then
    for s in $stub_suites; do
        [ -f "$here/$s" ] || bad "inventory: stubbed suite $s missing in real tree"
    done
    inventory_excluded="test-all.sh test-all-meta.sh"
    for f in $(find "$here" -name .git -prune -o -name out -prune -o -name tmp -prune -o -type f \( -name 'test-*.sh' -o -name 'test.sh' \) -print | sort); do
        rel=${f#$here/}
        case " $inventory_excluded " in *" $rel "*) continue ;; esac
        case " $stub_suites " in *" $rel "*) ;; *) bad "inventory: repo suite $rel not in stub list (stub it or exclude it by name above)" ;; esac
    done
fi

stub_root=$work/root
make_stub() {
    d=$(dirname "$stub_root/$1")
    mkdir -p "$d"
    cat > "$stub_root/$1" <<EOF
#!/bin/sh
printf '%s CC=%s HOSTCC=%s CROSS_CC=%s CROSS_LD=%s OBJCOPY=%s LD=%s argc=%s a1=%s a2=%s BAR=%s GO=%s SMP=%s MEM=%s PATCH=%s CPUS=%s DRAM=%s PANICLOG=%s ADT=%s MOD=%s PDONE=%s VIDEO_PA=%s NVRAM_SIZE=%s SMPB=%s ADT_CPUS=%s BOOT_SECONDS=%s ADT_FILE=%s PANIC_PA=%s WINDOW_BASE=%s WINDOW_SIZE=%s QEMU_MEM=%s KEEP=%s STUB_BIN=%s CMDLINE=%s PA1Q_VIDEO=%s PA1Q_CMDLINE=%s BOOT_MPIDR=%s LINUX_BOOT_SECONDS=%s GO_SECONDS=%s\n' \\
    "$1" "\${CC:-}" "\${HOSTCC:-}" "\${CROSS_CC:-}" "\${CROSS_LD:-}" "\${OBJCOPY:-}" "\${LD:-}" "\$#" "\${1:-}" "\${2:-}" \\
    "\${PA1Q_BAR-unset}" "\${PA1Q_GO-unset}" "\${PA1Q_SMP-unset}" "\${PA1Q_MEM-unset}" "\${PA1Q_LINUX_PATCH-unset}" \\
    "\${PA1Q_CPUS-unset}" "\${PA1Q_DRAM-unset}" "\${PA1Q_PANIC_LOG-unset}" "\${PA1Q_ADT-unset}" "\${PA1Q_MODULE-unset}" \\
    "\${PA1Q_QEMU_PROBE_DONE-unset}" "\${VIDEO_PA-unset}" "\${NVRAM_SIZE-unset}" "\${SMP-unset}" \\
    "\${ADT_CPUS-unset}" "\${BOOT_SECONDS-unset}" "\${ADT_FILE-unset}" "\${PANIC_PA-unset}" \\
    "\${WINDOW_BASE-unset}" "\${WINDOW_SIZE-unset}" "\${QEMU_MEM-unset}" "\${KEEP-unset}" \\
    "\${STUB_BIN-unset}" "\${CMDLINE-unset}" "\${PA1Q_VIDEO-unset}" "\${PA1Q_CMDLINE-unset}" \
    "\${BOOT_MPIDR-unset}" "\${LINUX_BOOT_SECONDS-unset}" "\${GO_SECONDS-unset}" >> "\$STUB_LOG"
if [ "\${STUB_KILL:-}" = "$1" ]; then kill -TERM \$\$; fi
if [ "\${STUB_FAIL:-}" = "$1" ]; then exit 3; fi
if [ -n "\${STUB_FAIL_BAR:-}" ] && [ -n "\${STUB_FAIL_GO:-}" ] && [ "\${PA1Q_BAR:-}" = "\${STUB_FAIL_BAR}" ] && [ "\${PA1Q_GO:-}" = "\${STUB_FAIL_GO}" ]; then exit 3; fi
if [ -n "\${STUB_FAIL_BAR:-}" ] && [ -z "\${STUB_FAIL_GO:-}" ] && [ "\${PA1Q_BAR:-}" = "\${STUB_FAIL_BAR}" ]; then exit 3; fi
if [ -z "\${STUB_FAIL_BAR:-}" ] && [ -n "\${STUB_FAIL_GO:-}" ] && [ "\${PA1Q_GO:-}" = "\${STUB_FAIL_GO}" ]; then exit 3; fi
exit 0
EOF
    chmod +x "$stub_root/$1"
}
build_root() {
    rm -rf "$stub_root"
    mkdir -p "$stub_root"
    cp "$here/test-all.sh" "$stub_root/test-all.sh"
    chmod +x "$stub_root/test-all.sh"
    for s in $stub_suites; do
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
    for t in cc clang ld.lld llvm-objcopy dtc python3 cpio gzip xxd \
        qemu-system-aarch64 aarch64-linux-gnu-gcc aarch64-linux-gnu-ld aarch64-linux-gnu-objcopy; do
        link_tool "$t" "${2:-1}"
    done
    # timeout is a passthrough, not /bin/true: test-all.sh wraps every
    # suite in `timeout $TEST_ALL_TIMEOUT`, and exec'ing the suite keeps
    # the stub log, rc and signal semantics the cases below pin. Gate
    # cases drop it by name (rm below) to model a missing timeout.
    cat > "$bin/timeout" <<'EOF'
#!/bin/sh
case "${1:-}" in -*) shift ;; esac
shift
exec "$@"
EOF
    chmod +x "$bin/timeout"
    # $1 = space list of tool names to DROP
    for t in $1; do rm -f "$bin/$t"; done
}
run_meta() {
    # $1 log suffix; env already set by caller via prefix assignments on this fn
    # (dash exports those into the function). PATH is restricted to the
    # controlled bin dir in a subshell so dropped tools stay dropped.
    # The suite run itself is bounded by the real timeout resolved here,
    # before PATH is restricted: gates inside test-all.sh still look
    # timeout up in the controlled bin (fake passthrough, or absent when
    # a case drops it), so dropped-tool semantics are unchanged.
    log=$work/$1.log
    : > "$log"
    meta_timeout=$(command -v timeout 2>/dev/null || true)
    if [ -n "$meta_timeout" ]; then
        ( PATH="$bin" STUB_LOG="$log" "$meta_timeout" "${TEST_ALL_TIMEOUT:-600}" "$stub_root/test-all.sh" >"$work/$1.out" 2>"$work/$1.err" )
    else
        ( PATH="$bin" STUB_LOG="$log" "$stub_root/test-all.sh" >"$work/$1.out" 2>"$work/$1.err" )
    fi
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
for s in window/test.sh adt/test.sh board/check.sh board/test-kernel-args.sh \
    board/test-check.sh injector/test-params.sh injector/test-fetch.sh \
    injector/test-panic-log.sh injector/test-run.sh injector/test-live-dt.sh \
    injector/test-build.sh injector/test-go.sh injector/test-load.sh \
    harness/linux/test-build-scripts.sh \
    scanout/test.sh safety/check.sh kernel/test.sh; do
    grep_line "$work/c1.log" "$s CC=cc " || bad "c1 $s CC not host cc"
done
grep_line "$work/c1.log" "payload/test.sh CC=clang HOSTCC=cc" || bad "c1 payload CC/HOSTCC wrong"
grep_line "$work/c1.log" "test.sh CC=aarch64-linux-gnu-gcc" || bad "c1 stub CC not cross"
grep_line "$work/c1.log" "OBJCOPY=aarch64-linux-gnu-objcopy LD=aarch64-linux-gnu-ld" || bad "c1 stub LD/OBJCOPY pinning wrong"
# Full suite sequence, in order (also pins every suite's presence: a
# deleted invocation changes the sequence and fails here by name).
seq=$(awk '{print $1}' "$work/c1.log" | paste -sd' ' -)
want="window/test.sh adt/test.sh board/check.sh board/test-kernel-args.sh board/test-check.sh injector/test-params.sh injector/test-fetch.sh injector/test-panic-log.sh injector/test-run.sh injector/test-live-dt.sh injector/test-build.sh injector/test-go.sh injector/test-load.sh scanout/test.sh safety/check.sh kernel/test.sh payload/test.sh test.sh harness/linux/test-build-scripts.sh"
[ "$seq" = "$want" ] || bad "c1 suite sequence wrong: got [$seq]"
# no PA1Q_KERNEL -> real checks skipped; no PA1Q_DEVICE -> check-kernel skipped;
# no PA1Q_LIVE_DTB -> check-live-dt skipped; dtc present -> board/check ran
grep -F "check-real.sh" "$work/c1.log" >/dev/null && bad "c1 check-real ran without PA1Q_KERNEL"
grep -F "check-kernel.sh" "$work/c1.log" >/dev/null && bad "c1 check-kernel ran without PA1Q_DEVICE"
grep -F "check-live-dt.sh" "$work/c1.log" >/dev/null && bad "c1 check-live-dt ran without PA1Q_LIVE_DTB"
grep_line "$work/c1.log" "board/check.sh" || bad "c1 board/check skipped despite dtc"
grep_line "$work/c1.out" "live-dt: skipped" || bad "c1 live-dt skip line missing"
grep -qxF "board: kernel constants skipped (set PA1Q_DEVICE to the kernel device repo)" "$work/c1.out" || bad "c1 board-constants skip tail wrong/missing"
grep_line "$work/c1.out" "window: real kernel skipped" || bad "c1 window-real skip line missing"
grep -qxF "window: real kernel skipped (set PA1Q_KERNEL to kernel.macho)" "$work/c1.out" || bad "c1 window-real skip tail wrong/missing"
grep_line "$work/c1.out" "qemu-load: skipped" || bad "c1 qemu-load skip line missing"
grep_line "$work/c1.out" "qemu-boot: skipped (needs PA1Q_KERNEL" || bad "c1 qemu-boot skip line missing"
grep -qxF "all: FAIL" "$work/c1.err" || bad "c1 all: FAIL line not exact"
note "c1 done"

# --- Case 2: explicit_missing names the tool and fails the run ------------
build_root; make_bin ""
rc=0; HOSTCC=no-such-hostcc-xyz run_meta c2 || rc=$?
[ "$rc" = 1 ] || bad "c2 HOSTCC=nope rc=$rc want 1"
grep_line "$work/c2.err" "all: FAIL: HOSTCC=no-such-hostcc-xyz names no tool" || { bad "c2 explicit_missing silent/wrong"; cat "$work/c2.err" >&2; }
rc=0; QEMU=no-such-qemu-xyz run_meta c2b || rc=$?
[ "$rc" = 1 ] || bad "c2b QEMU=nope rc=$rc want 1"
grep_line "$work/c2b.err" "all: FAIL: QEMU=no-such-qemu-xyz names no tool" || bad "c2b explicit_missing wrong"
# Every other named tool refuses by name too, not only HOSTCC/QEMU.
for var in CROSS_CC CROSS_LD PAYLOAD_CC DTC LD OBJCOPY; do
    case "$var" in
        CROSS_CC) rc=0; CROSS_CC=no-such-cc-xyz run_meta c2x || rc=$? ;;
        CROSS_LD) rc=0; CROSS_LD=no-such-ld-xyz run_meta c2x || rc=$? ;;
        PAYLOAD_CC) rc=0; PAYLOAD_CC=no-such-pcc-xyz run_meta c2x || rc=$? ;;
        DTC) rc=0; DTC=no-such-dtc-xyz run_meta c2x || rc=$? ;;
        LD) rc=0; LD=no-such-ld2-xyz run_meta c2x || rc=$? ;;
        OBJCOPY) rc=0; OBJCOPY=no-such-oc-xyz run_meta c2x || rc=$? ;;
    esac
    [ "$rc" = 1 ] || bad "c2 $var=nope rc=$rc want 1"
    grep_line "$work/c2x.err" "all: FAIL: $var=no-such" || { bad "c2 $var explicit_missing silent/wrong"; cat "$work/c2x.err" >&2; }
done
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
    grep -F -- "$s" "$work/c4.log" | grep -q "CPUS=1 " || bad "c4 $s CPUS not pinned to 1"
    grep -F -- "$s" "$work/c4.log" | grep -q "MEM=1024 " || bad "c4 $s MEM not pinned to 1024"
    grep -F -- "$s" "$work/c4.log" | grep -q "DRAM=0x20000000" || bad "c4 $s DRAM not pinned"
    grep -F -- "$s" "$work/c4.log" | grep -q "PANICLOG=unset" || bad "c4 $s PANIC_LOG leaked"
    grep -F -- "$s" "$work/c4.log" | grep -q "ADT=unset" || bad "c4 $s PA1Q_ADT leaked into qemu suite"
done
grep_line "$work/c4.log" "window/check-real.sh CC=cc" || bad "c4 check-real CC wrong"
grep -F -- "window/check-real.sh" "$work/c4.log" | grep -q "argc=2" || bad "c4 check-real argv wrong"
grep_line "$work/c4.log" "a1=$work/fake.macho" || bad "c4 check-real a1 wrong"
grep_line "$work/c4.log" "a2=ambient.adt" || bad "c4 check-real a2 ignores PA1Q_ADT"
for s in window/check-bootstrap.sh window/check-args.sh; do
    grep -F -- "$s" "$work/c4.log" | grep -q "argc=2" || bad "c4 $s argv wrong"
    grep_line "$work/c4.log" "$s CC=cc" || bad "c4 $s CC wrong"
done
grep -F "window/check-bootstrap.sh" "$work/c4.log" | grep -qF "a1=$work/fake.macho a2=ambient.adt" || bad "c4 check-bootstrap a1/a2 swapped or wrong"
grep -F "window/check-args.sh" "$work/c4.log" | grep -qF "a1=$work/fake.macho a2=ambient.adt" || bad "c4 check-args a1/a2 swapped or wrong"
grep -F "board/check-kernel.sh" "$work/c4.log" >/dev/null && bad "c4 check-kernel ran on PA1Q_KERNEL instead of PA1Q_DEVICE"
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
# Every run's full tuple, in order: a wrong BAR/GO/SMP/MEM/PATCH value
# on any one run fails here, not just on the plain run.
tuples=$(grep "^harness/linux/run.sh" "$work/c5.log" | sed 's/.*\(BAR=[^ ]* GO=[^ ]* SMP=[^ ]* MEM=[^ ]* PATCH=[^ ]*\).*/\1/' | paste -sd';' -)
want="BAR=0 GO=0 SMP=8 MEM=2048 PATCH=1;BAR=1 GO=0 SMP=8 MEM=2048 PATCH=1;BAR=2 GO=0 SMP=8 MEM=2048 PATCH=1;BAR=3 GO=0 SMP=8 MEM=2048 PATCH=1;BAR=4 GO=0 SMP=8 MEM=2048 PATCH=1;BAR=5 GO=0 SMP=8 MEM=2048 PATCH=1;BAR=6 GO=0 SMP=8 MEM=2048 PATCH=1;BAR=0 GO=1 SMP=8 MEM=2048 PATCH=1"
[ "$tuples" = "$want" ] || bad "c5 linux tuples wrong/order: [$tuples]"
ncc=$(grep "^harness/linux/run.sh" "$work/c5.log" | grep -c "CC=cc HOSTCC= CROSS_CC=aarch64-linux-gnu-gcc")
[ "$ncc" = 8 ] || bad "c5 linux CC scoping on $ncc/8 runs"
note "c5 done"

# --- Linux failure isolation: each run's ||fail=1 alone ----------------------
# Failing only the BAR=5 (or GO=1, or plain) run must fail the whole run:
# a dropped ||fail=1 on that one invocation is masked when the stub fails
# every linux run, so each tuple is failed in isolation here.
build_root; make_bin ""
printf 'img\n' > "$work/phone.img"; printf 'ko\n' > "$work/mod.ko"
for bar in 1 2 3 4 5 6; do
    rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img \
        PA1Q_MODULE=$work/mod.ko STUB_FAIL_BAR=$bar run_meta iso || rc=$?
    [ "$rc" = 1 ] || bad "iso BAR=$bar rc=$rc want 1 (its ||fail=1 dropped?)"
    n=$(grep -c "^harness/linux/run.sh" "$work/iso.log")
    [ "$n" = 8 ] || bad "iso BAR=$bar linux runs=$n want 8 (later runs masked/stopped)"
done
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img PA1Q_MODULE=$work/mod.ko \
    STUB_FAIL_GO=1 run_meta iso || rc=$?
[ "$rc" = 1 ] || bad "iso GO=1 rc=$rc want 1 (its ||fail=1 dropped?)"
n=$(grep -c "^harness/linux/run.sh" "$work/iso.log")
[ "$n" = 8 ] || bad "iso GO=1 linux runs=$n want 8"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img PA1Q_MODULE=$work/mod.ko \
    STUB_FAIL_BAR=0 STUB_FAIL_GO=0 run_meta iso || rc=$?
[ "$rc" = 1 ] || bad "iso plain rc=$rc want 1 (its ||fail=1 dropped?)"
n=$(grep -c "^harness/linux/run.sh" "$work/iso.log")
[ "$n" = 8 ] || bad "iso plain linux runs=$n want 8"
note "linux isolation done"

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

# --- Case 6b: built Image, no harness ko -> injector ko fallback -----------
build_root; make_bin ""
mkdir -p "$stub_root/harness/linux/out" "$stub_root/injector"
printf 'img\n' > "$stub_root/harness/linux/out/Image"
printf 'ko\n' > "$stub_root/injector/pa1q_handoff.ko"
rc=0; PA1Q_KERNEL=$work/fake.macho run_meta c6b || rc=$?
[ "$rc" = 0 ] || { bad "c6b rc=$rc want 0 (injector fallback)"; cat "$work/c6b.err" >&2; }
n=$(grep -c "harness/linux/run.sh" "$work/c6b.log")
[ "$n" = 1 ] || bad "c6b linux runs=$n want 1"
grep -F -- "harness/linux/run.sh" "$work/c6b.log" | grep -q "MOD=$stub_root/injector/pa1q_handoff.ko" || bad "c6b injector module fallback not picked"
note "c6b done"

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
grep -qxF "linux-boot: FAIL: PA1Q_LINUX_IMAGE/PA1Q_MODULE configured but missing: qemu-system-aarch64 cpio" "$work/c8.err" || bad "c8 missing list exact line wrong (spacing/order)"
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
case "$line" in *"missing: "*"harness/linux/out/Image"*) ;; *) bad "c9 missing list lacks the Image path: $line";; esac
case "$line" in *"missing: "*"python3"*) bad "c9 missing wrongly names present python3: $line";; esac
note "c9 done"

# --- Case 10: clean default skip (nothing configured, nothing built) -------
build_root; make_bin "qemu-system-aarch64"
rc=0; run_meta c10 || rc=$?
[ "$rc" = 0 ] || { bad "c10 rc=$rc"; cat "$work/c10.err" >&2; }
grep_line "$work/c10.out" "linux-boot: skipped" || bad "c10 linux skip line missing"
grep_line "$work/c10.out" "and build-module.sh, or set PA1Q_LINUX_IMAGE; needs" || bad "c10 linux skip continuation missing"
grep_line "$work/c10.out" "python3, cpio, gzip, xxd and timeout)" || bad "c10 linux skip tool list missing"
grep -qxF "all: pass" "$work/c10.out" || bad "c10 all: pass line not exact"
note "c10 done"

# --- Case 11: positive PA1Q_DEVICE / PA1Q_LIVE_DTB branches -----------------
build_root; make_bin ""
rc=0; PA1Q_DEVICE=$work/devrepo PA1Q_LIVE_DTB=$work/phone.dtb run_meta c11 || rc=$?
[ "$rc" = 0 ] || { bad "c11 rc=$rc"; cat "$work/c11.err" >&2; }
grep_line "$work/c11.log" "board/check-kernel.sh CC=cc " || bad "c11 check-kernel absent/wrong CC with PA1Q_DEVICE"
grep -F "injector/check-live-dt.sh" "$work/c11.log" | grep -qF "a1=$work/phone.dtb" || bad "c11 check-live-dt argv wrong"
grep -q "^window/check-real.sh " "$work/c11.log" && bad "c11 check-real ran without PA1Q_KERNEL"
note "c11 done"

# --- Case 12: default macho resolution + OUT-following adt_path ------------
build_root; make_bin ""
mkdir -p "$stub_root/out/kernel" "$stub_root/harness/linux/out" "$stub_root/injector"
printf 'x\n' > "$stub_root/out/kernel/pa1q-kernel.macho"
printf 'img\n' > "$stub_root/harness/linux/out/Image"
printf 'ko\n' > "$stub_root/harness/linux/out/pa1q_handoff.ko"
printf 'x\n' > "$stub_root/injector/stub.bin"
rc=0; OUT=$work/outx run_meta c12 || rc=$?
[ "$rc" = 0 ] || { bad "c12 rc=$rc"; cat "$work/c12.err" >&2; }
grep -F "window/check-real.sh" "$work/c12.log" | grep -qF "a1=$stub_root/out/kernel/pa1q-kernel.macho a2=$work/outx/pa1q.adt" || bad "c12 default macho / OUT adt_path wrong"
grep -F -- "harness/linux/run.sh" "$work/c12.log" | grep -q "MOD=$stub_root/harness/linux/out/pa1q_handoff.ko" || bad "c12 built module not picked"
note "c12 done"

# --- Aggregation: every suite's failure alone fails the run ------------------
build_root; make_bin ""
mkdir -p "$stub_root/harness/linux/out"
printf 'x\n' > "$stub_root/injector/stub.bin"
printf 'img\n' > "$stub_root/harness/linux/out/Image"
printf 'ko\n' > "$stub_root/harness/linux/out/pa1q_handoff.ko"
ai=0
for s in window/test.sh window/check-real.sh window/check-bootstrap.sh window/check-args.sh \
    adt/test.sh board/check.sh board/test-kernel-args.sh board/test-check.sh board/check-kernel.sh \
    injector/test-params.sh injector/test-fetch.sh injector/test-panic-log.sh injector/test-run.sh \
    injector/test-live-dt.sh injector/test-build.sh injector/test-go.sh injector/test-load.sh \
    injector/check-live-dt.sh scanout/test.sh safety/check.sh \
    kernel/test.sh payload/test.sh test.sh harness/qemu/test.sh harness/qemu/boot.sh \
    harness/linux/test-build-scripts.sh harness/linux/run.sh; do
    ai=$((ai + 1))
    rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_DEVICE=$work/dev PA1Q_LIVE_DTB=$work/phone.dtb \
        STUB_FAIL=$s run_meta agg$ai || rc=$?
    [ "$rc" = 1 ] || bad "agg STUB_FAIL=$s rc=$rc want 1 (failure not aggregated)"
done
note "agg done"

# --- Gate conjuncts: dropping one tool skips its suite by name --------------
build_root
mkdir -p "$stub_root/injector"; printf 'x\n' > "$stub_root/injector/stub.bin"
for t in clang ld.lld llvm-objcopy cc; do
    make_bin "$t"
    rc=0; run_meta gd || rc=$?
    [ "$rc" = 0 ] || bad "payload-drop $t rc=$rc want the rc0 skip"
    grep -q "^payload/test.sh " "$work/gd.log" && bad "payload-drop $t: payload ran without $t"
    grep_line "$work/gd.out" "payload: skipped (needs" || bad "payload-drop $t: skip line missing"
    grep -qxF "payload: skipped (needs clang, ld.lld, llvm-objcopy and cc)" "$work/gd.out" || bad "payload-drop $t: skip tail wrong/missing"
done
for t in qemu-system-aarch64 aarch64-linux-gnu-gcc aarch64-linux-gnu-ld aarch64-linux-gnu-objcopy timeout; do
    make_bin "$t"
    rc=0; run_meta gd || rc=$?
    [ "$rc" = 0 ] || bad "stub-drop $t rc=$rc want the rc0 skip"
    grep -q "^test.sh " "$work/gd.log" && bad "stub-drop $t: stub test ran without $t"
    grep_line "$work/gd.out" "stub: skipped (needs" || bad "stub-drop $t: skip line missing"
done
make_bin "dtc"
rc=0; run_meta gd || rc=$?
[ "$rc" = 0 ] || bad "board-drop dtc rc=$rc want the rc0 skip"
grep -q "^board/check.sh " "$work/gd.log" && bad "board-drop dtc: board/check ran without dtc"
grep_line "$work/gd.out" "board: skipped (no dtc)" || bad "board-drop dtc: skip line missing"
note "gate drops done"

# --- QEMU gate: PA1Q_KERNEL named, each tool dropped in turn ----------------
for t in qemu-system-aarch64 cc aarch64-linux-gnu-gcc aarch64-linux-gnu-ld python3; do
    make_bin "$t"
    rc=0; PA1Q_KERNEL=$work/fake.macho run_meta qd || rc=$?
    [ "$rc" = 1 ] || bad "qemu-drop $t rc=$rc want 1"
    grep -q "^harness/qemu/test.sh " "$work/qd.log" && bad "qemu-drop $t: qemu suite ran without $t"
    grep_line "$work/qd.err" "qemu-load: FAIL: PA1Q_KERNEL=$work/fake.macho named but" || bad "qemu-drop $t: refusal not by name"
done
note "qemu drops done"

# --- Linux gate: explicit config, each remaining tool dropped ---------------
printf 'img\n' > "$work/phone.img"; printf 'ko\n' > "$work/mod.ko"
for t in aarch64-linux-gnu-gcc cc python3 cpio gzip xxd timeout; do
    make_bin "$t"
    rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img PA1Q_MODULE=$work/mod.ko run_meta ld || rc=$?
    [ "$rc" = 1 ] || bad "linux-drop $t rc=$rc want 1"
    grep -q "^harness/linux/run.sh " "$work/ld.log" && bad "linux-drop $t: linux ran without $t"
    line=$(grep "linux-boot: FAIL: PA1Q_LINUX_IMAGE/PA1Q_MODULE configured but missing:" "$work/ld.err" || true)
    case "$line" in
        *"$t"*) ;;
        *) bad "linux-drop $t: missing list does not name it: $line" ;;
    esac
done
note "linux drops done"

# --- stub.bin gate: absent, and a directory in its place --------------------
build_root; make_bin ""
rc=0; PA1Q_KERNEL=$work/fake.macho run_meta sb || rc=$?
[ "$rc" = 0 ] || { bad "stubbin-absent rc=$rc"; cat "$work/sb.err" >&2; }
grep -q "^harness/qemu/boot.sh " "$work/sb.log" && bad "stubbin-absent: boot ran without stub.bin"
grep_line "$work/sb.out" "qemu-boot: skipped (needs injector/stub.bin" || bad "stubbin-absent: skip line missing"
mkdir -p "$stub_root/injector/stub.bin"
rc=0; PA1Q_KERNEL=$work/fake.macho run_meta sb || rc=$?
[ "$rc" = 0 ] || { bad "stubbin-dir rc=$rc"; cat "$work/sb.err" >&2; }
grep -q "^harness/qemu/boot.sh " "$work/sb.log" && bad "stubbin-dir: boot ran with a directory stub.bin"
note "stubbin done"

# --- Phone-image extras key on PA1Q_LINUX_IMAGE, module falls back ----------
build_root; make_bin ""
printf 'x\n' > "$stub_root/injector/stub.bin"
printf 'ko\n' > "$stub_root/injector/pa1q_handoff.ko"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img run_meta io || rc=$?
[ "$rc" = 0 ] || { bad "image-only rc=$rc"; cat "$work/io.err" >&2; }
n=$(grep -c "^harness/linux/run.sh" "$work/io.log")
[ "$n" = 8 ] || bad "image-only linux runs=$n want 8 (extras key on the image, not the module)"
grep -F -- "harness/linux/run.sh" "$work/io.log" | grep -q "MOD=$stub_root/injector/pa1q_handoff.ko" || bad "image-only module default is not the shipped injector ko"
mkdir -p "$stub_root/harness/linux/out"; printf 'img\n' > "$stub_root/harness/linux/out/Image"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_MODULE=$work/mod.ko run_meta mo || rc=$?
[ "$rc" = 0 ] || { bad "module-only rc=$rc"; cat "$work/mo.err" >&2; }
n=$(grep -c "^harness/linux/run.sh" "$work/mo.log")
[ "$n" = 1 ] || bad "module-only linux runs=$n want 1 (no phone-image extras)"
grep -F -- "harness/linux/run.sh" "$work/mo.log" | grep -q "PATCH=0" || bad "module-only PATCH not derived 0"
note "image/module resolution done"

# --- Linux explicit branches: pairing refusals and the fallthrough ----------
build_root; make_bin ""
printf 'img\n' > "$work/phone.img"; printf 'ko\n' > "$work/mod.ko"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img run_meta br || rc=$?
[ "$rc" = 1 ] || bad "branch image+missing-default-module rc=$rc want 1"
grep_line "$work/br.err" "pairs with $stub_root/injector/pa1q_handoff.ko, which is not a file" || { bad "branch pairing refusal wrong"; cat "$work/br.err" >&2; }
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_MODULE=$work/mod.ko run_meta br || rc=$?
[ "$rc" = 1 ] || bad "branch module+missing-image rc=$rc want 1"
grep_line "$work/br.err" "PA1Q_MODULE=$work/mod.ko pairs with $stub_root/harness/linux/out/Image, which is not a file" || { bad "branch module/image pairing refusal wrong"; cat "$work/br.err" >&2; }
mkdir -p "$stub_root/harness/linux/out"; printf 'img\n' > "$stub_root/harness/linux/out/Image"
make_bin "qemu-system-aarch64"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_MODULE=$work/mod.ko run_meta br || rc=$?
[ "$rc" = 1 ] || bad "branch module-only-tools-missing rc=$rc want 1 (silent skip?)"
grep_line "$work/br.err" "configured but missing:" || { bad "branch module-only fell through wrong"; cat "$work/br.err" >&2; }
make_bin ""
rc=0; PA1Q_LINUX_IMAGE=$work/phone.img PA1Q_MODULE=$work/mod.ko run_meta br || rc=$?
[ "$rc" = 1 ] || bad "branch no-kernel-explicit rc=$rc want 1"
line=$(grep "configured but missing:" "$work/br.err" || true)
case "$line" in *"PA1Q_KERNEL"*) ;; *) bad "branch no-kernel missing list lacks PA1Q_KERNEL: $line" ;; esac
grep -q "^harness/linux/run.sh " "$work/br.log" && bad "branch no-kernel: linux ran without a kernel"
mkdir -p "$work/imgdir"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/imgdir PA1Q_MODULE=$work/mod.ko run_meta br || rc=$?
[ "$rc" = 1 ] || bad "branch directory-image rc=$rc want 1"
grep_line "$work/br.err" "PA1Q_LINUX_IMAGE=$work/imgdir is not a file" || { bad "branch directory-image refusal wrong"; cat "$work/br.err" >&2; }
note "branches done"

# --- Partial-setup components: Image only, ko only, macho only --------------
build_root; make_bin "qemu-system-aarch64"
mkdir -p "$stub_root/harness/linux/out"; printf 'img\n' > "$stub_root/harness/linux/out/Image"
rc=0; run_meta pv || rc=$?
[ "$rc" = 1 ] || bad "partial Image-only rc=$rc want 1"
grep_line "$work/pv.err" "partial default setup: harness/linux/out/Image present" || { bad "partial Image-only refusal wrong"; cat "$work/pv.err" >&2; }
build_root; make_bin "qemu-system-aarch64"
mkdir -p "$stub_root/harness/linux/out"; printf 'ko\n' > "$stub_root/harness/linux/out/pa1q_handoff.ko"
rc=0; run_meta pv || rc=$?
[ "$rc" = 1 ] || bad "partial ko-only rc=$rc want 1"
grep_line "$work/pv.err" "partial default setup: harness/linux/out/pa1q_handoff.ko present" || { bad "partial ko-only refusal wrong"; cat "$work/pv.err" >&2; }
build_root; make_bin "qemu-system-aarch64"
mkdir -p "$stub_root/out/kernel"; printf 'x\n' > "$stub_root/out/kernel/pa1q-kernel.macho"
rc=0; run_meta pv || rc=$?
[ "$rc" = 1 ] || bad "partial macho-only rc=$rc want 1"
grep_line "$work/pv.err" "PA1Q_KERNEL=$stub_root/out/kernel/pa1q-kernel.macho present" || { bad "partial macho-only refusal wrong"; cat "$work/pv.err" >&2; }
note "partial variants done"

# --- Full sequence: every gate on, exact invocation order -------------------
build_root; make_bin ""
mkdir -p "$stub_root/injector" "$stub_root/harness/linux/out"
printf 'x\n' > "$stub_root/injector/stub.bin"
printf 'img\n' > "$stub_root/harness/linux/out/Image"
printf 'ko\n' > "$stub_root/harness/linux/out/pa1q_handoff.ko"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_DEVICE=$work/dev PA1Q_LIVE_DTB=$work/phone.dtb run_meta full || rc=$?
[ "$rc" = 0 ] || { bad "full rc=$rc"; cat "$work/full.err" >&2; }
seq=$(awk '{print $1}' "$work/full.log" | paste -sd' ' -)
want="window/test.sh adt/test.sh board/check.sh board/test-kernel-args.sh board/test-check.sh injector/test-params.sh injector/test-fetch.sh injector/test-panic-log.sh injector/test-run.sh injector/test-live-dt.sh injector/test-build.sh injector/test-go.sh injector/test-load.sh injector/check-live-dt.sh scanout/test.sh safety/check.sh kernel/test.sh payload/test.sh board/check-kernel.sh window/check-real.sh window/check-bootstrap.sh window/check-args.sh test.sh harness/qemu/test.sh harness/qemu/boot.sh harness/linux/test-build-scripts.sh harness/linux/run.sh"
[ "$seq" = "$want" ] || bad "full sequence wrong: got [$seq]"
note "full sequence done"

# --- Signal death aggregates like any failure, later suites still run -------
build_root; make_bin ""
rc=0; STUB_KILL=window/test.sh run_meta sig || rc=$?
unset STUB_KILL
[ "$rc" = 1 ] || bad "signal-death rc=$rc want 1"
grep_line "$work/sig.log" "kernel/test.sh" || bad "signal-death stopped the run at the killed suite"
grep -qxF "all: FAIL" "$work/sig.err" || bad "signal-death all: FAIL line not exact"
note "signal death done"

# --- Tools NOT in a gate do not gate it --------------------------------------
# timeout is in the stub gate but not the qemu gate.
build_root; make_bin "timeout"
mkdir -p "$stub_root/injector"; printf 'x\n' > "$stub_root/injector/stub.bin"
rc=0; PA1Q_KERNEL=$work/fake.macho run_meta ng || rc=$?
[ "$rc" = 0 ] || { bad "timeout-drop rc=$rc want the rc0 qemu run"; cat "$work/ng.err" >&2; }
grep_line "$work/ng.log" "harness/qemu/test.sh" || bad "timeout-drop: qemu suite skipped without timeout in its gate"
grep -q "^test.sh " "$work/ng.log" && bad "timeout-drop: stub suite ran without timeout"
# The linux gate has no cross-linker conjunct.
build_root; make_bin "aarch64-linux-gnu-ld"
printf 'img\n' > "$work/phone.img"; printf 'ko\n' > "$work/mod.ko"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_LINUX_IMAGE=$work/phone.img PA1Q_MODULE=$work/mod.ko run_meta ng || rc=$?
# The qemu gate does name cross-ld, so this run fails there by name --
# but the linux gate, later in the file, must still run without it.
[ "$rc" = 1 ] || { bad "crossld-drop rc=$rc want 1 (qemu gate names cross-ld)"; cat "$work/ng.err" >&2; }
grep_line "$work/ng.err" "qemu-load: FAIL: PA1Q_KERNEL=$work/fake.macho named but" || bad "crossld-drop: qemu refusal not by name"
grep -q "^harness/linux/run.sh " "$work/ng.log" || bad "crossld-drop: linux suite was gated by cross-ld"
# The stub gate has no host-cc conjunct (payload, which does, skips).
build_root; make_bin "cc"
rc=0; run_meta ng || rc=$?
[ "$rc" = 0 ] || { bad "hostcc-drop rc=$rc want the rc0 stub run"; cat "$work/ng.err" >&2; }
grep_line "$work/ng.log" "test.sh CC=aarch64-linux-gnu-gcc" || bad "hostcc-drop: stub suite skipped without host cc"
grep -q "^payload/test.sh " "$work/ng.log" && bad "hostcc-drop: payload ran without host cc"
note "not-in-gate drops done"

# --- Positive tool overrides flow through, not just refusals -----------------
build_root; make_bin ""
for t in cc-alt clang-alt gcc-alt ld-alt objcopy-alt dtc-alt qemu-alt; do ln -sf /bin/true "$bin/$t"; done
mkdir -p "$stub_root/injector"; printf 'x\n' > "$stub_root/injector/stub.bin"
rc=0; HOSTCC=cc-alt PAYLOAD_CC=clang-alt CROSS_CC=gcc-alt CROSS_LD=ld-alt OBJCOPY=objcopy-alt DTC=dtc-alt QEMU=qemu-alt PA1Q_KERNEL=$work/fake.macho run_meta alt || rc=$?
[ "$rc" = 0 ] || { bad "alt-tools rc=$rc"; cat "$work/alt.err" >&2; }
grep_line "$work/alt.log" "window/test.sh CC=cc-alt " || bad "alt HOSTCC did not reach host suites"
grep_line "$work/alt.log" "payload/test.sh CC=clang-alt HOSTCC=cc-alt" || bad "alt PAYLOAD_CC/HOSTCC did not reach payload"
grep_line "$work/alt.log" "test.sh CC=gcc-alt" || bad "alt CROSS_CC did not reach the stub suite"
grep_line "$work/alt.log" "board/check.sh" || bad "alt DTC did not open the board gate"
grep_line "$work/alt.log" "harness/qemu/test.sh" || bad "alt QEMU did not open the qemu gate"
note "alt tools done"

# --- Ambient env must not leak into the qemu/boot/linux invocations ---------
build_root; make_bin ""
mkdir -p "$stub_root/injector" "$stub_root/harness/linux/out"
printf 'x\n' > "$stub_root/injector/stub.bin"
printf 'img\n' > "$stub_root/harness/linux/out/Image"
printf 'ko\n' > "$stub_root/harness/linux/out/pa1q_handoff.ko"
rc=0; PA1Q_KERNEL=$work/fake.macho PA1Q_QEMU_PROBE_DONE=1 PA1Q_PANIC_LOG=0xdead PA1Q_ADT=/ambient \
    VIDEO_PA=0 NVRAM_SIZE=0 SMP=1 ADT_CPUS=9 BOOT_SECONDS=1 ADT_FILE=x PANIC_PA=1 \
    WINDOW_BASE=1 WINDOW_SIZE=1 QEMU_MEM=1 KEEP=1 STUB_BIN=/ambient CMDLINE=x PA1Q_VIDEO=1 \
    PA1Q_CMDLINE=ambient BOOT_MPIDR=7 LINUX_BOOT_SECONDS=1 GO_SECONDS=1 \
    PA1Q_CPUS=8 PA1Q_MEM=9 PA1Q_DRAM=1 PA1Q_BAR=6 PA1Q_GO=1 run_meta leak || rc=$?
[ "$rc" = 0 ] || { bad "leak rc=$rc"; cat "$work/leak.err" >&2; }
qline=$(grep -F "harness/qemu/test.sh" "$work/leak.log" || true)
case "$qline" in
    *"CPUS=1"*"DRAM=0x20000000"*"PANICLOG=unset"*"PDONE=unset"*) ;;
    *) bad "leak: qemu suite env not pinned: $qline" ;;
esac
case "$qline" in
    *"PA1Q_VIDEO=unset"*"PA1Q_CMDLINE=unset"*"BOOT_MPIDR=unset"*) ;;
    *) bad "leak: qemu PA1Q_CMDLINE/PA1Q_VIDEO/BOOT_MPIDR leaked: $qline" ;;
esac
bline=$(grep -F "harness/qemu/boot.sh" "$work/leak.log" || true)
case "$bline" in
    *"PDONE=unset VIDEO_PA=unset NVRAM_SIZE=unset SMPB=unset ADT_CPUS=unset BOOT_SECONDS=unset ADT_FILE=unset PANIC_PA=unset WINDOW_BASE=unset WINDOW_SIZE=unset QEMU_MEM=unset KEEP=unset STUB_BIN=unset CMDLINE=unset PA1Q_VIDEO=unset"*) ;;
    *) bad "leak: boot suite env not pinned: $bline" ;;
esac
case "$bline" in
    *"PA1Q_CMDLINE=unset"*"BOOT_MPIDR=unset"*) ;;
    *) bad "leak: boot PA1Q_CMDLINE/BOOT_MPIDR leaked: $bline" ;;
esac
lline=$(grep -F "harness/linux/run.sh" "$work/leak.log" || true)
case "$lline" in
    *"BAR=0 GO=0 SMP=8 MEM=2048 PATCH=0"*) ;;
    *) bad "leak: linux env not pinned: $lline" ;;
esac
case "$lline" in
    *"LINUX_BOOT_SECONDS=unset"*"GO_SECONDS=unset"*) ;;
    *) bad "leak: linux wall-clock limits leaked: $lline" ;;
esac
note "env leak done"

# --- No dirname in PATH: test-all must exit at once, emitting no skips ------
build_root; make_bin ""
rm -f "$bin/dirname"
rc=0; run_meta nodir || rc=$?
[ "$rc" != 0 ] || bad "nodir rc=0 want nonzero (set -e at the here= line)"
grep -q "skipped" "$work/nodir.out" && bad "nodir: skip lines emitted without dirname (set -e dropped?)"
grep -q "all:" "$work/nodir.out" && bad "nodir: all: line emitted without dirname"
note "nodir done"

# --- Signal traps: TERM exits 130; KEEP_META=1 keeps the work dir ----------
# Run a copy of this script (its own tmp/ tree) under timeout; the copy
# skips this probe via META_SIGNAL_PROBE so it cannot recurse.
if [ "${META_SIGNAL_PROBE:-}" != 1 ] && command -v timeout >/dev/null 2>&1; then
    probe=$work/sigprobe
    mkdir -p "$probe"
    cp "$here/test-all-meta.sh" "$here/test-all.sh" "$probe/"
    chmod +x "$probe/test-all-meta.sh" "$probe/test-all.sh"
    rc=0
    META_SIGNAL_PROBE=1 KEEP_META=1 timeout --preserve-status -s TERM 3 \
        "$probe/test-all-meta.sh" >"$work/sigprobe.out" 2>&1 || rc=$?
    [ "$rc" = 130 ] || bad "term-trap rc=$rc want 130"
    ls -d "$probe"/tmp/test-all-meta.* >/dev/null 2>&1 || bad "KEEP_META=1: work dir deleted on TERM (EXIT trap)"
    rm -rf "$probe"
    note "signal traps done"
fi

# --- Real test.sh PASS logic, over a fake qemu --------------------------------
# test.sh is stubbed above (as a suite of test-all), so its own verdict
# logic -- anchored PASS line, no FAIL line beside it, qemu exit 0, every
# case attempted, final exit status -- gets no coverage there. Run the
# real script with fake cc/ld/qemu: the fakes only create the -o outputs
# and print a canned serial log, so each verdict mutant dies by name.
ft=$work/faketools; mkdir -p "$ft"
for tool in cc ld; do
    cat > "$ft/$tool" <<'EOF'
#!/bin/sh
out=""; prev=""
for a in "$@"; do if [ "$prev" = "-o" ]; then out=$a; fi; prev=$a; done
if [ -n "$out" ]; then mkdir -p "$(dirname "$out")"; : > "$out"; fi
exit 0
EOF
    chmod +x "$ft/$tool"
done
cat > "$ft/qemu" <<'EOF'
#!/bin/sh
printf '%b' "${FAKE_SERIAL:-}"
if [ -n "${FAKE_QEMU_FAIL_KERNEL:-}" ]; then
    case " $* " in *"$FAKE_QEMU_FAIL_KERNEL"*) exit "${FAKE_QEMU_EXIT:-0}" ;; esac
    exit 0
fi
exit "${FAKE_QEMU_EXIT:-0}"
EOF
chmod +x "$ft/qemu"
cat > "$ft/objcopy" <<'EOF'
#!/bin/sh
out=""
for a in "$@"; do out=$a; done
printf '\037\165\010\325\037\207\010\325' > "$out"
exit 0
EOF
chmod +x "$ft/objcopy"
cat > "$ft/objdump" <<'EOF'
#!/bin/sh
for a in "$@"; do
    case "$a" in
    *entry-colour*)
        cat <<'INNER'
0000000000000000 <pa1q_handoff>:
   0: 528a8bd4 mov w10, #0x3456
   4: 72a7f8a1 movk w10, #0xff12, lsl #16
INNER
        exit 0 ;;
    *enter.o*)
        cat <<'INNER'
0000000000000000 <pa1q_enter>:
   0: d5110000 msr ttbr0_el1, x0
   4: d5380009 mrs x9, tcr_el1
   8: 92401d29 and x9, x9, #0xffffffffffffffc0
   c: aa0103e9 orr x9, x9, x1
  10: d5114a09 msr tcr_el1, x9
  14: d5033fdf isb
  18: d508871f tlbi vmalle1
  1c: d5033f9f dsb sy
  20: d5033fdf isb
  24: aa0203e9 mov x9, x2
  28: a8c97be0 ldp x0, x1, [x9]
  2c: a8d17be2 ldp x2, x3, [x9, #16]
  30: a8e57be4 ldp x4, x5, [x9, #32]
  34: f9400326 ldr x6, [x9, #48]
  38: f9400be7 ldr x7, [x9, #56]
  3c: aa0603fe mov sp, x6
  40: d61f00e0 br x7
INNER
        exit 0 ;;
    esac
done
for a in "$@"; do
    if [ "$a" = "-h" ]; then
        printf 'stub.elf: file format elf64-littleaarch64\n\nSections:\nIdx Name Size VMA LMA File off Algn\n  0 .stub 00000008 0000000000000000 0000000000000000 00001000 2**3\n'
        exit 0
    fi
done
cat <<'INNER'
stub.elf: file format elf64-littleaarch64

0000000000000000 <pa1q_handoff>:
   0: d508751f ic ialluis
   4: d5033f9f dsb sy
   8: d5033fdf isb
   c: d5114000 msr sctlr_el1, x0
  10: d508871f tlbi vmalle1
  14: d5033f9f dsb sy
  18: d5033fdf isb
  1c: 910003e9 mov x9, #0x800
  20: f2a9c109 movk x9, #0x3050, lsl #16
  24: d3481d4a ubfx x10, x10, #16, #4
  28: d538000a mrs x10, ctr_el0
  2c: 92401d29 and x9, x9, #0xfffffffffffffff8
  30: aa0003e9 mov x9, spur
  34: 529b884a mov w10, spurcolour
  38: ca010109 bic x8, x8, x11
  3c: 8b0a0108 add x8, x8, x10
  40: eb090109 cmp x8, x9
  44: aa0403e8 mov x8, x4
  48: 91001469 add x9, x4, x5, lsr #4
  4c: 1000009e adr x30, 3c <pa1q_clean>
  50: 14000006 b 10 <pa1q_clean>
  54: b4000063 cbz x3, 50 <pa1q_clean>
  58: aa0203e8 mov x8, x2
  5c: 91002469 add x9, x2, x3
  60: 1000015e adr x30, 50 <pa1q_clean>
  64: 1400000a b 20 <pa1q_clean>
  68: b4000034 cbz x4, 3c <pa1q_clean>
  6c: b40000c9 cbz x9, 3c <pa1q_clean>
  70: 540006ac b.cc 98 <pa1q_clean>
  74: aa0403eb mov x11, x4
  78: a8c27baa stp w10, w10, [x11], #8
  7c: d280008b mov x11, #0x4
  80: 9ac09c4a lsl x10, x11, x10
  84: d100054b sub x11, x10, #0x1
0000000000000090 <pa1q_clean>:
  90: d50b7e28 dc civac, x8
  94: d5033f9f dsb sy
  98: d5033fdf isb
  9c: d5033f9f dsb sy
  a0: d61f0020 br x1
INNER
exit 0
EOF
chmod +x "$ft/objdump"
export FAKE_SERIAL FAKE_QEMU_EXIT FAKE_QEMU_FAIL_KERNEL
ft_run() { # ft_run <case-name>; FAKE_* preset by caller
    # Bounded like run_meta: real timeout resolved in this (host-PATH)
    # process, env prefixes ride on it into test.sh. test.sh's own
    # per-case `timeout 30` lookup is unaffected (host PATH here).
    rm -rf "$work/ft-out"
    rc=0
    meta_timeout=$(command -v timeout 2>/dev/null || true)
    if [ -n "$meta_timeout" ]; then
        OUT="$work/ft-out" CC="$ft/cc" LD="$ft/ld" OBJCOPY="$ft/objcopy" \
            OBJDUMP="$ft/objdump" QEMU="$ft/qemu" "$meta_timeout" "${TEST_ALL_TIMEOUT:-600}" "$here/test.sh" \
            >"$work/$1.out" 2>"$work/$1.err" || rc=$?
    else
        OUT="$work/ft-out" CC="$ft/cc" LD="$ft/ld" OBJCOPY="$ft/objcopy" \
            OBJDUMP="$ft/objdump" QEMU="$ft/qemu" "$here/test.sh" \
            >"$work/$1.out" 2>"$work/$1.err" || rc=$?
    fi
}

FAKE_SERIAL='PA1Q PASS: all good\n' FAKE_QEMU_EXIT=0 FAKE_QEMU_FAIL_KERNEL= ft_run ftok
[ "$rc" = 0 ] || bad "ftok rc=$rc want 0"
grep_line "$work/ftok.out" "baremetal: pass" || bad "ftok final pass line missing"
n=$(grep -c "pass (qemu exit 0)" "$work/ftok.out")
[ "$n" = 5 ] || bad "ftok cases passed=$n want 5"

FAKE_SERIAL='PA1Q PASS: all good\n' FAKE_QEMU_EXIT=3 FAKE_QEMU_FAIL_KERNEL= ft_run ftexit
[ "$rc" = 1 ] || bad "ftexit rc=$rc want 1 (qemu exit status ignored?)"
grep_line "$work/ftexit.err" "baremetal: FAIL (stub, qemu exit 3)" || bad "ftexit FAIL line wrong/missing"
grep_line "$work/ftexit.err" "baremetal: FAIL" || bad "ftexit final FAIL line missing"

FAKE_SERIAL='no verdict here\n' FAKE_QEMU_EXIT=0 FAKE_QEMU_FAIL_KERNEL= ft_run ftnoanchor
[ "$rc" = 1 ] || bad "ftnoanchor rc=$rc want 1 (PASS anchor dropped?)"
grep_line "$work/ftnoanchor.err" "baremetal: FAIL (stub, qemu exit 0)" || bad "ftnoanchor FAIL line wrong/missing"
grep_line "$work/ftnoanchor.err" "baremetal: FAIL" || bad "ftnoanchor final FAIL line missing"

FAKE_SERIAL='PA1Q PASS: x\nPA1Q FAIL: y\n' FAKE_QEMU_EXIT=0 FAKE_QEMU_FAIL_KERNEL= ft_run ftfail
[ "$rc" = 1 ] || bad "ftfail rc=$rc want 1 (FAIL-line guard dropped?)"
grep_line "$work/ftfail.err" "baremetal: FAIL (stub, qemu exit 0)" || bad "ftfail FAIL line wrong/missing"
grep_line "$work/ftfail.err" "baremetal: FAIL" || bad "ftfail final FAIL line missing"

FAKE_SERIAL='xx PA1Q PASS: x\n' FAKE_QEMU_EXIT=0 FAKE_QEMU_FAIL_KERNEL= ft_run ftunanchored
[ "$rc" = 1 ] || bad "ftunanchored rc=$rc want 1 (PASS anchor ^ dropped?)"
grep_line "$work/ftunanchored.err" "baremetal: FAIL (stub, qemu exit 0)" || bad "ftunanchored FAIL line wrong/missing"
grep_line "$work/ftunanchored.err" "baremetal: FAIL" || bad "ftunanchored final FAIL line missing"

# Only the stub case fails: the other four must still run and pass, and
# the run must still fail overall (fail accumulation, no early exit).
FAKE_SERIAL='PA1Q PASS: x\n' FAKE_QEMU_EXIT=3 FAKE_QEMU_FAIL_KERNEL=pa1q-stub.elf ft_run ftfirst
[ "$rc" = 1 ] || bad "ftfirst rc=$rc want 1 (first failure masked by later passes?)"
n=$(grep -c "pass (qemu exit 0)" "$work/ftfirst.out")
[ "$n" = 4 ] || bad "ftfirst cases passed=$n want 4 (later cases stopped?)"
grep_line "$work/ftfirst.err" "baremetal: FAIL (stub, qemu exit 3)" || bad "ftfirst stub FAIL line wrong/missing"
note "real test.sh fake-qemu done"

if [ "${KEEP_META:-}" != 1 ]; then rm -rf "$work"; fi
if [ "$fail" = 0 ]; then echo "test-all-meta: pass"; else echo "test-all-meta: FAIL" >&2; exit 1; fi
