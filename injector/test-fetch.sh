#!/bin/sh
# Host test of injector/fetch.sh, with a fake adb that answers like the module's
# peek path. It checks the three things the device run cannot be repeated for:
# chunk boundaries, the dmesg extraction, and the short-read failure.
#
#   ./test-fetch.sh
#
# OUT names the build directory (default out/).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
mkdir -p "$out"
fetch=$here/fetch.sh

# A fake adb modelling the device shell: `dmesg -C` clears a ring file,
# `insmod` appends the module's peek lines to it (and fails if already
# loaded), `rmmod` unloads it, `dmesg` prints the ring. Deleting any plan
# step from fetch.sh's generated script therefore loses or duplicates
# bytes here instead of passing unseen. Payload bytes derive from the
# peek address page, so swapped chunk lines produce swapped bytes.
work=$out/fetch-test
rm -rf "$work"
mkdir -p "$work"
export FAKE_RING=$work/ring
fake=$out/fake-adb
cat >"$fake" <<'EOF'
#!/bin/sh
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
[ "$1" = shell ] && [ "$2" = "su -c 'sh -s'" ] || exit 2
ring=$FAKE_RING
loaded=$FAKE_RING.loaded
tryfile=$FAKE_RING.try
keepfile=$FAKE_RING.keep
: >"$ring"
rm -f "$loaded" "$keepfile"
echo 0 >"$tryfile"
while IFS= read -r line; do
    case "$line" in
    'dmesg -C')
        # FAKE_DUPCHUNK: after a good chunk the next clear silently does
        # nothing, modelling a failed clear on the phone.
        if [ -e "$keepfile" ]; then
            rm -f "$keepfile"
        else
            : >"$ring"
        fi
        ;;
    'insmod '*)
        tries=$(cat "$tryfile" 2>/dev/null || echo 0)
        if [ "${FAKE_DUPCHUNK:-0}" = 1 ] && [ "$tries" -ge 1 ]; then
            echo "insmod: ERROR: failed to load pa1q_handoff"
        elif [ -e "$loaded" ]; then
            echo "insmod: ERROR: module already loaded"
        else
            rest=${line#*peek=}
            at=${rest%% *}
            rest=${line#*peek_bytes=}
            n=${rest%% *}
            page=$(($at / 4096))
            # The real module prints the header address with %lx (no 0x);
            # printing the plan's 0x form here would pass a header check
            # the phone's lines could never satisfy.
            printf '[    0.000000] pa1q: peek %s+%s\n' "${at#0x}" "$n" >>"$ring"
            awk -v page="$page" -v n="$n" 'BEGIN { for (off = 0; off < n; off += 32) { s = ""; for (j = 0; j < 32 && off + j < n; j++) s = s sprintf("%02x", (page + off + j) % 256); printf "[    0.000001] pa1q: %04x: %s\n", off, s } }' >>"$ring"
            : >"$loaded"
            echo 1 >"$tryfile"
            if [ "${FAKE_DUPCHUNK:-0}" = 1 ]; then : >"$keepfile"; fi
        fi
        ;;
    'rmmod '*)
        if [ -e "$loaded" ]; then
            rm -f "$loaded"
        else
            echo "rmmod: ERROR: module not loaded"
        fi
        ;;
    'dmesg')
        # FAKE_SWAP: the first two payload lines of the chunk change
        # places (ring line 1 is the header, lines 2-3 the first data).
        if [ "${FAKE_SWAP:-0}" = 1 ]; then
            awk 'NR==2{a=$0; next} NR==3{print; print a; next} {print}' "$ring"
        else
            cat "$ring"
        fi
        ;;
    *)
        echo "fake-adb: unknown plan line: $line" >&2
        exit 2
        ;;
    esac
done
exit 0
EOF
chmod +x "$fake"

# A --plan line check that also asserts the exit status: in a pipeline the
# shell reports grep's status, so "... --plan ... | grep -qx line" passed a
# fetch that printed the line and then exited nonzero.
check_plan() {
    _exp=$1; shift
    _out=$("$fetch" --plan "$@" 2>/dev/null) || {
        echo "fetch: FAIL: --plan $* exited nonzero" >&2; exit 1; }
    printf '%s\n' "$_out" | grep -qx "$_exp" ||
        { echo "fetch: FAIL: --plan $*: plan line '$_exp' missing" >&2; exit 1; }
}

# Two chunks and a tail at the default chunk: 32768 + 32768 + 1000 bytes.
chunk=32768
want=$((chunk * 2 + 1000))
ADB=$fake "$fetch" 0xa1500000 "$want" "$work/ram.bin"

if [ ! -s "$work/ram.bin" ]; then
    echo "fetch: FAIL: no output" >&2
    exit 1
fi
size=$(wc -c <"$work/ram.bin")
size=$(printf '%s' "$size" | tr -d ' ')
# Read one byte without a pipeline masking od's status, and refuse an
# empty/non-numeric read instead of letting `[ "" -ne N ]` go false.
byte_at() {
    _raw=$(od -An -tu1 -j "$1" -N1 "$work/ram.bin") || {
        echo "fetch: FAIL: od could not read byte $1" >&2; exit 1; }
    printf '%s' "$_raw" | tr -d ' \n'
}
# Payload byte at chunk offset o of a chunk at page p is (p + o) % 256, so
# a wrong boundary, a swapped chunk, or a duplicated chunk shows up as a
# wrong byte, not just a wrong length.
p0=$((0xa1500000 / 4096))
p1=$((0xa1508000 / 4096))
p2=$((0xa1510000 / 4096))
exp_last=$(( (p0 + chunk - 1) % 256 ))
exp_first1=$(( p1 % 256 ))
exp_tail=$(( (p2 + 999) % 256 ))
last=$(byte_at $((chunk - 1)))
first1=$(byte_at "$chunk")
tail=$(byte_at $((chunk * 2 + 999)))
for v in "$last" "$first1" "$tail"; do
    case $v in
    ''|*[!0-9]*) echo "fetch: FAIL: a boundary byte read as '$v'" >&2; exit 1 ;;
    esac
done
if [ "$size" -ne "$want" ] || [ "$last" -ne "$exp_last" ] ||
   [ "$first1" -ne "$exp_first1" ] || [ "$tail" -ne "$exp_tail" ]; then
    echo "fetch: FAIL: got $size bytes, last=$last first1=$first1 tail=$tail (want $want, $exp_last, $exp_first1, $exp_tail)" >&2
    exit 1
fi
# No intermediate survives a successful read.
[ ! -e "$work/ram.bin.hex" ] && [ ! -e "$work/ram.bin.hex.raw" ] &&
[ ! -e "$work/ram.bin.hex.script" ] ||
    { echo "fetch: FAIL: a successful read left intermediates behind" >&2; exit 1; }

# A chunk that overflows the 128 KiB ring must be refused, not silently
# evicted: the host would compare a short read against the full length.
if ADB=$fake CHUNK=65536 "$fetch" --plan 0xa1b80000 70000 >/dev/null 2>&1; then
    echo "fetch: FAIL: a 64 KiB chunk was accepted" >&2
    exit 1
fi

# The plan names the addresses the host computed, never a device-side sum.
# Compare the whole plan byte for byte: presence-only line checks passed
# with the two equal 32 KiB chunk lines swapped, reading the halves from
# exchanged addresses. The default chunk is 32 KiB so one peek's 32-byte
# lines fit the 128 KiB ring.
plan_got=$("$fetch" --plan 0xa1b80000 70000) || {
    echo "fetch: FAIL: --plan 70000 exited nonzero" >&2; exit 1; }
printf '%s\n' "$plan_got" >"$work/plan.got"
cat >"$work/plan.want" <<'EOF'
dmesg -C
insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=32768
rmmod pa1q_handoff
dmesg
dmesg -C
insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b88000 peek_bytes=32768
rmmod pa1q_handoff
dmesg
dmesg -C
insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b90000 peek_bytes=4464
rmmod pa1q_handoff
dmesg
EOF
cmp "$work/plan.want" "$work/plan.got" ||
    { echo "fetch: FAIL: the 70000-byte plan differs (order, addresses or steps):" >&2
      diff "$work/plan.want" "$work/plan.got" >&2; exit 1; }

# BYTES is decimal: a leading zero must not turn 0100 into octal 64 (or make
# 08 a shell arithmetic error), and 17+ significant digits must be refused
# instead of wrapping in shell arithmetic to a small size.
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=100' 0xa1b80000 0100
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=8' 0xa1b80000 08
if "$fetch" --plan 0x10000000000000000 4096 >/dev/null 2>&1; then
    echo "fetch: FAIL: a 65-bit ADDRESS was accepted" >&2
    exit 1
fi
if "$fetch" --plan 0xa1b80000 0x10000000000000000 >/dev/null 2>&1; then
    echo "fetch: FAIL: a BYTES value past 64 bits was accepted" >&2
    exit 1
fi
# ADDRESS+BYTES past 2^64 wrapped the later chunks' peek= addresses to small
# values, silently reading a different region than the one named.
if "$fetch" --plan 0xfffffffffffffff0 70000 >/dev/null 2>&1; then
    echo "fetch: FAIL: an ADDRESS+BYTES range past 2^64 was accepted" >&2
    exit 1
fi
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0x8000000000008000 peek_bytes=32768' 0x8000000000000000 70000
# BYTES past 2^62-1 wraps the doubled hex-digit count the length check uses.
if "$fetch" --plan 0xa1b80000 0x4000000000000000 >/dev/null 2>&1; then
    echo "fetch: FAIL: a BYTES value past 2^62-1 was accepted" >&2
    exit 1
fi
# One prefix only: stripping 0x then 0X accepted 0x0X1000 as 0x1000, reading
# a different address than the one named.
if "$fetch" --plan 0x0X1000 4096 >/dev/null 2>&1; then
    echo "fetch: FAIL: a double-prefixed ADDRESS was accepted" >&2
    exit 1
fi
if "$fetch" --plan 0xa1b80000 0x0X1000 >/dev/null 2>&1; then
    echo "fetch: FAIL: a double-prefixed BYTES was accepted" >&2
    exit 1
fi
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=4096' 0XA1B80000 4096
# Bare ADDRESS, hex BYTES (either prefix case), and a range ending exactly
# at 2^64 are all valid; BYTES=0 and CHUNK=0 refuse by name.
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=16' a1b80000 16
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=256' 0xa1b80000 0x100
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=16' 0xa1b80000 0X10
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xffffffffffff8000 peek_bytes=32768' 0xffffffffffff0000 65536
zero_rc=0
zero_out=$("$fetch" --plan 0xa1b80000 0 2>&1 >/dev/null) || zero_rc=$?
{ [ "$zero_rc" -eq 2 ] && [ -n "$zero_out" ]; } ||
    { echo "fetch: FAIL: BYTES=0 gave rc=$zero_rc out='$zero_out'" >&2; exit 1; }
case $zero_out in
*"BYTES must be positive"*) ;;
*) echo "fetch: FAIL: BYTES=0 was not refused by name: $zero_out" >&2; exit 1 ;;
esac
# ADDRESS=0 is the module's peek=0 sentinel: the plan must refuse it, not
# print an insmod line that loads the module normally and reads nothing.
addr0_rc=0
addr0_out=$("$fetch" --plan 0 4096 2>&1 >/dev/null) || addr0_rc=$?
{ [ "$addr0_rc" -eq 2 ] && [ -n "$addr0_out" ]; } ||
    { echo "fetch: FAIL: ADDRESS=0 gave rc=$addr0_rc out='$addr0_out'" >&2; exit 1; }
case $addr0_out in
*"no-peek sentinel"*) ;;
*) echo "fetch: FAIL: ADDRESS=0 was not refused by name: $addr0_out" >&2; exit 1 ;;
esac
if ADB=$fake "$fetch" 0x0 4096 "$work/addr0.bin" >/dev/null 2>&1; then
    echo "fetch: FAIL: a production ADDRESS=0 fetch was accepted" >&2
    exit 1
fi
[ ! -e "$work/addr0.bin" ] ||
    { echo "fetch: FAIL: the ADDRESS=0 refusal left output behind" >&2; exit 1; }
chunk0_rc=0
chunk0_out=$(CHUNK=0 "$fetch" --plan 0xa1b80000 16 2>&1 >/dev/null) || chunk0_rc=$?
{ [ "$chunk0_rc" -eq 2 ] && [ -n "$chunk0_out" ]; } ||
    { echo "fetch: FAIL: CHUNK=0 gave rc=$chunk0_rc out='$chunk0_out'" >&2; exit 1; }
case $chunk0_out in
*"CHUNK must be 1..32768"*) ;;
*) echo "fetch: FAIL: CHUNK=0 was not refused by name: $chunk0_out" >&2; exit 1 ;;
esac
# A validation refusal happens before the fetch: it must still remove the
# previous run's output, or a stale file reads as this run's evidence.
printf 'stale\n' >"$work/stale.bin"
printf 'stale\n' >"$work/stale.bin.hex"
if ADB=$fake "$fetch" nothex 4096 "$work/stale.bin" >/dev/null 2>&1; then
    echo "fetch: FAIL: a non-hex ADDRESS was accepted" >&2
    exit 1
fi
[ ! -e "$work/stale.bin" ] && [ ! -e "$work/stale.bin.hex" ] ||
    { echo "fetch: FAIL: a refused fetch left stale output behind" >&2; exit 1; }
# An extra argument is a usage refusal, but $3 still names this run's output:
# the stale file there must be swept before refusing, not left readable.
printf 'stale\n' >"$work/stale.bin"
if ADB=$fake "$fetch" 0xa1500000 4096 "$work/stale.bin" extra >/dev/null 2>&1; then
    echo "fetch: FAIL: an extra argument was accepted" >&2
    exit 1
fi
[ ! -e "$work/stale.bin" ] ||
    { echo "fetch: FAIL: a usage refusal left stale output behind" >&2; exit 1; }
# SU/MODULE land unquoted in the device shell text: a metacharacter is a
# root command on the phone, so both refuse before any device command.
printf 'stale\n' >"$work/stale.bin"
meta_rc=0
meta_out=$(MODULE='mod;id' ADB=$fake "$fetch" 0xa1500000 4096 "$work/stale.bin" 2>&1 >/dev/null) || meta_rc=$?
{ [ "$meta_rc" -eq 2 ] && [ ! -e "$work/stale.bin" ]; } ||
    { echo "fetch: FAIL: a MODULE with ';' gave rc=$meta_rc or left output" >&2; exit 1; }
case $meta_out in
*"MODULE must be a plain path"*) ;;
*) echo "fetch: FAIL: a MODULE with ';' was not refused by name: $meta_out" >&2; exit 1 ;;
esac
# Recreate the stale file: the MODULE case above already consumed the
# first one, so without this the SU sweep below asserts nothing.
printf 'stale\n' >"$work/stale.bin"
printf 'stale\n' >"$work/stale.bin.hex"
meta_rc=0
meta_out=$(SU='su;id' ADB=$fake "$fetch" 0xa1500000 4096 "$work/stale.bin" 2>&1 >/dev/null) || meta_rc=$?
{ [ "$meta_rc" -eq 2 ] && [ ! -e "$work/stale.bin" ] && [ ! -e "$work/stale.bin.hex" ]; } ||
    { echo "fetch: FAIL: an SU with ';' gave rc=$meta_rc or left output" >&2; exit 1; }
case $meta_out in
*"SU must be a bare command"*) ;;
*) echo "fetch: FAIL: an SU with ';' was not refused by name: $meta_out" >&2; exit 1 ;;
esac
# A CHUNK past int64 made `[` error (status 2, false here), bypassing the
# 1..32768 cap and printing a wrapped peek_bytes into the device script. The
# refusal must be clean: exit 2 and no plan line at all (the old code exited 1
# from printf after already printing the corrupt insmod line).
chunk_rc=0
chunk_out=$(CHUNK=99999999999999999999999999 "$fetch" --plan 0xa1500000 16 2>/dev/null) || chunk_rc=$?
if [ "$chunk_rc" -ne 2 ] || [ -n "$chunk_out" ]; then
    echo "fetch: FAIL: a CHUNK past 64 bits gave rc=$chunk_rc out='$chunk_out'" >&2
    exit 1
fi
CHUNK=032768 check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=16' 0xa1500000 16

# A short read must fail loudly instead of writing a short file.
short=$out/fake-adb-short
sed 's/off < n; off += 32/off < n - 32; off += 32/' "$fake" >"$short"
chmod +x "$short"
if ADB=$short "$fetch" 0xa1500000 4096 "$work/short.bin" >/dev/null 2>&1; then
    echo "fetch: FAIL: a short read was accepted" >&2
    exit 1
fi
[ ! -e "$work/short.bin.hex" ] && [ ! -e "$work/short.bin" ] ||
    { echo "fetch: FAIL: the short read left output behind" >&2; exit 1; }

# A duplicated chunk must refuse: chunk 2's dmesg -C fails to clear and its
# insmod fails, so its dmesg reprints chunk 1. Two equal full chunks keep
# the aggregate hex count exact, so only the header address sequence (or
# the content) exposes the copy; fetch must refuse, never write chunk 1
# twice as a full read.
dup_rc=0
dup_out=$(FAKE_DUPCHUNK=1 ADB=$fake "$fetch" 0xa1500000 65536 "$work/dup.bin" 2>&1 >/dev/null) || dup_rc=$?
{ [ "$dup_rc" -eq 1 ] && [ ! -e "$work/dup.bin" ]; } ||
    { echo "fetch: FAIL: a duplicated chunk gave rc=$dup_rc or left output" >&2; exit 1; }
case $dup_out in
*"wrong chunk addresses"*) ;;
*) echo "fetch: FAIL: a duplicated chunk was not refused by name: $dup_out" >&2; exit 1 ;;
esac

# Two payload lines swapped inside a chunk keep the byte count and every
# chunk total: only the per-line offset climb refuses this.
swap_rc=0
swap_out=$(FAKE_SWAP=1 ADB=$fake "$fetch" 0xa1500000 4096 "$work/swap.bin" 2>&1 >/dev/null) || swap_rc=$?
{ [ "$swap_rc" -eq 1 ] && [ ! -e "$work/swap.bin" ]; } ||
    { echo "fetch: FAIL: swapped peek lines gave rc=$swap_rc or left output" >&2; exit 1; }
case $swap_out in
*"out of order"*) ;;
*) echo "fetch: FAIL: swapped peek lines were not refused by name: $swap_out" >&2; exit 1 ;;
esac

# A dying device read (the first phone run's adb exit 255) must surface the
# phone's own output, not just the host exit code: that text is the only
# evidence of whether insmod or su refused.
dying=$out/fake-adb-dying
cat >"$dying" <<'EOF'
#!/bin/sh
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
# The device error goes to stdout, as real adb merges the phone's stderr
# into its stdout: fetch captures that into $raw and shows the tail. Writing
# it to the fake's own stderr would reach this test's log directly and pass
# even with show_device_tail removed. Thirty numbered lines pin the tail
# window: only the last 20 may show (lines 12-31), so a head/tail swap or a
# one-line grab both fail.
i=1
while [ "$i" -le 30 ]; do
    printf 'device line %02d\n' "$i"
    i=$((i + 1))
done
echo "insmod: failed to load /data/local/tmp/pa1q_handoff.ko: No such file or directory"
exit 255
EOF
chmod +x "$dying"
if ADB=$dying "$fetch" 0xa1500000 4096 "$work/dying.bin" >"$work/dying.out" 2>&1; then
    echo "fetch: FAIL: a dead device read was accepted" >&2
    exit 1
fi
grep -q "failed to load" "$work/dying.out" ||
    { echo "fetch: FAIL: the device error was not shown:" >&2; cat "$work/dying.out" >&2; exit 1; }
grep -q "device line 12" "$work/dying.out" ||
    { echo "fetch: FAIL: the tail window lost line 12 (want the last 20 lines)" >&2; exit 1; }
grep -q "device line 05" "$work/dying.out" &&
    { echo "fetch: FAIL: line 05 shown; show_device_tail is not a 20-line tail" >&2; exit 1; }
[ ! -e "$work/dying.bin" ] && [ ! -e "$work/dying.bin.hex" ] &&
[ ! -e "$work/dying.bin.hex.raw" ] && [ ! -e "$work/dying.bin.hex.script" ] ||
    { echo "fetch: FAIL: the dead read left output behind" >&2; exit 1; }

# A phone without root (su -c id fails) must refuse at the precheck, before
# any device script runs: the fake records whether `sh -s` was ever called.
noroot=$out/fake-adb-noroot
cat >"$noroot" <<'EOF'
#!/bin/sh
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    exit 1
fi
: >"$FAKE_NOROOT_MARKER"
echo "should never run"
exit 0
EOF
chmod +x "$noroot"
export FAKE_NOROOT_MARKER=$work/noroot-marker
printf 'stale\n' >"$work/noroot.bin"
noroot_rc=0
noroot_out=$(ADB=$noroot "$fetch" 0xa1500000 4096 "$work/noroot.bin" 2>&1 >/dev/null) || noroot_rc=$?
{ [ "$noroot_rc" -eq 1 ] && [ ! -e "$work/noroot.bin" ] && [ ! -e "$FAKE_NOROOT_MARKER" ]; } ||
    { echo "fetch: FAIL: a rootless phone gave rc=$noroot_rc marker=$(test -e "$FAKE_NOROOT_MARKER" && echo yes || echo no)" >&2; exit 1; }
case $noroot_out in
*"no root shell"*) ;;
*) echo "fetch: FAIL: a rootless phone was not refused by name: $noroot_out" >&2; exit 1 ;;
esac

# An inherited `status` must not be read as this run's adb exit code: the
# success path never assigns it, so ${status:-0} kept the caller's value and
# reported a good read as "adb exit 9".
if ! status=9 ADB=$fake "$fetch" 0xa1500000 4096 "$work/status.bin" >/dev/null 2>&1; then
    echo "fetch: FAIL: an inherited status variable poisoned a good read" >&2
    exit 1
fi
[ -s "$work/status.bin" ] && [ ! -e "$work/status.bin.hex" ] &&
[ ! -e "$work/status.bin.hex.raw" ] ||
    { echo "fetch: FAIL: the inherited-status read wrote no output or left intermediates" >&2; exit 1; }

# A failing decode (disk full) must not leave a partial output that reads
# as this run's evidence: set -e alone exited past the cleanup below it.
mkdir -p "$work/fakebin"
printf '#!/bin/sh\necho partial\nexit 1\n' >"$work/fakebin/xxd"
chmod +x "$work/fakebin/xxd"
if PATH="$work/fakebin:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/decode.bin" >/dev/null 2>&1; then
    echo "fetch: FAIL: a failed xxd decode was accepted" >&2
    exit 1
fi
[ ! -e "$work/decode.bin" ] && [ ! -e "$work/decode.bin.hex" ] &&
[ ! -e "$work/decode.bin.hex.raw" ] ||
    { echo "fetch: FAIL: the failed decode left output behind" >&2; exit 1; }

# A failing extraction (the sed that mines peek lines out of the device
# output) must not exit past cleanup under set -e, leaving the partial
# .hex and the raw device output readable as this run's evidence.
mkdir -p "$work/fakebin2"
real_sed=$(command -v sed)
printf '#!/bin/sh\ncase "$*" in\n*pa1q:*) echo partialhex; exit 1 ;;\nesac\nexec %s "$@"\n' "$real_sed" >"$work/fakebin2/sed"
chmod +x "$work/fakebin2/sed"
sed_rc=0
sed_out=$(PATH="$work/fakebin2:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/sedfail.bin" 2>&1 >/dev/null) || sed_rc=$?
if [ "$sed_rc" -eq 0 ]; then
    echo "fetch: FAIL: a failed extraction was accepted" >&2
    exit 1
fi
[ ! -e "$work/sedfail.bin" ] && [ ! -e "$work/sedfail.bin.hex" ] &&
[ ! -e "$work/sedfail.bin.hex.raw" ] ||
    { echo "fetch: FAIL: the failed extraction left output behind" >&2; exit 1; }
case $sed_out in
*"could not extract"*) ;;
*) echo "fetch: FAIL: the failed extraction was not refused by name: $sed_out" >&2; exit 1 ;;
esac

rm -rf "$work"
rm -f "$fake" "$short" "$dying" "$noroot"
echo "fetch: pass"
