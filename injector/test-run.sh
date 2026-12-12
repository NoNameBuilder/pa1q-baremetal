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
mkdir -p "$work/fakebin" "$work/state" "$work/device"
# Hermetic board package: the default-cmdline branch must read this fixture,
# never an ambient ~/pa1q-kernel-build/device left by a previous build.
printf '[payload]\nkernel_args = ["serial=0"]\n' >"$work/device/board.toml"
export PA1Q_DEVICE=$work/device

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
    if [ -f "$state/getstate_daemon" ]; then
        printf '* daemon not running; starting now at tcp:5037\n* daemon started successfully\n' >&2
    fi
    [ -f "$state/fail_getstate" ] && exit 1
    if [ -f "$state/getstate_err" ]; then
        echo "error: more than one device/emulator" >&2
        exit 1
    fi
    if [ -f "$state/getstate_word" ]; then
        cat "$state/getstate_word"
        exit 0
    fi
    echo device
    exit 0
fi
[ "$1" = push ] && {
    [ -f "$state/fail_push" ] && exit 1
    printf '%s\n' "$3" >>"$state/pushed"
    printf '%s %s\n' "$2" "$3" >>"$state/pushed_src"
    # Record the device-side size run.sh verifies after the push;
    # trunc_push models an exit-0 push that landed short.
    _sz=$(wc -c <"$2" | tr -d ' ')
    [ -f "$state/trunc_push" ] && _sz=$((_sz / 2))
    case $3 in
    */pa1qgo) _k=pa1qgo ;;
    */pa1q_handoff.ko) _k=pa1q_handoff.ko ;;
    */pa1q-kernel.macho) _k=pa1q-kernel.macho ;;
    */pa1q.adt) _k=pa1q.adt ;;
    *) _k=other ;;
    esac
    printf '%s' "$_sz" >"$state/pushsize_$_k"
    # Pushing the loader resets its mode on the phone: a chmod done
    # before this push does not survive it, so clear the mark.
    case $3 in
    */pa1qgo) rm -f "$state/chmod_done" ;;
    esac
    exit 0
}

# Every staged input must have been pushed (and the loader made executable)
# before the module is asked to peek or jump: deleting one push line from
# run.sh loses bytes on the phone, so the fake refuses the jump instead of
# letting the case pass with three files.
require_staged() {
    [ -f "$state/chmod_done" ] || { echo "fake-adb: loader was not made executable" >&2; exit 2; }
    for dest in /data/local/tmp/pa1qgo /data/local/tmp/pa1q_handoff.ko \
                /data/local/tmp/pa1q-kernel.macho /data/local/tmp/pa1q.adt; do
        grep -qxF "$dest" "$state/pushed" 2>/dev/null ||
            { echo "fake-adb: $dest was never pushed" >&2; exit 2; }
    done
}

[ "$1" = shell ] || exit 2
case $2 in
"wc -c < "*)
    case ${2#wc -c < } in
    */pa1qgo) _k=pa1qgo ;;
    */pa1q_handoff.ko) _k=pa1q_handoff.ko ;;
    */pa1q-kernel.macho) _k=pa1q-kernel.macho ;;
    */pa1q.adt) _k=pa1q.adt ;;
    *) _k=other ;;
    esac
    cat "$state/pushsize_$_k" 2>/dev/null || echo 0
    exit 0 ;;
"chmod 755 /data/local/tmp/pa1qgo")
    [ -f "$state/fail_chmod" ] && exit 1
    : >"$state/chmod_done"
    exit 0 ;;
"su -c 'dmesg -C; insmod /data/local/tmp/pa1q_handoff.ko; dmesg'")
    require_staged
    echo "[    0.000001] pa1q: init go=0 bar=0 kick=0 image 0 bytes adt 0 bytes"
    if [ -f "$state/ramoops_lines" ]; then
        cat "$state/ramoops_lines"
    elif [ ! -f "$state/no_ramoops" ]; then
        printf '[    0.000002] pa1q: ramoops %x+%x\n' "$((FAKE_RAMOOPS))" "$((FAKE_RAMOOPS_SIZE))"
    fi
    exit 0 ;;
"su -c id")
    # Post-jump polls are counted so the root-wait loop's bounds are
    # pinned by call count, not by wall time (sleep is faked below).
    if [ -f "$state/jumped" ]; then
        c=$(cat "$state/su_after" 2>/dev/null || echo 0)
        c=$((c + 1))
        printf '%s' "$c" >"$state/su_after"
        if [ -f "$state/su_lag2" ] && [ "$c" -le 2 ]; then
            exit 1
        fi
    fi
    if [ -f "$state/su_pre_fail" ]; then
        exit 1
    fi
    if [ -f "$state/jumped" ] && [ -f "$state/su_never" ]; then
        exit 1
    fi
    if [ -f "$state/jumped" ] && [ -f "$state/su_lag" ]; then
        rm -f "$state/su_lag"
        exit 1
    fi
    echo "uid=0(root) gid=0(root)"
    exit 0 ;;
"cat /proc/sys/kernel/random/boot_id")
    if [ "$which" = before ] && [ -f "$state/boot_cr" ]; then
        printf '11111111-1111-1111-1111-111111111111\r\n'
        exit 0
    fi
    if [ "$which" = after ] && [ -f "$state/boot_cr_after" ]; then
        printf '11111111-1111-1111-1111-111111111111\r\n'
        exit 0
    fi
    if [ "$which" = before ] && [ -f "$state/boot_garbage_before" ]; then
        printf 'not a boot id\nsecond line\n'
        exit 0
    fi
    if [ "$which" = after ] && [ -f "$state/boot_flip_after" ]; then
        c=$(cat "$state/boot_polls" 2>/dev/null || echo 0)
        c=$((c + 1))
        printf '%s' "$c" >"$state/boot_polls"
        if [ $((c % 2)) -eq 1 ]; then
            echo 22222222-2222-2222-2222-222222222222
        else
            echo 11111111-1111-1111-1111-111111111111
        fi
        exit 0
    fi
    if [ "$which" = after ] && [ -f "$state/empty_boot_after" ]; then
        c=$(cat "$state/boot_polls" 2>/dev/null || echo 0)
        printf '%s' $((c + 1)) >"$state/boot_polls"
        exit 0
    fi
    if [ "$which" = before ] && [ -f "$state/empty_boot_before" ]; then
        exit 0
    fi
    if [ "$which" = after ] && [ "$(cat "$state/reboot" 2>/dev/null)" = yes ]; then
        # boot_on=N: the boot id changes on the Nth post-jump poll, so a
        # wait loop that breaks (or errors) on the first poll is exposed.
        n=$(cat "$state/boot_on" 2>/dev/null || echo 1)
        c=$(cat "$state/boot_polls" 2>/dev/null || echo 0)
        c=$((c + 1))
        printf '%s' "$c" >"$state/boot_polls"
        if [ "$c" -ge "$n" ]; then
            echo 22222222-2222-2222-2222-222222222222
        else
            cat "$state/boot_id"
        fi
    else
        cat "$state/boot_id"
    fi
    exit 0 ;;
su\ -c\ \'sh\ -s\')
    # Transient fetch failure injection: fetch_fail_calls lists the
    # 1-based sh -s call numbers that exit 1 (adb failure, no data), so
    # run.sh's retry wrapper can be pinned attempt by attempt.
    if [ -f "$state/fetch_fail_calls" ]; then
        _fc=$(cat "$state/fetch_calls" 2>/dev/null || echo 0)
        _fc=$((_fc + 1))
        printf '%s' "$_fc" >"$state/fetch_calls"
        for _n in $(cat "$state/fetch_fail_calls"); do
            [ "$_n" = "$_fc" ] && exit 1
        done
    fi
    require_staged
    while IFS= read -r line; do
        case $line in
        insmod\ *)
            at=; n=; _mod=; _i=0
            for word in $line; do
                _i=$((_i + 1))
                [ "$_i" = 2 ] && _mod=$word
                case $word in
                peek=*) at=${word#peek=} ;;
                peek_bytes=*) n=${word#peek_bytes=} ;;
                esac
            done
            printf '%s\n' "$_mod" >>"$state/insmods"
            [ -n "$at" ] && [ -n "$n" ] || continue
            if [ $((at)) -ge "$panic" ] && [ $((at)) -lt $((panic + panic_size)) ]; then
                file=$state/panic_$which
                skip=$((at - panic))
            else
                file=$state/frame_$which
                skip=$((at - fb))
            fi
            # Truncated serve: the header still claims the full count, the
            # data lines stop one line short, as a lost ring tail would.
            ln=$n
            if [ -f "$state/trunc_$which" ]; then
                ln=$((n - 32))
            fi
            # The real peek path prints its header line before the data
            # lines (handoff.c peek block); fetch validates chunk headers
            # now, so the fake must print one or every painted run refuses.
            # dup_after: dmesg -C failed, so every chunk after the first
            # reprints the previous chunk's header and lines verbatim.
            hdr_at=$at; eff_skip=$skip
            if [ -f "$state/dup_after" ] && [ "$skip" -ge 32768 ]; then
                hdr_at=$((at - 32768)); eff_skip=$((skip - 32768))
            fi
            printf '[    0.000001] pa1q: peek %x+%s\n' "$hdr_at" "$n"
            xxd -p -s "$eff_skip" -l "$ln" "$file" | tr -d '\n' |
                awk -v n="$ln" '{
                    for (off = 0; off < n; off += 32)
                        printf "[    0.000001] pa1q: %04x: %s\n", off, substr($0, off * 2 + 1, 64)
                }'
            ;;
        esac
    done
    exit 0 ;;
*--go*)
    printf '%s\n' "$2" >"$state/jump_line"
    require_staged
    if [ -f "$state/fail_jump" ]; then
        # A loader refusal before the branch: the phone is still alive and
        # su propagates the loader's exit code (1), never adb's 255.
        exit 1
    fi
    if [ -f "$state/jump_return0" ]; then
        # The module loaded and returned without branching.
        exit 0
    fi
    if [ -f "$state/jump_exit42" ]; then
        exit 42
    fi
    : >"$state/jumped"
    # adb exits 255 when the jump takes the device off the bus; a zero exit
    # is the loader returning, which run.sh must not read as success.
    exit 255 ;;
esac
exit 0
EOF
chmod +x "$fake"

# A fake sleep: records each requested duration and returns at once, so
# the wait loops are pinned by poll/sleep counts instead of wall time
# (and the default WAIT=150 case does not take 150 s).
cat >"$work/fakebin/sleep" <<'EOF'
#!/bin/sh
printf '%s\n' "${1:-}" >>"${FAKE_STATE:?}/sleeps"
EOF
chmod +x "$work/fakebin/sleep"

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

# Painted fixture geometry, inside the BootProgress limits run.sh refuses
# outside (w>=18, h>=294, pitch>=w*4, pitch%4==0, pitch*h<=64MiB): pitch
# 512 is a pitched stride (packed would be 64*4=256); the frame is
# 384*512=196608 bytes, six 32768-byte peek chunks.
fb_w=64
fb_h=384
fb_row=512
frame=$((fb_h * fb_row))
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
    # Store the real CRC32 over bytes [8,size): a zero crc makes
    # panic-log.sh prepend a mismatch warning line to panic.txt, which
    # shifts the 40-line head pin in the manylines case by one line.
    if _crc=$(python3 -c 'import sys, zlib; print(zlib.crc32(open(sys.argv[1], "rb").read()[8:]))' "$file" 2>/dev/null); then
        le32 "$_crc" | dd of="$file" bs=1 seek=4 conv=notrunc 2>/dev/null
    fi
}

# frame_FILE MODE writes the frame bytes served after the jump.
make_frame() {
    file=$1 mode=$2
    zeros "$file" "$frame"
    case $mode in
    painted) printf '\000\000\000\377' | dd of="$file" conv=notrunc 2>/dev/null ;;
    bar) printf '\126\064\022\377' | dd of="$file" conv=notrunc 2>/dev/null ;;
    # Painted only past the 32768-byte baseline head: the unchanged proof
    # compares that head, so this must still read as unchanged.
    latepaint) printf '\000\000\000\377' | dd of="$file" bs=1 seek=40000 conv=notrunc 2>/dev/null ;;
    esac
}

run_case() {
    name=$1 mode=$2 reboot=$3 expect=$4 want=$5 failpush=${6:-no} failjump=${7:-no} flag=${8:-} extra=${9:-}
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf '11111111-1111-1111-1111-111111111111\n' >"$work/state/boot_id"
    printf '%s\n' "$reboot" >"$work/state/reboot"
    : >"$work/state/su_lag"
    zeros "$work/state/frame_before" "$frame"
    make_frame "$work/state/frame_after" "$mode"
    # The mailbox a never-painted run fetches for diagnosis: a valid panic
    # so the fetch succeeds and its bytes can be checked after the run.
    zeros "$work/state/panic_before" "$panic_size"
    make_panic "$work/state/panic_after" "panic: residual mailbox"
    [ "$failpush" = no ] || : >"$work/state/fail_push"
    [ "$failjump" = no ] || : >"$work/state/fail_jump"
    case $flag in
    fail_getstate) : >"$work/state/fail_getstate" ;;
    getstate_unauth) printf 'unauthorized\n' >"$work/state/getstate_word" ;;
    getstate_multi) : >"$work/state/getstate_err" ;;
    getstate_daemon) : >"$work/state/getstate_daemon" ;;
    magick_fail) : >"$work/state/magick_fail" ;;
    magick_empty) : >"$work/state/magick_empty" ;;
    linux_packed) printf 'PA1QLIN1' >"$work/state/linux.bin"; head -c 4088 /dev/zero >>"$work/state/linux.bin" ;;
    fail_chmod) : >"$work/state/fail_chmod" ;;
    su_pre_fail) : >"$work/state/su_pre_fail" ;;
    empty_boot) : >"$work/state/empty_boot_before" ;;
    su_never) : >"$work/state/su_never" ;;
    return0) : >"$work/state/jump_return0" ;;
    exit42) : >"$work/state/jump_exit42" ;;
    trunc_before) : >"$work/state/trunc_before" ;;
    trunc_after) : >"$work/state/trunc_after" ;;
    boot_on3) printf '3' >"$work/state/boot_on" ;;
    boot_on2) printf '2' >"$work/state/boot_on" ;;
    boot_on5) printf '5' >"$work/state/boot_on" ;;
    fetchfail2) printf '2' >"$work/state/fetch_fail_calls" ;;
    fetchfail234) printf '2 3 4' >"$work/state/fetch_fail_calls" ;;
    su_lag2) : >"$work/state/su_lag2" ;;
    noramoops) : >"$work/state/no_ramoops" ;;
    bothbar) printf '\126\064\022\377' | dd of="$work/state/frame_before" conv=notrunc 2>/dev/null ;;
    bootcr) : >"$work/state/boot_cr" ;;
    bootcr_after) : >"$work/state/boot_cr_after" ;;
    boot_garbage_before) : >"$work/state/boot_garbage_before" ;;
    boot_flip_after) : >"$work/state/boot_flip_after" ;;
    trunc_push) : >"$work/state/trunc_push" ;;
    empty_boot_after) : >"$work/state/empty_boot_after" ;;
    dup_after) : >"$work/state/dup_after" ;;
    esac

    # WAIT=3 unless the case says otherwise: $extra tokens follow, and a
    # waitunset flag drops the assignment entirely (default-WAIT pin).
    waitenv="WAIT=3"
    [ "$flag" = waitunset ] && waitenv=""

    rc=0
    env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" \
        PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
        FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w $waitenv $extra \
        "$here/run.sh" >"$work/$name.log" 2>&1 || rc=$?

    check "$name" "$expect" "$want" "$rc" "$work/run/screen.before"
}

run_headless() {
    name=$1 kind=$2 expect=$3 want=$4 flag=${5:-} extra=${6:-}
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf '11111111-1111-1111-1111-111111111111\n' >"$work/state/boot_id"
    printf 'yes\n' >"$work/state/reboot"
    : >"$work/state/su_lag"
    zeros "$work/state/frame_before" "$frame"
    zeros "$work/state/frame_after" "$frame"
    zeros "$work/state/panic_before" "$panic_size"
    case $kind in
    valid) make_panic "$work/state/panic_after" "panic: xnu verifier" ;;
    # DBGC: Linux pstore zap overwrote magic+version; fields and text survive.
    validdbgc) make_panic "$work/state/panic_after" "panic: xnu verifier"
               le32 $((0x43474244)) | dd of="$work/state/panic_after" conv=notrunc 2>/dev/null ;;
    manylines)
        t="panic: L01"; i=2
        while [ "$i" -le 50 ]; do
            t="$t
L$(printf %02d "$i")"
            i=$((i + 1))
        done
        make_panic "$work/state/panic_after" "$t" ;;
    unchanged) zeros "$work/state/panic_after" "$panic_size" ;;
    bogus) zeros "$work/state/panic_after" "$panic_size"
           printf 'not a panic' | dd of="$work/state/panic_after" bs=1 seek=169 conv=notrunc 2>/dev/null ;;
    esac
    case $flag in
    fail_getstate) : >"$work/state/fail_getstate" ;;
    empty_boot) : >"$work/state/empty_boot_before" ;;
    su_never) : >"$work/state/su_never" ;;
    return0) : >"$work/state/jump_return0" ;;
    exit42) : >"$work/state/jump_exit42" ;;
    trunc_before) : >"$work/state/trunc_before" ;;
    trunc_after) : >"$work/state/trunc_after" ;;
    fetchfail2) printf '2' >"$work/state/fetch_fail_calls" ;;
    fetchfail234) printf '2 3 4' >"$work/state/fetch_fail_calls" ;;
    boot_on3) printf '3' >"$work/state/boot_on" ;;
    # Both regions are valid panics agreeing for the first 512+ bytes and
    # differing only later: the unchanged proof compares the whole region.
    longdiff)
        # Same "panic: " head and text through file byte 512 (169 header +
        # 343 text bytes), differing only after it.
        a336=$(printf 'A%.0s' $(seq 336))
        a257=$(printf 'A%.0s' $(seq 257))
        b257=$(printf 'B%.0s' $(seq 257))
        make_panic "$work/state/panic_before" "panic: $a336$a257"
        make_panic "$work/state/panic_after" "panic: $a336$b257"
        ;;
    esac

    rc=0
    env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" \
        PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
        FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 $extra \
        "$here/run.sh" --headless >"$work/$name.log" 2>&1 || rc=$?

    check "$name" "$expect" "$want" "$rc" "$work/run/panic.before"
}

# The discovered-mailbox case: PANIC unset, so run.sh learns the address
# from the module's ramoops line (a slice far from the old placeholder)
# and peeks there. FAKE_PANIC moves with it, as the real region would.
run_headless_ramoops() {
    name=$1 kind=$2 expect=$3 want=$4 rmode=${5:-default}
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf '11111111-1111-1111-1111-111111111111\n' >"$work/state/boot_id"
    printf 'yes\n' >"$work/state/reboot"
    : >"$work/state/su_lag"
    zeros "$work/state/frame_before" "$frame"
    zeros "$work/state/frame_after" "$frame"
    zeros "$work/state/panic_before" "$panic_size"
    make_panic "$work/state/panic_after" "panic: xnu verifier"
    ram_size=0x200000
    case $rmode in
    # Two ramoops lines: only the last names the region to fetch.
    double) printf '[    0.000002] pa1q: ramoops 88000000+200000\n[    0.000003] pa1q: ramoops 880b02000+200000\n' >"$work/state/ramoops_lines" ;;
    none) : >"$work/state/no_ramoops" ;;
    small) ram_size=0x1000 ;;
    exact) ram_size=0x80000 ;;
    esac

    rc=0
    env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_PANIC=0x880b02000 FAKE_PANIC_SIZE="$panic_size" \
        FAKE_RAMOOPS=0x880b02000 FAKE_RAMOOPS_SIZE=$ram_size \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt.fixture" \
        MODULE="$work/module" OUT="$work/run" \
        FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
        "$here/run.sh" --headless >"$work/$name.log" 2>&1 || rc=$?

    check "$name" "$expect" "$want" "$rc" "$work/run/panic.before"
}

# A painted run at packed geometry inside the BootProgress limits:
# W=64 H=384 pitch 256 is a 98304-byte frame, three 32768 chunks, so the
# mailbox peek count below stays head 1 + frame 3 + mailbox 16 = 20.
# MODE is the frame after the
# jump (bar, unchanged, painted); DISCOVER=1 leaves PANIC unset, so the
# mailbox address must come from the module after the reboot.
run_case_mailbox() {
    name=$1 mode=$2 discover=$3 expect=$4 want=$5
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf '11111111-1111-1111-1111-111111111111\n' >"$work/state/boot_id"
    printf 'yes\n' >"$work/state/reboot"
    : >"$work/state/su_lag"
    _mb_saved_frame=$frame
    frame=98304
    zeros "$work/state/frame_before" "$frame"
    make_frame "$work/state/frame_after" "$mode"
    frame=$_mb_saved_frame
    zeros "$work/state/panic_before" "$panic_size"
    make_panic "$work/state/panic_after" "panic: residual mailbox"

    rc=0
    if [ "$discover" = 1 ]; then
        env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
            FAKE_FB=0xa1500000 FAKE_PANIC=0x880b02000 FAKE_PANIC_SIZE="$panic_size" \
            FAKE_RAMOOPS=0x880b02000 FAKE_RAMOOPS_SIZE=0x200000 \
            LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt.fixture" \
            MODULE="$work/module" OUT="$work/run" \
            FB=0xa1500000 FB_ROW=256 H=384 W=64 WAIT=3 \
            "$here/run.sh" >"$work/$name.log" 2>&1 || rc=$?
    else
        env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
            FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
            LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
            MODULE="$work/module" OUT="$work/run" \
            PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
            FB=0xa1500000 FB_ROW=256 H=384 W=64 WAIT=3 \
            "$here/run.sh" >"$work/$name.log" 2>&1 || rc=$?
    fi

    check "$name" "$expect" "$want" "$rc" "$work/run/screen.before"
}

# NAME LOG: a never-painted run fetched the mailbox before exiting 1.
# The fetch is pinned three ways: the fetched line names panic.bin, the
# file is exactly the mailbox size holding the residual panic text, and
# the peek count grew by the mailbox's 16 chunks (baseline head 1 +
# frame 3 + mailbox 16 = 20 insmods).
check_mailbox_fetched() {
    _mf_name=$1 _mf_log=$2
    if ! grep -qF "fetched panic mailbox -> $work/run/panic.bin" "$work/$_mf_log" ||
       [ "$(wc -c <"$work/run/panic.bin" 2>/dev/null | tr -d ' ')" != "$panic_size" ] ||
       ! grep -a -qF "panic: residual mailbox" "$work/run/panic.bin" 2>/dev/null; then
        echo "run-test: FAIL: $_mf_name did not fetch the panic mailbox to panic.bin" >&2
        sed -n '1,10p' "$work/$_mf_log" >&2
        fail=1
        return
    fi
    echo "run-test: pass: $_mf_name fetched the panic mailbox to panic.bin"
    if [ "$(grep -c . "$work/state/insmods" 2>/dev/null)" != 20 ]; then
        echo "run-test: FAIL: $_mf_name made $(grep -c . "$work/state/insmods" 2>/dev/null) peek insmods (want 20: head 1 + frame 3 + mailbox 16)" >&2
        fail=1
    else
        echo "run-test: pass: $_mf_name mailbox fetch is 16 peek chunks (20 insmods total)"
    fi
}

check() {
    name=$1 expect=$2 want=$3 rc=$4 baseline=$5
    if [ "$expect" = ok ] && [ "$rc" -ne 0 ]; then
        echo "run-test: FAIL: $name exited $rc (want 0)" >&2
        sed -n '1,20p' "$work/$name.log" >&2
        return 1
    fi
    if [ "$expect" = fail ] && [ "$rc" -ne 1 ]; then
        # Every post-plan refusal in run.sh exits 1 by contract; pinning
        # the exact code keeps a stray exit 2 (a validator leaking past
        # the plan gate) from passing as a refusal.
        echo "run-test: FAIL: $name exited $rc (want a refusal rc1)" >&2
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

# A --screen run: no baseline, no readback; the jump status alone decides.
run_watch() {
    name=$1 flag=$2 expect=$3 want=$4
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf '11111111-1111-1111-1111-111111111111\n' >"$work/state/boot_id"
    printf 'yes\n' >"$work/state/reboot"
    : >"$work/state/su_lag"
    zeros "$work/state/frame_before" "$frame"
    zeros "$work/state/frame_after" "$frame"
    case $flag in
    return0) : >"$work/state/jump_return0" ;;
    exit42) : >"$work/state/jump_exit42" ;;
    fail_jump) : >"$work/state/fail_jump" ;;
    emptyboot) : >"$work/state/empty_boot_before" ;;
    esac
    rc=0
    env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" \
        PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
        FB_PID=123 FB_VA=0x10000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
        "$here/run.sh" --screen >"$work/$name.log" 2>&1 || rc=$?
    check "$name" "$expect" "$want" "$rc" "$work/run/screen.before"
}

# expect_plan NAME RC WANT --env... -- run.sh args...
# The env words are split on purpose (plain VAR=value tokens); values that
# need spaces/tabs travel as exported variables on the call line instead.
expect_plan() {
    _name=$1; _wantrc=$2; _want=$3; shift 3
    _envs=""
    while [ "$1" != "--" ]; do _envs="$_envs $1"; shift; done
    shift
    mkdir -p "$work/state"
    _got=0
    env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" \
        PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 $_envs \
        "$here/run.sh" "$@" >"$work/$_name.log" 2>&1 || _got=$?
    if [ "$_got" != "$_wantrc" ]; then
        echo "run-test: FAIL: $_name gave rc=$_got (want $_wantrc)" >&2
        sed -n '1,10p' "$work/$_name.log" >&2
        fail=1
        return
    fi
    if [ -n "$_want" ] && ! grep -qF -- "$_want" "$work/$_name.log"; then
        echo "run-test: FAIL: $_name did not say: $_want" >&2
        sed -n '1,10p' "$work/$_name.log" >&2
        fail=1
        return
    fi
    echo "run-test: pass: $_name"
}

fail=0
run_case painted painted yes ok "run: done" || fail=1
# Round-4 run pins: the closing line is exact (not a substring), and the
# jump names the pushed device paths for image and ADT (go.c loads both
# by name; a machX/pa1q.adt mixup jumps with the wrong file on the phone).
if grep -qxF "run: done" "$work/painted.log"; then
    echo "run-test: pass: the closing line is exactly 'run: done'"
else
    echo "run-test: FAIL: no exact 'run: done' line in the painted log" >&2
    fail=1
fi
if grep -qF -- '--image /data/local/tmp/pa1q-kernel.macho --adt /data/local/tmp/pa1q.adt' "$work/state/jump_line" 2>/dev/null; then
    echo "run-test: pass: the jump line names the pushed image and ADT paths"
else
    echo "run-test: FAIL: the jump line image/ADT paths are wrong: $(cat "$work/state/jump_line" 2>/dev/null)" >&2
    fail=1
fi
# Each push pairs its own source with its destination: swapping the
# module/kernel sources still pushes both destinations, so the pairing
# is asserted by name here (the fake records both words now).
for pair in "$work/loader /data/local/tmp/pa1qgo" \
            "$work/module /data/local/tmp/pa1q_handoff.ko" \
            "$work/kernel /data/local/tmp/pa1q-kernel.macho" \
            "$work/adt /data/local/tmp/pa1q.adt"; do
    if ! grep -qxF "$pair" "$work/state/pushed_src" 2>/dev/null; then
        echo "run-test: FAIL: push pairing missing: $pair" >&2
        fail=1
    fi
done
echo "run-test: pass: every push pairs its source with its destination"
# Every peek insmods the pushed device copy: run_case exports MODULE as
# the host fixture path, so an unprefixed fetch would insmod that path
# on the phone and die there — the recorded words must all be the
# device path.
if [ ! -s "$work/state/insmods" ] ||
   [ "$(grep -cvx '/data/local/tmp/pa1q_handoff.ko' "$work/state/insmods")" != 0 ]; then
    echo "run-test: FAIL: a peek insmodded a non-device module path" >&2
    fail=1
else
    echo "run-test: pass: every peek insmods the pushed device module"
fi
# The recorded jump line pins every argument the loader receives, not just
# the presence of a --go substring: fb spelling, geometry, wdt, the board
# fixture's cmdline and the --go terminator.
if ! grep -qF -- "--fb 0xa1500000 --fb-row $fb_row --fb-width $fb_w --fb-height $fb_h --fb-depth 32 --wdt 0 --cmdline \"serial=0\" --go" "$work/state/jump_line" 2>/dev/null; then
    echo "run-test: FAIL: the painted jump line is wrong: $(cat "$work/state/jump_line" 2>/dev/null)" >&2
    fail=1
else
    echo "run-test: pass: painted jump line carries fb/geometry/wdt/cmdline/--go verbatim"
fi
# Fetched evidence is exactly the requested size, not whatever the fake sent.
if [ "$(wc -c <"$work/run/screen.bin" | tr -d ' ')" != "$frame" ]; then
    echo "run-test: FAIL: painted screen.bin is $(wc -c <"$work/run/screen.bin") bytes, want $frame" >&2
    fail=1
else
    echo "run-test: pass: painted screen.bin has the exact frame size"
fi
if ! grep -qF "pitched stride, not packed width*4" "$work/painted.log"; then
    echo "run-test: FAIL: the pitched fixture frame wrote a packed png (packed bgra would skew it)" >&2
    fail=1
else
    echo "run-test: pass: pitched frame keeps raw screen.bin, no packed png"
fi
# Round-6: the pitched-stride line is exact (stride, packed width and the
# kept file all named), and get-state output is suppressed (no bare
# "device" line reaches the log).
if grep -qxF "run: FB_ROW $fb_row is a pitched stride, not packed width*4 $((fb_w * 4)); keeping pitched $work/run/screen.bin, no png written" "$work/painted.log"; then
    echo "run-test: pass: the pitched-stride line is exact"
else
    echo "run-test: FAIL: no exact pitched-stride line in the painted log" >&2
    fail=1
fi
if grep -qxF "device" "$work/painted.log"; then
    echo "run-test: FAIL: unsuppressed get-state output reached the painted log" >&2
    fail=1
else
    echo "run-test: pass: get-state output is suppressed in a painted run"
fi
if ! grep -qxF "run: framebuffer run: the embedded log is empty by design; the panel is the record" "$work/painted.log"; then
    echo "run-test: FAIL: a painted run did not say its embedded log is empty by design" >&2
    fail=1
else
    echo "run-test: pass: a painted run names the empty embedded log"
fi
run_case unchanged unchanged yes fail "no takeover" || fail=1
run_case bar bar yes fail "stub bar" || fail=1
# The never-painted branches fetch the mailbox before exiting 1, at
# geometry that reaches them: stub bar, unchanged frame, and the same
# stub bar with the address discovered after the reboot.
run_case_mailbox stubfetch bar 0 fail "stub bar" || fail=1
check_mailbox_fetched stubfetch stubfetch.log
run_case_mailbox unchangedfetch unchanged 0 fail "no takeover" || fail=1
check_mailbox_fetched unchangedfetch unchangedfetch.log
run_case_mailbox stubdisc bar 1 fail "stub bar" || fail=1
check_mailbox_fetched stubdisc stubdisc.log
# A painted run that painted never touches the mailbox.
run_case_mailbox paintedok painted 0 ok "run: done" || fail=1
if grep -qF "fetched panic mailbox" "$work/paintedok.log" || [ -e "$work/run/panic.bin" ]; then
    echo "run-test: FAIL: a painted run fetched the panic mailbox" >&2
    fail=1
else
    echo "run-test: pass: a painted run fetches no panic mailbox"
fi
run_case no-reboot painted no fail "did not reboot" || fail=1
run_case push-fail painted yes fail "cannot push" yes || fail=1
# A loader refusal before the branch exits 1 through su, not adb's 255: it
# must fail by name at the jump, never read as a takeover (--screen exited 0).
run_case jump-fail painted yes fail "before the branch" no yes || fail=1
run_headless panic valid ok "panic: xnu verifier" || fail=1
if [ "$(wc -c <"$work/run/panic.bin" | tr -d ' ')" != "$panic_size" ]; then
    echo "run-test: FAIL: panic.bin is $(wc -c <"$work/run/panic.bin") bytes, want $panic_size" >&2
    fail=1
else
    echo "run-test: pass: panic.bin has the exact requested size"
fi
if ! grep -qF "panic-log: version" "$work/run/panic.txt" ||
   ! grep -qF "panic-log: log 169+" "$work/run/panic.txt"; then
    echo "run-test: FAIL: panic.txt carries no panic-log header lines" >&2
    fail=1
else
    echo "run-test: pass: panic.txt carries the panic-log header lines"
fi
# The fixture stores the real CRC32 (make_panic), so the decode is
# CRC-good: no mismatch or unavailable warning rides into panic.txt.
if grep -qF "crc mismatch" "$work/run/panic.txt" ||
   grep -qF "crc check unavailable" "$work/run/panic.txt"; then
    echo "run-test: FAIL: a CRC-good panic.txt carries a crc warning" >&2
    fail=1
else
    echo "run-test: pass: panic.txt is CRC-good (no crc warning)"
fi
# A headless jump carries no framebuffer: the recorded jump line must
# never name --fb (the headless branch of the fb_args selection).
if grep -qF -- "--fb" "$work/state/jump_line" 2>/dev/null; then
    echo "run-test: FAIL: the headless jump line carries --fb: $(cat "$work/state/jump_line")" >&2
    fail=1
else
    echo "run-test: pass: headless jump line carries no --fb"
fi
# Round-6: every insmod in the headless fetch names the pushed device
# module path (fetch_panic must not insmod the host fixture path).
if [ ! -s "$work/state/insmods" ] ||
   [ "$(grep -cvx '/data/local/tmp/pa1q_handoff.ko' "$work/state/insmods")" != 0 ]; then
    echo "run-test: FAIL: a headless fetch insmodded a non-device module path" >&2
    fail=1
else
    echo "run-test: pass: the headless fetch insmods the pushed device module"
fi
run_headless unchanged unchanged fail "unchanged from before the jump" || fail=1
run_headless bogus bogus fail "holds no panic" || fail=1
if [ -s "$work/run/panic.txt" ]; then
    echo "run-test: FAIL: a bogus region left a non-empty panic.txt" >&2
    fail=1
else
    echo "run-test: pass: a bogus region leaves panic.txt empty"
fi
if ! grep -qF "no embedded panic" "$work/bogus.log"; then
    echo "run-test: FAIL: a bogus region did not show the panic-log refusal" >&2
    fail=1
else
    echo "run-test: pass: a bogus region shows why it holds no panic"
fi
run_headless dbgc validdbgc ok "pstore zap" || fail=1
if ! grep -qF "panic-log: log 169+" "$work/run/panic.txt"; then
    echo "run-test: FAIL: a DBGC-zapped region printed no log header" >&2
    fail=1
else
    echo "run-test: pass: a DBGC-zapped region still decodes its log"
fi
run_headless manylines manylines ok "panic: L01" || fail=1
if ! grep -qF "L38" "$work/manylines.log" || grep -qF "L39" "$work/manylines.log"; then
    echo "run-test: FAIL: the panic head is not exactly 40 lines (L38 in, L39 out)" >&2
    fail=1
else
    echo "run-test: pass: the panic head stops at 40 lines"
fi
run_headless_ramoops ramoops valid ok "panic: xnu verifier" || fail=1

# Jump-status and watch paths: a loader that returns (0) or fails with an
# unrelated code (42) never branched; --screen used to exit 0 on both.
run_case loader-return painted yes fail "the loader returned" no no return0 || fail=1
# The loader-return refusal fires at the jump, before any readback:
# the only peek insmod is the pre-jump baseline head, and no fetched
# frame or mailbox may exist for the run.
if [ "$(grep -c . "$work/state/insmods" 2>/dev/null)" != 1 ] ||
   [ -e "$work/run/screen.bin" ] || [ -e "$work/run/panic.bin" ]; then
    echo "run-test: FAIL: the loader-return case fetched after the refused jump" >&2
    fail=1
else
    echo "run-test: pass: a loader that returns fetches nothing past the baseline"
fi
run_case jump-42 painted yes fail "before the branch" no no exit42 || fail=1
run_watch watch-ok ok ok "panic is on the panel" || fail=1
# The watch jump line verbatim: the live-scanout fb spelling, --kick for
# the panel refresh, --go terminator -- and none of the go-only flags
# run.sh never emits (--bar/--trust/--ramdisk/--window/--ram-end).
if ! grep -qF -- "--fb-pid 123 --fb-va 0x10000 --fb-row $fb_row --fb-width $fb_w --fb-height $fb_h --fb-depth 32 --kick --wdt 0 --cmdline \"serial=0\" --go" "$work/state/jump_line" 2>/dev/null; then
    echo "run-test: FAIL: the watch jump line is wrong: $(cat "$work/state/jump_line" 2>/dev/null)" >&2
    fail=1
else
    echo "run-test: pass: watch jump line carries fb-pid/geometry/kick/go verbatim"
fi
for _never in --bar --trust --ramdisk --window --ram-end; do
    if grep -qF -- "$_never" "$work/state/jump_line" 2>/dev/null; then
        echo "run-test: FAIL: the watch jump line carries never-emitted $_never: $(cat "$work/state/jump_line")" >&2
        fail=1
    fi
done
echo "run-test: pass: watch jump line carries no never-emitted go flag"
run_watch watch-return return0 fail "the loader returned" || fail=1
run_watch watch-42 exit42 fail "before the branch" || fail=1
run_watch watch-jumpfail fail_jump fail "before the branch" || fail=1
# A watch run never reads the baseline boot id: with the gate widened to
# always, an empty boot_before would refuse a screen run that must jump.
run_watch watch-emptyboot emptyboot ok "panic is on the panel" || fail=1

# Device polling: each stage's refusal is fatal by name, and the boot-id
# wait loops until the id actually changes (3rd poll here, WAIT=9).
run_case getstate-fail painted yes fail "no device on adb" no no fail_getstate || fail=1
# The preflight precedes every push: a device that never answers must
# not have received the loader, module, kernel or ADT first.
if [ -e "$work/state/pushed" ] || [ -e "$work/state/chmod_done" ]; then
    echo "run-test: FAIL: the getstate-fail case pushed files before the preflight" >&2
    fail=1
else
    echo "run-test: pass: a failed get-state preflight pushes nothing"
fi
# Round-7: an unauthorized device answers get-state rc0 naming the
# state: refuse by that name before any push, never as a Magisk/root
# diagnosis after the plan.
run_case getstate-unauth painted yes fail "adb device state is 'unauthorized'" no no getstate_unauth || fail=1
if [ -e "$work/state/pushed" ] || [ -e "$work/state/chmod_done" ]; then
    echo "run-test: FAIL: the unauthorized case pushed files before the device-state refusal" >&2
    fail=1
else
    echo "run-test: pass: an unauthorized device pushes nothing"
fi
# Several devices fail get-state rc1; adb's own error line is named.
run_case getstate-multi painted yes fail "no device on adb (error: more than one device/emulator)" no no getstate_multi || fail=1
# A cold adb server prints daemon-start lines on get-state's stderr
# and still answers device: the run proceeds and the lines stay out
# of the run log.
run_case getstate-daemon painted yes ok "run: done" no no getstate_daemon || fail=1
if grep -qF "daemon" "$work/getstate-daemon.log"; then
    echo "run-test: FAIL: daemon-start lines reached the run log" >&2
    fail=1
else
    echo "run-test: pass: daemon-start lines stay out of the run log"
fi
# Linux Milestone 1: LINUX=1 stages nothing. The blob (and a raw
# Image's DTB) are freshness-checked by name, then the run refuses
# before any push: the handoff module has no linux/dtb parameters yet.
run_case linuxpacked painted yes fail "linux mode is blocked on the handoff module" no no linux_packed "LINUX=1 LINUX_BLOB=$work/state/linux.bin" || fail=1
if [ -e "$work/state/pushed" ]; then
    echo "run-test: FAIL: the linux gate pushed files before refusing" >&2
    fail=1
else
    echo "run-test: pass: the linux gate pushes nothing"
fi
# The rc2 gates cannot ride run_case (its fail is rc1 by contract):
# direct runs against the state the packed case left behind.
lin_rc=0
env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" LINUX=1 \
    LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" WAIT=3 \
    PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    "$here/run.sh" >"$work/linuxnoenv.log" 2>&1 || lin_rc=$?
if [ "$lin_rc" -eq 2 ] && grep -qF "LINUX=1 needs LINUX_BLOB" "$work/linuxnoenv.log"; then
    echo "run-test: pass: LINUX=1 without LINUX_BLOB refuses rc2 by name"
else
    echo "run-test: FAIL: LINUX=1 without LINUX_BLOB gave rc=$lin_rc (want 2 by name)" >&2
    sed -n '1,10p' "$work/linuxnoenv.log" >&2
    fail=1
fi
head -c 4096 /dev/zero >"$work/state/linux.bin"
lin_rc=0
env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" LINUX=1 \
    LINUX_BLOB="$work/state/linux.bin" \
    LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" WAIT=3 \
    PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    "$here/run.sh" >"$work/linuxraw.log" 2>&1 || lin_rc=$?
if [ "$lin_rc" -eq 2 ] && grep -qF "needs LINUX_DTB" "$work/linuxraw.log"; then
    echo "run-test: pass: a raw linux Image without LINUX_DTB refuses rc2 by name"
else
    echo "run-test: FAIL: a raw linux Image without LINUX_DTB gave rc=$lin_rc (want 2 by name)" >&2
    sed -n '1,10p' "$work/linuxraw.log" >&2
    fail=1
fi
: >"$work/state/linux.bin"
lin_rc=0
env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" LINUX=1 \
    LINUX_BLOB="$work/state/linux.bin" \
    LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" WAIT=3 \
    PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    "$here/run.sh" >"$work/linuxempty.log" 2>&1 || lin_rc=$?
if [ "$lin_rc" -eq 2 ] && grep -qF "is empty; rebuild it first" "$work/linuxempty.log"; then
    echo "run-test: pass: an empty LINUX_BLOB refuses rc2 by name"
else
    echo "run-test: FAIL: an empty LINUX_BLOB gave rc=$lin_rc (want 2 by name)" >&2
    sed -n '1,10p' "$work/linuxempty.log" >&2
    fail=1
fi
run_case emptyboot painted yes fail "cannot read the phone's boot id" no no empty_boot || fail=1
# Garbage is not a boot id either: a banner/multi-line answer must not
# stand as boot_before for a later different line to "reboot" against.
run_case garbageboot painted yes fail "cannot read the phone's boot id" no no boot_garbage_before || fail=1
# A flapping A -> B -> A answer never repeats on the confirm re-read,
# so it is no reboot proof even though B != A once.
run_case bootflip painted yes fail "did not reboot" no no boot_flip_after "WAIT=9" || fail=1
# An exit-0 push that lands short (device size != local size) refuses
# by name instead of jumping on a truncated image.
run_case truncpush painted yes fail "cannot verify push" no no trunc_push || fail=1
run_case sunever painted yes fail "no root shell within" no no su_never || fail=1
# The root-wait bound is >=: with WAIT=3 the loop polls twice after the
# jump (root_wait 0, then 3) and refuses; a > bound polls a third time.
if [ "$(cat "$work/state/su_after" 2>/dev/null)" != 2 ]; then
    echo "run-test: FAIL: the su_never case made $(cat "$work/state/su_after" 2>/dev/null) post-jump su polls (want 2)" >&2
    fail=1
else
    echo "run-test: pass: root-wait bound refuses at exactly WAIT"
fi
# Same >= bound at a wider WAIT: polls at 0, 3, 6, 9, 12 s, then refuses.
run_case sunever12 painted yes fail "no root shell within" no no su_never "WAIT=12" || fail=1
if [ "$(cat "$work/state/su_after" 2>/dev/null)" != 5 ]; then
    echo "run-test: FAIL: the sunever12 case made $(cat "$work/state/su_after" 2>/dev/null) post-jump su polls (want 5)" >&2
    fail=1
else
    echo "run-test: pass: root-wait bound refuses at WAIT=12 after five polls"
fi
run_case boot3 painted yes ok "run: done" no no boot_on3 "WAIT=9" || fail=1
# waited advances 3 s per poll: the third poll lands at 9 s, and every
# sleep the run asked for was 3 s (the fake sleep records them).
if ! grep -qF "phone back after 9s" "$work/boot3.log"; then
    echo "run-test: FAIL: boot3 did not report 'phone back after 9s'" >&2
    fail=1
elif [ "$(grep -cvx '3' "$work/state/sleeps" 2>/dev/null)" != 0 ] ||
     [ "$(grep -c . "$work/state/sleeps" 2>/dev/null)" != 4 ]; then
    echo "run-test: FAIL: boot3 sleeps were not four 3-second waits" >&2
    fail=1
else
    echo "run-test: pass: waited advances 3 s per poll with 3 s sleeps"
fi
# The second poll lands at 6 s: waited is 3 s per poll from the first.
run_case boot2 painted yes ok "run: done" no no boot_on2 "WAIT=9" || fail=1
if ! grep -qF "phone back after 6s" "$work/boot2.log"; then
    echo "run-test: FAIL: boot2 did not report 'phone back after 6s'" >&2
    fail=1
else
    echo "run-test: pass: boot2 reports phone back after 6s"
fi
run_headless hboot3 valid ok "panic: xnu verifier" boot_on3 "WAIT=9" || fail=1
# The reboot-wait bound is <: with WAIT=9 and the boot id never changing
# in range, exactly three polls happen (at 3, 6, 9 s); a <= bound polls
# a fourth time past the deadline.
run_case bootlimit painted yes fail "did not reboot" no no boot_on5 "WAIT=9" || fail=1
if [ "$(cat "$work/state/boot_polls" 2>/dev/null)" != 3 ]; then
    echo "run-test: FAIL: the bootlimit case made $(cat "$work/state/boot_polls" 2>/dev/null) boot polls (want 3)" >&2
    fail=1
else
    echo "run-test: pass: reboot-wait bound polls exactly up to WAIT"
fi
# The default WAIT is 150 s: fifty 3 s polls, named in the refusal.
run_case waitdefault painted no fail "did not reboot within 150s" no no waitunset || fail=1
if [ "$(grep -c . "$work/state/sleeps" 2>/dev/null)" != 50 ]; then
    echo "run-test: FAIL: the default-WAIT case slept $(grep -c . "$work/state/sleeps" 2>/dev/null) times (want 50)" >&2
    fail=1
else
    echo "run-test: pass: default WAIT is 150 s of 3 s polls"
fi
# A root shell appearing only at the WAIT boundary still refuses: the
# bound is checked before the sleep that would reach it, so two failed
# polls with WAIT=3 end the run (su_after stays 2; see sunever above).
run_case rootlag2 painted yes fail "no root shell within 3s" no no su_lag2 || fail=1
if [ "$(cat "$work/state/su_after" 2>/dev/null)" != 2 ]; then
    echo "run-test: FAIL: the rootlag2 case made $(cat "$work/state/su_after" 2>/dev/null) post-jump su polls (want 2)" >&2
    fail=1
fi
# Non-multiple WAIT in the root wait: polls at 0, 3, 6, 8 s (final sleep
# capped at the 2 s remainder), then refuses at exactly WAIT.
run_case rootcap8 painted yes fail "no root shell within 8s" no no su_never "WAIT=8" || fail=1
if [ "$(cat "$work/state/su_after" 2>/dev/null)" != 4 ] ||
   [ "$(tail -3 "$work/state/sleeps" 2>/dev/null | tr '\n' ' ')" != "3 3 2 " ]; then
    echo "run-test: FAIL: the rootcap8 case made $(cat "$work/state/su_after" 2>/dev/null) su polls with sleeps $(tr '\n' ' ' <"$work/state/sleeps" 2>/dev/null) (want 4 polls, root sleeps 3,3,2)" >&2
    fail=1
else
    echo "run-test: pass: WAIT=8 root sleeps cap the final step at the remainder"
fi
# A painted run never insmods for discovery: with no ramoops line on
# offer it still jumps (the discovery gate is headless-only).
run_case paintednoram painted yes ok "run: done" no no noramoops || fail=1
# Round-10: the same with no PANIC preset, so discovery would fire if
# its headless gate were dropped -- a painted run has no ramoops line
# to discover from and must still jump.
run_case painteddisc painted yes ok "run: done" no no noramoops "PANIC= PANIC_SIZE= ADT=$work/adt.fixture" || fail=1

# A root shell that is absent before the jump stops the run at the
# pre-jump check, by name, and nothing is jumped.
run_case supre painted yes fail "no root shell; boot the phone" no no su_pre_fail || fail=1
if [ -e "$work/state/pushed" ] || [ -e "$work/state/chmod_done" ]; then
    echo "run-test: FAIL: the su_pre_fail case pushed files before the preflight" >&2
    fail=1
else
    echo "run-test: pass: a missing pre-jump root shell pushes nothing"
fi
if [ -e "$work/state/jumped" ]; then
    echo "run-test: FAIL: the su_pre_fail case jumped anyway" >&2
    fail=1
else
    echo "run-test: pass: a missing pre-jump root shell never jumps"
fi
# Leading-zero WAIT is decimal-stripped before the reboot-wait loop.
run_case waitlead painted yes ok "run: done" no no "" "WAIT=03" || fail=1
# WAIT=08 is decimal 8, not an octal error: without the strip the loop
# test errors on 08, no poll runs, and the refusal names 08s.
run_case waitdec painted no fail "did not reboot within 8s" no no "" "WAIT=08" || fail=1
# Non-multiple WAIT: the final boot sleep is capped at the remainder
# (3, 3, 2 at WAIT=8), never overshooting to a full 3 s step past it.
if [ "$(cat "$work/state/sleeps" 2>/dev/null | tr '\n' ' ')" != "3 3 2 " ]; then
    echo "run-test: FAIL: WAIT=8 boot sleeps were not capped 3,3,2 (got: $(tr '\n' ' ' <"$work/state/sleeps" 2>/dev/null))" >&2
    fail=1
else
    echo "run-test: pass: WAIT=8 boot sleeps cap the final step at the remainder"
fi
# Headless ignores geometry depth (no frame), FB_VA (no readback guard),
# and an unnamed FB (ramoops is the channel): each exemption by name.
run_headless hdepth valid ok "panic: xnu verifier" "" "DEPTH=16" || fail=1
run_headless hva valid ok "panic: xnu verifier" "" "FB_VA=0x100" || fail=1
run_headless hnofb valid ok "panic: xnu verifier" "" "FB=" || fail=1

# Ramoops discovery: last slice wins, no slice refuses, a slice smaller
# than the tree pram size refuses before the jump.
run_headless_ramoops ramoops2 valid ok "panic: xnu verifier" double || fail=1
run_headless_ramoops ramoopsnone valid fail "named no ramoops region" none || fail=1
run_headless_ramoops ramoopssmall valid fail "smaller than the tree pram size" small || fail=1
# A slice exactly the tree pram size fits (>=, not >).
run_headless_ramoops ramoopsexact valid ok "panic: xnu verifier" exact || fail=1

# Baseline compare semantics: the painted proof compares only the first
# 32768 bytes (paint past the head still reads unchanged), the panic proof
# compares the whole region (a difference past byte 512 is a new panic),
# and unchanged is reported before the stub bar when both hold.
run_case latepaint latepaint yes fail "no takeover" || fail=1
run_case bothbar bar yes fail "no takeover" no no bothbar || fail=1
run_headless longdiff valid ok "panic: AAA" longdiff || fail=1

# Fetch truncation: a short baseline read stops the run before the jump;
# a short post-jump read fails the run instead of decoding stale bytes.
run_headless truncbefore valid fail "cannot read the panic region before the jump" trunc_before || fail=1
run_case truncframe painted yes fail "cannot read the frame before the jump" no no trunc_before || fail=1
run_headless truncafter valid fail "out of order or incomplete" trunc_after || fail=1
if grep -qF "run: done" "$work/truncafter.log"; then
    echo "run-test: FAIL: a truncated post-jump fetch still reported done" >&2
    fail=1
else
    echo "run-test: pass: truncated post-jump fetch never reports done"
fi
run_case truncscreen painted yes fail "out of order or incomplete" no no trunc_after || fail=1
if grep -qF "run: done" "$work/truncscreen.log"; then
    echo "run-test: FAIL: a truncated post-jump frame fetch still reported done" >&2
    fail=1
else
    echo "run-test: pass: truncated post-jump frame fetch never reports done"
fi
# Fetch retry: a transient failure of the post-jump fetch (call 2, after
# the pre-jump baseline on call 1) is retried and the run still passes;
# three failures exhaust the bounded retry and refuse rc1. Painted
# fetch_screen and headless fetch_panic alike.
run_headless hfetchretry valid ok "panic: xnu verifier" fetchfail2 || fail=1
if [ "$(cat "$work/state/fetch_calls" 2>/dev/null)" != 3 ]; then
    echo "run-test: FAIL: the headless fetch-retry case made $(cat "$work/state/fetch_calls" 2>/dev/null) fetch calls (want 3: baseline, failed attempt, retry)" >&2
    fail=1
else
    echo "run-test: pass: a transient headless fetch failure retries to success"
fi
run_case fetchretry painted yes ok "run: done" no no fetchfail2 || fail=1
if [ "$(cat "$work/state/fetch_calls" 2>/dev/null)" != 3 ]; then
    echo "run-test: FAIL: the painted fetch-retry case made $(cat "$work/state/fetch_calls" 2>/dev/null) fetch calls (want 3: baseline, failed attempt, retry)" >&2
    fail=1
else
    echo "run-test: pass: a transient painted fetch failure retries to success"
fi
run_headless hfetchfail valid fail "fetch: the device read failed (adb exit 1)" fetchfail234 || fail=1
if [ "$(cat "$work/state/fetch_calls" 2>/dev/null)" != 4 ]; then
    echo "run-test: FAIL: the headless fetch-exhausted case made $(cat "$work/state/fetch_calls" 2>/dev/null) fetch calls (want 4: baseline + 3 attempts)" >&2
    fail=1
else
    echo "run-test: pass: an exhausted headless fetch retry refuses rc1 after 3 attempts"
fi
run_case fetchfail painted yes fail "fetch: the device read failed (adb exit 1)" no no fetchfail234 || fail=1
if [ "$(cat "$work/state/fetch_calls" 2>/dev/null)" != 4 ]; then
    echo "run-test: FAIL: the painted fetch-exhausted case made $(cat "$work/state/fetch_calls" 2>/dev/null) fetch calls (want 4: baseline + 3 attempts)" >&2
    fail=1
else
    echo "run-test: pass: an exhausted painted fetch retry refuses rc1 after 3 attempts"
fi
# panic-log rc2 (read-fail: a deliberate PANIC_SIZE below the 169-byte
# header) is cannot-decode rc1, never labelled "holds no panic".
run_headless pszsmall valid fail "cannot decode the panic region (panic-log exit 2)" "" "PANIC_SIZE=100" || fail=1
if grep -qF "holds no panic" "$work/pszsmall.log"; then
    echo "run-test: FAIL: a panic-log rc2 was labelled as holding no panic" >&2
    fail=1
else
    echo "run-test: pass: panic-log rc2 refuses as cannot-decode, not holds-no-panic"
fi
# A repeated chunk (dmesg -C failed) is internally in order; only the
# chunk-header walk exposes it.
run_case dupchunk painted yes fail "wrong chunk addresses" no no dup_after || fail=1
# boot_id arriving with a CR (adb shell line endings): stripped on both
# sides, so an unchanged id still reads unchanged and a changed one reads new.
run_case bootcr painted yes ok "run: done" no no bootcr || fail=1
run_case bootcrnoreb painted no fail "did not reboot" no no bootcr || fail=1
# The CR must be stripped on the after side too: an unchanged id with a
# CR still reads unchanged (no false reboot proof).
run_case bootcrafter painted no fail "did not reboot" no no bootcr_after || fail=1
# An empty post-jump answer is not a new boot id: the loop keeps polling
# for the full WAIT (3 polls at WAIT=9), and an all-empty result refuses
# as did-not-reboot (boot id unreadable) instead of passing through as a
# false "phone back" into the root wait.
run_case emptyafter painted yes fail "did not reboot within 9s (boot id unreadable)" no no empty_boot_after "WAIT=9" || fail=1
if [ "$(cat "$work/state/boot_polls" 2>/dev/null)" != 3 ]; then
    echo "run-test: FAIL: an empty boot_after broke the wait early (polls=$(cat "$work/state/boot_polls" 2>/dev/null), want 3)" >&2
    fail=1
else
    echo "run-test: pass: an empty boot_after polls for the full WAIT then refuses did-not-reboot"
fi

# chmod is a staged-input gate of its own: without +x the loader cannot run.
run_case noperm painted yes fail "cannot make /data/local/tmp/pa1qgo executable" no no fail_chmod || fail=1

# A controllable magick for the decode-failure pins below: state files
# magick_fail (partial output, exit 1) and magick_empty (exit 0, no
# output) shape the result; anything else delegates to the real one.
# It lives in its own dir, prepended only by those cases, so the
# no-magick farm case still sees no magick at all.
real_magick=$(command -v magick || true)
if [ -n "$real_magick" ]; then
    mkdir -p "$work/magickbin"
    cat >"$work/magickbin/magick" <<'EOF'
#!/bin/sh
out=
for a in "$@"; do out=$a; done
if [ -n "${FAKE_STATE:-}" ] && [ -f "$FAKE_STATE/magick_fail" ]; then
    printf 'partial-png' >"$out"
    exit 1
fi
if [ -n "${FAKE_STATE:-}" ] && [ -f "$FAKE_STATE/magick_empty" ]; then
    exit 0
fi
exec REALMAGICK "$@"
EOF
    sed -i "s|REALMAGICK|$real_magick|" "$work/magickbin/magick"
    chmod +x "$work/magickbin/magick"
fi

# Packed frame (FB_ROW == W*4): the magick branch runs and no pitched
# warning is printed; the pitched painted case above asserts the opposite.
# H=384 keeps the packed geometry inside the BootProgress limits; the
# fake frame is the packed 384*256=98304 bytes this geometry fetches.
saved_frame=$frame
frame=$((fb_w * 4 * fb_h))
run_case packed painted yes ok "run: done" no no "" "FB_ROW=256 H=$fb_h" || fail=1
if grep -qF "pitched stride, not packed width*4" "$work/packed.log"; then
    echo "run-test: FAIL: a packed frame printed the pitched warning" >&2
    fail=1
elif grep -qF "screen ->" "$work/packed.log" || grep -qF "no magick" "$work/packed.log"; then
    echo "run-test: pass: packed frame takes the magick/no-magick branch, no pitched warning"
else
    echo "run-test: FAIL: a packed frame printed neither the magick nor the no-magick line" >&2
    sed -n '1,10p' "$work/packed.log" >&2
    fail=1
fi
if command -v magick >/dev/null 2>&1; then
    if [ -s "$work/run/screen.png" ]; then
        echo "run-test: pass: packed frame wrote screen.png"
        # The PNG is W x H, not transposed: IHDR width/height are
        # big-endian u32 at offset 16 (64 x 384 in the packed case).
        _dims=$(od -An -tx1 -j 16 -N 8 "$work/run/screen.png" | tr -d ' \n')
        if [ "$_dims" != "0000004000000180" ]; then
            echo "run-test: FAIL: screen.png IHDR dims are $_dims (want 00000040 00000180)" >&2
            fail=1
        else
            echo "run-test: pass: screen.png IHDR dims are 64x384 (not transposed)"
        fi
    else
        echo "run-test: FAIL: packed frame wrote no screen.png" >&2
        fail=1
    fi
fi

# Round-10: without magick anywhere on PATH a packed frame keeps the
# raw frame and prints the decode hint; taking the magick branch
# unconditionally would die 127 under set -e after a successful run.
# The farm mirrors the host PATH minus magick, fakebin stays first.
mkdir -p "$work/nomagbin"
for _dir in /usr/bin /bin /usr/local/bin /usr/sbin /sbin; do
    [ -d "$_dir" ] || continue
    for _tool in "$_dir"/*; do
        [ -e "$_tool" ] || continue
        [ "${_tool##*/}" = magick ] && continue
        ln -sf "$_tool" "$work/nomagbin/${_tool##*/}" 2>/dev/null || true
    done
done
run_case packednomag painted yes ok "run: done" no no "" "PATH=$work/fakebin:$work/nomagbin FB_ROW=256 H=$fb_h" || fail=1
if grep -qF "no magick" "$work/packednomag.log" && [ ! -e "$work/run/screen.png" ]; then
    echo "run-test: pass: a packed frame without magick keeps the raw frame"
else
    echo "run-test: FAIL: a packed frame without magick did not take the no-magick branch" >&2
    sed -n '1,10p' "$work/packednomag.log" >&2
    fail=1
fi

# Round-7: a magick that fails (truncated PNG stream) or exits 0
# writing nothing refuses by name: no partial or empty screen.png is
# left readable as evidence, and the raw frame stays.
if [ -n "$real_magick" ]; then
    run_case magickfail painted yes fail "magick could not decode" no no magick_fail "PATH=$work/magickbin:$work/fakebin:$PATH FB_ROW=256 H=$fb_h" || fail=1
    if [ ! -e "$work/run/screen.png" ] && [ ! -e "$work/run/.screen.tmp.png" ] &&
       [ "$(wc -c <"$work/run/screen.bin" | tr -d ' ')" = "$frame" ]; then
        echo "run-test: pass: a failing magick leaves no png or temp, raw frame kept"
    else
        echo "run-test: FAIL: a failing magick left png/temp behind or lost the raw frame" >&2
        fail=1
    fi
    run_case magickempty painted yes fail "magick could not decode" no no magick_empty "PATH=$work/magickbin:$work/fakebin:$PATH FB_ROW=256 H=$fb_h" || fail=1
    if [ ! -e "$work/run/screen.png" ] && [ ! -e "$work/run/.screen.tmp.png" ]; then
        echo "run-test: pass: an empty magick output publishes no png"
    else
        echo "run-test: FAIL: an empty magick output left a png or temp behind" >&2
        fail=1
    fi
fi

frame=$saved_frame

# A frame whose size is not a whole number of 32768-byte chunks fetches
# exactly H*FB_ROW bytes (1574400 here: H=384 at pitch 4100).
saved_frame=$frame
frame=$((fb_h * 4100))
run_case oddsize painted yes ok "run: done" no no "" "FB_ROW=4100" || fail=1
if [ "$(wc -c <"$work/run/screen.bin" | tr -d ' ')" != "$frame" ]; then
    echo "run-test: FAIL: odd-size screen.bin is $(wc -c <"$work/run/screen.bin") bytes, want $frame" >&2
    fail=1
else
    echo "run-test: pass: odd-size frame fetched at exactly H*FB_ROW bytes"
fi
frame=$saved_frame

# Round-7: the minimal pitched stride (packed width*4 plus one pixel)
# is already pitched: no packed png may be written for any row > W*4.
saved_frame=$frame
frame=$((fb_h * 260))
run_case pitchedmin painted yes ok "run: done" no no "" "FB_ROW=260" || fail=1
if grep -qxF "run: FB_ROW 260 is a pitched stride, not packed width*4 $((fb_w * 4)); keeping pitched $work/run/screen.bin, no png written" "$work/pitchedmin.log" &&
   [ ! -e "$work/run/screen.png" ] &&
   [ "$(wc -c <"$work/run/screen.bin" | tr -d ' ')" = "$frame" ]; then
    echo "run-test: pass: the minimal pitched stride keeps the raw frame, no png"
else
    echo "run-test: FAIL: the minimal pitched stride did not keep the raw frame only" >&2
    fail=1
fi
frame=$saved_frame

# A kernel built without the DT panic region keeps no embedded log, so a
# headless jump would panic into a mailbox nothing fills. Refuse it before
# anything is pushed.
badk_rc=0
: >"$work/kernel.bad"
PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
    CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel.bad" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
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
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --headless >"$work/smallpanic.log" 2>&1 || small_rc=$?
if [ "$small_rc" -ne 1 ] || ! grep -qF "smaller than the tree pram size" "$work/smallpanic.log"; then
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
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --headless >"$work/smallpanic0.log" 2>&1 || small_rc=$?
if [ "$small_rc" -ne 1 ] || ! grep -qF "smaller than the tree pram size" "$work/smallpanic0.log"; then
    echo "run-test: FAIL: PANIC_SIZE=080000 gave rc=$small_rc (want the smaller-than-tree refusal)" >&2
    sed -n '1,10p' "$work/smallpanic0.log" >&2
    fail=1
else
    echo "run-test: pass: PANIC_SIZE=080000 refused as decimal below tree size"
fi

# R5 discovery spellings: uppercase 0X and 0x-less decimal PANIC_SIZE
# reach the same tree-size comparison and reset -- fetch.sh accepts
# every spelling run.sh emits, so the plan fetch size is the tree's.
expect_plan psdisc0xcap 0 "<ramoops-pa> 0x80000" CMDLINE=-v PANIC= PANIC_SIZE=0X80000 ADT=$work/adt.fixture -- --headless --plan
expect_plan psdiscdec 0 "<ramoops-pa> 0x80000" CMDLINE=-v PANIC= PANIC_SIZE=524288 ADT=$work/adt.fixture -- --headless --plan
expect_plan psdisc0xsmall 1 "smaller than the tree pram size" CMDLINE=-v PANIC= PANIC_SIZE=0X40000 ADT=$work/adt.fixture -- --headless --plan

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
    FB=a1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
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
    FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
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
    FB=a1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --plan >"$work/bare.log" 2>&1 || bare_rc=$?
if [ "$bare_rc" -ne 0 ] || ! grep -qF -- "--fb 0xa1500000" "$work/bare.log"; then
    echo "run-test: FAIL: bare FB gave rc=$bare_rc (want --fb 0xa1500000 in the plan)" >&2
    fail=1
else
    echo "run-test: pass: bare FB normalized to 0x for the loader"
fi

# The same for FB_VA: a bare spelling must not reach the loader's base-0
# parser as octal while the shell reads it as hex. The value is page
# aligned (0x10000): an unaligned dummy now refuses at the alignment gate.
bareva_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB_PID=123 FB_VA=010000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --screen --plan >"$work/bareva.log" 2>&1 || bareva_rc=$?
if [ "$bareva_rc" -ne 0 ] || ! grep -qF -- "--fb-va 0x010000" "$work/bareva.log"; then
    echo "run-test: FAIL: bare FB_VA gave rc=$bareva_rc (want --fb-va 0x010000 in the plan)" >&2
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
# pa1qgo, where an octal-reading parser would turn 01 into 1 only by luck
# of spelling. Only 0 and 1 are legal (the loader refuses the rest on the
# phone), so 01 normalizes to --wdt 1 and any other value refuses here.
wdt_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 WDT=01 \
    "$here/run.sh" --plan >"$work/wdt.log" 2>&1 || wdt_rc=$?
if [ "$wdt_rc" -ne 0 ] || ! grep -qF -- "--wdt 1" "$work/wdt.log"; then
    echo "run-test: FAIL: WDT=01 gave rc=$wdt_rc (want --wdt 1 in the plan)" >&2
    sed -n '1,10p' "$work/wdt.log" >&2
    fail=1
else
    echo "run-test: pass: WDT leading zero stripped, 01 plans as --wdt 1"
fi
expect_plan wdt2 2 "WDT must be 0 or 1" CMDLINE=-v WDT=2 -- --plan
expect_plan wdtbig 2 "WDT must be 0 or 1" CMDLINE=-v WDT=222222222222222222222222 -- --plan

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

# The su -c validators and decimal application, one clause each: SU,
# MODULE and WDT are interpolated into root commands, and a leading zero
# must be decimal-stripped before arithmetic or the loader sees it.
expect_plan su-meta 2 "SU must be a bare command" CMDLINE=-v 'SU=x;y' -- --plan
expect_plan module-meta 2 "MODULE must be a plain path" CMDLINE=-v 'MODULE=x;y' -- --plan
# Round-10: '.' and '_' are inside the MODULE charset (the default
# pa1q_handoff.ko name needs both); dropping either refuses every
# default run while the plain-name cases above still pass.
: >"$work/mo_dule"
: >"$work/mod.ule"
expect_plan moduleus 0 "--go" CMDLINE=-v MODULE=$work/mo_dule -- --plan
expect_plan moduledot 0 "--go" CMDLINE=-v MODULE=$work/mod.ule -- --plan
expect_plan wdt-meta 2 "WDT must be a decimal number" CMDLINE=-v 'WDT=8;x' -- --plan
expect_plan declead 0 "--fb-pid 123 --fb-va 0x010000 --fb-row 4352 --fb-width 64 --fb-height 384 --fb-depth 32 --kick" CMDLINE=-v FB_PID=0123 FB_VA=010000 W=0064 H=0384 FB_ROW=04352 -- --screen --plan

# CMDLINE/KLN separators and the argument parser itself.
expect_plan cmdmeta 2 "shell metacharacters" 'CMDLINE=-v;id' -- --plan
CMDLINE=$(printf -- '-v\tdebug=0') expect_plan cmdtab 2 "tabs or newlines" -- --plan
unset CMDLINE
# XNU-misparsed number forms refuse (uppercase 0X base, leading-zero
# octal after '-', '+' sign); lowercase 0x/-0x parse as intended.
expect_plan cmd0xcap 2 "malformed boot-arg token" 'CMDLINE=debug=0X14e' -- --plan
expect_plan cmdnegoct 2 "malformed boot-arg token" 'CMDLINE=x=-010' -- --plan
expect_plan cmdplus 2 "malformed boot-arg token" 'CMDLINE=x=+5' -- --plan
expect_plan cmdneghex 0 "x=-0x10" 'CMDLINE=x=-0x10' -- --plan
# Bare tokens are their own XNU keys (last-wins): a bare+keyed or
# bare+bare duplicate of one name refuses; distinct bare flags pass.
CMDLINE='cpus=8 cpus' expect_plan cmdbarekeydup 2 "malformed boot-arg token" -- --plan
CMDLINE='cpus cpus=8' expect_plan cmdkeybaredup 2 "malformed boot-arg token" -- --plan
CMDLINE='-v -v' expect_plan cmdbarebaredup 2 "malformed boot-arg token" -- --plan
CMDLINE='-v quiet' expect_plan cmdbaredistinct 0 "-v quiet" -- --plan
unset CMDLINE
KLN='--kln-bogus 0x1' expect_plan klnbogus 2 "KLN must be" CMDLINE=-v -- --plan
unset KLN
KLN='--kln-idmap 0x1000 --kln-clean 0x2000' expect_plan klnok 0 "--kln-idmap 0x1000 --kln-clean 0x2000" CMDLINE=-v -- --plan
unset KLN
expect_plan bogusarg 2 "unknown argument: --bogus" CMDLINE=-v -- --bogus
expect_plan exclusive 2 "--headless and --screen are exclusive" CMDLINE=-v -- --headless --screen

# Every number()/address() call by name: a non-digit/geometry/address
# value for each variable refuses at its own validator, not downstream.
expect_plan walpha 2 "W must be a decimal number" CMDLINE=-v W=abc -- --plan
expect_plan halpha 2 "H must be a decimal number" CMDLINE=-v H=1x -- --plan
expect_plan rowalpha 2 "FB_ROW must be a decimal number" CMDLINE=-v FB_ROW=x -- --plan
expect_plan depthalpha 2 "DEPTH must be a decimal number" CMDLINE=-v DEPTH=x -- --plan
expect_plan waitalpha 2 "WAIT must be a decimal number" CMDLINE=-v WAIT=x -- --plan
expect_plan pidalpha 2 "FB_PID must be a decimal number" CMDLINE=-v FB_PID=x -- --screen --plan
expect_plan fbalpha 2 "fb must be a hex address" CMDLINE=-v FB=zz -- --plan
expect_plan panicalpha 2 "PANIC must be a hex address" CMDLINE=-v PANIC=zz -- --plan
expect_plan vaalpha 2 "FB_VA must be a hex address" CMDLINE=-v FB_VA=zz -- --screen --plan
expect_plan pszalpha 2 "PANIC_SIZE must be a hex address" CMDLINE=-v PANIC_SIZE=zz -- --plan
expect_plan depthlead 0 "--fb-depth 32" CMDLINE=-v DEPTH=032 -- --plan

# CMDLINE metacharacters: every refused character, one case each (only
# ';' was pinned before; each other disjunct was deletable alone).
mc_i=0
for mc in '"' "'" '$' '`' '\' ';' '|' '&' '<' '>' '(' ')'; do
    mc_i=$((mc_i + 1))
    CMDLINE=$(printf -- '-v%sdebug=0' "$mc")
    export CMDLINE
    expect_plan "cmdmeta$mc_i" 2 "shell metacharacters" -- --plan
done
unset CMDLINE
CMDLINE=$(printf -- '-v\ndebug=0')
export CMDLINE
expect_plan cmdnewline 2 "tabs or newlines" -- --plan
unset CMDLINE
# A control byte that is not shell whitespace (\x01) refuses too: it would
# ride the quoted device string into a boot-args token no consumer matches.
CMDLINE=$(printf -- '-v\001debug=0')
export CMDLINE
expect_plan cmdctrl 2 "CMDLINE must not contain" -- --plan
unset CMDLINE
# KLN: tab separator, and the pairs regex anchored at both ends.
KLN=$(printf -- '--kln-idmap\t0x1')
export KLN
expect_plan klntab 2 "KLN must not contain" CMDLINE=-v -- --plan
unset KLN
kln_i=0
for kval in 'junk --kln-idmap 0x1' '--kln-idmap 0x1 junk' '--kln-idmap xyz'; do
    kln_i=$((kln_i + 1))
    KLN=$kval
    export KLN
    expect_plan "klnanchor$kln_i" 2 "KLN must be '--kln-NAME ADDRESS' pairs" CMDLINE=-v -- --plan
done
unset KLN
# SU/MODULE validators beyond the ';' cases above.
expect_plan su-dollar 2 "SU must be a bare command" CMDLINE=-v 'SU=x$y' -- --plan
SU='x y' expect_plan su-space 2 "SU must be a bare command" CMDLINE=-v -- --plan
unset SU
expect_plan module-dollar 2 "MODULE must be a plain path" CMDLINE=-v 'MODULE=x$y' -- --plan

# Watch-mode exemptions: WAIT=0 is refused for readback runs but legal
# for --screen (no wait loop). A sub-baseline frame is legal for
# --screen too, but the BootProgress gate has no watch exemption: at
# W=1 H=1 it refuses rc2 by name before the scanout branch.
expect_plan screen-subbase 2 "outside the BootProgress limits" CMDLINE=-v FB=0xa1600000 W=1 FB_ROW=4 H=1 -- --screen --plan
expect_plan screen-wait0 0 "--go" CMDLINE=-v FB=0xa1600000 WAIT=0 -- --screen --plan
expect_plan screenbare 2 "does not scan" CMDLINE=-v -- --screen
# The FB_VA readback refusal fires on VA alone (before the pair check);
# a PID alone reaches the pair check in the fb_args branch.
expect_plan vaonlyread 2 "have no readback" CMDLINE=-v FB_VA=0x10000 -- --plan
expect_plan pidonlyplan 2 "must be set together" CMDLINE=-v FB_PID=123 -- --plan

# BootProgress refusal: each disjunct isolated (only width>8192 was
# pinned, through the bpwarn case below which also trips pitch).
expect_plan bp-h 2 "outside the BootProgress limits" CMDLINE=-v H=9000 -- --plan
expect_plan bp-row 2 "outside the BootProgress limits" CMDLINE=-v W=1088 H=1470 FB_ROW=40000 -- --plan
expect_plan bp-frame 2 "outside the BootProgress limits" CMDLINE=-v H=8192 FB_ROW=16384 -- --plan
expect_plan bp-wsmall 2 "outside the BootProgress limits" CMDLINE=-v W=17 -- --plan
expect_plan bp-hsmall 2 "outside the BootProgress limits" CMDLINE=-v H=293 -- --plan

# KICK=1 on a painted plan adds --kick; 0X spellings survive untouched
# (the loader's base-0 parser reads them), and 0X spare still refuses.
expect_plan kickplan 0 "--kick" CMDLINE=-v KICK=1 -- --plan
expect_plan fb0xcap 0 "--fb 0XA1500000" CMDLINE=-v FB=0XA1500000 -- --plan
expect_plan va0xcap 0 "--fb-va 0X10000" CMDLINE=-v FB_PID=123 FB_VA=0X10000 -- --screen --plan
expect_plan fb0xscreen 2 "does not scan" CMDLINE=-v FB=0XA1500000 -- --screen --plan
expect_plan psz0xcap 0 "0xa1b80000 0x80000" CMDLINE=-v PANIC_SIZE=0X00080000 -- --headless --plan

# A painted plan with PANIC unset discovers nothing: the discovery insmod
# is headless-only, and the painted plan prints its screen fetch instead.
expect_plan painteddiscover 0 "screen.before" CMDLINE=-v PANIC= PANIC_SIZE= ADT=$work/adt.fixture -- --plan
# The plan comments name the readback waits and the conditional mailbox
# fetch a replay must perform (or consciously skip).
expect_plan planwaits 0 "poll the boot id for up to WAIT=" CMDLINE=-v -- --plan
expect_plan planmailbox 0 "fetch the panic mailbox" CMDLINE=-v -- --plan
expect_plan plancmp 0 "an unchanged region refuses as no new panic" CMDLINE=-v -- --headless --plan
if grep -qF "insmod" "$work/painteddiscover.log"; then
    echo "run-test: FAIL: a painted plan printed the headless discovery insmod" >&2
    fail=1
else
    echo "run-test: pass: painted plan prints no discovery insmod"
fi

# Missing named inputs refuse by name before any plan is printed.
expect_plan loadmissing 1 "run: missing $work/nope-loader" CMDLINE=-v LOADER=$work/nope-loader -- --plan

# An empty kernel_args array is a board package with no boot args: refuse
# by name instead of jumping with an empty --cmdline.
mkdir -p "$work/device-empty"
printf '[payload]\nkernel_args = []\n' >"$work/device-empty/board.toml"
expect_plan boardempty 1 "has no kernel_args" CMDLINE= PA1Q_DEVICE=$work/device-empty -- --plan
# The args tool must be executable for the board branch to run at all.
chmod -x "$here/../board/kernel-args.sh"
expect_plan boardnoexec 1 "no board package" CMDLINE= -- --plan
chmod +x "$here/../board/kernel-args.sh"

# Geometry: each digit/maxima disjunct, the 256 MiB cap, and the
# BootProgress refusal (rc2 with the refusal named, before any plan).
expect_plan wdigit 2 "at most five digits" CMDLINE=-v W=100000 -- --plan
expect_plan rowdigit 2 "at most five digits" CMDLINE=-v FB_ROW=100000 -- --plan
expect_plan hmax 2 "exceed the module maxima" CMDLINE=-v H=20000 -- --plan
expect_plan rowmax 2 "exceed the module maxima" CMDLINE=-v FB_ROW=70000 -- --plan
expect_plan framecap 2 "256 MiB frame cap" CMDLINE=-v W=1088 H=16384 FB_ROW=20000 -- --plan
expect_plan bpwarn 2 "outside the BootProgress limits" CMDLINE=-v W=9000 FB_ROW=36000 -- --plan
# Round-11: the refusal goes to stderr only, not the plan on stdout.
_bp_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 W=9000 FB_ROW=36000 "$here/run.sh" --plan \
    >"$work/bpsep.out" 2>"$work/bpsep.err" || _bp_rc=$?
if [ "$_bp_rc" != 2 ] || ! grep -qF "outside the BootProgress limits" "$work/bpsep.err" ||
   grep -qF "outside the BootProgress limits" "$work/bpsep.out"; then
    echo "run-test: FAIL: BootProgress refusal is not on stderr only (rc $_bp_rc)" >&2
    fail=1
else
    echo "run-test: pass: BootProgress refusal is on stderr only"
fi

# Scanout guards: a readback of the live scanout has no address to peek,
# PID/VA are a pair, and the zero-padded spare window is still the spare.
expect_plan pidvapaainted 2 "have no readback" CMDLINE=-v FB_PID=123 FB_VA=0x10000 -- --plan
expect_plan pidonly 2 "must be set together" CMDLINE=-v FB_PID=123 -- --screen --plan
expect_plan vaonly 2 "must be set together" CMDLINE=-v FB_VA=0x10000 -- --screen --plan
# FB/FB_VA must be 4096-aligned (the loader/module refuse on the phone),
# and a frame ending past 2^64 wraps: both refuse here by name. The
# unaligned FB_VA case is the deliberate-invalid pin for the new gate;
# every other fixture above uses a page-aligned dummy so its own refusal
# (readback, pair) is what fires.
expect_plan fbunaligned 2 "fb must be 4096 aligned" CMDLINE=-v FB=0xa1500001 -- --plan
expect_plan vaunaligned 2 "FB_VA must be 4096 aligned" CMDLINE=-v FB_PID=123 FB_VA=0x10001 -- --screen --plan
expect_plan fbwrap 2 "fb+frame wraps" CMDLINE=-v FB=0xfffffffffffff000 -- --plan
expect_plan vawrap 2 "FB_VA+frame wraps" CMDLINE=-v FB_PID=123 FB_VA=0xfffffffffffff000 -- --screen --plan
# FB_PID names a task: 0 names none and over INT_MAX it aliases to another
# pid_t. Exactly INT_MAX plans.
expect_plan pid0 2 "FB_PID must not be zero" CMDLINE=-v FB_PID=0 FB_VA=0x10000 -- --screen --plan
expect_plan pidbig 2 "FB_PID is too large" CMDLINE=-v FB_PID=2147483648 FB_VA=0x10000 -- --screen --plan
expect_plan pidhuge 2 "FB_PID is too large" CMDLINE=-v FB_PID=99999999999 FB_VA=0x10000 -- --screen --plan
expect_plan pidmax 0 "--fb-pid 2147483647 --fb-va 0x10000" CMDLINE=-v FB_PID=2147483647 FB_VA=0x10000 -- --screen --plan
expect_plan fbzeroscreen 2 "does not scan" CMDLINE=-v FB=0x00a1500000 -- --screen --plan

# Panic-size discovery: PANIC alone still reads the tree size, discovery
# resets a grown PANIC_SIZE to the tree size, and bare-hex / oversized
# spellings refuse by name.
expect_plan paniconly 0 "0xa1b80000 0x80000" CMDLINE=-v PANIC_SIZE= ADT=$work/adt.fixture -- --headless --plan
expect_plan discovergrow 0 "<ramoops-pa> 0x80000" CMDLINE=-v PANIC= PANIC_SIZE=0x100000 ADT=$work/adt.fixture -- --headless --plan
if grep -qF "0x100000" "$work/discovergrow.log"; then
    echo "run-test: FAIL: discovery kept the grown PANIC_SIZE=0x100000 in the plan" >&2
    fail=1
else
    echo "run-test: pass: discovery resets a grown PANIC_SIZE to the tree size"
fi
if [ "$(grep -cF "<ramoops-pa> 0x80000 $work/run/panic.bin" "$work/discovergrow.log")" != 1 ]; then
    echo "run-test: FAIL: the post-jump discovered fetch line is not printed exactly once" >&2
    fail=1
else
    echo "run-test: pass: post-jump discovered fetch line printed exactly once"
fi
expect_plan barepanic 2 "PANIC_SIZE must be decimal or 0x hex" CMDLINE=-v PANIC_SIZE=abcdef -- --plan
expect_plan bigpanic 2 "too large for a 64-bit address" CMDLINE=-v PANIC_SIZE=1000000000000000000 -- --plan
# fetch.sh's BYTES bound is 2^62-1 and its range-wrap refusal: mirror both
# for the deliberate PANIC+PANIC_SIZE override. The boundary value spells
# 4611686018427387903 in hex (the decimal spelling is already refused by
# the 16-digit address bound) and plans headless; one past it, a sign-bit
# value, and a base whose range wraps each refuse by name.
expect_plan pszbound 0 "0xa1b80000 0x3fffffffffffffff" CMDLINE=-v PANIC_SIZE=0x3fffffffffffffff -- --headless --plan
expect_plan pszhuge 2 "PANIC_SIZE is too large" CMDLINE=-v PANIC_SIZE=0x4000000000000000 -- --plan
expect_plan pszneg 2 "PANIC_SIZE is too large" CMDLINE=-v PANIC_SIZE=0x8000000000000000 -- --plan
expect_plan panicwrap 2 "PANIC+PANIC_SIZE wraps past" CMDLINE=-v PANIC=0xfffffffffffff000 PANIC_SIZE=0x80000 -- --plan
# R5 override spellings normalize before the plan prints them: an
# uppercase 0X prefix lowercases, leading zeros strip, and bare
# decimal stays decimal -- every emitted spelling fetch.sh accepts.
expect_plan psz0xcap 0 "0xa1b80000 0x80000" CMDLINE=-v PANIC_SIZE=0X00080000 -- --headless --plan
expect_plan pszlead0 0 "0xa1b80000 524288" CMDLINE=-v PANIC_SIZE=0524288 -- --headless --plan

# Zero names no byte: PANIC, PANIC_SIZE and FB refuse it in the
# validators instead of reaching fetch.sh's ADDRESS 0 refusal after
# the push.
expect_plan panic0 2 "PANIC must not be zero" CMDLINE=-v PANIC=0x0 -- --plan
expect_plan psz0 2 "PANIC_SIZE must not be zero" CMDLINE=-v PANIC_SIZE=0 -- --plan
expect_plan fb0 2 "fb must not be zero" CMDLINE=-v FB=0x0000 -- --plan
# More than 16 significant hex digits cannot fit in 64 bits: the
# loader's strtoul would wrap a 17-digit FB onto the default slice.
expect_plan bigdigit 2 "too large for a 64-bit address" CMDLINE=-v FB=0x11111111111111111 -- --plan
expect_plan fbalias 2 "too large for a 64-bit address" CMDLINE=-v FB=0x100000000a1500000 -- --screen --plan

# Geometry maxima are inclusive at the module bound (exactly 16384
# wide, exactly 65536 pitch, a frame of exactly the 256 MiB cap all pass
# those gates), but each is outside the BootProgress limits, so a
# painted plan refuses rc2 by that name; a frame under the 32768-byte
# baseline head refuses by name at the earlier baseline gate.
expect_plan wmaxok 2 "outside the BootProgress limits" CMDLINE=-v W=16384 H=16 FB_ROW=65536 -- --plan
expect_plan rowmaxok 2 "outside the BootProgress limits" CMDLINE=-v W=64 H=16 FB_ROW=65536 -- --plan
expect_plan frameexact 2 "outside the BootProgress limits" CMDLINE=-v W=4096 H=16384 FB_ROW=16384 -- --plan
expect_plan subbase 2 "32768-byte baseline" CMDLINE=-v W=100 H=100 FB_ROW=200 -- --plan

# A PANIC_SIZE exactly the tree pram size is accepted for discovery
# (the refusal is strictly smaller).
expect_plan discovereq 0 "<ramoops-pa> 0x80000" CMDLINE=-v PANIC= PANIC_SIZE=0x80000 ADT=$work/adt.fixture -- --headless --plan

# Every KLN word and address form the regex names: font, random, a
# decimal address and uppercase hex each ride into the jump line.
KLN='--kln-font 0x10' expect_plan klnfont 0 "--kln-font 0x10" CMDLINE=-v -- --plan
KLN='--kln-random 4096' expect_plan klndec 0 "--kln-random 4096" CMDLINE=-v -- --plan
KLN='--kln-clean 0xABCD' expect_plan klnupper 0 "--kln-clean 0xABCD" CMDLINE=-v -- --plan
KLN='--kln-idmap0x1' expect_plan klnnospace 2 "KLN must be" CMDLINE=-v -- --plan
# Round-11: glued pairs (no space before the next --kln-) refuse too.
KLN='--kln-idmap 0x1--kln-clean 0x2' expect_plan klnglued 2 "KLN must be '--kln-NAME ADDRESS' pairs" CMDLINE=-v -- --plan
KLN='--kln-idmap 0xab' expect_plan klnidab 0 "--kln-idmap 0xab" CMDLINE=-v -- --plan
# A bare decimal with a leading zero is octal trap in the loader's base-0
# parser (0100 would be 64), so the regex refuses it. Each address is
# bounded to 64 bits here, a flag may appear once, and the decimal maximum
# itself still plans.
KLN='--kln-idmap 0100' expect_plan klnleadzero 2 "KLN must be '--kln-NAME ADDRESS' pairs" CMDLINE=-v -- --plan
KLN='--kln-idmap 0x1000 --kln-idmap 0x2000' expect_plan klndup 2 "KLN has a duplicate flag" CMDLINE=-v -- --plan
KLN='--kln-idmap 0x11111111111111111' expect_plan klnhexbig 2 "KLN address is too large" CMDLINE=-v -- --plan
KLN='--kln-idmap 18446744073709551616' expect_plan klndecbig 2 "KLN address is too large" CMDLINE=-v -- --plan
KLN='--kln-idmap 18446744073709551615' expect_plan klndecmax 0 "--kln-idmap 18446744073709551615" CMDLINE=-v -- --plan
unset KLN

# CMDLINE length is the loader's 1023-byte cap: 1023 plans, 1024
# refuses before the push, and a blank CMDLINE refuses by name.
export CMDLINE=$(printf 'a%.0s' $(seq 1023))
expect_plan cmlexact 0 "--go" -- --plan
export CMDLINE=$(printf 'a%.0s' $(seq 1024))
expect_plan cmlover 2 "longer than 1023 bytes" -- --plan
export CMDLINE=' '
expect_plan cmdblank 2 "CMDLINE must not be blank" -- --plan
unset CMDLINE

# Round-9: the length cap counts bytes, not characters (512 two-byte
# chars are 1024 bytes), and XNU-hostile token shapes refuse here
# rather than reaching the phone: empty value, second '=', leading-
# zero numeric, duplicate key, space-adjacent '=' either side.
cmbyte=$(printf '\303\251')
cm511=""; cm_i=0
while [ "$cm_i" -lt 511 ]; do cm511="$cm511$cmbyte"; cm_i=$((cm_i + 1)); done
export CMDLINE=$cm511
expect_plan cmdmbok 0 "--go" -- --plan
export CMDLINE="$cm511$cmbyte"
expect_plan cmdmb512 2 "run: CMDLINE is longer than 1023 bytes: 1024" -- --plan
unset CMDLINE
for cmspec in 'serial= -no_corpses' 'debug=0x1=2 -no_corpses' \
              'cpus=08 -no_corpses' 'serial=0 serial=1 -no_corpses' \
              'serial =0 -no_corpses' 'serial= 0 -no_corpses'; do
    CMDLINE=$cmspec
    export CMDLINE
    case $cmspec in
    'serial= -no_corpses')    _cmname=cmdemptyval ;;
    'debug=0x1=2 -no_corpses') _cmname=cmdsecondeq ;;
    'cpus=08 -no_corpses')    _cmname=cmdleadzero ;;
    'serial=0 serial=1 -no_corpses') _cmname=cmddupkey ;;
    'serial =0 -no_corpses')  _cmname=cmdspacebefore ;;
    *)                        _cmname=cmdspaceafter ;;
    esac
    expect_plan "$_cmname" 2 "CMDLINE has a malformed boot-arg token" -- --plan
done
unset CMDLINE
export CMDLINE='debug=0x14e serial=0 -no_corpses'
expect_plan cmdtokok 0 "--go" -- --plan
unset CMDLINE

# Each named-missing staged input refuses in plan mode by name.
expect_plan modmissing 1 "run: missing $work/nope-module" CMDLINE=-v MODULE=$work/nope-module -- --plan
expect_plan kernmissing 1 "run: missing $work/nope-kernel" CMDLINE=-v KERNEL=$work/nope-kernel -- --plan
expect_plan adtmissing 1 "run: missing $work/nope-adt" CMDLINE=-v ADT=$work/nope-adt -- --plan

# The plan names the adb run.sh would drive: a custom ADB appears in
# push and shell lines instead of a literal adb a replay would miss.
expect_plan planadb 0 "/custom/adb push $work/loader /data/local/tmp/pa1qgo" CMDLINE=-v ADB=/custom/adb -- --plan
if ! grep -qF "/custom/adb shell su -c" "$work/planadb.log"; then
    echo "run-test: FAIL: the plan's shell line did not name the custom adb" >&2
    fail=1
fi
if grep -qxF "adb push $work/loader /data/local/tmp/pa1qgo" "$work/planadb.log"; then
    echo "run-test: FAIL: the plan printed a literal adb line under ADB=/custom/adb" >&2
    fail=1
fi

# KICK=0 leaves --kick out of the jump (the gate is exactly "1").
expect_plan kick0 0 "--go" CMDLINE=-v KICK=0 -- --plan
if grep -qF -- "--kick" "$work/kick0.log"; then
    echo "run-test: FAIL: KICK=0 added --kick to the jump" >&2
    fail=1
else
    echo "run-test: pass: KICK=0 plans without --kick"
fi

# KICK is admitted only as 0 or 1, decimal-normalized like WDT: 01 plans
# --kick, 2 refuses by name (it used to plan silently without the kick).
expect_plan kick2 2 "KICK must be 0 or 1" CMDLINE=-v KICK=2 -- --plan
expect_plan kick01 0 "--kick" CMDLINE=-v KICK=01 -- --plan
expect_plan kickalpha 2 "KICK must be a decimal number" CMDLINE=-v KICK=x -- --plan

# Round-11: a --screen --plan prints the jump exactly once and no
# readback fetches (the block exits after printing the plan).
expect_plan watchplanexact 0 "# no readback: read the panel before the watchdog resets it (WDT=1 keeps it)" CMDLINE=-v FB_PID=123 FB_VA=0x10000 -- --screen --plan
if [ "$(grep -cF -- "--go" "$work/watchplanexact.log")" != 1 ] ||
   grep -qF "fetch.sh" "$work/watchplanexact.log" ||
   grep -qF "screen.before" "$work/watchplanexact.log"; then
    echo "run-test: FAIL: watch plan is not exactly one jump with no readback" >&2
    fail=1
else
    echo "run-test: pass: watch plan jump is exactly once, no readback fetches"
fi

# The DT gate guards plans too: a headless plan over a kernel without
# the string refuses, a painted one proceeds (its record is the panel).
printf 'embedded-panic-log' >"$work/kernel-partial"
printf 'no dt string here' >"$work/kernel-nodt"
expect_plan dtpartial 1 "has no DT panic region" CMDLINE=-v KERNEL=$work/kernel-partial -- --headless --plan
expect_plan paintednodt 0 "--go" CMDLINE=-v KERNEL=$work/kernel-nodt -- --plan

# --plan touches neither baseline: planted .before files survive a plan
# intact (the EXIT-trap cleanup is plan-exempt).
mkdir -p "$work/run"
printf 'keep-screen' >"$work/run/screen.before"
printf 'keep-panic' >"$work/run/panic.before"
expect_plan plankeep 0 "--go" CMDLINE=-v -- --plan
if [ "$(cat "$work/run/screen.before" 2>/dev/null)" != keep-screen ] ||
   [ "$(cat "$work/run/panic.before" 2>/dev/null)" != keep-panic ]; then
    echo "run-test: FAIL: --plan deleted or changed a planted baseline" >&2
    fail=1
else
    echo "run-test: pass: --plan leaves both baselines untouched"
fi
# The plan scan sees every argument, not just the first: --headless
# before --plan still leaves both baselines untouched.
expect_plan plankeep2 0 "" CMDLINE=-v -- --headless --plan
if [ "$(cat "$work/run/screen.before" 2>/dev/null)" != keep-screen ] ||
   [ "$(cat "$work/run/panic.before" 2>/dev/null)" != keep-panic ]; then
    echo "run-test: FAIL: a multi-arg plan deleted or changed a planted baseline" >&2
    fail=1
else
    echo "run-test: pass: a multi-arg --plan leaves both baselines untouched"
fi

# A caller-named ADT is theirs: a stale sentinel tree survives a plan
# byte-identical (generation never touches a named ADT).
printf 'sentinel-adt' >"$work/adt-sentinel"
env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt-sentinel" \
    MODULE="$work/module" OUT="$work/run" \
    PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 CMDLINE=-v \
    "$here/run.sh" --plan >"$work/adtsentinel.log" 2>&1 || true
if [ "$(cat "$work/adt-sentinel")" != sentinel-adt ]; then
    echo "run-test: FAIL: a named ADT was regenerated over by a plan run" >&2
    fail=1
else
    echo "run-test: pass: a named ADT survives a plan byte-identical"
fi

# BootProgress limits are exclusive: geometry exactly at the lower
# bounds (W=18, H=294) and exactly at the upper bounds (W=8192,
# FB_ROW=32768, frame = 64 MiB) plans without the warning.
expect_plan bpmin 0 "--go" CMDLINE=-v FB=0xa1600000 W=18 H=294 FB_ROW=72 -- --screen --plan
if grep -qF "BootProgress limits" "$work/bpmin.log"; then
    echo "run-test: FAIL: W=18 H=294 warned about BootProgress limits" >&2
    fail=1
fi
expect_plan bpmax 0 "--go" CMDLINE=-v W=8192 H=2048 FB_ROW=32768 -- --plan
if grep -qF "BootProgress limits" "$work/bpmax.log"; then
    echo "run-test: FAIL: W=8192 FB_ROW=32768 frame=64MiB warned about BootProgress limits" >&2
    fail=1
else
    echo "run-test: pass: BootProgress edges plan without the warning"
fi
# One notch past the pitch edge refuses rc2 by name (no plan proceeds).
expect_plan bpwide 2 "outside the BootProgress limits" CMDLINE=-v FB_ROW=32772 -- --plan
if ! grep -qF "BootProgress limits" "$work/bpwide.log"; then
    echo "run-test: FAIL: FB_ROW=32772 did not refuse on BootProgress limits" >&2
    fail=1
else
    echo "run-test: pass: FB_ROW=32772 refuses on BootProgress limits"
fi
# WAIT allows five digits (10000), the int64 guard's other side.
expect_plan wait10000 0 "--go" CMDLINE=-v WAIT=10000 -- --plan
# FB_ROW one past the module maximum refuses rc2, beside the word-size
# checks: 65537 is five digits and whole-frame legal otherwise.
expect_plan fbrowmax 2 "exceed the module maxima" CMDLINE=-v W=64 H=16 FB_ROW=65537 -- --plan
# A bare SU command may carry '-' and '_' (no path, no spaces).
expect_plan sudash 0 "--go" CMDLINE=-v SU=a-b -- --plan
expect_plan suunder 0 "--go" CMDLINE=-v SU=a_b -- --plan
# A caller-named ADB is used verbatim in the printed jump line.
expect_plan adbcustom 0 "/custom/adb shell su -c" CMDLINE=-v ADB=/custom/adb FB_PID=123 FB_VA=0x10000 -- --screen --plan

# Board package success branch (hermetic fixture) and its cannot-read
# refusal for a malformed array.
expect_plan boardcmd 0 '--cmdline "serial=0"' CMDLINE= -- --plan
mkdir -p "$work/baddevice"
printf '[payload]\nkernel_args = ["serial=0"\n' >"$work/baddevice/board.toml"
expect_plan boardbad 1 "cannot read kernel_args" CMDLINE= PA1Q_DEVICE=$work/baddevice -- --plan
# With PA1Q_DEVICE unset the default package is $HOME/pa1q-kernel-build/
# device: a fixture there supplies the cmdline with no CMDLINE given.
mkdir -p "$work/fakehome/pa1q-kernel-build/device"
printf '[payload]\nkernel_args = ["serial=0"]\n' >"$work/fakehome/pa1q-kernel-build/device/board.toml"
defdev_rc=0
env -u PA1Q_DEVICE -u CMDLINE PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    HOME="$work/fakehome" LOADER="$work/loader" KERNEL="$work/kernel" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 "$here/run.sh" --plan >"$work/defdev.log" 2>&1 || defdev_rc=$?
if [ "$defdev_rc" -ne 0 ] || ! grep -qF -- '--cmdline "serial=0"' "$work/defdev.log"; then
    echo "run-test: FAIL: the default \$HOME board package gave rc=$defdev_rc (want serial=0 cmdline)" >&2
    sed -n '1,10p' "$work/defdev.log" >&2
    fail=1
else
    echo "run-test: pass: default \$HOME board package supplies the cmdline"
fi

# R4 census: HOME unset (and PA1Q_DEVICE/CMDLINE unset) used to die as
# a bare "HOME: unbound variable" under set -u; it refuses by name rc1.
nohome_rc=0
env -u HOME -u PA1Q_DEVICE -u CMDLINE PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    LOADER="$work/loader" KERNEL="$work/kernel" \
    MODULE="$work/module" ADT="$work/adt" OUT="$work/run" \
    PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 "$here/run.sh" --plan >"$work/nohome.log" 2>&1 || nohome_rc=$?
if [ "$nohome_rc" -ne 1 ] || ! grep -qF "run: HOME is not set and PA1Q_DEVICE is not set" "$work/nohome.log"; then
    echo "run-test: FAIL: unset HOME gave rc=$nohome_rc (want 1 with the named refusal)" >&2
    sed -n '1,10p' "$work/nohome.log" >&2
    fail=1
else
    echo "run-test: pass: unset HOME refuses by name instead of an unbound-variable death"
fi

# R4 census: a spaced ADB can never run (it is argv[0], quoted) and
# used to surface as "no device on adb" after planning fine. Refuse
# rc2 by name at the SU validation site, in plan mode too.
adbmulti_rc=0
env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    CMDLINE=-v ADB='adb -s emulator-1' \
    LOADER="$work/loader" KERNEL="$work/kernel" \
    MODULE="$work/module" ADT="$work/adt" OUT="$work/run" \
    PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 "$here/run.sh" --plan >"$work/adbmulti.log" 2>&1 || adbmulti_rc=$?
if [ "$adbmulti_rc" -ne 2 ] || ! grep -qF "run: ADB must be a bare command: adb -s emulator-1" "$work/adbmulti.log"; then
    echo "run-test: FAIL: spaced ADB gave rc=$adbmulti_rc (want 2 with the named refusal)" >&2
    sed -n '1,10p' "$work/adbmulti.log" >&2
    fail=1
else
    echo "run-test: pass: a spaced ADB refuses by name at the parser"
fi

# R5 alignment with fetch.sh: a space inside an ADB path is one quoted
# argv[0] (the head before the first space carries a slash), so run.sh
# plans it quoted instead of refusing -- the same pin fetch carries.
adbpath_rc=0
env PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    CMDLINE=-v ADB='/with space/adb' \
    LOADER="$work/loader" KERNEL="$work/kernel" \
    MODULE="$work/module" ADT="$work/adt" OUT="$work/run" \
    PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 "$here/run.sh" --plan >"$work/adbpath.log" 2>&1 || adbpath_rc=$?
if [ "$adbpath_rc" -ne 0 ] || ! grep -qF "'/with space/adb' push $work/loader" "$work/adbpath.log"; then
    echo "run-test: FAIL: spaced-path ADB gave rc=$adbpath_rc (want 0 with the quoted plan line)" >&2
    sed -n '1,10p' "$work/adbpath.log" >&2
    fail=1
else
    echo "run-test: pass: a spaced ADB path plans quoted like fetch.sh"
fi

# Both fetch lines of a headless plan print exactly once each (a grep for
# the size alone is satisfied by either line).
expect_plan fetchlines 0 "" CMDLINE=-v -- --headless --plan
if [ "$(grep -cF "MODULE=/data/local/tmp/pa1q_handoff.ko $here/fetch.sh 0xa1b80000 0x80000 $work/run/panic.before" "$work/fetchlines.log")" != 1 ] ||
   [ "$(grep -cF "MODULE=/data/local/tmp/pa1q_handoff.ko $here/fetch.sh 0xa1b80000 0x80000 $work/run/panic.bin" "$work/fetchlines.log")" != 1 ]; then
    echo "run-test: FAIL: a headless plan fetch line is missing or duplicated" >&2
    fail=1
else
    echo "run-test: pass: both headless fetch lines printed exactly once"
fi

# Plan golden lines: the push lines, the baseline fetches, the panic-log
# decode, the stub-bar comment, the discovery insmod, the packed magick
# line and the pitched comment each print exactly as run.sh names them.
expect_plan plangolden 0 "" CMDLINE=-v -- --plan
for pline in "adb push $work/loader /data/local/tmp/pa1qgo" \
             "adb push $work/module /data/local/tmp/pa1q_handoff.ko" \
             "adb push $work/kernel /data/local/tmp/pa1q-kernel.macho" \
             "adb push $work/adt /data/local/tmp/pa1q.adt" \
             "MODULE=/data/local/tmp/pa1q_handoff.ko $here/fetch.sh 0xa1500000 32768 $work/run/screen.before" \
             "MODULE=/data/local/tmp/pa1q_handoff.ko $here/fetch.sh 0xa1500000 6397440 $work/run/screen.bin" \
             "dd if=$work/run/screen.bin bs=32768 count=1 | cmp - $work/run/screen.before" \
             "# the frame must also differ from the stub's bar (56 34 12 ff)" \
             "magick -size 1088x1470 -depth 8 bgra:$work/run/screen.bin $work/run/screen.png"; do
    if [ "$(grep -cF -- "$pline" "$work/plangolden.log")" != 1 ]; then
        echo "run-test: FAIL: painted plan line missing or duplicated: $pline" >&2
        fail=1
    fi
done
echo "run-test: pass: painted plan golden lines printed exactly once each"
if [ "$(grep -cF "$here/panic-log.sh $work/run/panic.bin" "$work/fetchlines.log")" != 1 ]; then
    echo "run-test: FAIL: headless plan panic-log line missing or duplicated" >&2
    fail=1
else
    echo "run-test: pass: headless plan panic-log line printed exactly once"
fi
if [ "$(grep -cF "insmod /data/local/tmp/pa1q_handoff.ko; dmesg" "$work/discovergrow.log")" != 1 ] ||
   [ "$(grep -cF "MODULE=/data/local/tmp/pa1q_handoff.ko $here/fetch.sh <ramoops-pa> 0x80000 $work/run/panic.before" "$work/discovergrow.log")" != 1 ]; then
    echo "run-test: FAIL: discovery plan insmod/baseline lines missing or duplicated" >&2
    fail=1
else
    echo "run-test: pass: discovery plan insmod and baseline fetch lines printed exactly once"
fi
expect_plan watchplan 0 "# no readback: read the panel before the watchdog resets it (WDT=1 keeps it)" CMDLINE=-v FB_PID=123 FB_VA=0x10000 -- --screen --plan
expect_plan packedplan 0 "magick -size 64x384 -depth 8 bgra:$work/run/screen.bin $work/run/screen.png" CMDLINE=-v W=64 H=384 FB_ROW=256 -- --plan
expect_plan pitchedplan 0 "# pitched frame (FB_ROW 4096 != width*4 256): packed bgra would skew it; decode row-wise from $work/run/screen.bin" CMDLINE=-v W=64 H=384 FB_ROW=4096 -- --plan

# Build-tool failures refuse by name: CC=false makes adtgen (default ADT)
# and adt-check (discovery) unbuildable, each with its own message.
ccfail_rc=0
cc_adt_file="$here/../adt/out/pa1q.adt"
cc_backup=""
if [ -f "$cc_adt_file" ]; then
    cc_backup=$work/cc-adt.bak
    cp "$cc_adt_file" "$cc_backup"
    rm -f "$cc_adt_file"
fi
CC=false CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    WAIT=3 "$here/run.sh" --plan >"$work/cc-adtgen.log" 2>&1 || ccfail_rc=$?
if [ -n "$cc_backup" ]; then cp "$cc_backup" "$cc_adt_file"; else rm -f "$cc_adt_file"; fi
if [ "$ccfail_rc" -ne 1 ] || ! grep -qF "run: cannot build adtgen" "$work/cc-adtgen.log"; then
    echo "run-test: FAIL: CC=false default-ADT gave rc=$ccfail_rc (want 1 with cannot build adtgen)" >&2
    sed -n '1,5p' "$work/cc-adtgen.log" >&2
    fail=1
else
    echo "run-test: pass: unbuildable adtgen refused by name"
fi
ccfail_rc=0
CC=false CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt.fixture" \
    MODULE="$work/module" OUT="$work/run" PANIC= PANIC_SIZE= WAIT=3 \
    "$here/run.sh" --headless --plan >"$work/cc-adtcheck.log" 2>&1 || ccfail_rc=$?
if [ "$ccfail_rc" -ne 1 ] || ! grep -qF "run: cannot build" "$work/cc-adtcheck.log"; then
    echo "run-test: FAIL: CC=false discovery gave rc=$ccfail_rc (want 1 with cannot build adt-check)" >&2
    sed -n '1,5p' "$work/cc-adtcheck.log" >&2
    fail=1
else
    echo "run-test: pass: unbuildable adt-check refused by name"
fi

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

# The module's exclusion list must hold every range the jump adds to the
# tree's reserved list: pram, the framebuffer and the stub's stack.
# collect_reserved sizes both the allocation and the bound for three
# spares (a size of two silently dropped the stack exclusion whenever
# the tree's list was empty or full), and module init excludes all
# three before the window search. handoff.c is kernel-only and never
# runs here, so pin the exact lines.
_capfail=0
for pin in \
    'if (count > PA1Q_RESERVED_MAX - 3) {' \
    'ranges = kvmalloc_array(count + 3, sizeof(*ranges), GFP_KERNEL);' \
    'reserved_capacity = (int)count + 3;' \
    'exclude_range(pram_start, pram_bytes, "pram")' \
    'exclude_range(fb_pa, fb_bytes, "framebuffer")' \
    'exclude_range(stack_pa, PA1Q_STACK_BYTES, "stub stack")' \
    'static_assert(PA1Q_PAGE == PAGE_SIZE,' \
    'clean_area(start, end - start);' \
    '#define IDMAP_MAX 8' \
    'if (idmap_count >= IDMAP_MAX) {' \
    '(tcr & 0x3f) != 16' \
    'l0[(dst >> 39) & 0x1ff]' \
    'if (count >= max) {' \
    'length != 4 && length != 8' \
    'be32_to_cpu(prop[0]) << 32' \
    'out->gicr_base >= out->gic_base + out->gic_size &&' \
    'if (index >= 3) {' \
    'pa != previous + PAGE_SIZE' \
    '(unsigned long)got < want' \
    'va + span > vma->vm_end' \
    '(VM_IO | VM_PFNMAP)' \
    '#define PA1Q_SCAN_ATTEMPTS 16384' \
    '(entry->flags & IORESOURCE_SYSTEM_RAM) != IORESOURCE_SYSTEM_RAM' \
    'of_address_to_resource(node, tuple, &resource) == 0' \
    '!pfn_valid(pfn) || is_migrate_cma_page(pfn_to_page(pfn))' \
    '!pfn_valid(pfn) || !is_migrate_cma_page(pfn_to_page(pfn))' \
    '} else if (!go && !range_all_movable(start, end)) {' \
    'if (reservations[index].held) {' \
    'if (low < start) { low = start; }' \
    'static __nocfi noinline void clean_poc_range' \
    'if (bar && go) {' \
    'kln("dcache_clean_inval_poc")' \
    '(trust_ptr == 0) != (trust_len == 0)' \
    'if (random_bytes != 0) {' \
    'live_soc.gic_present && !have_gic' \
    '(uint32_t)nodes != count' \
    'stack_order = get_order(PA1Q_STACK_BYTES);' \
    'if (!go) {' \
    'fb_ram = range_is_ram(fb_pa, fb_bytes);'; do
    if ! grep -qF "$pin" "$here/handoff.c"; then
        echo "run-test: FAIL: handoff.c lost: $pin" >&2
        _capfail=1
        fail=1
    fi
done
if [ "$_capfail" -eq 0 ]; then
    echo "run-test: pass: exclusion list sized for pram + framebuffer + stub stack"
fi
# Round-3 counts: the status and pfn_valid guards each guard exactly
# the sites their consumers count on (run.sh parses the module's
# status lines; the dry-run and jump paths share the pfn checks).
_status0=$(grep -cF 'if (status == 0) {' "$here/handoff.c")
_pfnvalid=$(grep -cF 'if (!pfn_valid(pfn)) {' "$here/handoff.c")
if [ "$_status0" != 2 ] || [ "$_pfnvalid" != 5 ]; then
    echo "run-test: FAIL: handoff.c guard counts drifted (status0=$_status0 want 2, pfn_valid=$_pfnvalid want 5)" >&2
    fail=1
else
    echo "run-test: pass: handoff.c status/pfn_valid guard counts pinned"
fi

# The default module and loader are build products. run.sh cannot rebuild
# them (build.sh needs the phone kernel tree), but it must refuse to push
# ones that are missing or older than their sources instead of jumping with
# yesterday's handoff. Caller-named MODULE=/LOADER= bypass this, as above.
fresh_rc=0
module_default="$here/pa1q_handoff.ko"
# A missing default module refuses by name (not as stale): move the real
# one aside so the missing branch, not the -nt branch, is what fires.
module_backup=""
if [ -f "$module_default" ]; then
    module_backup=$work/module.bak
    mv "$module_default" "$module_backup"
fi
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE= OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-missing.log" 2>&1 || fresh_rc=$?
if [ -n "$module_backup" ]; then mv "$module_backup" "$module_default"; fi
if [ "$fresh_rc" -ne 1 ] || ! grep -qF "missing $module_default; build it first" "$work/fresh-missing.log"; then
    echo "run-test: FAIL: a missing default module gave rc=$fresh_rc (want 1 with the missing refusal)" >&2
    sed -n '1,5p' "$work/fresh-missing.log" >&2
    fail=1
else
    echo "run-test: pass: missing default module refused by name"
fi
fresh_rc=0
# Caller-named artifacts bypass freshness entirely: a named artifact
# older than its source still plans (the [ -z "${VAR:-}" ] guards).
for pair in "loader:$here/go.c" "module:$here/handoff.c" \
            "kernel:$here/../kernel/build.sh" "adt:$here/../adt/gen.c"; do
    bypass_what=${pair%%:*}
    bypass_src=${pair#*:}
    touch -r "$bypass_src" "$work/ref"
    touch -d 'next hour' "$bypass_src"
    expect_plan "namedbypass-$bypass_what" 0 "--go" CMDLINE=-v -- --plan
    touch -r "$work/ref" "$bypass_src"
done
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

# Empty/non-ELF gate: a 0-byte product of a failed build is newer than its
# sources, so the -nt check alone lets it through to die on-device.
# check_fresh refuses it rc2 by name after the staleness check; a valid
# ELF loader newer than its sources still plans.
fresh_save() {
    _fs_path=$1; _fs_had=0
    _fs_bak=$work/freshgate.bak; _fs_ref=$work/freshgate.ref
    if [ -f "$_fs_path" ]; then
        _fs_had=1
        cp "$_fs_path" "$_fs_bak"
        touch -r "$_fs_path" "$_fs_ref"
    fi
}
fresh_restore() {
    if [ "$_fs_had" = 1 ]; then
        cp "$_fs_bak" "$_fs_path"
        touch -r "$_fs_ref" "$_fs_path"
    else
        rm -f "$_fs_path"
    fi
}
# Generated headers (stub_img.h/go_img.h) are build products a cleaned
# tree may lack; check_fresh now refuses a missing source instead of
# skipping it, so plant ancient placeholders for this section and
# restore the real absence/contents afterwards.
_gen_had=""
for _gen in "$here/go_img.h" "$here/stub_img.h"; do
    if [ -f "$_gen" ]; then
        cp "$_gen" "$_gen.freshbak"; touch -r "$_gen" "$_gen.freshref"
        _gen_had="$_gen_had $_gen"
    fi
    : >"$_gen"; touch -d '2000-01-01 00:00:00' "$_gen"
done
fresh_save "$loader_default"
: >"$loader_default"; touch "$loader_default"
fresh_rc=0
CMDLINE=-v LOADER= KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-empty-loader.log" 2>&1 || fresh_rc=$?
fresh_restore
if [ "$fresh_rc" -ne 2 ] || ! grep -qF "pa1qgo-static is empty" "$work/fresh-empty-loader.log"; then
    echo "run-test: FAIL: an empty default loader gave rc=$fresh_rc (want 2 with the empty refusal)" >&2
    sed -n '1,10p' "$work/fresh-empty-loader.log" >&2
    fail=1
else
    echo "run-test: pass: empty default loader refused by name rc2"
fi
fresh_save "$module_default"
: >"$module_default"; touch "$module_default"
fresh_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE= OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-empty-module.log" 2>&1 || fresh_rc=$?
fresh_restore
if [ "$fresh_rc" -ne 2 ] || ! grep -qF "pa1q_handoff.ko is empty" "$work/fresh-empty-module.log"; then
    echo "run-test: FAIL: an empty default module gave rc=$fresh_rc (want 2 with the empty refusal)" >&2
    sed -n '1,10p' "$work/fresh-empty-module.log" >&2
    fail=1
else
    echo "run-test: pass: empty default module refused by name rc2"
fi
kernel_default="$here/../out/kernel/pa1q-kernel.macho"
_fg_kdir=0
if [ ! -d "$(dirname "$kernel_default")" ]; then
    mkdir -p "$(dirname "$kernel_default")"; _fg_kdir=1
fi
fresh_save "$kernel_default"
: >"$kernel_default"; touch "$kernel_default"
fresh_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL= ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-empty-kernel.log" 2>&1 || fresh_rc=$?
fresh_restore
[ "$_fg_kdir" = 0 ] || rmdir "$(dirname "$kernel_default")" 2>/dev/null || true
if [ "$fresh_rc" -ne 2 ] || ! grep -qF "pa1q-kernel.macho is empty" "$work/fresh-empty-kernel.log"; then
    echo "run-test: FAIL: an empty default kernel gave rc=$fresh_rc (want 2 with the empty refusal)" >&2
    sed -n '1,10p' "$work/fresh-empty-kernel.log" >&2
    fail=1
else
    echo "run-test: pass: empty default kernel refused by name rc2"
fi
fresh_save "$loader_default"
printf 'not an ELF binary xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n' >"$loader_default"; touch "$loader_default"
fresh_rc=0
CMDLINE=-v LOADER= KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-nonelf-loader.log" 2>&1 || fresh_rc=$?
fresh_restore
if [ "$fresh_rc" -ne 2 ] || ! grep -qF "pa1qgo-static is not an ELF" "$work/fresh-nonelf-loader.log"; then
    echo "run-test: FAIL: a non-ELF default loader gave rc=$fresh_rc (want 2 with the ELF refusal)" >&2
    sed -n '1,10p' "$work/fresh-nonelf-loader.log" >&2
    fail=1
else
    echo "run-test: pass: non-ELF default loader refused by name rc2"
fi
fresh_save "$loader_default"
{ printf '\177ELF'; printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'; } >"$loader_default"; touch "$loader_default"
fresh_rc=0
CMDLINE=-v LOADER= KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-valid-loader.log" 2>&1 || fresh_rc=$?
fresh_restore
if [ "$fresh_rc" -ne 0 ] || ! grep -qF -- "--go" "$work/fresh-valid-loader.log"; then
    echo "run-test: FAIL: a valid ELF default loader gave rc=$fresh_rc (want a plan)" >&2
    sed -n '1,10p' "$work/fresh-valid-loader.log" >&2
    fail=1
else
    echo "run-test: pass: valid ELF default loader passes the gate"
fi
# ELF magic alone is not enough: a loader below the 64-byte Elf64_Ehdr
# floor is a truncated build and refuses rc2 by the same name.
fresh_save "$loader_default"
printf '\177ELFtiny\n' >"$loader_default"; touch "$loader_default"
fresh_rc=0
CMDLINE=-v LOADER= KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-shortelf-loader.log" 2>&1 || fresh_rc=$?
fresh_restore
if [ "$fresh_rc" -ne 2 ] || ! grep -qF "pa1qgo-static is not an ELF" "$work/fresh-shortelf-loader.log"; then
    echo "run-test: FAIL: a short ELF default loader gave rc=$fresh_rc (want 2 with the ELF refusal)" >&2
    sed -n '1,10p' "$work/fresh-shortelf-loader.log" >&2
    fail=1
else
    echo "run-test: pass: short ELF default loader refused by name rc2"
fi

# Default ADT: moved aside, a --plan run must rebuild it (and rebuild
# again when any generator source goes newer than it). Caller-named ADT=
# cases above never touch this path.
adt_file="$here/../adt/out/pa1q.adt"
mkdir -p "$(dirname "$adt_file")"
adt_backup=""
if [ -f "$adt_file" ]; then
    adt_backup=$work/pa1q.adt.bak
    cp "$adt_file" "$adt_backup"
    rm -f "$adt_file"
fi
adt_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" MODULE="$work/module" \
    OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/adt-default.log" 2>&1 || adt_rc=$?
if [ "$adt_rc" -ne 0 ] || [ ! -f "$adt_file" ] || ! grep -qF "generated" "$work/adt-default.log"; then
    echo "run-test: FAIL: a missing default ADT gave rc=$adt_rc (want regenerated)" >&2
    sed -n '1,10p' "$work/adt-default.log" >&2
    fail=1
else
    echo "run-test: pass: missing default ADT regenerated"
fi
# A second plan over the just-regenerated tree is fresh: no rebuild, no
# "generated" line (generation is not unconditional).
adt_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" MODULE="$work/module" \
    OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/adt-keep.log" 2>&1 || adt_rc=$?
if [ "$adt_rc" -ne 0 ] || grep -qF "generated" "$work/adt-keep.log"; then
    echo "run-test: FAIL: a fresh default ADT gave rc=$adt_rc and/or regenerated" >&2
    sed -n '1,10p' "$work/adt-keep.log" >&2
    fail=1
else
    echo "run-test: pass: a fresh default ADT is left alone"
fi
# The regenerated tree carries the generator's fixed sizes: pram at the
# panic placeholder with the 0x80000 log size, and the 256 MiB window.
cc=${CC:-cc}
"$cc" -std=c11 -O2 -I"$here/../adt" -I"$here/../window" \
    -o "$here/../adt/out/adt-check" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c" "$here/../adt/check.c" \
    "$here/../window/pa1q_window.c" ||
    { echo "run-test: FAIL: cannot build adt-check for the generated-ADT pins" >&2; fail=1; }
genreg=$("$here/../adt/out/adt-check" --reg "$adt_file" /device-tree/pram 2>/dev/null || echo FAIL)
genmem=$("$here/../adt/out/adt-check" --prop "$adt_file" /device-tree/chosen darwinboot-memory-size 2>/dev/null || echo FAIL)
if [ "${genreg%% *}" != "0xa1b80000" ] || [ "${genreg#* }" != "0x80000" ] || [ "$genmem" != "0x10000000" ]; then
    echo "run-test: FAIL: generated ADT pram '$genreg' memory '$genmem' (want 0xa1b80000/0x80000, memory 0x10000000)" >&2
    fail=1
else
    echo "run-test: pass: generated ADT carries the panic-log and window sizes"
fi
# The regenerated tree carries all 8 cpus and the fixed seed byte for
# byte (the jump's SMP count and the canary seed both come from here).
if "$here/../adt/out/adt-check" --parse "$adt_file" 2>/dev/null | grep -qxF "/device-tree/cpus/cpu7" &&
   ! "$here/../adt/out/adt-check" --parse "$adt_file" 2>/dev/null | grep -qxF "/device-tree/cpus/cpu8"; then
    echo "run-test: pass: generated ADT carries cpu0..cpu7 and no cpu8"
else
    echo "run-test: FAIL: generated ADT cpu set is not exactly cpu0..cpu7" >&2
    fail=1
fi
if python3 - "$adt_file" <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
sys.exit(0 if data.find(bytes(range(64))) >= 0 else 1)
PY
then
    echo "run-test: pass: generated ADT carries the fixed seed bytes"
else
    echo "run-test: FAIL: generated ADT does not carry the fixed seed" >&2
    fail=1
fi
# From a tree with no adt/out at all, generation recreates the directory
# and the generated line goes to stdout, not stderr.
rm -rf "$work/adt-out-backup"
cp -a "$here/../adt/out" "$work/adt-out-backup"
rm -rf "$here/../adt/out"
adt_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" MODULE="$work/module" \
    OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/adt-fresh.out" 2>"$work/adt-fresh.err" || adt_rc=$?
if [ "$adt_rc" -ne 0 ] || [ ! -x "$here/../adt/out/adtgen" ]; then
    echo "run-test: FAIL: generation from no adt/out gave rc=$adt_rc (want rebuilt adtgen)" >&2
    fail=1
elif grep -qF "generated" "$work/adt-fresh.out" && ! grep -qF "generated" "$work/adt-fresh.err"; then
    echo "run-test: pass: generation recreates adt/out and reports on stdout"
else
    echo "run-test: FAIL: the generated line is not on stdout only" >&2
    fail=1
fi
rm -rf "$here/../adt/out"
mkdir -p "$here/../adt/out"
cp -a "$work/adt-out-backup/." "$here/../adt/out/"
for src in "$here/run.sh" "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c" \
           "$here/../adt/gen.c" "$here"/../adt/*.h \
           "$here/../window/pa1q_window.c" "$here/../window/pa1q_window.h"; do
    touch -r "$src" "$work/ref"
    touch -d 'next hour' "$src"
    adt_rc=0
    CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" MODULE="$work/module" \
        OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
        "$here/run.sh" --plan >"$work/adt-stale.log" 2>&1 || adt_rc=$?
    touch -r "$work/ref" "$src"
    if [ "$adt_rc" -ne 0 ] || ! grep -qF "generated" "$work/adt-stale.log"; then
        echo "run-test: FAIL: a default ADT older than $src gave rc=$adt_rc (want regenerated)" >&2
        sed -n '1,10p' "$work/adt-stale.log" >&2
        fail=1
    fi
done
echo "run-test: pass: default ADT rebuilt when older than any generator source"
# A directory at the default ADT path cannot be generated over: rc1
# naming the generation, not a silent skip or a later parse death.
rm -rf "$adt_file"
mkdir "$adt_file"
adt_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" MODULE="$work/module" \
    OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/adt-dir.log" 2>&1 || adt_rc=$?
if [ "$adt_rc" -ne 1 ] || ! grep -qF "cannot generate" "$work/adt-dir.log"; then
    echo "run-test: FAIL: a directory at the default ADT gave rc=$adt_rc (want cannot generate rc1)" >&2
    sed -n '1,10p' "$work/adt-dir.log" >&2
    fail=1
else
    echo "run-test: pass: a directory at the default ADT refuses cannot generate"
fi
rm -rf "$adt_file"
if [ -n "$adt_backup" ]; then
    cp "$adt_backup" "$adt_file"
else
    rm -f "$adt_file"
fi

# Default kernel freshness: kernel/build.sh and prepare.py are its sources.
kernel_default="$here/../out/kernel/pa1q-kernel.macho"
made_kdir=0
if [ ! -d "$(dirname "$kernel_default")" ]; then
    mkdir -p "$(dirname "$kernel_default")"
    made_kdir=1
fi
for src in "$here/../kernel/build.sh" "$here/../kernel/prepare.py"; do
    made_dummy=0
    if [ ! -f "$kernel_default" ]; then
        : >"$kernel_default"; made_dummy=1
    fi
    touch -r "$src" "$work/ref"
    touch -d 'next hour' "$src"
    fresh_rc=0
    CMDLINE=-v LOADER="$work/loader" KERNEL= ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
        "$here/run.sh" --plan >"$work/fresh-kernel.log" 2>&1 || fresh_rc=$?
    touch -r "$work/ref" "$src"
    [ "$made_dummy" = 0 ] || rm -f "$kernel_default"
    if [ "$fresh_rc" -eq 0 ] || ! grep -qF "pa1q-kernel.macho is older than" "$work/fresh-kernel.log" ||
       ! grep -qF "/$(basename "$src")" "$work/fresh-kernel.log"; then
        echo "run-test: FAIL: a default kernel older than $src gave rc=$fresh_rc (want refusal)" >&2
        sed -n '1,10p' "$work/fresh-kernel.log" >&2
        fail=1
    fi
done
echo "run-test: pass: stale default kernel refused for build.sh and prepare.py"
[ "$made_kdir" = 0 ] || rmdir "$(dirname "$kernel_default")" 2>/dev/null || true

# Every remaining module source, one touch each: dropping any entry from
# check_fresh's list must refuse here instead of pushing a stale .ko.
# Plant a fresh >=64-byte ELF module first: the real pa1q_handoff.ko may
# be older than handoff.c (its first listed source) after a sources-only
# edit by another owner, which would mask every later source's refusal.
for src in "$here/pa1q_el1.c" "$here/dpu_kick.c" "$here/enter.S" "$here/params.h" \
           "$here/compat.h" "$here/stub_img.h" "$here/window_kernel.c" \
           "$here/video_kernel.c" "$here/screen_kernel.c" "$here/Makefile" \
           "$here/build.sh" "$here/../window/pa1q_window.c" \
           "$here/../window/pa1q_window.h" "$here/../window/pa1q_video.c" \
           "$here/../window/pa1q_video.h" "$here/../window/pa1q_screen.c" \
           "$here/../window/pa1q_screen.h" "$here/../stub/entry.S" \
           "$here/../stub/handoff.inc" "$here/../stub/blob.ld"; do
    fresh_save "$module_default"
    { printf '\177ELF'; printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'; } >"$module_default"; touch "$module_default"
    touch -r "$src" "$work/ref"
    touch -d 'next hour' "$src"
    fresh_rc=0
    CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE= OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
        "$here/run.sh" --plan >"$work/fresh-module2.log" 2>&1 || fresh_rc=$?
    touch -r "$work/ref" "$src"
    fresh_restore
    if [ "$fresh_rc" -eq 0 ] || ! grep -qF "pa1q_handoff.ko is older than" "$work/fresh-module2.log" ||
       ! grep -qF "/$(basename "$src")" "$work/fresh-module2.log"; then
        echo "run-test: FAIL: a stale default module vs $src gave rc=$fresh_rc (want refusal)" >&2
        sed -n '1,10p' "$work/fresh-module2.log" >&2
        fail=1
    fi
done
echo "run-test: pass: stale default module refused for every listed source"

# The loader's remaining sources, plus the module itself as a loader input.
# Plant a fresh >=64-byte ELF loader first: the real pa1qgo-static may be
# older than go.c (its first listed source) after a go.c-only edit, which
# would mask the params.h/go_img.h refusal this loop pins by name.
for src in "$here/params.h" "$here/go_img.h"; do
    fresh_save "$loader_default"
    { printf '\177ELF'; printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'; } >"$loader_default"; touch "$loader_default"
    touch -r "$src" "$work/ref"
    touch -d 'next hour' "$src"
    fresh_rc=0
    CMDLINE=-v LOADER= KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
        "$here/run.sh" --plan >"$work/fresh-loader2.log" 2>&1 || fresh_rc=$?
    touch -r "$work/ref" "$src"
    fresh_restore
    if [ "$fresh_rc" -eq 0 ] || ! grep -qF "pa1qgo-static is older than" "$work/fresh-loader2.log" ||
       ! grep -qF "/$(basename "$src")" "$work/fresh-loader2.log"; then
        echo "run-test: FAIL: a stale default loader vs $src gave rc=$fresh_rc (want refusal)" >&2
        sed -n '1,10p' "$work/fresh-loader2.log" >&2
        fail=1
    fi
done
echo "run-test: pass: stale default loader refused for params.h and go_img.h"
# Same fresh-plant as above: a real loader older than go.c would mask
# the module refusal with a go.c stale refusal.
fresh_save "$loader_default"
{ printf '\177ELF'; printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'; } >"$loader_default"; touch "$loader_default"
touch -r "$work/module" "$work/ref"
touch -d 'next hour' "$work/module"
fresh_rc=0
CMDLINE=-v LOADER= KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" --plan >"$work/fresh-loader3.log" 2>&1 || fresh_rc=$?
touch -r "$work/ref" "$work/module"
fresh_restore
if [ "$fresh_rc" -eq 0 ] || ! grep -qF "pa1qgo-static is older than" "$work/fresh-loader3.log" ||
   ! grep -qF "run-test/module" "$work/fresh-loader3.log"; then
    echo "run-test: FAIL: a stale default loader vs the module gave rc=$fresh_rc (want refusal)" >&2
    sed -n '1,10p' "$work/fresh-loader3.log" >&2
    fail=1
else
    echo "run-test: pass: stale default loader vs the module refused"
fi

for _gen in "$here/go_img.h" "$here/stub_img.h"; do
    case " $_gen_had" in
        *" $_gen"*)
            cp "$_gen.freshbak" "$_gen"; touch -r "$_gen.freshref" "$_gen"
            rm -f "$_gen.freshbak" "$_gen.freshref" ;;
        *) rm -f "$_gen" ;;
    esac
done

# A --plan run creates nothing: OUT is not even mkdir'd for a plan.
planmkdir_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/plan-no-dir" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w \
    "$here/run.sh" --plan >"$work/planmkdir.log" 2>&1 || planmkdir_rc=$?
if [ "$planmkdir_rc" -ne 0 ] || [ -e "$work/plan-no-dir" ]; then
    echo "run-test: FAIL: a --plan run gave rc=$planmkdir_rc and/or created OUT" >&2
    sed -n '1,10p' "$work/planmkdir.log" >&2
    fail=1
else
    echo "run-test: pass: a --plan run does not create OUT"
fi

# A caller-named LOADER holding shell metacharacters is single-quoted in
# the plan, so replaying the plan cannot execute it.
mkdir -p "$work/weird dir"
printf 'x' >"$work/weird dir/\$(touch pwned)"
planquote_rc=0
CMDLINE=-v LOADER="$work/weird dir/\$(touch pwned)" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w \
    "$here/run.sh" --plan >"$work/planquote.log" 2>&1 || planquote_rc=$?
if [ "$planquote_rc" -ne 0 ] ||
   ! grep -qF "push '$work/weird dir/\$(touch pwned)'" "$work/planquote.log" ||
   [ -e "$work/weird dir/pwned" ] || [ -e "$work/pwned" ] || [ -e ./pwned ]; then
    echo "run-test: FAIL: a metachar LOADER plan gave rc=$planquote_rc (want the single-quoted push line, nothing executed)" >&2
    sed -n '1,10p' "$work/planquote.log" >&2
    fail=1
else
    echo "run-test: pass: a metachar LOADER is single-quoted in the plan"
fi

[ "$fail" = 0 ] || { echo "run-test: FAIL" >&2; exit 1; }
rm -rf "$work"
# A --plan run preserves the previous run's evidence; a refusal before the
# readback (here the blind default FB) must not leave it readable either.
plant_evidence() {
    # The inputs were wiped with $work above; recreate the dummies the runs
    # below name (their contents are never read by a --plan run).
    mkdir -p "$work/run"
    for f in loader adt module; do : >"$work/$f"; done
    printf 'embedded-panic-log-size\0' >"$work/kernel"
    for f in panic.bin panic.txt panic.err screen.bin screen.png panic.before screen.before; do
        printf 'old %s\n' "$f" >"$work/run/$f"
    done
}
plant_evidence
stale_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --plan >"$work/plan-evidence.log" 2>&1 || stale_rc=$?
keep_ok=1
for f in panic.bin panic.txt panic.err screen.bin screen.png; do
    [ "$(cat "$work/run/$f" 2>/dev/null)" = "old $f" ] || keep_ok=0
done
if [ "${stale_rc:-0}" != 0 ] || [ "$keep_ok" != 1 ]; then
    echo "run-test: FAIL: a --plan run dropped or changed the previous evidence (rc=${stale_rc:-0})" >&2
    fail=1
else
    echo "run-test: pass: a --plan run preserves the previous evidence files"
fi
rm -rf "$work/run"
plant_evidence
stale_rc=0
env -u FB -u FB_PID -u FB_VA CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 WAIT=3 \
    "$here/run.sh" >"$work/stale-evidence.log" 2>&1 || stale_rc=$?
if [ "$stale_rc" -ne 2 ] || [ -e "$work/run/panic.txt" ] || [ -e "$work/run/panic.bin" ] ||
   [ -e "$work/run/panic.err" ] || [ -e "$work/run/screen.bin" ] ||
   [ -e "$work/run/screen.png" ] || [ -e "$work/run/panic.before" ] ||
   [ -e "$work/run/screen.before" ] || ! grep -qF "FB defaults to 0xa1500000" "$work/stale-evidence.log"; then
    echo "run-test: FAIL: a blind-FB refusal left stale evidence (rc=$stale_rc)" >&2
    sed -n '1,10p' "$work/stale-evidence.log" >&2
    fail=1
else
    echo "run-test: pass: a refusal drops the previous run's evidence files"
fi

# The drop happens before every validator, not just the blind-FB one:
# a bad number and a missing board package refuse before the jump too,
# and neither may leave the old evidence readable as this run's.
evidence_gone() {
    for f in panic.bin panic.txt panic.err screen.bin screen.png panic.before screen.before; do
        [ ! -e "$work/run/$f" ] || return 1
    done
    return 0
}
plant_evidence
stale_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=4096 H=16 W=abc WAIT=3 \
    "$here/run.sh" >"$work/stale-w.log" 2>&1 || stale_rc=$?
if [ "$stale_rc" -ne 2 ] || ! evidence_gone || ! grep -qF "W must be a decimal number" "$work/stale-w.log"; then
    echo "run-test: FAIL: a bad-geometry refusal left stale evidence (rc=$stale_rc)" >&2
    sed -n '1,10p' "$work/stale-w.log" >&2
    fail=1
else
    echo "run-test: pass: a bad-geometry refusal drops the previous evidence"
fi
plant_evidence
stale_rc=0
env -u CMDLINE PA1Q_DEVICE="$work/no-board-package" \
    LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" >"$work/stale-board.log" 2>&1 || stale_rc=$?
if [ "$stale_rc" -ne 1 ] || ! evidence_gone || ! grep -qF "no board package" "$work/stale-board.log"; then
    echo "run-test: FAIL: a missing-board refusal left stale evidence (rc=$stale_rc)" >&2
    sed -n '1,10p' "$work/stale-board.log" >&2
    fail=1
else
    echo "run-test: pass: a missing-board refusal drops the previous evidence"
fi
plant_evidence
: >"$work/kernel.bad"
stale_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel.bad" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --headless >"$work/stale-kernel.log" 2>&1 || stale_rc=$?
if [ "$stale_rc" -ne 1 ] || ! evidence_gone || ! grep -qF "has no DT panic region" "$work/stale-kernel.log"; then
    echo "run-test: FAIL: a DT-kernel refusal left stale evidence (rc=$stale_rc)" >&2
    sed -n '1,10p' "$work/stale-kernel.log" >&2
    fail=1
else
    echo "run-test: pass: a DT-kernel refusal drops the previous evidence"
fi

# Round-10: the evidence drop also precedes the ADT build and the
# freshness refusals. A stale default module and an unbuildable
# adtgen both refuse before the jump and neither may leave the old
# evidence readable as this run's.
plant_evidence
made_dummy=0
if [ ! -f "$module_default" ]; then
    : >"$module_default"; made_dummy=1
fi
touch -r "$here/handoff.c" "$work/ref"
touch -d 'next hour' "$here/handoff.c"
stale_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE= OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" >"$work/stale-module.log" 2>&1 || stale_rc=$?
touch -r "$work/ref" "$here/handoff.c"
[ "$made_dummy" = 0 ] || rm -f "$module_default"
if [ "$stale_rc" -ne 1 ] || ! evidence_gone || ! grep -qF "pa1q_handoff.ko is older than" "$work/stale-module.log"; then
    echo "run-test: FAIL: a stale-module refusal left stale evidence (rc=$stale_rc)" >&2
    sed -n '1,10p' "$work/stale-module.log" >&2
    fail=1
else
    echo "run-test: pass: a stale-module refusal drops the previous evidence"
fi
plant_evidence
cc2_adt_file="$here/../adt/out/pa1q.adt"
cc2_backup=""
if [ -f "$cc2_adt_file" ]; then
    cc2_backup=$work/cc2-adt.bak
    cp "$cc2_adt_file" "$cc2_backup"
    rm -f "$cc2_adt_file"
fi
stale_rc=0
CC=false CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" >"$work/stale-adtgen.log" 2>&1 || stale_rc=$?
if [ -n "$cc2_backup" ]; then cp "$cc2_backup" "$cc2_adt_file"; else rm -f "$cc2_adt_file"; fi
if [ "$stale_rc" -ne 1 ] || ! evidence_gone || ! grep -qF "run: cannot build adtgen" "$work/stale-adtgen.log"; then
    echo "run-test: FAIL: an adtgen-build refusal left stale evidence (rc=$stale_rc)" >&2
    sed -n '1,10p' "$work/stale-adtgen.log" >&2
    fail=1
else
    echo "run-test: pass: an adtgen-build refusal drops the previous evidence"
fi

# Round-4 pins: a directory named board.toml is not a board package; a
# width one past the BootProgress limit refuses by name; a bare 0x KLN
# address refuses at the host parser; the plan fetches the baseline
# before it jumps.
mkdir -p "$work/boarddir/board.toml"
boarddir_rc=0
env -u CMDLINE PA1Q_DEVICE="$work/boarddir" \
    LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --plan >"$work/boarddir.log" 2>&1 || boarddir_rc=$?
if [ "$boarddir_rc" -ne 1 ] || ! grep -qF "no board package" "$work/boarddir.log"; then
    echo "run-test: FAIL: a directory board.toml gave rc=$boarddir_rc (want no board package)" >&2
    sed -n '1,10p' "$work/boarddir.log" >&2
    fail=1
else
    echo "run-test: pass: a directory named board.toml is refused as no board package"
fi

expect_plan width8193 2 "outside the BootProgress limits" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=32772 H=300 W=8193 -- --plan

KLN='--kln-idmap 0x'
export KLN
expect_plan klnbare0x 2 "KLN must be" CMDLINE=-v -- --plan
unset KLN

plan_rc=0
CMDLINE=-v LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" OUT="$work/run" PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --plan >"$work/planorder.log" 2>&1 || plan_rc=$?
_base_line=$(grep -nF "screen.before" "$work/planorder.log" | head -n 1 | cut -d: -f1)
_jump_line=$(grep -nF -- "--go" "$work/planorder.log" | head -n 1 | cut -d: -f1)
if [ "$plan_rc" -ne 0 ] || [ -z "$_base_line" ] || [ -z "$_jump_line" ] ||
   [ "$_base_line" -ge "$_jump_line" ]; then
    echo "run-test: FAIL: the plan baseline/jump order is $_base_line/$_jump_line (want baseline first)" >&2
    sed -n '1,20p' "$work/planorder.log" >&2
    fail=1
else
    echo "run-test: pass: the plan fetches the baseline before the jump"
fi

# Round-6 pins: the default OUT names out/phone; a non-decimal W, a
# six-digit WAIT, a one-past-maximum dimension and a sub-baseline frame
# refuse rc2 at their gates; SU classes keep / and .; the BootProgress
# height boundary refuses only past 8192; KLN pairs split on runs of
# spaces; the jump line keeps token spaces after --kick and KLN; the
# headless fetch insmods the pushed device module; the painted log
# carries the exact pitched-stride line and no get-state chatter.
# The mid-suite wipe above removed the board fixture and the ADT
# generator output; the discovery pin below reads both, so restore them.
mkdir -p "$work/device"
printf '[payload]\nkernel_args = ["serial=0"]\n' >"$work/device/board.toml"
cc=${CC:-cc}
"$cc" -std=c11 -O2 -I"$here/../adt" -I"$here/../window" -o "$work/adtgen" \
    "$here/../adt/adt.c" "$here/../adt/pa1q_adt.c" "$here/../adt/gen.c" ||
    { echo "run-test: cannot rebuild the ADT fixture generator" >&2; exit 1; }
"$work/adtgen" --output "$work/adt.fixture" --memory 0x10000000 --cpus 8 \
    --panic-log 0xa1b80000 --panic-log-size 0x80000 \
    --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f ||
    { echo "run-test: cannot rebuild the ADT fixture" >&2; exit 1; }
plan_rc=0
env -u OUT PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
    FAKE_FB=0xa1500000 FAKE_PANIC="$panic" FAKE_PANIC_SIZE="$panic_size" \
    LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
    MODULE="$work/module" PANIC=0xa1b80000 PANIC_SIZE=0x80000 CMDLINE=-v \
    FB=0xa1500000 FB_ROW=$fb_row H=$fb_h W=$fb_w WAIT=3 \
    "$here/run.sh" --plan >"$work/defaultout.log" 2>&1 || plan_rc=$?
if [ "$plan_rc" -ne 0 ] || ! grep -qF "$here/out/phone/screen.before" "$work/defaultout.log"; then
    echo "run-test: FAIL: the default OUT is not out/phone (rc=$plan_rc)" >&2
    sed -n '1,10p' "$work/defaultout.log" >&2
    fail=1
else
    echo "run-test: pass: the default OUT is out/phone"
fi

expect_plan w1x1 2 "W must be a decimal number" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=16 W=1x1 WAIT=3 -- --plan
expect_plan wait100000 2 "WAIT must be at most five digits" \
    WAIT=100000 CMDLINE=-v -- --plan
expect_plan suabs 0 "/bin/su -c" \
    SU=/bin/su CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=384 W=64 WAIT=3 -- --plan
expect_plan sudot 0 "./su -c" \
    SU=./su CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=384 W=64 WAIT=3 -- --plan
expect_plan w16385 2 "exceed the module maxima" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=16 W=16385 WAIT=3 -- --plan
expect_plan h16385 2 "exceed the module maxima" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=16385 W=64 WAIT=3 -- --plan
expect_plan h8193 2 "outside the BootProgress limits" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=8193 W=64 WAIT=3 -- --plan
expect_plan h8192 0 "screen.before" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=8192 W=64 WAIT=3 -- --plan
if grep -qF "outside the BootProgress limits" "$work/h8192.log"; then
    echo "run-test: FAIL: H=8192 was refused on the BootProgress limits" >&2
    fail=1
else
    echo "run-test: pass: H=8192 stays inside the BootProgress limits"
fi
expect_plan base32764 2 "32768-byte baseline" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=4 H=8191 W=1 WAIT=3 -- --plan
expect_plan kickplan 0 "--kick --wdt 0" \
    KICK=1 CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=384 W=64 WAIT=3 -- --plan
# The 18-char length pin at the largest legal value: 0x8000000000000000
# (the old spelling here) is past fetch.sh's 2^62-1 BYTES bound and now
# refuses rc2 at the PANIC_SIZE gate (pszneg above).
expect_plan panicsize18 0 "0xa1b80000 0x3fffffffffffffff" \
    PANIC_SIZE=0x3fffffffffffffff CMDLINE=-v -- --headless --plan

KLN='--kln-idmap 0x1000  --kln-clean 0x2000'
export KLN
expect_plan klndblspace 0 "screen.before" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=384 W=64 WAIT=3 -- --plan
KLN='--kln-clean 0x2000'
export KLN
expect_plan klnplan 0 "--kln-clean 0x2000 --wdt 0" \
    CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=384 W=64 WAIT=3 -- --plan
unset KLN

# A directory at the default module path is missing, not fresh: the
# freshness gate tests -f. (Restored immediately; the .ko is a build
# product this suite never rebuilds.)
_modback=""
if [ -e "$here/pa1q_handoff.ko" ]; then
    mv "$here/pa1q_handoff.ko" "$here/pa1q_handoff.ko.testbak"
    _modback=1
fi
mkdir -p "$here/pa1q_handoff.ko"
expect_plan moddir 1 "missing $here/pa1q_handoff.ko; build it first" \
    MODULE= CMDLINE=-v -- --plan
rmdir "$here/pa1q_handoff.ko"
if [ -n "$_modback" ]; then
    mv "$here/pa1q_handoff.ko.testbak" "$here/pa1q_handoff.ko"
fi

# The discovery branch recreates adt/out before building adt-check into
# it: with the directory removed the plan still succeeds.
_adtout="$here/../adt/out"
_adtback="$work/adtout-backup"
rm -rf "$_adtback"
if [ -e "$_adtout" ]; then
    mv "$_adtout" "$_adtback"
fi
expect_plan adtdiscover 0 "<ramoops-pa>" \
    PANIC= ADT="$work/adt.fixture" CMDLINE=-v FB=0xa1500000 FB_ROW=4096 H=16 W=64 WAIT=3 -- --headless --plan
if [ -d "$_adtout" ]; then
    echo "run-test: pass: the discovery branch recreates adt/out"
else
    echo "run-test: FAIL: the discovery branch did not recreate adt/out" >&2
    fail=1
fi
rm -rf "$_adtout"
if [ -e "$_adtback" ]; then
    mv "$_adtback" "$_adtout"
fi

[ "$fail" = 0 ] || { echo "run-test: FAIL" >&2; exit 1; }
echo "run-test: pass"
