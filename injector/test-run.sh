#!/bin/sh
# Host test of injector/run.sh's readback proof, with a fake adb. It drives the
# real script through a jump, a reboot and a fetched frame, and checks that a
# painted frame passes while an unchanged frame, the stub's bar and a jump with
# no reboot are refused. That is the software half of the phone session: no
# device, but the same shell code the device run executes.
#
#   ./test-run.sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
work=$out/run-test
rm -rf "$work"
mkdir -p "$work/fakebin" "$work/state"

# A fake adb: answers the boot id, records the jump, and renders the peek hex
# lines the module would print. Frame bytes are zero before the jump; after it
# they are zero, painted (00 00 00 ff) or the stub's bar (56 34 12 ff).
fake=$work/fakebin/adb
cat >"$fake" <<'EOF'
#!/bin/sh
state=${FAKE_STATE:?}
jumped=0
[ -f "$state/jumped" ] && jumped=1
mode=$(cat "$state/mode" 2>/dev/null || echo unchanged)

if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
[ "$1" = push ] && exit 0

[ "$1" = shell ] || exit 2
case $2 in
"su -c id")
    echo "uid=0(root) gid=0(root)"
    exit 0 ;;
"cat /proc/sys/kernel/random/boot_id")
    if [ "$jumped" = 1 ] && [ "$(cat "$state/reboot" 2>/dev/null)" = yes ]; then
        echo boot-b
    else
        cat "$state/boot_id"
    fi
    exit 0 ;;
su\ -c\ \'sh\ -s\')
    fb=$((FAKE_FB))
    frame=$((FAKE_FRAME))
    exec awk -v fb="$fb" -v frame="$frame" -v jumped="$jumped" -v mode="$mode" '
    function h2d(s,  i, c, v) {
        v = 0
        for (i = 1; i <= length(s); i++) {
            c = index("0123456789abcdef", substr(tolower(s), i, 1)) - 1
            if (c < 0) return -1
            v = v * 16 + c
        }
        return v
    }
    function byte(o) {
        if (!jumped || mode == "unchanged") return 0
        if (mode == "bar") {
            if (o == 0) return 0x56
            if (o == 1) return 0x34
            if (o == 2) return 0x12
            if (o == 3) return 0xff
            return 0
        }
        if (o == 3) return 0xff
        return 0
    }
    /^insmod .*peek=0x/ {
        at = 0; n = 0
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^peek=/) { sub(/^peek=/, "", $i); sub(/^0x/, "", $i); at = h2d($i) }
            if ($i ~ /^peek_bytes=/) { sub(/^peek_bytes=/, "", $i); n = $i + 0 }
        }
        for (off = 0; off < n; off += 32) {
            line = ""
            for (j = 0; j < 32 && off + j < n; j++) {
                o = at + off + j - fb
                if (o < 0 || o >= frame) v = 0
                else v = byte(o)
                line = line sprintf("%02x", v)
            }
            printf "[    0.000001] pa1q: %04x: %s\n", off, line
        }
    }
    ' ;;

*--go*)
    : >"$state/jumped"
    # The loader does not return on a real jump; a zero exit is the failure the
    # script must not read as success.
    exit 1 ;;
esac
exit 0
EOF
chmod +x "$fake"

# The script checks its inputs exist; these are never read by the fake.
for f in loader kernel adt module; do
    : >"$work/$f"
done

frame=65536

run_case() {
    name=$1 mode=$2 reboot=$3 expect=$4 want=$5
    rm -rf "$work/run" "$work/state"
    mkdir -p "$work/run" "$work/state"
    printf 'boot-a\n' >"$work/state/boot_id"
    printf '%s\n' "$mode" >"$work/state/mode"
    printf '%s\n' "$reboot" >"$work/state/reboot"

    rc=0
    PATH="$work/fakebin:$PATH" FAKE_STATE="$work/state" \
        FAKE_FB=0xa1500000 FAKE_FRAME="$frame" \
        LOADER="$work/loader" KERNEL="$work/kernel" ADT="$work/adt" \
        MODULE="$work/module" OUT="$work/run" \
        PANIC=0xa1b80000 PANIC_SIZE=0x80000 \
        FB=0xa1500000 FB_ROW=4096 H=16 W=64 WAIT=3 \
        "$here/run.sh" >"$work/$name.log" 2>&1 || rc=$?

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
    if [ -e "$work/run/screen.before" ]; then
        echo "run-test: FAIL: $name left the frame baseline behind" >&2
        return 1
    fi
    echo "run-test: pass: $name ($want)"
}

fail=0
run_case painted painted yes ok "run: done" || fail=1
run_case unchanged unchanged yes fail "no takeover" || fail=1
run_case bar bar yes fail "stub bar" || fail=1
run_case no-reboot painted no fail "did not reboot" || fail=1

[ "$fail" = 0 ] || { echo "run-test: FAIL" >&2; exit 1; }
echo "run-test: pass"
