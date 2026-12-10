#!/bin/sh
# Host test of injector/run.sh's readback proof, with a fake adb. It drives the
# real script through a jump, a reboot and a fetched region, and checks that a
# painted frame passes while an unchanged frame, the stub's bar and a jump with
# no reboot are refused. The headless cases do the same for the embedded panic
# log: a fresh panic decodes, an unchanged region and a region with no header
# are refused. No device, but the same shell code the phone run executes.
#
#   ./test-run.sh
#
# OUT names the build directory (default out/).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
work=$out/run-test
rm -rf "$work"
mkdir -p "$work/fakebin" "$work/state"

# A fake adb: answers the boot id, records the jump, and renders the peek hex
# lines the module would print. Each peek is served from a state file for the
# frame or the panic region, before or after the jump, so the test controls the
# exact bytes run.sh sees.
fake=$work/fakebin/adb
cat >"$fake" <<'EOF'
#!/bin/sh
state=${FAKE_STATE:?}
fb=$((FAKE_FB))
panic=$((FAKE_PANIC))
panic_size=$((FAKE_PANIC_SIZE))
which=before
if [ -f "$state/jumped" ]; then
    which=after
fi

if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
[ "$1" = push ] && {
    [ -f "$state/fail_push" ] && exit 1
    exit 0
}

[ "$1" = shell ] || exit 2
case $2 in
"su -c 'dmesg -C; insmod /data/local/tmp/pa1q_handoff.ko; dmesg'")
    echo "[    0.000001] pa1q: init go=0 bar=0 kick=0 image 0 bytes adt 0 bytes"
    printf '[    0.000002] pa1q: ramoops %x+%x\n' "$((FAKE_RAMOOPS))" "$((FAKE_RAMOOPS_SIZE))"
    exit 0 ;;
"su -c id")
    if [ -f "$state/jumped" ] && [ -f "$state/su_lag" ]; then
        rm -f "$state/su_lag"
        exit 1
    fi
    echo "uid=0(root) gid=0(root)"
    exit 0 ;;
"cat /proc/sys/kernel/random/boot_id")
    if [ "$which" = after ] && [ "$(cat "$state/reboot" 2>/dev/null)" = yes ]; then
        echo boot-b
    else
        cat "$state/boot_id"
    fi
    exit 0 ;;
su\ -c\ \'sh\ -s\')
    while IFS= read -r line; do
        case $line in
        insmod\ *)
            at=; n=
            for word in $line; do
                case $word in
                peek=*) at=${word#peek=} ;;
                peek_bytes=*) n=${word#peek_bytes=} ;;
                esac
            done
            [ -n "$at" ] && [ -n "$n" ] || continue
            if [ $((at)) -ge "$panic" ] && [ $((at)) -lt $((panic + panic_size)) ]; then
                file=$state/panic_$which
                skip=$((at - panic))
            else
                file=$state/frame_$which
                skip=$((at - fb))
            fi
            # The real peek path prints its header line before the data
            # lines (handoff.c peek block); fetch validates chunk headers
            # now, so the fake must print one or every painted run refuses.
            printf '[    0.000001] pa1q: peek %x+%s\n' "$((at))" "$n"
            xxd -p -s "$skip" -l "$n" "$file" | tr -d '\n' |
                awk -v n="$n" '{
                    for (off = 0; off < n; off += 32)
                        printf "[    0.000001] pa1q: %04x: %s\n", off, substr($0, off * 2 + 1, 64)
                }'
            ;;
        esac
    done
    exit 0 ;;
*--go*)
    if [ -f "$state/fail_jump" ]; then
        # A loader refusal before the branch: the phone is still alive and
        # su propagates the loader's exit code (1), never adb's 255.
        exit 1
    fi
    : >"$state/jumped"
    # adb exits 255 when the jump takes the device off the bus; a zero exit
    # is the loader returning, which run.sh must not read as success.
    exit 255 ;;
esac
exit 0
EOF
chmod +x "$fake"

# The script checks its inputs exist; these are never read by the fake.
for f in loader adt module; do
    : >"$work/$f"
done
printf 'embedded-panic-log-size\0' >"$work/kernel"
# A real ADT fixture for the discovery cases: run.sh reads the tree pram size
# from it (0x80000, as $panic_size below), so the empty $work/adt above is
# only for cases that name PANIC+PANIC_SIZE deliberately.
cc=${CC:-cc}
"$cc" -std=c11 -O2 -I"$here/../adt" -I"$here/../window" -o "$work/adtgen" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c" "$here/../adt/gen.c" ||
    { echo "run-test: cannot build the ADT fixture generator" >&2; exit 1; }
"$work/adtgen" --output "$work/adt.fixture" --memory 0x10000000 --cpus 8 \
    --panic-log 0xa1b80000 --panic-log-size 0x80000 \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f ||
    { echo "run-test: cannot build the ADT fixture" >&2; exit 1; }

frame=65536
panic=0xa1b80000
panic_size=$((0x80000))

zeros() {
    dd if=/dev/zero of="$1" bs=1 count="$2" 2>/dev/null
}

# Little-endian u32, the same bytes panic-log.sh reads.
le32() {
    printf "\\$(printf %03o $(($1 & 255)))\\$(printf %03o $((($1 >> 8) & 255)))\\$(printf %03o $((($1 >> 16) & 255)))\\$(printf %03o $((($1 >> 24) & 255)))"
}

# A valid embedded panic header with `text` at its log offset.
make_panic() {
    file=$1 text=$2
    zeros "$file" "$panic_size"
    {
        le32 $((0x46554e4b))       # magic
        le32 0                     # crc
        le32 5                     # version
        le32 0                     # flags, low half
        le32 0                     # flags, high half
        le32 169                   # log offset
        le32 "${#text}"            # log length
        le32 0                     # stackshot offset
        le32 0                     # stackshot length
        le32 0                     # other offset
        le32 0                     # other length
    } | dd of="$file" conv=notrunc 2>/dev/null
    printf '%s' "$text" | dd of="$file" bs=1 seek=169 conv=notrunc 2>/dev/null
}

# frame_FILE MODE writes the frame bytes served after the jump.
make_frame() {
    file=$1 mode=$2
    zeros "$file" "$frame"
    case $mode in
    painted) printf '\000\000\000\377' | dd of="$file" conv=notrunc 2>/dev/null ;;
    bar) printf '\126\064\022\377' | dd of="$file" conv=notrunc 2>/dev/null ;;
    esac
}

run_case() {
    name=$1 mode=$2 reboot=$3 expect=$4 want=$5 failpush=${6:-no} failjump=${7:-no}
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf 'boot-a\n' >"$work/state/boot_id"
    printf '%s\n' "$reboot" >"$work/state/reboot"
    : >"$work/state/su_lag"
    zeros "$work/state/frame_before" "$frame"
    make_frame "$work/state/frame_after" "$mode"
    [ "$failpush" = no ] || : >"$work/state/fail_push"
    [ "$failjump" = no ] || : >"$work/state/fail_jump"

    rc=0
    PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" \
        PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
        FB=0xa1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
        "$here/run.sh" >"$work/$name.log" 2>&1 || rc=$?

    check "$name" "$expect" "$want" "$rc" "$work/run/screen.before"
}

run_headless() {
    name=$1 kind=$2 expect=$3 want=$4
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf 'boot-a\n' >"$work/state/boot_id"
    printf 'yes\n' >"$work/state/reboot"
    : >"$work/state/su_lag"
    zeros "$work/state/frame_before" "$frame"
    zeros "$work/state/frame_after" "$frame"
    zeros "$work/state/panic_before" "$panic_size"
    case $kind in
    valid) make_panic "$work/state/panic_after" "panic: xnu verifier" ;;
    unchanged) zeros "$work/state/panic_after" "$panic_size" ;;
    bogus) zeros "$work/state/panic_after" "$panic_size"
           printf 'not a panic' | dd of="$work/state/panic_after" bs=1 seek=169 conv=notrunc 2>/dev/null ;;
    esac

    rc=0
    PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" \
        PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
        FB=0xa1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
        "$here/run.sh" --headless >"$work/$name.log" 2>&1 || rc=$?

    check "$name" "$expect" "$want" "$rc" "$work/run/panic.before"
}

# The discovered-mailbox case: PANIC unset, so run.sh learns the address
# from the module's ramoops line (a slice far from the old placeholder)
# and peeks there. FAKE_PANIC moves with it, as the real region would.
run_headless_ramoops() {
    name=$1 kind=$2 expect=$3 want=$4
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf 'boot-a\n' >"$work/state/boot_id"
    printf 'yes\n' >"$work/state/reboot"
    : >"$work/state/su_lag"
    zeros "$work/state/frame_before" "$frame"
    zeros "$work/state/frame_after" "$frame"
    zeros "$work/state/panic_before" "$panic_size"
    make_panic "$work/state/panic_after" "panic: xnu verifier"

    rc=0
    PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_PANIC=0x880b02000 FAKE_PANIC_SIZE="$panic_size" \
        FAKE_RAMOOPS=0x880b02000 FAKE_RAMOOPS_SIZE=0x200000 \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt.fixture" \
        MODULE="$work/module" OUT="$work/run" \
        FB=0xa1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
        "$here/run.sh" --headless >"$work/$name.log" 2>&1 || rc=$?

    check "$name" "$expect" "$want" "$rc" "$work/run/panic.before"
}

check() {
    name=$1 expect=$2 want=$3 rc=$4 baseline=$5
    if [ "$expect" = ok ] && [ "$rc" -ne 0 ]; then
        echo "run-test: FAIL: $name exited $rc (want 0)" >&2
        sed -n '1,20p' "$work/$name.log" >&2
        return 1
    fi
    if [ "$expect" = fail ] && [ "$rc" -eq 0 ]; then
        echo "run-test: FAIL: $name exited 0 (want a refusal)" >&2
        return 1
    fi
    if ! grep -qF -- "$want" "$work/$name.log"; then
        echo "run-test: FAIL: $name did not say: $want" >&2
        sed -n '1,20p' "$work/$name.log" >&2
        return 1
    fi
    if [ -e "$baseline" ]; then
        echo "run-test: FAIL: $name left its baseline behind" >&2
        return 1
    fi
    echo "run-test: pass: $name ($want)"
}

fail=0
run_case painted painted yes ok "run: done" || fail=1
if ! grep -qF "pitched stride, not packed width*4" "$work/painted.log"; then
    echo "run-test: FAIL: the pitched fixture frame wrote a packed png (packed bgra would skew it)" >&2
    fail=1
else
    echo "run-test: pass: pitched frame keeps raw screen.bin, no packed png"
fi
run_case unchanged unchanged yes fail "no takeover" || fail=1
run_case bar bar yes fail "stub bar" || fail=1
run_case no-reboot painted no fail "did not reboot" || fail=1
run_case push-fail painted yes fail "cannot push" yes || fail=1
# A loader refusal before the branch exits 1 through su, not adb's 255: it
# must fail by name at the jump, never read as a takeover (--screen exited 0).
run_case jump-fail painted yes fail "before the branch" no yes || fail=1
run_headless panic valid ok "panic: xnu verifier" || fail=1
run_headless unchanged unchanged fail "unchanged from before the jump" || fail=1
run_headless bogus bogus fail "holds no panic" || fail=1
run_headless_ramoops ramoops valid ok "panic: xnu verifier" || fail=1

# A kernel built without the DT panic region keeps no embedded log, so a
# headless jump would panic into a mailbox nothing fills. Refuse it before
# anything is pushed.
badk_rc=0
: >"$work/kernel.bad"
PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
    CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel.bad" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
    "$here/run.sh" --headless >"$work/badkernel.log" 2>&1 || badk_rc=$?
if [ "$badk_rc" -eq 0 ] || ! grep -qF "has no DT panic region" "$work/badkernel.log"; then
    echo "run-test: FAIL: a kernel without DT panic region gave rc=$badk_rc (want refusal)" >&2
    sed -n '1,10p' "$work/badkernel.log" >&2
    fail=1
else
    echo "run-test: pass: kernel without DT panic region refused"
fi

# Discovery fetches the tree pram size (0x80000 in the fixture). A PANIC_SIZE
# below it would fetch a prefix of the panic XNU mapped and lose the rest,
# so it is refused before anything is pushed.
small_rc=0
PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
    CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt.fixture" \
    MODULE="$work/module" OUT="$work/run" PANIC_SIZE=0x40000 \
    FB=0xa1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
    "$here/run.sh" --headless >"$work/smallpanic.log" 2>&1 || small_rc=$?
if [ "$small_rc" -eq 0 ] || ! grep -qF "smaller than the tree pram size" "$work/smallpanic.log"; then
    echo "run-test: FAIL: PANIC_SIZE below the tree pram size gave rc=$small_rc (want refusal)" >&2
    sed -n '1,10p' "$work/smallpanic.log" >&2
    fail=1
else
    echo "run-test: pass: PANIC_SIZE below the tree pram size refused"
fi

# The same refusal with a leading-zero decimal: 080000 is decimal 80000 to
# fetch.sh, but unnormalized it is invalid octal to shell arithmetic and
# used to abort with a dash error instead of this refusal.
small_rc=0
PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
    CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt.fixture" \
    MODULE="$work/module" OUT="$work/run" PANIC_SIZE=080000 \
    FB=0xa1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
    "$here/run.sh" --headless >"$work/smallpanic0.log" 2>&1 || small_rc=$?
if [ "$small_rc" -eq 0 ] || ! grep -qF "smaller than the tree pram size" "$work/smallpanic0.log"; then
    echo "run-test: FAIL: PANIC_SIZE=080000 gave rc=$small_rc (want the smaller-than-tree refusal)" >&2
    sed -n '1,10p' "$work/smallpanic0.log" >&2
    fail=1
else
    echo "run-test: pass: PANIC_SIZE=080000 refused as decimal below tree size"
fi

# A geometry whose height*fb_row wraps shell arithmetic must be refused before
# --plan prints it: the old code printed a fetch of 0 bytes for this run.
geom_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB_ROW=4 H=4611686018427387904 W=64 WAIT=3 \
    "$here/run.sh" --plan >"$work/geom.log" 2>&1 || geom_rc=$?
if [ "$geom_rc" -ne 2 ] || ! grep -qF "at most five digits" "$work/geom.log"; then
    echo "run-test: FAIL: a wrapping geometry gave rc=$geom_rc (want 2 with the digit bound)" >&2
    sed -n '1,10p' "$work/geom.log" >&2
    fail=1
else
    echo "run-test: pass: wrapping geometry refused at the digit bound"
fi

# --screen with the spare window spelled as bare hex (no 0x) must still be
# refused: $((fb)) on a bare a1500000 evaluates the variable (0), so the old
# comparison never fired and the run painted a buffer the panel does not scan.
screen_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=a1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
    "$here/run.sh" --screen --plan >"$work/screenfb.log" 2>&1 || screen_rc=$?
if [ "$screen_rc" -ne 2 ] || ! grep -qF "does not scan" "$work/screenfb.log"; then
    echo "run-test: FAIL: --screen with bare-hex FB gave rc=$screen_rc (want 2 with the scan warning)" >&2
    sed -n '1,10p' "$work/screenfb.log" >&2
    fail=1
else
    echo "run-test: pass: --screen with bare-hex FB refused"
fi

# A painted readback with no FB= named peeks the default slice inside the
# ADSP firmware image -- the blind peek that kills the phone. Refuse it
# before anything is pushed; --headless (ramoops) and --screen need no peek.
fbdefault_rc=0
PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
    CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB_ROW=4096 H=16 W=64 WAIT=3 \
    "$here/run.sh" >"$work/fbdefault.log" 2>&1 || fbdefault_rc=$?
if [ "$fbdefault_rc" -ne 2 ] || ! grep -qF "blind peek" "$work/fbdefault.log"; then
    echo "run-test: FAIL: default FB gave rc=$fbdefault_rc (want 2 with the blind-peek refusal)" >&2
    sed -n '1,10p' "$work/fbdefault.log" >&2
    fail=1
else
    echo "run-test: pass: default FB blind peek refused"
fi

# A WAIT with more digits than int64 makes the reboot-wait loop's `[` test
# error out (rc 2, false), so after a real jump the loop never ran and the
# readback was skipped as "did not reboot". Refuse it at the parser instead.
wait_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=99999999999999999999 \
    "$here/run.sh" --plan >"$work/wait.log" 2>&1 || wait_rc=$?
if [ "$wait_rc" -ne 2 ] || ! grep -qF "WAIT must be at most five digits" "$work/wait.log"; then
    echo "run-test: FAIL: huge WAIT gave rc=$wait_rc (want 2 with the WAIT bound)" >&2
    sed -n '1,10p' "$work/wait.log" >&2
    fail=1
else
    echo "run-test: pass: huge WAIT refused"
fi

# WAIT=0 passes every digit check, jumps, and then polls zero times: the
# readback loop never runs. Refuse it before a plan can be printed.
waitzero_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=0 \
    "$here/run.sh" --plan >"$work/waitzero.log" 2>&1 || waitzero_rc=$?
if [ "$waitzero_rc" -ne 2 ] || ! grep -qF "WAIT must be positive" "$work/waitzero.log"; then
    echo "run-test: FAIL: WAIT=0 gave rc=$waitzero_rc (want 2 with the positive bound)" >&2
    fail=1
else
    echo "run-test: pass: WAIT=0 refused"
fi

# Zero geometry selects a module default the shell fetch size (H*FB_ROW)
# does not follow, so the refusal belongs before the jump, not at the
# post-jump fetch. Each named knob must refuse on its own.
for geom in 'W=0' 'H=0' 'FB_ROW=0'; do
    zero_rc=0
    env CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
        WAIT=3 FB=0xa1500000 "$geom" \
        "$here/run.sh" --plan >"$work/zero.log" 2>&1 || zero_rc=$?
    if [ "$zero_rc" -ne 2 ] || ! grep -qF "must be positive" "$work/zero.log"; then
        echo "run-test: FAIL: $geom gave rc=$zero_rc (want 2 with the positive bound)" >&2
        sed -n '1,5p' "$work/zero.log" >&2
        fail=1
    else
        echo "run-test: pass: $geom refused"
    fi
done

# A frame smaller than the 32768-byte baseline head can never compare
# equal to it, so the unchanged-proof would pass vacuously after a jump.
small_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=4 H=16 W=64 WAIT=3 \
    "$here/run.sh" --plan >"$work/small.log" 2>&1 || small_rc=$?
if [ "$small_rc" -ne 2 ] || ! grep -qF "smaller than the 32768-byte baseline" "$work/small.log"; then
    echo "run-test: FAIL: a sub-baseline frame gave rc=$small_rc (want 2 with the baseline bound)" >&2
    fail=1
else
    echo "run-test: pass: sub-baseline frame refused"
fi

# Geometry the digit bound lets through but the module itself refuses
# (BAD_GEOMETRY after push+baseline, depth refused by pa1qgo on the phone)
# must refuse here instead, each on its own named bound.
for geom in 'W=20000 FB_ROW=4352 H=1470|exceed the module maxima' \
            'W=1088 FB_ROW=4000 H=1470|smaller than W*4' \
            'W=1088 FB_ROW=4354 H=1470|not a whole number of pixels' \
            'DEPTH=16|DEPTH must be 32'; do
    want=${geom##*|}
    env CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
        WAIT=3 FB=0xa1500000 W=1088 H=1470 FB_ROW=4352 ${geom%|*} \
        "$here/run.sh" --plan >"$work/geom2.log" 2>&1 || geom2_rc=$?
    geom2_rc=${geom2_rc:-0}
    if [ "$geom2_rc" -ne 2 ] || ! grep -qF "$want" "$work/geom2.log"; then
        echo "run-test: FAIL: $geom gave rc=$geom2_rc (want 2 with '$want')" >&2
        sed -n '1,5p' "$work/geom2.log" >&2
        fail=1
    else
        echo "run-test: pass: $geom refused"
    fi
    geom2_rc=0
done

# A missing board package must refuse, not invent a bare -v jump behind a
# warning: CMDLINE=-v is the deliberate spelling of that experiment.
board_rc=0
PA1Q_DEVICE="$work/no-such-device" \
    LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 FB=0xa1500000 \
    "$here/run.sh" --plan >"$work/board.log" 2>&1 || board_rc=$?
if [ "$board_rc" -ne 1 ] || ! grep -qF "no board package" "$work/board.log"; then
    echo "run-test: FAIL: a missing board package gave rc=$board_rc (want 1 with the board refusal)" >&2
    sed -n '1,5p' "$work/board.log" >&2
    fail=1
else
    echo "run-test: pass: missing board package refused (no invented -v)"
fi

# Bare-hex FB must reach the loader as 0x hex: strtoul base 0 stops at the
# leading letter, and fetch.sh reads the same spelling as hex, so without
# normalization the two consumers name different addresses.
bare_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=a1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
    "$here/run.sh" --plan >"$work/bare.log" 2>&1 || bare_rc=$?
if [ "$bare_rc" -ne 0 ] || ! grep -qF -- "--fb 0xa1500000" "$work/bare.log"; then
    echo "run-test: FAIL: bare FB gave rc=$bare_rc (want --fb 0xa1500000 in the plan)" >&2
    fail=1
else
    echo "run-test: pass: bare FB normalized to 0x for the loader"
fi

# The same for FB_VA: 0100 must not reach the loader's base-0 parser as
# octal 64 while the shell reads it as hex 256.
bareva_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB_PID=123 FB_VA=0100 FB_ROW=4096 H=16 W=64 WAIT=3 \
    "$here/run.sh" --screen --plan >"$work/bareva.log" 2>&1 || bareva_rc=$?
if [ "$bareva_rc" -ne 0 ] || ! grep -qF -- "--fb-va 0x0100" "$work/bareva.log"; then
    echo "run-test: FAIL: bare FB_VA gave rc=$bareva_rc (want --fb-va 0x0100 in the plan)" >&2
    fail=1
else
    echo "run-test: pass: bare FB_VA normalized to 0x for the loader"
fi

# A long zero-padded hex PANIC_SIZE is the same size fetch.sh accepts;
# the length bound must count significant digits, not leading zeros.
longzero_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 \
    PANIC_SIZE=0x0000000000000000080000 \
    "$here/run.sh" --headless --plan >"$work/longzero.log" 2>&1 || longzero_rc=$?
if [ "$longzero_rc" -ne 0 ] || ! grep -qF "0xa1b80000 0x80000" "$work/longzero.log"; then
    echo "run-test: FAIL: zero-padded PANIC_SIZE gave rc=$longzero_rc (want the stripped 0x80000 in the plan)" >&2
    fail=1
else
    echo "run-test: pass: zero-padded hex PANIC_SIZE stripped before the length bound"
fi

# WDT is passed on like every other decimal: a leading zero must not reach
# pa1qgo, where an octal-reading parser would turn 08 into an error or 0.
wdt_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 WDT=08 \
    "$here/run.sh" --plan >"$work/wdt.log" 2>&1 || wdt_rc=$?
if [ "$wdt_rc" -ne 0 ] || ! grep -qF -- "--wdt 8" "$work/wdt.log"; then
    echo "run-test: FAIL: WDT=08 gave rc=$wdt_rc (want --wdt 8 in the plan)" >&2
    sed -n '1,10p' "$work/wdt.log" >&2
    fail=1
else
    echo "run-test: pass: WDT leading zero stripped"
fi

# KLN rides inside the su -c string the device shell re-parses, and grep
# validates one line at a time: a KLN whose first line is a well-formed pair
# but which carries a second line passes the regex and puts a newline -- a
# command separator -- into the jump command on the phone.
kln_rc=0
KLN=$(printf -- '--kln-idmap 0x1\nid') CMDLINE=-v LOADER="$work/loader" \
    KERNEL="$work/kernel" ADT="$work/adt" MODULE="$work/module" \
    OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/kln.log" 2>&1 || kln_rc=$?
if [ "$kln_rc" -ne 2 ] || ! grep -qF "KLN must not contain" "$work/kln.log"; then
    echo "run-test: FAIL: a KLN with a newline gave rc=$kln_rc (want 2 with the newline refusal)" >&2
    sed -n '1,10p' "$work/kln.log" >&2
    fail=1
else
    echo "run-test: pass: KLN with a newline refused"
fi

# \v, \f and \r are not tabs or newlines, but XNU separates boot args on
# space/tab only (isargsep), so any of them in CMDLINE would ride through the
# module-parameter quoting into a token no consumer matches.
for ws in '\v' '\f' '\r'; do
    cmd_rc=0
    # shellcheck disable=SC2059
    CMDLINE=$(printf -- "-v${ws}debug=0") LOADER="$work/loader" \
        KERNEL="$work/kernel" ADT="$work/adt" MODULE="$work/module" \
        OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
        "$here/run.sh" --plan >"$work/cmdline.log" 2>&1 || cmd_rc=$?
    if [ "$cmd_rc" -ne 2 ] || ! grep -qF "CMDLINE must not contain" "$work/cmdline.log"; then
        echo "run-test: FAIL: a CMDLINE with $ws gave rc=$cmd_rc (want 2 with the whitespace refusal)" >&2
        sed -n '1,10p' "$work/cmdline.log" >&2
        fail=1
    else
        echo "run-test: pass: CMDLINE with $ws refused"
    fi
done

# A stale adt-check left in adt/out by an older build must not supply
# pram.reg: run.sh reads the region from whatever binary happens to sit
# there, so a checker built from pre-edit sources would silently name a
# different region than the ADT the phone gets. Rebuild it every run.
stale_rc=0
mkdir -p "$here/../adt/out"
printf '#!/bin/sh\necho "0xdead 0xbeef"\n' >"$here/../adt/out/adt-check"
chmod +x "$here/../adt/out/adt-check"
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" WAIT=3 \
    "$here/run.sh" --plan >"$work/stale.log" 2>&1 || stale_rc=$?
if [ "$stale_rc" -eq 0 ] || ! grep -qF "cannot read pram.reg" "$work/stale.log"; then
    echo "run-test: FAIL: a stale adt-check supplied pram.reg (rc=$stale_rc, want refusal on the empty ADT)" >&2
    sed -n '1,10p' "$work/stale.log" >&2
    fail=1
else
    echo "run-test: pass: stale adt-check rebuilt, not trusted"
fi

# The default module and loader are build products. run.sh cannot rebuild
# them (build.sh needs the phone kernel tree), but it must refuse to push
# ones that are missing or older than their sources instead of jumping with
# yesterday's handoff. Caller-named MODULE=/LOADER= bypass this, as above.
fresh_rc=0
module_default="$here/pa1q_handoff.ko"
# A dummy .ko when the real one is absent (fresh tree): the missing-file
# refusal would otherwise satisfy this check without handoff.c being in
# the freshness list at all.
made_dummy=0
if [ ! -f "$module_default" ]; then
    : >"$module_default"; made_dummy=1
fi
touch -r "$here/handoff.c" "$work/handoff.ref"
touch -d 'next hour' "$here/handoff.c"
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE= OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-module.log" 2>&1 || fresh_rc=$?
touch -r "$work/handoff.ref" "$here/handoff.c"
[ "$made_dummy" = 0 ] || rm -f "$module_default"
fresh_want="pa1q_handoff.ko is older than"
if [ "$fresh_rc" -eq 0 ] || ! grep -qF -- "$fresh_want" "$work/fresh-module.log"; then
    echo "run-test: FAIL: a stale default module gave rc=$fresh_rc (want refusal)" >&2
    sed -n '1,10p' "$work/fresh-module.log" >&2
    fail=1
else
    echo "run-test: pass: stale default module refused"
fi

# The header half of the same check: dpu_kick.h is included by handoff.c
# and dpu_kick.c, so a .ko older than it is stale even with sources untouched.
fresh_rc=0
made_dummy=0
if [ ! -f "$module_default" ]; then
    : >"$module_default"; made_dummy=1
fi
touch -r "$here/dpu_kick.h" "$work/dpu_kick.ref"
touch -d 'next hour' "$here/dpu_kick.h"
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE= OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-header.log" 2>&1 || fresh_rc=$?
touch -r "$work/dpu_kick.ref" "$here/dpu_kick.h"
[ "$made_dummy" = 0 ] || rm -f "$module_default"
fresh_want="pa1q_handoff.ko is older than"
if [ "$fresh_rc" -eq 0 ] || ! grep -qF -- "$fresh_want" "$work/fresh-header.log"; then
    echo "run-test: FAIL: a module older than dpu_kick.h was accepted (rc=$fresh_rc)" >&2
    sed -n '1,10p' "$work/fresh-header.log" >&2
    fail=1
else
    echo "run-test: pass: module older than dpu_kick.h refused"
fi

fresh_rc=0
loader_default="$here/pa1qgo-static"
made_dummy=0
if [ ! -f "$loader_default" ]; then
    : >"$loader_default"; made_dummy=1
fi
touch -r "$here/go.c" "$work/go.ref"
touch -d 'next hour' "$here/go.c"
CMDLINE=-v LOADER= KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-loader.log" 2>&1 || fresh_rc=$?
touch -r "$work/go.ref" "$here/go.c"
[ "$made_dummy" = 0 ] || rm -f "$loader_default"
fresh_want="pa1qgo-static is older than"
if [ "$fresh_rc" -eq 0 ] || ! grep -qF -- "$fresh_want" "$work/fresh-loader.log"; then
    echo "run-test: FAIL: a stale default loader gave rc=$fresh_rc (want refusal)" >&2
    sed -n '1,10p' "$work/fresh-loader.log" >&2
    fail=1
else
    echo "run-test: pass: stale default loader refused"
fi

# build.sh compiles pa1qgo (flags included), so a loader older than it is
# stale even when go.c and the module are untouched. MODULE is named here,
# so only the loader check can refuse.
fresh_rc=0
made_dummy=0
if [ ! -f "$loader_default" ]; then
    : >"$loader_default"; made_dummy=1
fi
touch -r "$here/build.sh" "$work/build.ref"
touch -d 'next hour' "$here/build.sh"
CMDLINE=-v LOADER= KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-loader-build.log" 2>&1 || fresh_rc=$?
touch -r "$work/build.ref" "$here/build.sh"
[ "$made_dummy" = 0 ] || rm -f "$loader_default"
if [ "$fresh_rc" -eq 0 ] || ! grep -qF -- "$fresh_want" "$work/fresh-loader-build.log"; then
    echo "run-test: FAIL: a stale default loader (build.sh) gave rc=$fresh_rc (want refusal)" >&2
    sed -n '1,10p' "$work/fresh-loader-build.log" >&2
    fail=1
else
    echo "run-test: pass: stale default loader vs build.sh refused"
fi

[ "$fail" = 0 ] || { echo "run-test: FAIL" >&2; exit 1; }
rm -rf "$work"
# A refusal before the readback (here the blind default FB) must not leave
# the previous run's readback files readable as this run's evidence.
mkdir -p "$work/run"
printf 'old panic\n' >"$work/run/panic.txt"
printf 'old\n' >"$work/run/panic.bin"
printf 'old\n' >"$work/run/screen.png"
stale_rc=0
env -u FB -u FB_PID -u FB_VA CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" >"$work/stale-evidence.log" 2>&1 || stale_rc=$?
if [ "$stale_rc" -ne 2 ] || [ -e "$work/run/panic.txt" ] || [ -e "$work/run/panic.bin" ] ||
   [ -e "$work/run/screen.png" ] || ! grep -qF "FB defaults to 0xa1500000" "$work/stale-evidence.log"; then
    echo "run-test: FAIL: a blind-FB refusal left stale evidence (rc=$stale_rc)" >&2
    sed -n '1,10p' "$work/stale-evidence.log" >&2
    fail=1
else
    echo "run-test: pass: a refusal drops the previous run's evidence files"
fi

echo "run-test: pass"
