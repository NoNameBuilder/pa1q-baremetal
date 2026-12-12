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
mkdir -p "$work" "$work/tmp"
# fetch's intermediates are mktemp files under TMPDIR: pointing it at a
# controlled empty directory makes a leaked intermediate observable (the
# EXIT trap is the only thing that removes stream/hexdata/heads).
export TMPDIR=$work/tmp
export FAKE_RING=$work/ring
fake=$out/fake-adb
cat >"$fake" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    [ "${FAKE_DAEMON:-0}" = 1 ] &&
        printf '* daemon not running; starting now at tcp:5037\n* daemon started successfully\n' >&2
    if [ "${FAKE_GETSTATE_RC:-0}" != 0 ]; then
        [ -n "${FAKE_GETSTATE_ERR:-}" ] && printf '%s\n' "$FAKE_GETSTATE_ERR" >&2
        exit "$FAKE_GETSTATE_RC"
    fi
    printf '%s\n' "${FAKE_GETSTATE:-device}"
    exit 0
fi
if [ "$1" = shell ] && [ "$2" = "${FAKE_SU:-su} -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    [ "${FAKE_IDERR:-0}" = 1 ] && echo "id-warn" >&2
    exit 0
fi
[ "$1" = shell ] && [ "$2" = "${FAKE_SU:-su} -c 'sh -s'" ] || exit 2
[ "${FAKE_MAINERR:-0}" = 1 ] && echo "adb host warn" >&2
ring=$FAKE_RING
loaded=$FAKE_RING.loaded
tryfile=$FAKE_RING.try
keepfile=$FAKE_RING.keep
: >"$ring"
rm -f "$loaded" "$keepfile"
if [ "${FAKE_PRELOAD:-0}" = 1 ]; then : >"$loaded"; fi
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
        case "$line" in
        "insmod ${FAKE_MODULE:-/data/local/tmp/pa1q_handoff.ko} "*) ;;
        *) echo "fake-adb: wrong module path in: $line" >&2; exit 2 ;;
        esac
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
            # FAKE_SKIP2: later peeks print nothing at all (a silent load
            # failure): only the header sequence's running total exposes
            # the missing chunk.
            if [ "${FAKE_SKIP2:-0}" = 1 ] && [ "$tries" -ge 1 ]; then
                echo 1 >"$tryfile"
            elif [ -n "${FAKE_STREAM:-}" ]; then
                # Crafted per-chunk streams for the climb/heads guards:
                # fixed lines by try index, no generated payload.
                case "${FAKE_STREAM}:$tries" in
                trans6:0) printf '[    0.000000] pa1q: peek a1500000+4\n[    0.000001] pa1q: 0: aabbccdd\n[    0.000001] pa1q: 4: eeff\n' >>"$ring" ;;
                trans6:1) printf '[    0.000000] pa1q: peek a1500004+4\n[    0.000001] pa1q: 0: 00112233\n' >>"$ring" ;;
                skipoff:0) printf '[    0.000000] pa1q: peek a1500000+6\n[    0.000001] pa1q: 0: aabb\n[    0.000001] pa1q: 4: ccdd\n[    0.000001] pa1q: 4: eeff\n' >>"$ring" ;;
                dupoff:0) printf '[    0.000000] pa1q: peek a1500000+4\n[    0.000001] pa1q: 0: aabb\n[    0.000001] pa1q: 0: ccdd\n' >>"$ring" ;;
                overlong:0) printf '[    0.000000] pa1q: peek a1500000+2\n[    0.000001] pa1q: 0: aabb\n[    0.000001] pa1q: 2: ccdd\n' >>"$ring" ;;
                wrongaddr:0) printf '[    0.000000] pa1q: peek a1500000+4\n[    0.000001] pa1q: 0: aabbccdd\n' >>"$ring" ;;
                wrongaddr:1) printf '[    0.000000] pa1q: peek a1509999+4\n[    0.000001] pa1q: 0: 00112233\n' >>"$ring" ;;
                count4:0) printf '[    0.000000] pa1q: peek a1500000+4\n[    0.000001] pa1q: 0: aabbccdd\n' >>"$ring" ;;
                extra0:0) printf '[    0.000000] pa1q: peek a1500000+4\n[    0.000001] pa1q: 0: aabbccdd\n[    0.000001] pa1q: peek a1500004+0\n' >>"$ring" ;;
                shortcounts:0) printf '[    0.000000] pa1q: peek a1500000+2\n[    0.000001] pa1q: 0: aabb\n' >>"$ring" ;;
                shortcounts:1) printf '[    0.000000] pa1q: peek a1500004+2\n[    0.000001] pa1q: 0: ccdd\n' >>"$ring" ;;
                wrapaddr:0) printf '[    0.000000] pa1q: peek 100000000a1500000+4\n[    0.000001] pa1q: 0: aabbccdd\n' >>"$ring" ;;
                leadzero:0) printf '[    0.000000] pa1q: peek 008000000000000101+4\n[    0.000001] pa1q: 0: aabbccdd\n' >>"$ring" ;;
                hoff5:0) printf '[    0.000000] pa1q: peek a1500000+0000004\n[    0.000001] pa1q: 0: aabbccdd\n' >>"$ring" ;;
                coff8:0) printf '[    0.000000] pa1q: peek a1500000+00000004\n[    0.000001] pa1q: 0: aabbccdd\n' >>"$ring" ;;
                pad8cnt:0) printf '[    0.000000] pa1q: peek a1500000+0008\n[    0.000001] pa1q: 0: 0011223344556677\n' >>"$ring" ;;
                baredata:0) printf '[    0.000000] pa1q: peek a1500000+4\npa1q: 0: aabbccdd\n' >>"$ring" ;;
                barehdr:0) printf 'pa1q: peek a1500000+4\n[    0.000001] pa1q: 0: aabbccdd\n' >>"$ring" ;;
                doff5:0) printf '[    0.000000] pa1q: peek a1500000+4\n[    0.000001] pa1q: 00000: aabbccdd\n' >>"$ring" ;;
                doff6:0) printf '[    0.000000] pa1q: peek a1500000+4\n[    0.000001] pa1q: 000000: aabbccdd\n' >>"$ring" ;;
                dlen66:0) { printf '[    0.000000] pa1q: peek a1500000+33\n[    0.000001] pa1q: 0: '; _i=0; while [ "$_i" -lt 33 ]; do printf aa; _i=$((_i + 1)); done; printf '\n'; } >>"$ring" ;;
                esac
                : >"$loaded"
                echo 1 >"$tryfile"
            else
            # Payload byte = low byte of (absolute address + offset): the
            # bytes are memory contents, so an unaligned peek starts at
            # its own low byte, not its page start, and a high (>=2^63)
            # address keeps its low byte through the signed wrap.
            page=$(($at & 255))
            hn=$n; ln=$n
            case "${FAKE_SPLIT:-0}:${FAKE_MIDSHORT:-0}:${FAKE_FIRSTSHORT:-0}:$tries" in
            1:0:0:0) hn=$((n - 32)); ln=$((n - 32)) ;;
            1:0:0:*) hn=$((n + 32)); ln=$((n + 32)) ;;
            0:1:0:0) ln=$((n - 32)) ;;
            0:1:0:*) ln=$((n + 32)) ;;
            0:0:1:0) ln=$((n - 32)) ;;
            esac
            # FAKE_COMP3: three chunks, c1 short by a line, c2 long by a
            # line, c3 exact, headers claiming full counts throughout.
            # The grand total and every header are right, so only the
            # chunk-transition accumulator (fetch.sh:229) refuses it.
            case "${FAKE_COMP3:-0}:$tries" in
            1:0) ln=$((n - 32)) ;;
            1:1) ln=$((n + 32)) ;;
            esac
            # The real module prints the header address with %lx (no 0x);
            # printing the plan's 0x form here would pass a header check
            # the phone's lines could never satisfy.
            case "${FAKE_PREHDR:-}" in
            missingprefix) printf '[    0.000000] junk peek deadbeef+4\n' >>"$ring" ;;
            emptyaddr) printf '[    0.000000] pa1q: peek +4\n' >>"$ring" ;;
            emptycount) printf '[    0.000000] pa1q: peek a1500000+\n' >>"$ring" ;;
            hexcount) printf '[    0.000000] pa1q: peek a1500000+4a\n' >>"$ring" ;;
            nopeek) printf '[    0.000000] pa1q: deadbeef+4\n' >>"$ring" ;;
            xsep) printf '[    0.000000] pa1q: peek deadbeefX4\n' >>"$ring" ;;
            peeknospace) printf '[    0.000000] pa1q: peekdeadbeef+4\n' >>"$ring" ;;
            data) printf '[    0.000001] pa1q: 0: aabb\n' >>"$ring" ;;
            esac
            case "${FAKE_HDR:-}" in
            emptyaddr) printf '[    0.000000] pa1q: peek +%s\n' "$hn" >>"$ring" ;;
            upper) _up=$(printf %s "${at#0x}" | tr 'a-f' 'A-F'); printf '[    0.000000] pa1q: peek %s+%s\n' "$_up" "$hn" >>"$ring" ;;
            junk) printf '[    0.000000] pa1q: peek %s+%s junk\n' "${at#0x}" "$hn" >>"$ring" ;;
            *) printf '[    0.000000] pa1q: peek %s+%s\n' "${at#0x}" "$hn" >>"$ring" ;;
            esac
            if [ "${FAKE_FAULT0:-0}" = 1 ] && [ "$tries" = 0 ]; then
                printf '[    0.000002] pa1q: peek %s+%s: read fault at +0\n' "${at#0x}" "$hn" >>"$ring"
                ln=0
            fi
            if [ "${FAKE_EMPTY:-0}" = 1 ]; then
                printf '[    0.000001] pa1q: 0000: \n' >>"$ring"
            fi
            if [ "${FAKE_MIDEMPTYOFF:-0}" = 1 ]; then
                printf '[    0.000001] pa1q: : eeff\n' >>"$ring"
            fi
            awk -v page="$page" -v n="$ln" -v up="${FAKE_UPPERPAYLOAD:-0}" 'BEGIN { for (off = 0; off < n; off += 32) { s = ""; for (j = 0; j < 32 && off + j < n; j++) s = s sprintf(up ? "%02X" : "%02x", (page + off + j) % 256); printf "[    0.000001] pa1q: %04x: %s\n", off, s } }' >>"$ring"
            : >"$loaded"
            echo 1 >"$tryfile"
            if [ "${FAKE_DUPCHUNK:-0}" = 1 ]; then : >"$keepfile"; fi
            fi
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
        if [ "${FAKE_EMPTYOFF:-0}" = 1 ]; then
            awk 'NR==2{sub(/pa1q: 0000:/, "pa1q: :")} {print}' "$ring"
        elif [ "${FAKE_TRAILJUNK:-0}" = 1 ]; then
            awk 'NR==2{print $0 " zz"; next} {print}' "$ring"
        elif [ "${FAKE_SWAP:-0}" = 1 ]; then
            awk 'NR==2{a=$0; next} NR==3{print; print a; next} {print}' "$ring"
        elif [ "${FAKE_SWAPREWRITE:-0}" = 1 ]; then
            # Payloads of the first two data lines change places but the
            # offset labels stay put: the climb sees a perfect stream.
            awk 'NR==2{saved=$5; next} NR==3{printf "[    0.000001] pa1q: 0000: %s\n", $5; printf "[    0.000001] pa1q: 0020: %s\n", saved; next} {print}' "$ring"
        elif [ "${FAKE_CRLF:-0}" = 1 ]; then
            awk '{printf "%s\r\n", $0}' "$ring"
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
exit "${FAKE_EXIT:-0}"
EOF
chmod +x "$fake"

# No mktemp intermediate may survive any fetch exit path.
no_tmp_leftovers() {
    [ -z "$(ls -A "$work/tmp" 2>/dev/null)" ] ||
        { echo "fetch: FAIL: $1 left mktemp intermediates in TMPDIR: $(ls -A "$work/tmp" | tr '\n' ' ')" >&2; exit 1; }
}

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

# A refusal's first stderr line must be the exact fetch message, not merely
# contain it: a prefix-dropped or garbage-appended message passed the old
# substring checks. (The device tail follows on later lines.)
exact_first_line() {
    _got=$(printf '%s\n' "$2" | head -n 1)
    [ "$_got" = "$1" ] ||
        { echo "fetch: FAIL: $3 (first line '$_got' want '$1')" >&2; exit 1; }
}

# Two chunks and a tail at the default chunk: 32768 + 32768 + 1000 bytes.
chunk=32768
want=$((chunk * 2 + 1000))
ADB=$fake "$fetch" 0xa1500000 "$want" "$work/ram.bin" >"$work/main.out" 2>"$work/main.err" ||
    { echo "fetch: FAIL: the main read was refused" >&2; exit 1; }
# Success stdout is exactly the one summary line, stderr empty: the
# su-precheck's id output must stay redirected, and no other chatter
# may ride along.
if [ "$(cat "$work/main.out")" != "fetch: $want bytes from 0xa1500000 -> $work/ram.bin" ] ||
   [ -s "$work/main.err" ]; then
    echo "fetch: FAIL: success output is not the exact one-line summary:" >&2
    cat "$work/main.out" "$work/main.err" >&2
    exit 1
fi
echo "fetch: pass: success stdout is the exact summary line, stderr empty"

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
# Payload byte at chunk offset o is (low byte of the chunk address + o) %
# 256 (the fake's model), so a wrong boundary, a swapped chunk, or a
# duplicated chunk shows up as a wrong byte, not just a wrong length.
p0=$((0xa1500000 & 255))
p1=$((0xa1508000 & 255))
p2=$((0xa1510000 & 255))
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
no_tmp_leftovers "a successful read"

# An unaligned peek starts at its own low byte (the fake's absolute-address
# model), and a >=2^63 address keeps its low byte through the signed wrap:
# a page-based fake or a page-aligning fetch both passed before.
ADB=$fake "$fetch" 0xa1500001 4096 "$work/unaligned.bin" || {
    echo "fetch: FAIL: an unaligned fetch was refused" >&2; exit 1; }
u0=$(od -An -tu1 -j 0 -N1 "$work/unaligned.bin" | tr -d ' \n')
u100=$(od -An -tu1 -j 100 -N1 "$work/unaligned.bin" | tr -d ' \n')
[ "$u0" = 1 ] && [ "$u100" = 101 ] ||
    { echo "fetch: FAIL: unaligned bytes are $u0/$u100, want 1/101" >&2; exit 1; }
ADB=$fake "$fetch" 0x8000000000000101 4096 "$work/high.bin" || {
    echo "fetch: FAIL: a >=2^63 fetch was refused" >&2; exit 1; }
h0=$(od -An -tu1 -j 0 -N1 "$work/high.bin" | tr -d ' \n')
h255=$(od -An -tu1 -j 255 -N1 "$work/high.bin" | tr -d ' \n')
[ "$h0" = 1 ] && [ "$h255" = 0 ] ||
    { echo "fetch: FAIL: high-address bytes are $h0/$h255, want 1/0" >&2; exit 1; }
no_tmp_leftovers "the unaligned/high reads"

# The success line names the canonical address (0x$hex after the strip,
# digit case preserved), not the caller's raw argument: an uppercase,
# zero-padded ADDRESS must report as 0xA1500000, never 0X000A1500000.
ADB=$fake "$fetch" 0X000A1500000 4096 "$work/canon.bin" >"$work/canon.out" 2>"$work/canon.err" ||
    { echo "fetch: FAIL: a padded uppercase ADDRESS read was refused" >&2; exit 1; }
if [ "$(cat "$work/canon.out")" != "fetch: 4096 bytes from 0xA1500000 -> $work/canon.bin" ] ||
   [ -s "$work/canon.err" ]; then
    echo "fetch: FAIL: the success line is not the canonical summary:" >&2
    cat "$work/canon.out" "$work/canon.err" >&2
    exit 1
fi
echo "fetch: pass: success line reports the canonical address"

# A chunk that overflows the 128 KiB ring must be refused, not silently
# evicted: the host would compare a short read against the full length.
if ADB=$fake CHUNK=65536 "$fetch" --plan 0xa1b80000 70000 >/dev/null 2>&1; then
    echo "fetch: FAIL: a 64 KiB chunk was accepted" >&2
    exit 1
fi

# D3: a module left loaded by an interrupted fetch must not make chunk0's
# insmod fail EEXIST: the plan's leading best-effort rmmod clears it first.
_rc=0
_out=$(FAKE_PRELOAD=1 ADB=$fake "$fetch" 0xa1500000 4 "$work/preload.bin" 2>"$work/preload.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ ! -s "$work/preload.err" ] &&
  [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/preload.bin" ] &&
  [ "$(od -An -tx1 "$work/preload.bin" | tr -d ' \n')" = "00010203" ] &&
  [ "$("$fetch" --plan 0xa1500000 4 2>/dev/null | head -n 1)" = "rmmod pa1q_handoff" ]; } ||
    { echo "fetch: FAIL: a preset-loaded module gave rc=$_rc out='$_out' (want rc0 complete read, leading rmmod)" >&2; exit 1; }
echo "fetch: pass: preset-loaded module clears via leading rmmod and reads complete"
no_tmp_leftovers "the preset-loaded read"

# D2: a transient fault in chunk0 must survive in the diagnostics even
# though chunks1-2 then succeed and push it out of the tail-20 window.
_rc=0
_out=$(FAKE_FAULT0=1 ADB=$fake "$fetch" 0xa1500000 98304 "$work/transfault.bin" 2>&1 >/dev/null) || _rc=$?
{ [ "$_rc" -eq 1 ] && [ ! -e "$work/transfault.bin" ]; } ||
    { echo "fetch: FAIL: a transient chunk0 fault gave rc=$_rc or left output (want rc1)" >&2; exit 1; }
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$_out" "a transient chunk0 fault was not refused by the climb"
case $_out in *"read fault at +0"*) ;; *) echo "fetch: FAIL: transient chunk0 fault lost from diagnostics" >&2; exit 1 ;; esac
echo "fetch: pass: transient chunk0 read fault survives outside the tail window"
no_tmp_leftovers "the transient-fault read"

# The plan names the addresses the host computed, never a device-side sum.
# Compare the whole plan byte for byte: presence-only line checks passed
# with the two equal 32 KiB chunk lines swapped, reading the halves from
# exchanged addresses. The default chunk is 32 KiB so one peek's 32-byte
# lines fit the 128 KiB ring.
plan_got=$("$fetch" --plan 0xa1b80000 70000) || {
    echo "fetch: FAIL: --plan 70000 exited nonzero" >&2; exit 1; }
printf '%s\n' "$plan_got" >"$work/plan.got"
cat >"$work/plan.want" <<'EOF'
rmmod pa1q_handoff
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
addrbig_rc=0
addrbig_out=$("$fetch" --plan 0x10000000000000000 4096 2>"$work/addrbig.err") || addrbig_rc=$?
if [ "$addrbig_rc" -ne 2 ] || [ -n "$addrbig_out" ] ||
   [ "$(cat "$work/addrbig.err")" != "fetch: ADDRESS is too large" ]; then
    echo "fetch: FAIL: a 65-bit ADDRESS gave rc=$addrbig_rc, want rc2 ADDRESS too large" >&2; exit 1
fi
if "$fetch" --plan 0xa1b80000 0x10000000000000000 >/dev/null 2>&1; then
    echo "fetch: FAIL: a BYTES value past 64 bits was accepted" >&2
    exit 1
fi
# The digit-length guards themselves: a BYTES that wraps to 1 in shell
# arithmetic (0x1 followed by 16 zeros) must refuse as too large, not pass
# the positivity check as a 1-byte read; same for a 20-digit decimal.
bhex_rc=0
"$fetch" --plan 0xa1b80000 0x10000000000000001 >"$work/bighex.out" 2>"$work/bighex.err" || bhex_rc=$?
if [ "$bhex_rc" -ne 2 ] || [ -s "$work/bighex.out" ] ||
   ! grep -qxF "fetch: BYTES is too large" "$work/bighex.err"; then
    echo "fetch: FAIL: a wrapping hex BYTES gave rc=$bhex_rc, want rc2 BYTES too large" >&2; exit 1
fi
bdec_rc=0
"$fetch" --plan 0xa1b80000 18446744073709551617 >"$work/bigdec.out" 2>"$work/bigdec.err" || bdec_rc=$?
if [ "$bdec_rc" -ne 2 ] || [ -s "$work/bigdec.out" ] ||
   ! grep -qxF "fetch: BYTES is too large" "$work/bigdec.err"; then
    echo "fetch: FAIL: a wrapping decimal BYTES gave rc=$bdec_rc, want rc2 BYTES too large" >&2; exit 1
fi
# ADDRESS+BYTES past 2^64 wrapped the later chunks' peek= addresses to small
# values, silently reading a different region than the one named.
wrap_rc=0
wrap_out=$("$fetch" --plan 0xfffffffffffffff0 70000 2>"$work/wrap.err") || wrap_rc=$?
if [ "$wrap_rc" -ne 2 ] || [ -n "$wrap_out" ] ||
   [ "$(cat "$work/wrap.err")" != "fetch: ADDRESS+BYTES wraps past the 64-bit address space" ]; then
    echo "fetch: FAIL: a wrapping range gave rc=$wrap_rc, want rc2 wrap refusal by name" >&2; exit 1
fi
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0x8000000000008000 peek_bytes=32768' 0x8000000000000000 70000
# Validation precedence, dual-invalid: a BYTES past the 2^62 bound over a
# wrapping ADDRESS refuses as BYTES-too-large (the bound is checked before
# the wrap), never as a wrap refusal.
prec_rc=0
prec_out=$("$fetch" --plan 0xfffffffffffffff0 0x4000000000000000 2>"$work/prec.err") || prec_rc=$?
if [ "$prec_rc" -ne 2 ] || [ -n "$prec_out" ] ||
   [ "$(cat "$work/prec.err")" != "fetch: BYTES is too large" ]; then
    echo "fetch: FAIL: dual-invalid bound+wrap gave rc=$prec_rc err='$(cat "$work/prec.err")', want rc2 BYTES too large" >&2; exit 1
fi
# BYTES past 2^62-1 wraps the doubled hex-digit count the length check uses.
bound_rc=0
bound_out=$("$fetch" --plan 0xa1b80000 0x4000000000000000 2>"$work/bound.err") || bound_rc=$?
if [ "$bound_rc" -ne 2 ] || [ -n "$bound_out" ] ||
   [ "$(cat "$work/bound.err")" != "fetch: BYTES is too large" ]; then
    echo "fetch: FAIL: BYTES=2^62 gave rc=$bound_rc, want rc2 BYTES too large" >&2; exit 1
fi
# BYTES=2^64-1 is negative as a signed shell total: the positivity
# check must refuse it by name, not wave it through to an empty plan.
max_rc=0
max_out=$("$fetch" --plan 0xa1b80000 0xffffffffffffffff 2>"$work/max.err") || max_rc=$?
if [ "$max_rc" -ne 2 ] || [ -n "$max_out" ] ||
   [ "$(cat "$work/max.err")" != "fetch: BYTES must be positive" ]; then
    echo "fetch: FAIL: BYTES=2^64-1 gave rc=$max_rc, want rc2 BYTES must be positive" >&2; exit 1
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
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa150000f peek_bytes=4' 0xA150000F 4
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa150000e peek_bytes=4096' 0xa150000e 4096
SU=su9 check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
MODULE=/custom/z.ko check_plan 'insmod /custom/z.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa150000e peek_bytes=4096' 0xA150000E 4096
MODULE=/custom/m9.ko check_plan 'insmod /custom/m9.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
SU=MySu check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
SU=Zsu check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
MODULE=/custom/Z.ko check_plan 'insmod /custom/Z.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b90000 peek_bytes=4096' 0xa1b90000 4096
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=9' 0xa1500000 0x9
SU=Asu check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
SU=asu check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
SU=suz check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
SU=su0 check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
MODULE=/custom/A.ko check_plan 'insmod /custom/A.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
MODULE=/custom/m0.ko check_plan 'insmod /custom/m0.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=171' 0xa1500000 0xab
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa150000c peek_bytes=4' 0xa150000c 4
CHUNK=5 check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=5' 0xa1500000 5
# Every numeric validator refuses garbage cleanly at rc2 by name, with no
# plan printed: a deleted guard here died instead as a shell arithmetic
# error (rc1, no message) after the plan had partly printed.
for bad_addr in nothex 1x2 0x '' 1g 1G 0x1z a150_0000 +100 0x+100; do
    _rc=0
    _out=$("$fetch" --plan "$bad_addr" 4096 2>"$work/badaddr.err") || _rc=$?
    if [ "$_rc" -ne 2 ] || [ -n "$_out" ] ||
       [ "$(cat "$work/badaddr.err")" != "fetch: ADDRESS is not hexadecimal" ]; then
        echo "fetch: FAIL: ADDRESS='$bad_addr' gave rc=$_rc, want rc2 not-hexadecimal" >&2; exit 1
    fi
done
for bad_bytes in 0xZZ 12x '' 0x 0X 0x1g 1g 1.5 0x1:2 0x1G 1_2 0x1_2; do
    _rc=0
    _out=$("$fetch" --plan 0xa1b80000 "$bad_bytes" 2>"$work/badbytes.err") || _rc=$?
    if [ "$_rc" -ne 2 ] || [ -n "$_out" ] ||
       [ "$(cat "$work/badbytes.err")" != "fetch: BYTES is not a number" ]; then
        echo "fetch: FAIL: BYTES='$bad_bytes' gave rc=$_rc, want rc2 not-a-number" >&2; exit 1
    fi
done
chunkbad_rc=0
chunkbad_out=$(CHUNK=abc "$fetch" --plan 0xa1b80000 4096 2>"$work/badchunk.err") || chunkbad_rc=$?
if [ "$chunkbad_rc" -ne 2 ] || [ -n "$chunkbad_out" ] ||
   [ "$(cat "$work/badchunk.err")" != "fetch: CHUNK must be a decimal number" ]; then
    echo "fetch: FAIL: CHUNK=abc gave rc=$chunkbad_rc, want rc2 decimal refusal" >&2; exit 1
fi
CHUNK=0x10 _rc=0
_out=$(CHUNK=0x10 "$fetch" --plan 0xa1b80000 4096 2>"$work/badchunkx.err") || _rc=$?
if [ "$_rc" -ne 2 ] || [ -n "$_out" ] ||
   [ "$(cat "$work/badchunkx.err")" != "fetch: CHUNK must be a decimal number" ]; then
    echo "fetch: FAIL: CHUNK=0x10 gave rc=$_rc, want rc2 decimal refusal" >&2; exit 1
fi
chunkg_rc=0
chunkg_out=$(CHUNK=1g "$fetch" --plan 0xa1b80000 4096 2>"$work/badchunkg.err") || chunkg_rc=$?
if [ "$chunkg_rc" -ne 2 ] || [ -n "$chunkg_out" ] ||
   [ "$(cat "$work/badchunkg.err")" != "fetch: CHUNK must be a decimal number" ]; then
    echo "fetch: FAIL: CHUNK=1g gave rc=$chunkg_rc, want rc2 decimal refusal" >&2; exit 1
fi
chunkp_rc=0
chunkp_out=$(CHUNK=+4096 "$fetch" --plan 0xa1b80000 4096 2>"$work/badchunkp.err") || chunkp_rc=$?
if [ "$chunkp_rc" -ne 2 ] || [ -n "$chunkp_out" ] ||
   [ "$(cat "$work/badchunkp.err")" != "fetch: CHUNK must be a decimal number" ]; then
    echo "fetch: FAIL: CHUNK=+4096 gave rc=$chunkp_rc, want rc2 decimal refusal" >&2; exit 1
fi
chunkm_rc=0
chunkm_out=$(CHUNK=-1 "$fetch" --plan 0xa1500000 4096 2>"$work/badchunkm.err") || chunkm_rc=$?
if [ "$chunkm_rc" -ne 2 ] || [ -n "$chunkm_out" ] ||
   [ "$(cat "$work/badchunkm.err")" != "fetch: CHUNK must be a decimal number" ]; then
    echo "fetch: FAIL: CHUNK=-1 gave rc=$chunkm_rc, want rc2 decimal refusal" >&2; exit 1
fi
chunk_rc=0
chunk_out=$(CHUNK=4_096 "$fetch" --plan 0xa1500000 4096 2>"$work/badchunk_.err") || chunk_rc=$?
if [ "$chunk_rc" -ne 2 ] || [ -n "$chunk_out" ] ||
   [ "$(cat "$work/badchunk_.err")" != "fetch: CHUNK must be a decimal number" ]; then
    echo "fetch: FAIL: CHUNK=4_096 gave rc=$chunk_rc, want rc2 decimal refusal" >&2; exit 1
fi
# Round-40: a dash-leading OUTPUT is swept with rm -- before the
# refusal, so no stale file survives as evidence and the refusal
# itself still prints.
mkdir -p "$work/dashout"
printf stale >"$work/dashout/-n"
printf stale >"$work/dashout/-n.hex"
_dash_rc=0
_dash_out=$(cd "$work/dashout" && "$fetch" NOTHEX 4096 -n 2>"$work/badaddr_dash.err") || _dash_rc=$?
if [ "$_dash_rc" -ne 2 ] || [ -n "$_dash_out" ] ||
   [ "$(cat "$work/badaddr_dash.err")" != "fetch: ADDRESS is not hexadecimal" ] ||
   [ -e "$work/dashout/-n" ] || [ -e "$work/dashout/-n.hex" ]; then
    echo "fetch: FAIL: dash OUTPUT sweep gave rc=$_dash_rc or left stale files" >&2; exit 1
fi
CHUNK=1 check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=1' 0xa1500000 1
# SU/MODULE metacharacters beyond ';': each lands unquoted in the device
# shell text, so each refuses at its own guard before any plan prints.
for bad_su in 'su id' 'su$id' 'su`id`' 'su|id' 'su&id' 'su(id)' 'su(id' 'su*id' "su'id" 'su>id' 'su+id' 'su:id' 'su~id' 'su=id' 'su?id' 'su<id' 'su!id' 'su@id' 'su%id' 'su#id' 'su,id' 'su\id' 'su^id' 'su{id' 'su}id'; do
    _rc=0
    _out=$(SU="$bad_su" "$fetch" --plan 0xa1500000 4096 2>"$work/badsu.err") || _rc=$?
    if [ "$_rc" -ne 2 ] || [ -n "$_out" ] ||
       [ "$(cat "$work/badsu.err")" != "fetch: SU must be a bare command: $bad_su" ]; then
        echo "fetch: FAIL: SU='$bad_su' gave rc=$_rc, want rc2 bare-command refusal" >&2; exit 1
    fi
done
for bad_mod in 'mod id' 'mod$id' 'mod|id' 'mod&id' "m'id" 'm>id' 'mod:id' 'mod+id' 'mod*id' 'mod`id' 'mod=id' 'mod<id' 'mod@id' 'mod!id' 'mod#id' 'mod%id' 'mod\id' 'm{id' 'mod?id' 'mod}id' 'mod~id'; do
    _rc=0
    _out=$(MODULE="$bad_mod" "$fetch" --plan 0xa1500000 4096 2>"$work/badmod.err") || _rc=$?
    if [ "$_rc" -ne 2 ] || [ -n "$_out" ] ||
       [ "$(cat "$work/badmod.err")" != "fetch: MODULE must be a plain path: $bad_mod" ]; then
        echo "fetch: FAIL: MODULE='$bad_mod' gave rc=$_rc, want rc2 plain-path refusal" >&2; exit 1
    fi
done
# A hyphenated module path is legitimate and must reach the plan line.
MODULE=/custom/my-mod.ko check_plan 'insmod /custom/my-mod.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
# Uppercase letters are legitimate in both bare-command classes: run.sh
# accepts SU=MySu and then hands fetch the same word.
MODULE=/custom/Mod.ko check_plan 'insmod /custom/Mod.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
# A bare module name (no slash) is likewise a plain path: the class
# allows it, and only a metacharacter refuses. Requiring a slash
# here would refuse a module the caller staged by bare name.
MODULE=mod.ko check_plan 'insmod mod.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
# Validation precedence, dual-invalid: SU and MODULE both carrying
# metacharacters refuse as SU (checked first), never as MODULE.
prec_rc=0
prec_out=$(SU='su;id' MODULE='mod;id' "$fetch" --plan 0xa1500000 4096 2>"$work/prec2.err") || prec_rc=$?
if [ "$prec_rc" -ne 2 ] || [ -n "$prec_out" ] ||
   [ "$(cat "$work/prec2.err")" != "fetch: SU must be a bare command: su;id" ]; then
    echo "fetch: FAIL: dual-invalid SU+MODULE gave rc=$prec_rc err='$(cat "$work/prec2.err")', want rc2 SU refusal" >&2; exit 1
fi
# Usage arity below --plan: zero, one and two non-plan arguments all print
# the exact two-line usage at rc2 (a $# guard loosened to -le 3 planned
# whatever arguments were present instead).
usage_want=$(printf 'usage: %s ADDRESS BYTES OUTPUT.bin\n       %s --plan ADDRESS BYTES' "$fetch" "$fetch")
for nargs in zero one two; do
    _rc=0
    case $nargs in
    zero) _out=$("$fetch" 2>"$work/usage.err") || _rc=$? ;;
    one)  _out=$("$fetch" 0xa1500000 2>"$work/usage.err") || _rc=$? ;;
    two)  _out=$("$fetch" 0xa1500000 4096 2>"$work/usage.err") || _rc=$? ;;
    esac
    if [ "$_rc" -ne 2 ] || [ -n "$_out" ] || [ "$(cat "$work/usage.err")" != "$usage_want" ]; then
        echo "fetch: FAIL: $nargs-argument invocation gave rc=$_rc, want rc2 exact usage" >&2; exit 1
    fi
done
echo "fetch: pass: numeric validators, SU/MODULE metachars and usage arity pin by name"
# Length-boundary acceptance probes: a 16-significant-digit hex BYTES,
# exactly 2^62-1, and an 18-digit decimal BYTES (the dec length guard is
# -le 18, so 18 accepts and 19 refuses) plan (endlessly), so read only
# the first line under a timeout; a 19-digit decimal BYTES refuses at
# once as too large.
for big_bytes in 0x1000000000000000 0x3fffffffffffffff 100000000000000000; do
    _head=$(timeout 5 "$fetch" --plan 0xa1000000 "$big_bytes" 2>/dev/null | head -3 | tail -1) || _head=
    [ "$_head" = 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1000000 peek_bytes=32768' ] ||
        { echo "fetch: FAIL: BYTES=$big_bytes was not accepted (first plan line: '$_head')" >&2; exit 1; }
done
dec19_rc=0
dec19_out=$(timeout 5 "$fetch" --plan 0xa1b80000 1000000000000000000 2>"$work/dec19.err") || dec19_rc=$?
if [ "$dec19_rc" -ne 2 ] || [ -n "$dec19_out" ] ||
   [ "$(cat "$work/dec19.err")" != "fetch: BYTES is too large" ]; then
    echo "fetch: FAIL: a 19-digit BYTES gave rc=$dec19_rc, want rc2 too large" >&2; exit 1
fi
echo "fetch: pass: BYTES length boundaries pin accepted and refused sides"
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
[ "$zero_out" = "fetch: BYTES must be positive" ] ||
    { echo "fetch: FAIL: BYTES=0 was not refused by the exact name: $zero_out" >&2; exit 1; }
# ADDRESS=0 is the module's peek=0 sentinel: the plan must refuse it, not
# print an insmod line that loads the module normally and reads nothing.
addr0_rc=0
addr0_out=$("$fetch" --plan 0 4096 2>&1 >/dev/null) || addr0_rc=$?
{ [ "$addr0_rc" -eq 2 ] && [ -n "$addr0_out" ]; } ||
    { echo "fetch: FAIL: ADDRESS=0 gave rc=$addr0_rc out='$addr0_out'" >&2; exit 1; }
[ "$addr0_out" = "fetch: ADDRESS 0 is the module's no-peek sentinel; refusing" ] ||
    { echo "fetch: FAIL: ADDRESS=0 was not refused by the exact name: $addr0_out" >&2; exit 1; }
if ADB=$fake "$fetch" 0x0 4096 "$work/addr0.bin" >/dev/null 2>&1; then
    echo "fetch: FAIL: a production ADDRESS=0 fetch was accepted" >&2
    exit 1
fi
[ ! -e "$work/addr0.bin" ] ||
    { echo "fetch: FAIL: the ADDRESS=0 refusal left output behind" >&2; exit 1; }
# The leading-zero strips are load-bearing: 0x0000 must still be the
# sentinel (an unstripped "0000" != "0" planned a normal load), and a
# long zero-padded ADDRESS/BYTES must strip before the digit-length
# guards, not refuse as too large.
addr0z_rc=0
addr0z_out=$("$fetch" --plan 0x0000 4096 2>&1 >/dev/null) || addr0z_rc=$?
[ "$addr0z_out" = "fetch: ADDRESS 0 is the module's no-peek sentinel; refusing" ] ||
    { echo "fetch: FAIL: ADDRESS=0x0000 was not refused as the sentinel (rc=$addr0z_rc): $addr0z_out" >&2; exit 1; }
# Round-23: the sentinel refuses before BYTES validation: with both
# invalid, the sentinel name wins.
_rc=0
_out=$("$fetch" --plan 0 notanumber 2>"$work/sentinelprec.err") || _rc=$?
{ [ "$_rc" -eq 2 ] && [ -z "$_out" ] &&
  [ "$(cat "$work/sentinelprec.err")" = "fetch: ADDRESS 0 is the module's no-peek sentinel; refusing" ]; } ||
    { echo "fetch: FAIL: ADDRESS=0 + bad BYTES gave rc=$_rc, want rc2 sentinel precedence" >&2; exit 1; }
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=4096' 0x00000000000000a1b80000 4096
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=256' 0xa1b80000 0x0000000000000100
# The BYTES strips must run before the digit-length guards with pads
# longer than the guard itself: a 23-char decimal pad and a 23-digit hex
# pad both strip to short values and plan, where a length-before-strip
# dec guard or a missing hex strip refuses them as too large. (The hex
# pad above totals exactly 16 digits, which passed even unstripped.)
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=100' 0xa1b80000 00000000000000000000100
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=256' 0xa1b80000 0x00000000000000000000100
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80001 peek_bytes=4096' 0xa1b80001 4096
chunk0_rc=0
chunk0_out=$(CHUNK=0 "$fetch" --plan 0xa1b80000 16 2>&1 >/dev/null) || chunk0_rc=$?
{ [ "$chunk0_rc" -eq 2 ] && [ -n "$chunk0_out" ]; } ||
    { echo "fetch: FAIL: CHUNK=0 gave rc=$chunk0_rc out='$chunk0_out'" >&2; exit 1; }
[ "$chunk0_out" = "fetch: CHUNK must be 1..32768" ] ||
    { echo "fetch: FAIL: CHUNK=0 was not refused by the exact name: $chunk0_out" >&2; exit 1; }
# The cap's interior: 32769 must refuse (a cap loosened to 65535 accepted
# it), and a valid custom chunk must size every plan chunk, not just the
# first.
chunk_rc=0
chunk_out=$(CHUNK=32769 "$fetch" --plan 0xa1b80000 70000 2>"$work/chunk69.err") || chunk_rc=$?
if [ "$chunk_rc" -ne 2 ] || [ -n "$chunk_out" ] ||
   [ "$(cat "$work/chunk69.err")" != "fetch: CHUNK must be 1..32768" ]; then
    echo "fetch: FAIL: CHUNK=32769 gave rc=$chunk_rc, want rc2 cap refusal" >&2; exit 1
fi
CHUNK=4096 check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 8192
CHUNK=4096 check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1501000 peek_bytes=4096' 0xa1500000 8192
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
# set -e is load-bearing at the sweep: with $3 naming a directory the
# sweep's rm fails, and the script must abort there (rc1, rm's own words)
# instead of continuing into validation (rc2 "not hexadecimal").
mkdir -p "$work/outdir"
se_rc=0
se_out=$("$fetch" nothex 4096 "$work/outdir" 2>&1 >/dev/null) || se_rc=$?
{ [ "$se_rc" -eq 1 ] && [ -d "$work/outdir" ]; } ||
    { echo "fetch: FAIL: a directory output sweep gave rc=$se_rc, want rc1 abort" >&2; exit 1; }
case $se_out in
*"not hexadecimal"*) echo "fetch: FAIL: the sweep failure did not abort under set -e: $se_out" >&2; exit 1 ;;
esac
rm -rf "$work/outdir"
# --plan arity is exact too: a third plan argument must refuse rc2 with no
# plan printed, not be silently ignored.
arity_rc=0
arity_out=$("$fetch" --plan 0xa1500000 4096 extra 2>/dev/null) || arity_rc=$?
if [ "$arity_rc" -ne 2 ] || [ -n "$arity_out" ]; then
    echo "fetch: FAIL: --plan with an extra argument gave rc=$arity_rc out='$arity_out', want rc2 empty" >&2; exit 1
fi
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
chunk_out=$(CHUNK=99999999999999999999999999 "$fetch" --plan 0xa1500000 16 2>"$work/hugechunk.err") || chunk_rc=$?
if [ "$chunk_rc" -ne 2 ] || [ -n "$chunk_out" ] ||
   [ "$(cat "$work/hugechunk.err")" != "fetch: CHUNK must be 1..32768" ]; then
    echo "fetch: FAIL: a CHUNK past 64 bits gave rc=$chunk_rc out='$chunk_out'" >&2
    exit 1
fi
CHUNK=032768 check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=16' 0xa1500000 16

# A short read must fail loudly instead of writing a short file.
short=$out/fake-adb-short
sed 's/off < n; off += 32/off < n - 32; off += 32/' "$fake" >"$short"
chmod +x "$short"
short_rc=0
short_out=$(ADB=$short "$fetch" 0xa1500000 4096 "$work/short.bin" 2>&1 >/dev/null) || short_rc=$?
if [ "$short_rc" -eq 0 ]; then
    echo "fetch: FAIL: a short read was accepted" >&2
    exit 1
fi
case $short_out in
*"out of order or incomplete"*) ;;
*) echo "fetch: FAIL: a short read was not refused by the chunk-end check: $short_out" >&2; exit 1 ;;
esac
case $short_out in
*"device output (tail)"*) ;;
*) echo "fetch: FAIL: a short read showed no device tail" >&2; exit 1 ;;
esac
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$short_out" "a short read's refusal is not the exact climb message"
[ ! -e "$work/short.bin.hex" ] && [ ! -e "$work/short.bin" ] ||
    { echo "fetch: FAIL: the short read left output behind" >&2; exit 1; }
no_tmp_leftovers "the short read"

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
case $dup_out in
*"device output (tail)"*) ;;
*) echo "fetch: FAIL: a duplicated chunk showed no device tail" >&2; exit 1 ;;
esac
exact_first_line "fetch: the device answered with the wrong chunk addresses" "$dup_out" "a duplicated chunk's refusal is not the exact heads message"
no_tmp_leftovers "the duplicated chunk"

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
case $swap_out in
*"device output (tail)"*) ;;
*) echo "fetch: FAIL: swapped peek lines showed no device tail" >&2; exit 1 ;;
esac
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$swap_out" "swapped lines' refusal is not the exact climb message"
no_tmp_leftovers "the swapped lines"

# Census pin (round 6): payloads swapped WITH their offset labels
# rewritten to climb pass every framing check and fetch swaps the
# bytes (byte 0 is line 2's first payload byte, 32, not 0). No fix
# exists host-side: the peek protocol carries no checksum, so a
# consistently lying device is indistinguishable from a truthful one
# until handoff.c adds one. Pinned so nobody claims framing catches it.
swaprw_out=$(FAKE_SWAPREWRITE=1 ADB=$fake "$fetch" 0xa1500000 64 "$work/swaprw.bin" 2>&1 >/dev/null) ||
    { echo "fetch: FAIL: the rewritten-offset swap stream was refused: $swaprw_out" >&2; exit 1; }
[ "$(od -An -tu1 -j 0 -N1 "$work/swaprw.bin" | tr -d ' \n')" = 32 ] &&
[ "$(od -An -tu1 -j 32 -N1 "$work/swaprw.bin" | tr -d ' \n')" = 0 ] ||
    { echo "fetch: FAIL: the rewritten-offset swap did not swap the fetched bytes (census pin moved)" >&2; exit 1; }
echo "fetch: pass: rewritten-offset swap is the pinned census residual (no protocol checksum)"
no_tmp_leftovers "the rewritten-offset swap"

# A compensating split (chunk 1 short by one line, chunk 2 long by one,
# headers telling the truth): every chunk is internally consistent and the
# total is exact, so only the header COUNT sequence refuses it.
split_rc=0
split_out=$(FAKE_SPLIT=1 ADB=$fake "$fetch" 0xa1500000 65536 "$work/split.bin" 2>&1 >/dev/null) || split_rc=$?
{ [ "$split_rc" -eq 1 ] && [ ! -e "$work/split.bin" ]; } ||
    { echo "fetch: FAIL: a compensating split gave rc=$split_rc or left output" >&2; exit 1; }
case $split_out in
*"wrong chunk addresses"*) ;;
*) echo "fetch: FAIL: a compensating split was not refused by name: $split_out" >&2; exit 1 ;;
esac
exact_first_line "fetch: the device answered with the wrong chunk addresses" "$split_out" "a compensating split's refusal is not the exact heads message"

# Chunk 1 short, chunk 2 long, headers claiming full counts: only the
# chunk-transition accumulator refuses it (the total bytes still match).
mid_rc=0
mid_out=$(FAKE_MIDSHORT=1 ADB=$fake "$fetch" 0xa1500000 65536 "$work/midshort.bin" 2>&1 >/dev/null) || mid_rc=$?
{ [ "$mid_rc" -eq 1 ] && [ ! -e "$work/midshort.bin" ]; } ||
    { echo "fetch: FAIL: a mid-short chunk gave rc=$mid_rc or left output" >&2; exit 1; }
case $mid_out in
*"out of order or incomplete"*) ;;
*) echo "fetch: FAIL: a mid-short chunk was not refused by name: $mid_out" >&2; exit 1 ;;
esac
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$mid_out" "a mid-short chunk's refusal is not the exact climb message"

# The compensating three-chunk case the two-chunk mid-short cannot
# express: c1 short a line, c2 long a line, c3 exact, headers claiming
# full counts. Totals and headers all agree, so only the transition
# accumulator at fetch.sh:229 refuses it; deleting that clause accepts
# three shifted chunks as a full read.
comp_rc=0
comp_out=$(FAKE_COMP3=1 ADB=$fake "$fetch" 0xa1500000 98304 "$work/comp3.bin" 2>&1 >/dev/null) || comp_rc=$?
{ [ "$comp_rc" -eq 1 ] && [ ! -e "$work/comp3.bin" ]; } ||
    { echo "fetch: FAIL: a compensating three-chunk read gave rc=$comp_rc or left output" >&2; exit 1; }
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$comp_out" "a compensating three-chunk read was not refused by the transition check"
no_tmp_leftovers "the compensating three-chunk read"

# Chunk 1 short by one line, chunk 2 exact, headers claiming full counts:
# the final total is short too, so only the chunk-transition accumulator
# (or the total-bytes check, with a different message) can refuse it by
# the out-of-order name. Deleting both checks accepts a short read.
first_rc=0
first_out=$(FAKE_FIRSTSHORT=1 ADB=$fake "$fetch" 0xa1500000 65536 "$work/firstshort.bin" 2>&1 >/dev/null) || first_rc=$?
{ [ "$first_rc" -eq 1 ] && [ ! -e "$work/firstshort.bin" ]; } ||
    { echo "fetch: FAIL: a first-short chunk gave rc=$first_rc or left output" >&2; exit 1; }
case $first_out in
*"out of order or incomplete"*) ;;
*) echo "fetch: FAIL: a first-short chunk was not refused by the transition check: $first_out" >&2; exit 1 ;;
esac
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$first_out" "a first-short chunk's refusal is not the exact climb message"
no_tmp_leftovers "the first-short chunk"

# Chunk 2 never prints: only the header sequence's running total refuses
# it as wrong addresses (the byte total would name a different failure).
skip_rc=0
skip_out=$(FAKE_SKIP2=1 ADB=$fake "$fetch" 0xa1500000 65536 "$work/skip2.bin" 2>&1 >/dev/null) || skip_rc=$?
{ [ "$skip_rc" -eq 1 ] && [ ! -e "$work/skip2.bin" ]; } ||
    { echo "fetch: FAIL: a missing chunk gave rc=$skip_rc or left output" >&2; exit 1; }
case $skip_out in
*"wrong chunk addresses"*) ;;
*) echo "fetch: FAIL: a missing chunk was not refused by name: $skip_out" >&2; exit 1 ;;
esac
exact_first_line "fetch: the device answered with the wrong chunk addresses" "$skip_out" "a missing chunk's refusal is not the exact heads message"

# An empty payload line at the expected offset: only the nonempty clause
# refuses it (zero bytes advance the climb by nothing).
empty_rc=0
empty_out=$(FAKE_EMPTY=1 ADB=$fake "$fetch" 0xa1500000 4096 "$work/emptyline.bin" 2>&1 >/dev/null) || empty_rc=$?
{ [ "$empty_rc" -eq 1 ] && [ ! -e "$work/emptyline.bin" ]; } ||
    { echo "fetch: FAIL: an empty payload line gave rc=$empty_rc or left output" >&2; exit 1; }
case $empty_out in
*"out of order"*) ;;
*) echo "fetch: FAIL: an empty payload line was not refused by name: $empty_out" >&2; exit 1 ;;
esac
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$empty_out" "an empty payload line's refusal is not the exact climb message"
no_tmp_leftovers "the split/midshort/skip/empty reads"

# A dying device read (the first phone run's adb exit 255) must surface the
# phone's own output, not just the host exit code: that text is the only
# evidence of whether insmod or su refused.
dying=$out/fake-adb-dying
cat >"$dying" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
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
grep -q "device line 11" "$work/dying.out" &&
    { echo "fetch: FAIL: line 11 shown; show_device_tail is not exactly a 20-line tail" >&2; exit 1; }
[ ! -e "$work/dying.bin" ] && [ ! -e "$work/dying.bin.hex" ] &&
[ ! -e "$work/dying.bin.hex.raw" ] && [ ! -e "$work/dying.bin.hex.script" ] ||
    { echo "fetch: FAIL: the dead read left output behind" >&2; exit 1; }
no_tmp_leftovers "the dead read"
# Split streams: the refusal and the whole device tail ride stderr,
# stdout stays empty. A tail redirected to stdout hides the evidence
# in merged logs and breaks callers that capture stdout alone.
dying_rc=0
ADB=$dying "$fetch" 0xa1500000 4096 "$work/dying2.bin" \
    >"$work/dying2.out" 2>"$work/dying2.err" || dying_rc=$?
{ [ "$dying_rc" -eq 1 ] && [ ! -s "$work/dying2.out" ]; } ||
    { echo "fetch: FAIL: a dead read on split streams gave rc=$dying_rc or stdout chatter" >&2; exit 1; }
grep -qxF "fetch: device output (tail):" "$work/dying2.err" ||
    { echo "fetch: FAIL: the device tail header is not on stderr" >&2; exit 1; }
# Round-11: the header precedes the tail (line 2 then line 3); the
# greps above are unordered and would pass a swapped show_device_tail.
{ [ "$(sed -n 2p "$work/dying2.err")" = "fetch: device output (tail):" ] &&
  [ "$(sed -n 3p "$work/dying2.err")" = "device line 12" ]; } ||
    { echo "fetch: FAIL: the device tail header does not precede the tail" >&2; exit 1; }
grep -q "failed to load" "$work/dying2.err" ||
    { echo "fetch: FAIL: the device tail is not on stderr" >&2; exit 1; }
no_tmp_leftovers "the split-stream dead read"

# Round-39: a spaced TMPDIR keeps the tail test quoted: the dying
# read still shows the device tail and leaves no intermediates.
mkdir -p "$work/with space/tmp"
_rc=0
_out=$(TMPDIR="$work/with space/tmp" ADB=$dying "$fetch" 0xa1500000 4096 "$work/spacedtmp.bin" 2>&1 >/dev/null) || _rc=$?
{ [ "$_rc" -eq 1 ] && [ ! -e "$work/spacedtmp.bin" ]; } ||
    { echo "fetch: FAIL: spaced-TMPDIR dying read gave rc=$_rc or left output" >&2; exit 1; }
case $_out in *"fetch: device output (tail):"*) ;; *) echo "fetch: FAIL: spaced TMPDIR lost the device tail" >&2; exit 1 ;; esac
case $_out in *"failed to load"*) ;; *) echo "fetch: FAIL: spaced TMPDIR tail lost the device error" >&2; exit 1 ;; esac
[ -z "$(ls -A "$work/with space/tmp" 2>/dev/null)" ] ||
    { echo "fetch: FAIL: spaced-TMPDIR read left intermediates" >&2; exit 1; }

# A nonzero adb exit after a COMPLETE valid stream: deleting the status
# guard would accept the (perfect) stream, so only the guard's own refusal
# can fail this -- the dying case above cannot isolate it.
exit_rc=0
exit_out=$(FAKE_EXIT=255 ADB=$fake "$fetch" 0xa1500000 4096 "$work/exit255.bin" 2>&1 >/dev/null) || exit_rc=$?
{ [ "$exit_rc" -eq 1 ] && [ ! -e "$work/exit255.bin" ]; } ||
    { echo "fetch: FAIL: a 255-exit complete stream gave rc=$exit_rc or left output" >&2; exit 1; }
case $exit_out in
*"the device read failed (adb exit 255)"*) ;;
*) echo "fetch: FAIL: a 255-exit stream was not refused by name: $exit_out" >&2; exit 1 ;;
esac
case $exit_out in
*"device output (tail)"*) ;;
*) echo "fetch: FAIL: a 255-exit stream showed no device tail" >&2; exit 1 ;;
esac
# First line exact: the refusal message precedes the device tail
# (fetch.sh:202-203), so a tail-first reorder fails here.
exact_first_line "fetch: the device read failed (adb exit 255)" "$exit_out" "a 255-exit stream's refusal is not the exact first line"
no_tmp_leftovers "the 255-exit stream"

# Any nonzero adb exit refuses, not only exit 255: a status guard
# weakened to `-gt 1` accepts a complete stream from an exit-1 read
# and writes the evidence run.sh then trusts.
exit1_rc=0
exit1_out=$(FAKE_EXIT=1 ADB=$fake "$fetch" 0xa1500000 4096 "$work/exit1.bin" 2>&1 >/dev/null) || exit1_rc=$?
{ [ "$exit1_rc" -eq 1 ] && [ ! -e "$work/exit1.bin" ]; } ||
    { echo "fetch: FAIL: a 1-exit complete stream gave rc=$exit1_rc or left output" >&2; exit 1; }
exact_first_line "fetch: the device read failed (adb exit 1)" "$exit1_out" "a 1-exit stream's refusal is not the exact first line"
no_tmp_leftovers "the 1-exit stream"

# The decode truncates its output: bytes planted at the output path
# during the device read must not survive into the evidence. An
# append would prepend them and shift every readback offset while
# the success line still claims the fetched size.
plant=$out/fake-adb-plant
{
    echo '#!/bin/sh'
    echo 'if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then echo "uid=0(root) gid=0(root)"; exit 0; fi'
    echo 'printf "XX" >> "$FAKE_PLANT_OUT"'
    echo "exec $fake \"\$@\""
} >"$plant"
chmod +x "$plant"
FAKE_PLANT_OUT="$work/plant.bin" ADB=$plant "$fetch" 0xa1500000 4 "$work/plant.bin" \
    >"$work/plant.out" 2>"$work/plant.err" ||
    { echo "fetch: FAIL: the planted read was refused" >&2; cat "$work/plant.err" >&2; exit 1; }
[ "$(od -An -tx1 "$work/plant.bin" | tr -d ' \n')" = "00010203" ] ||
    { echo "fetch: FAIL: planted bytes survived the decode: $(od -An -tx1 "$work/plant.bin" | tr -d ' \n'), want 00010203" >&2; exit 1; }
no_tmp_leftovers "the planted read"

# A phone without root (su -c id fails) must refuse at the precheck, before
# any device script runs: the fake records whether `sh -s` was ever called.
noroot=$out/fake-adb-noroot
cat >"$noroot" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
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
exact_first_line "fetch: no root shell (su -c id failed); is the phone booted and Magisk up?" "$noroot_out" "a rootless phone's refusal is not the exact precheck message"

# Round-7: adb device states that answer get-state rc0 (unauthorized,
# offline) refuse by state name before the root check, never as
# "no root shell"; an rc1 get-state names adb's own error line.
for _st in unauthorized offline; do
    printf 'stale\n' >"$work/devstate.bin"
    _rc=0
    _out=$(FAKE_GETSTATE="$_st" ADB=$fake "$fetch" 0xa1500000 4096 "$work/devstate.bin" 2>&1 >/dev/null) || _rc=$?
    { [ "$_rc" -eq 1 ] && [ ! -e "$work/devstate.bin" ]; } ||
        { echo "fetch: FAIL: a $_st device gave rc=$_rc or left output" >&2; exit 1; }
    exact_first_line "fetch: adb device state is '$_st', not 'device'" "$_out" "a $_st device was not refused by state name"
done
echo "fetch: pass: unauthorized/offline devices refuse by state name, not as no-root"
no_tmp_leftovers "the device-state refusals"
printf 'stale\n' >"$work/devstate.bin"
_rc=0
_out=$(FAKE_GETSTATE_RC=1 FAKE_GETSTATE_ERR='error: more than one device/emulator' ADB=$fake "$fetch" 0xa1500000 4096 "$work/devstate.bin" 2>&1 >/dev/null) || _rc=$?
{ [ "$_rc" -eq 1 ] && [ ! -e "$work/devstate.bin" ]; } ||
    { echo "fetch: FAIL: a multi-device get-state gave rc=$_rc or left output" >&2; exit 1; }
exact_first_line "fetch: no device on adb (error: more than one device/emulator)" "$_out" "a multi-device refusal does not name adb's error"
echo "fetch: pass: a multi-device get-state failure names adb's error"
no_tmp_leftovers "the multi-device refusal"
# A cold adb server prints its daemon-start lines on get-state's
# stderr and still answers device: the read proceeds and the lines
# never reach fetch's stderr.
FAKE_DAEMON=1 ADB=$fake "$fetch" 0xa1500000 4096 "$work/daemon.bin" \
    >"$work/daemon.out" 2>"$work/daemon.err" ||
    { echo "fetch: FAIL: a daemon-start read was refused" >&2; exit 1; }
[ ! -s "$work/daemon.err" ] ||
    { echo "fetch: FAIL: daemon-start lines reached fetch stderr:" >&2; cat "$work/daemon.err" >&2; exit 1; }
echo "fetch: pass: daemon-start lines stay off fetch stderr on a cold server"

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
no_tmp_leftovers "the inherited-status read"

# Custom SU/MODULE must reach the device commands: the fake only answers
# the exact strings it is told to expect, so a fetch that hardcoded su or
# the default module path fails here (the plan line pins MODULE too).
SU=customsu FAKE_SU=customsu ADB=$fake "$fetch" 0xa1500000 4096 "$work/customsu.bin" ||
    { echo "fetch: FAIL: a custom SU was not used" >&2; exit 1; }
# Round-7: an uppercase SU (run.sh accepts it and exports it into fetch)
# must work, and the success summary ends with exactly one newline.
SU=SU123 FAKE_SU=SU123 ADB=$fake "$fetch" 0xa1500000 4096 "$work/suupper.bin" \
    >"$work/suupper.out" 2>"$work/suupper.err" ||
    { echo "fetch: FAIL: an uppercase SU was not used" >&2; exit 1; }
printf 'fetch: 4096 bytes from 0xa1500000 -> %s\n' "$work/suupper.bin" >"$work/suupper.want"
cmp "$work/suupper.want" "$work/suupper.out" ||
    { echo "fetch: FAIL: the success summary is not byte-exact (one trailing newline)" >&2; exit 1; }
[ -s "$work/suupper.bin" ] && [ ! -s "$work/suupper.err" ] ||
    { echo "fetch: FAIL: the uppercase-SU read wrote no output or warned" >&2; exit 1; }
# Round-7: a junk 'peek' line without the pa1q: prefix is a stray line,
# not a header: the genuine header after it still validates the read.
FAKE_PREHDR=missingprefix ADB=$fake "$fetch" 0xa1500000 4 "$work/prehdr.bin" \
    >"$work/prehdr.out" 2>"$work/prehdr.err" ||
    { echo "fetch: FAIL: a prefix-less junk peek line refused a good read" >&2; exit 1; }
printf '\000\001\002\003' >"$work/prehdr.want"
cmp "$work/prehdr.want" "$work/prehdr.bin" &&
    [ "$(cat "$work/prehdr.out")" = "fetch: 4 bytes from 0xa1500000 -> $work/prehdr.bin" ] &&
    [ ! -s "$work/prehdr.err" ] ||
    { echo "fetch: FAIL: the prefix-less junk peek read is wrong" >&2; exit 1; }
[ -s "$work/customsu.bin" ] ||
    { echo "fetch: FAIL: the custom-SU read wrote no output" >&2; exit 1; }
MODULE=/custom/x.ko FAKE_MODULE=/custom/x.ko ADB=$fake "$fetch" 0xa1500000 4096 "$work/custommod.bin" ||
    { echo "fetch: FAIL: a custom MODULE was not used" >&2; exit 1; }
MODULE=/custom/x.ko check_plan 'insmod /custom/x.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
no_tmp_leftovers "the custom SU/MODULE reads"

# The SU bare-command class admits / . _ - : a path-shaped su must reach
# the device unchanged (the fake only answers the exact string).
SU=/opt/my-su_1.2 FAKE_SU=/opt/my-su_1.2 ADB=$fake "$fetch" 0xa1500000 4096 "$work/su_path.bin" ||
    { echo "fetch: FAIL: a path-shaped SU was not used" >&2; exit 1; }
[ -s "$work/su_path.bin" ] ||
    { echo "fetch: FAIL: the path-SU read wrote no output" >&2; exit 1; }

# The su -c id precheck's stderr stays redirected even on success: an id
# that warns on stderr must not ride into fetch's own stderr.
FAKE_IDERR=1 ADB=$fake "$fetch" 0xa1500000 4096 "$work/iderr.bin" \
    >"$work/iderr.out" 2>"$work/iderr.err" ||
    { echo "fetch: FAIL: a stderr-warning id read was refused" >&2; exit 1; }
if [ "$(cat "$work/iderr.out")" != "fetch: 4096 bytes from 0xa1500000 -> $work/iderr.bin" ] ||
   [ -s "$work/iderr.err" ]; then
    echo "fetch: FAIL: the precheck stderr leaked into fetch stderr:" >&2
    cat "$work/iderr.out" "$work/iderr.err" >&2; exit 1
fi
echo "fetch: pass: path-shaped SU works, precheck stderr stays redirected"
no_tmp_leftovers "the path-SU and id-stderr reads"

# Empty overrides take the defaults (:-, not -): an exported-but-empty
# SU/MODULE/CHUNK must behave exactly like unset, in the device commands
# (SU, pinned by the fake's exact strings), the plan's insmod line
# (MODULE) and the chunk sizing (CHUNK).
SU= ADB=$fake "$fetch" 0xa1500000 4096 "$work/emptysu.bin" ||
    { echo "fetch: FAIL: an empty SU did not take the su default" >&2; exit 1; }
MODULE= check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=4096' 0xa1500000 4096
CHUNK= check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=32768' 0xa1500000 70000
no_tmp_leftovers "the empty-override reads"

# A failing decode (disk full) must not leave a partial output that reads
# as this run's evidence: set -e alone exited past the cleanup below it.
mkdir -p "$work/fakebin"
printf '#!/bin/sh\necho partial\nexit 1\n' >"$work/fakebin/xxd"
chmod +x "$work/fakebin/xxd"
dec_rc=0
dec_out=$(PATH="$work/fakebin:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/decode.bin" 2>&1 >/dev/null) || dec_rc=$?
if [ "$dec_rc" -ne 1 ]; then
    echo "fetch: FAIL: a failed xxd decode gave rc=$dec_rc, want rc1" >&2
    exit 1
fi
case $dec_out in
*"xxd failed to decode"*) ;;
*) echo "fetch: FAIL: a failed decode was not refused by name: $dec_out" >&2; exit 1 ;;
esac
exact_first_line "fetch: xxd failed to decode the read; output removed" "$dec_out" "a failed decode's refusal is not the exact message"
[ ! -e "$work/decode.bin" ] && [ ! -e "$work/decode.bin.hex" ] &&
[ ! -e "$work/decode.bin.hex.raw" ] ||
    { echo "fetch: FAIL: the failed decode left output behind" >&2; exit 1; }
no_tmp_leftovers "the failed decode"

# A signal during the xxd decode: the trap exits rc1 silently, but the
# already-opened $out (partial bytes) must not survive readable as
# evidence, unlike the decode-failure rm above and the read-signal
# pins. fetch_done flips only after a whole decode, so the EXIT trap
# sweeps $out; a successful decode's output is untouched by it.
mkdir -p "$work/fakebin-sigxxd"
cat >"$work/fakebin-sigxxd/xxd" <<'EOF'
#!/bin/sh
printf 'partial'
kill -INT "$PPID"
exit 0
EOF
chmod +x "$work/fakebin-sigxxd/xxd"
sigxxd_rc=0
PATH="$work/fakebin-sigxxd:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/sigxxd.bin" \
    >"$work/sigxxd.out" 2>"$work/sigxxd.err" || sigxxd_rc=$?
rm -rf "$work/fakebin-sigxxd"
{ [ "$sigxxd_rc" -eq 1 ] && [ ! -e "$work/sigxxd.bin" ] && [ ! -s "$work/sigxxd.err" ]; } ||
    { echo "fetch: FAIL: a SIGINT during xxd gave rc=$sigxxd_rc or left output or stderr: $(cat "$work/sigxxd.err")" >&2; exit 1; }
no_tmp_leftovers "the SIGINT-during-xxd decode"
echo "fetch: pass: a signal during the decode leaves no partial output"

# An oversized device stream (mutated device): the size gate refuses
# before sed/awk process the junk. 17 MB against a 4-byte range, whose
# legitimate stream bound is ~16.8 MB, must refuse by name rc1 with
# the device tail shown and no output.
junkfake=$out/fake-adb-junk
cat >"$junkfake" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
yes 'pa1q: junk stream line that is not a peek record' | head -c 17000000
exit 0
EOF
chmod +x "$junkfake"
junk_rc=0
ADB=$junkfake "$fetch" 0xa1500000 4 "$work/junk.bin" >"$work/junk.out" 2>"$work/junk.err" || junk_rc=$?
rm -f "$junkfake"
{ [ "$junk_rc" -eq 1 ] && [ ! -e "$work/junk.bin" ] &&
  grep -qF "fetch: the device output is larger than the peek stream for this range; refusing" "$work/junk.err" &&
  grep -qF "fetch: device output (tail):" "$work/junk.err"; } ||
    { echo "fetch: FAIL: an oversized stream gave rc=$junk_rc or left output or an unnamed refusal: $(head -n 2 "$work/junk.err")" >&2; exit 1; }
no_tmp_leftovers "the oversized stream"
echo "fetch: pass: an oversized device stream is refused before extraction"

# R4: the cap bounds the read itself: a device streaming forever is
# cut at the stream cap (adb dies by SIGPIPE into the cap) and refused
# by the same oversize name, instead of filling the disk until killed.
# The timeout wrapper only bounds the test if the cap regresses.
loopfake=$out/fake-adb-loop
cat >"$loopfake" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
while :; do printf 'pa1q: junk line streaming forever and ever\n'; done
EOF
chmod +x "$loopfake"
loop_rc=0
timeout 15 env ADB=$loopfake "$fetch" 0xa1500000 4 "$work/loop.bin" >"$work/loop.out" 2>"$work/loop.err" || loop_rc=$?
rm -f "$loopfake"
{ [ "$loop_rc" -eq 1 ] && [ ! -e "$work/loop.bin" ] &&
  grep -qF "fetch: the device output is larger than the peek stream for this range; refusing" "$work/loop.err"; } ||
    { echo "fetch: FAIL: an infinite stream gave rc=$loop_rc or an unnamed refusal: $(head -n 1 "$work/loop.err")" >&2; exit 1; }
no_tmp_leftovers "the infinite stream"
echo "fetch: pass: an infinite device stream is capped during the read"

# R4 census: a spaced ADB can never run (argv[0], quoted) and used to
# read as "no root shell"; refuse rc2 by name like SU.
adbmulti_rc=0
ADB='adb -s emulator-1' "$fetch" 0xa1500000 4 "$work/adbmulti.bin" >"$work/adbmulti.out" 2>"$work/adbmulti.err" || adbmulti_rc=$?
{ [ "$adbmulti_rc" -eq 2 ] && [ ! -e "$work/adbmulti.bin" ] &&
  [ "$(cat "$work/adbmulti.err")" = "fetch: ADB must be a bare command: adb -s emulator-1" ]; } ||
    { echo "fetch: FAIL: a spaced ADB gave rc=$adbmulti_rc (want 2 with the named refusal): $(cat "$work/adbmulti.err")" >&2; exit 1; }
no_tmp_leftovers "the spaced ADB"
echo "fetch: pass: a spaced ADB refuses by name"

# R5 alignment with run.sh: an empty SU/MODULE/ADB env word is the
# unset default in both scripts (:- spelling), never an empty command
# reaching the device shell; the plan prints the defaults.
empty_rc=0
empty_out=$(SU= MODULE= ADB= "$fetch" --plan 0xa1500000 16 2>"$work/emptyenv.err") || empty_rc=$?
[ "$empty_rc" -eq 0 ] &&
printf '%s' "$empty_out" | grep -qF 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=16' ||
    { echo "fetch: FAIL: empty SU/MODULE/ADB env gave rc=$empty_rc (want defaults in the plan): $(cat "$work/emptyenv.err")" >&2; exit 1; }
echo "fetch: pass: empty SU/MODULE/ADB env words take the defaults like run.sh"

# A failing extraction (the sed that mines peek lines out of the device
# output) must not exit past cleanup under set -e, leaving the partial
# .hex and the raw device output readable as this run's evidence.
mkdir -p "$work/fakebin2"
real_sed=$(command -v sed)
printf '#!/bin/sh\ncase "$*" in\n*pa1q:*) echo partialhex; exit 1 ;;\nesac\nexec %s "$@"\n' "$real_sed" >"$work/fakebin2/sed"
chmod +x "$work/fakebin2/sed"
sed_rc=0
sed_out=$(PATH="$work/fakebin2:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/sedfail.bin" 2>&1 >/dev/null) || sed_rc=$?
if [ "$sed_rc" -ne 1 ]; then
    echo "fetch: FAIL: a failed extraction gave rc=$sed_rc, want rc1" >&2
    exit 1
fi
[ ! -e "$work/sedfail.bin" ] && [ ! -e "$work/sedfail.bin.hex" ] &&
[ ! -e "$work/sedfail.bin.hex.raw" ] ||
    { echo "fetch: FAIL: the failed extraction left output behind" >&2; exit 1; }
case $sed_out in
*"could not extract"*) ;;
*) echo "fetch: FAIL: the failed extraction was not refused by name: $sed_out" >&2; exit 1 ;;
esac
case $sed_out in
*"device output (tail)"*) ;;
*) echo "fetch: FAIL: the failed extraction showed no device tail" >&2; exit 1 ;;
esac
exact_first_line "fetch: could not extract the peek lines from the device output" "$sed_out" "a failed extraction's refusal is not the exact message"
no_tmp_leftovers "the failed extraction"

# The climb/heads awk guards must refuse by name when their own awk
# fails: a wrapper awk that fails only the heads program (fetch.sh:252)
# or only the climb program (fetch.sh:219, matched on its
# `acc += length` accumulation) distinguishes the two guards. (The old
# probe matched a `n += length` count program fetch.sh no longer has,
# so it never fired and aborted this test before the cases below.)
mkdir -p "$work/fakebin4"
real_awk=$(command -v awk) || { echo "fetch: FAIL: cannot resolve awk" >&2; exit 1; }
cat >"$work/fakebin4/awk" <<EOF
#!/bin/sh
case "\${FAKE_AWK_FAIL:-}" in
heads) case "\$*" in *'print \$2, \$3'*) exit 1 ;; esac ;;
climb) case "\$*" in *'acc += length'*) exit 1 ;; esac ;;
esac
exec "$real_awk" "\$@"
EOF
chmod +x "$work/fakebin4/awk"
awk_rc=0
awk_out=$(FAKE_AWK_FAIL=heads PATH="$work/fakebin4:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/heads.bin" 2>&1 >/dev/null) || awk_rc=$?
{ [ "$awk_rc" -eq 1 ] && [ ! -e "$work/heads.bin" ]; } ||
    { echo "fetch: FAIL: a failing heads awk gave rc=$awk_rc or left output" >&2; exit 1; }
exact_first_line "fetch: could not read the peek chunk headers" "$awk_out" "a failing heads awk was not refused by the exact message"
awk_rc=0
awk_out=$(FAKE_AWK_FAIL=climb PATH="$work/fakebin4:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/climb.bin" 2>&1 >/dev/null) || awk_rc=$?
{ [ "$awk_rc" -eq 1 ] && [ ! -e "$work/climb.bin" ]; } ||
    { echo "fetch: FAIL: a failing climb awk gave rc=$awk_rc or left output" >&2; exit 1; }
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$awk_out" "a failing climb awk was not refused by the exact message"
no_tmp_leftovers "the awk-guard failures"

# The default adb comes from PATH when ADB is unset: every other case
# names the fake explicitly, so a dropped default would pass unseen.
mkdir -p "$work/pathbin"
cp "$fake" "$work/pathbin/adb"
chmod +x "$work/pathbin/adb"
PATH="$work/pathbin:$PATH" "$fetch" 0xa1500000 4096 "$work/adbdefault.bin" >/dev/null ||
    { echo "fetch: FAIL: the PATH-default adb was not used" >&2; exit 1; }
[ -s "$work/adbdefault.bin" ] ||
    { echo "fetch: FAIL: the PATH-default read wrote no output" >&2; exit 1; }
no_tmp_leftovers "the PATH-default adb read"
# An exported-but-empty ADB takes the adb default too.
ADB= PATH="$work/pathbin:$PATH" "$fetch" 0xa1500000 4096 "$work/adbempty.bin" >/dev/null ||
    { echo "fetch: FAIL: an empty ADB did not take the adb default" >&2; exit 1; }
[ -s "$work/adbempty.bin" ] ||
    { echo "fetch: FAIL: the empty-ADB read wrote no output" >&2; exit 1; }
no_tmp_leftovers "the empty-ADB read"

# An adb that answers the precheck then prints nothing at all: the empty
# stream refuses as out-of-order (the stream END guard), and the empty
# raw device output shows no tail header.
emptyfake=$out/fake-adb-silent
cat >"$emptyfake" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
exit 0
EOF
chmod +x "$emptyfake"
silent_rc=0
silent_out=$(ADB=$emptyfake "$fetch" 0xa1500000 4096 "$work/silent.bin" 2>&1 >/dev/null) || silent_rc=$?
{ [ "$silent_rc" -eq 1 ] && [ ! -e "$work/silent.bin" ]; } ||
    { echo "fetch: FAIL: a silent device read gave rc=$silent_rc or left output" >&2; exit 1; }
case $silent_out in
*"out of order or incomplete"*) ;;
*) echo "fetch: FAIL: a silent read was not refused by name: $silent_out" >&2; exit 1 ;;
esac
case $silent_out in
*"device output (tail)"*) echo "fetch: FAIL: an empty device read showed a tail header" >&2; exit 1 ;;
esac
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$silent_out" "a silent read's refusal is not the exact climb message"
no_tmp_leftovers "the silent read"
rm -f "$emptyfake"

# A mktemp failure partway (the third call) must refuse by name and remove
# the intermediates already created, not leak them.
mkdir -p "$work/fakebin5"
real_mktemp=$(command -v mktemp) || { echo "fetch: FAIL: cannot resolve mktemp" >&2; exit 1; }
export FAKE_MKTEMP_COUNT=$work/mktemp.count
cat >"$work/fakebin5/mktemp" <<EOF
#!/bin/sh
n=0
[ -f "\$FAKE_MKTEMP_COUNT" ] && n=\$(cat "\$FAKE_MKTEMP_COUNT")
n=\$((n + 1))
printf '%s' "\$n" >"\$FAKE_MKTEMP_COUNT"
if [ "\$n" -ge "\${FAKE_MKTEMP_FAIL_AT:-3}" ]; then echo "mktemp: fake failure" >&2; exit 1; fi
exec "$real_mktemp" "\$@"
EOF
chmod +x "$work/fakebin5/mktemp"
# Every mktemp call site: failing call N refuses by name rc1 and removes
# the intermediates already created (each guard carries its own rm list;
# the trap is not installed yet at that point).
for failat in 1 2 3 4 5 6; do
    rm -f "$FAKE_MKTEMP_COUNT"
    mkt_rc=0
    FAKE_MKTEMP_FAIL_AT=$failat PATH="$work/fakebin5:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/mkt.bin" \
        >"$work/mkt.out" 2>"$work/mkt.err" || mkt_rc=$?
    # Round-11: the refusal line is exact at every site (the fake's own
    # line is first), not merely a substring of the merged output.
    { [ "$mkt_rc" -eq 1 ] && [ ! -e "$work/mkt.bin" ] &&
      [ "$(sed -n 2p "$work/mkt.err")" = "fetch: mktemp failed" ] &&
      { [ "$failat" != 1 ] || [ "$(wc -l <"$work/mkt.err")" = 2 ]; }; } ||
        { echo "fetch: FAIL: a mktemp failure at call $failat gave rc=$mkt_rc or left output or an inexact refusal: $(sed -n 2p "$work/mkt.err")" >&2; exit 1; }
    no_tmp_leftovers "the mktemp failure at call $failat"
done
echo "fetch: pass: every mktemp site refuses by name and cleans up"
# Round-7: the call-2 refusal line is exact (no trailing punctuation):
# the fake's own line is first, fetch's refusal is second.
rm -f "$FAKE_MKTEMP_COUNT"
mkt_rc=0
FAKE_MKTEMP_FAIL_AT=2 PATH="$work/fakebin5:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/mkt2.bin" \
    >"$work/mkt2.out" 2>"$work/mkt2.err" || mkt_rc=$?
{ [ "$mkt_rc" -eq 1 ] && [ ! -s "$work/mkt2.out" ] && [ ! -e "$work/mkt2.bin" ] &&
  [ "$(sed -n 2p "$work/mkt2.err")" = "fetch: mktemp failed" ]; } ||
    { echo "fetch: FAIL: the call-2 mktemp refusal is not exact (rc=$mkt_rc)" >&2; exit 1; }
no_tmp_leftovers "the call-2 mktemp refusal"

# A signal during the device read: the TERM trap must exit through the
# EXIT cleanup, leaving no intermediates and no output.
sigfake=$out/fake-adb-sig
cat >"$sigfake" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
kill -"${FAKE_SIG:-TERM}" "$PPID"
exit 0
EOF
chmod +x "$sigfake"
for sig in TERM INT HUP; do
    sig_rc=0
    FAKE_SIG=$sig ADB=$sigfake "$fetch" 0xa1500000 4096 "$work/sig.bin" >"$work/sig.out" 2>&1 || sig_rc=$?
    { [ "$sig_rc" -eq 1 ] && [ ! -e "$work/sig.bin" ]; } ||
        { echo "fetch: FAIL: a SIG$sig during the read gave rc=$sig_rc or left output" >&2; exit 1; }
    no_tmp_leftovers "the SIG$sig read"
done
echo "fetch: pass: TERM, INT and HUP during the read clean up at rc1"
rm -f "$sigfake"

# --plan arity low side: --plan alone and --plan ADDR are usage rc2 with
# empty stdout (a -le 2 loosening planned with whatever was present).
for pargs in alone onearg; do
    _rc=0
    if [ "$pargs" = alone ]; then
        _out=$("$fetch" --plan 2>"$work/planarity.err") || _rc=$?
    else
        _out=$("$fetch" --plan 0xa1500000 2>"$work/planarity.err") || _rc=$?
    fi
    if [ "$_rc" -ne 2 ] || [ -n "$_out" ] ||
       [ "$(cat "$work/planarity.err")" != "$usage_want" ]; then
        echo "fetch: FAIL: --plan $pargs gave rc=$_rc, want rc2 exact usage" >&2; exit 1
    fi
done
# A third --plan argument names a file fetch must not touch: plan writes
# nothing, so the planted file stays byte-identical through the refusal.
printf 'keepme\n' >"$work/planextra.bin"
_rc=0
_out=$("$fetch" --plan 0xa1500000 4096 "$work/planextra.bin" 2>/dev/null) || _rc=$?
{ [ "$_rc" -eq 2 ] && [ -z "$_out" ] && [ "$(cat "$work/planextra.bin")" = keepme ]; } ||
    { echo "fetch: FAIL: --plan ADDR BYTES F gave rc=$_rc out='$_out' file='$(cat "$work/planextra.bin" 2>/dev/null)'" >&2; exit 1; }

# All-zero hex BYTES strips to empty and must take the 0 fallback like
# the decimal branch, refusing as not-positive by name (not $((0x))).
for zb in 0x0 0x0000 0X000; do
    _rc=0
    _out=$("$fetch" --plan 0xa1500000 "$zb" 2>&1 >/dev/null) || _rc=$?
    if [ "$_rc" -ne 2 ] || [ "$_out" != "fetch: BYTES must be positive" ]; then
        echo "fetch: FAIL: BYTES=$zb gave rc=$_rc out='$_out', want rc2 must-be-positive" >&2; exit 1
    fi
done
echo "fetch: pass: plan arity exact both sides, all-zero hex BYTES refuses by name"

# Sed extraction contract: the module prints lowercase %lx fields, so an
# empty-address header, an uppercase header, and a data line with
# trailing junk each extract nothing usable and refuse at the climb.
for fmode in emptyaddr upper; do
    _rc=0
    _out=$(FAKE_HDR=$fmode ADB=$fake "$fetch" 0xa1500000 4096 "$work/hdr.bin" 2>&1 >/dev/null) || _rc=$?
    { [ "$_rc" -eq 1 ] && [ ! -e "$work/hdr.bin" ]; } ||
        { echo "fetch: FAIL: FAKE_HDR=$fmode gave rc=$_rc or left output" >&2; exit 1; }
    exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$_out" "a $fmode header was not refused by the climb"
    no_tmp_leftovers "the $fmode header read"
done
_rc=0
_out=$(FAKE_TRAILJUNK=1 ADB=$fake "$fetch" 0xa1500000 4096 "$work/junk.bin" 2>&1 >/dev/null) || _rc=$?
{ [ "$_rc" -eq 1 ] && [ ! -e "$work/junk.bin" ]; } ||
    { echo "fetch: FAIL: a trailing-junk data line gave rc=$_rc or left output" >&2; exit 1; }
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$_out" "a trailing-junk data line was not refused by the climb"
no_tmp_leftovers "the trailing-junk read"
# An empty data offset would hexval() to 0 and pass the climb's first
# step if the sed offset capture admitted empty fields.
_rc=0
_out=$(FAKE_EMPTYOFF=1 ADB=$fake "$fetch" 0xa1500000 4096 "$work/off.bin" 2>&1 >/dev/null) || _rc=$?
{ [ "$_rc" -eq 1 ] && [ ! -e "$work/off.bin" ]; } ||
    { echo "fetch: FAIL: an empty-offset data line gave rc=$_rc or left output" >&2; exit 1; }
exact_first_line "fetch: peek lines are out of order or incomplete within a chunk" "$_out" "an empty-offset data line was not refused by the climb"
no_tmp_leftovers "the empty-offset read"
echo "fetch: pass: empty/uppercase headers and trailing-junk lines refuse at the climb"

# Round-4 fetch pins: CLI validators (hex BYTES letters, junk decimal
# BYTES, non-decimal CHUNK, multi-zero CHUNK strip) and the summary
# line naming the parsed byte count, not the raw argument.
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=171' 0xa1500000 0xAB
check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1500000 peek_bytes=255' 0xa1500000 0xFF
_rc=0
_out=$("$fetch" --plan 0xa1500000 1a 2>"$work/bytesjunk.err" >/dev/null) || _rc=$?
{ [ "$_rc" -eq 2 ] && [ -z "$_out" ] && [ "$(cat "$work/bytesjunk.err")" = "fetch: BYTES is not a number" ]; } ||
    { echo "fetch: FAIL: BYTES=1a gave rc=$_rc err='$(cat "$work/bytesjunk.err")' (want rc2 BYTES-not-a-number)" >&2; exit 1; }
_rc=0
_out=$(CHUNK=ABC "$fetch" --plan 0xa1500000 4096 2>"$work/chunkabc.err" >/dev/null) || _rc=$?
{ [ "$_rc" -eq 2 ] && [ -z "$_out" ] && [ "$(cat "$work/chunkabc.err")" = "fetch: CHUNK must be a decimal number" ]; } ||
    { echo "fetch: FAIL: CHUNK=ABC gave rc=$_rc err='$(cat "$work/chunkabc.err")' (want rc2 CHUNK-decimal)" >&2; exit 1; }
chunklines=$(CHUNK=0004096 "$fetch" --plan 0xa1500000 8192 2>/dev/null | grep -c 'peek_bytes=4096' || true)
[ "$chunklines" = 2 ] ||
    { echo "fetch: FAIL: CHUNK=0004096 BYTES=8192 planned $chunklines chunks (want 2)" >&2; exit 1; }
echo "fetch: pass: CLI validators refuse BYTES/CHUNK junk by name and strip CHUNK zeros"
_rc=0
_out=$(ADB=$fake "$fetch" 0xa1500000 0x4 "$work/hexbytes.bin" 2>/dev/null) || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/hexbytes.bin" ]; } ||
    { echo "fetch: FAIL: BYTES=0x4 summary gave rc=$_rc out='$_out'" >&2; exit 1; }
echo "fetch: pass: the summary names the parsed byte count for hex BYTES"

# Sed capture strictness: spurious empty-field lines around a valid
# chunk extract nothing (the \+ captures), uppercase payload extracts
# no data lines, and a junk-suffixed header extracts no header: the
# first two still read the valid chunk, the rest refuse at the climb.
for pmode in emptyaddr emptycount hexcount nopeek xsep peeknospace; do
    _rc=0
    _out=$(FAKE_PREHDR=$pmode ADB=$fake "$fetch" 0xa1500000 4 "$work/prehdr.bin" 2>&1 >/dev/null) || _rc=$?
    { [ "$_rc" -eq 0 ] && [ -s "$work/prehdr.bin" ]; } ||
        { echo "fetch: FAIL: FAKE_PREHDR=$pmode gave rc=$_rc out='$_out' (want the valid chunk read)" >&2; exit 1; }
    _sz=$(wc -c <"$work/prehdr.bin" | tr -d ' ')
    [ "$_sz" = 4 ] ||
        { echo "fetch: FAIL: FAKE_PREHDR=$pmode wrote $_sz bytes (want 4)" >&2; exit 1; }
    no_tmp_leftovers "the $pmode pre-header read"
done
echo "fetch: pass: spurious empty-field pre-header lines extract nothing"
refuse_case() { # NAME, exact first stderr line, env assignments..., fetch args...
    _name=$1; _want=$2; shift 2
    _envs=
    while [ $# -gt 0 ]; do
        case $1 in *=*) _envs="$_envs $1"; shift ;; *) break ;; esac
    done
    _rc=0
    _out=$(env $_envs ADB=$fake "$fetch" "$@" 2>&1 >/dev/null) || _rc=$?
    { [ "$_rc" -eq 1 ] && [ ! -e "$work/refuse4.bin" ]; } ||
        { echo "fetch: FAIL: $_name gave rc=$_rc or left output (want rc1 refusal)" >&2; exit 1; }
    exact_first_line "$_want" "$_out" "$_name was not refused by its exact message"
    no_tmp_leftovers "$_name"
}
CLIMBM="fetch: peek lines are out of order or incomplete within a chunk"
HEADSM="fetch: the device answered with the wrong chunk addresses"
# An empty-offset data line inside a chunk extracts nothing (the \+
# offset capture), so the valid chunk still reads: loosening the
# capture to * would feed an empty offset into the climb and refuse.
_rc=0
_out=$(FAKE_MIDEMPTYOFF=1 ADB=$fake "$fetch" 0xa1500000 4 "$work/midempty.bin" 2>&1 >/dev/null) || _rc=$?
{ [ "$_rc" -eq 0 ] && [ -s "$work/midempty.bin" ]; } ||
    { echo "fetch: FAIL: FAKE_MIDEMPTYOFF=1 gave rc=$_rc out='$_out' (want the valid chunk read)" >&2; exit 1; }
_sz=$(wc -c <"$work/midempty.bin" | tr -d ' ')
[ "$_sz" = 4 ] ||
    { echo "fetch: FAIL: FAKE_MIDEMPTYOFF=1 wrote $_sz bytes (want 4)" >&2; exit 1; }
no_tmp_leftovers "the mid-chunk empty-offset read"
refuse_case upperpayload "$CLIMBM" FAKE_UPPERPAYLOAD=1 0xa150000a 4 "$work/refuse4.bin"
_rc=0
_out=$(FAKE_HDR=junk ADB=$fake "$fetch" 0xa1500000 4096 "$work/refuse4.bin" 2>&1 >/dev/null) || _rc=$?
{ [ "$_rc" -eq 1 ] && [ ! -e "$work/refuse4.bin" ]; } ||
    { echo "fetch: FAIL: a junk-suffixed header gave rc=$_rc or left output" >&2; exit 1; }
exact_first_line "$CLIMBM" "$_out" "a junk-suffixed header was not refused by the climb"
no_tmp_leftovers "the junk header read"
# A data line before the first header is out of chunk: its payload must
# never enter the readback (the first header used to reset the climb
# accounting and silently prepend it).
refuse_case prehdrdata "$CLIMBM" FAKE_PREHDR=data 0xa1500000 2 "$work/refuse4.bin"
echo "fetch: pass: empty-offset/uppercase/junk/pre-header-data streams refuse at the climb"

# Climb guards: chunk-transition count, offset-skips and duplicates,
# and a chunk whose data overruns its header all refuse by name.
refuse_case trans6 "$CLIMBM" FAKE_STREAM=trans6 CHUNK=4 0xa1500000 8 "$work/refuse4.bin"
# A CRLF stream (adb over a pty) never matches the sed $ anchors, so
# extraction finds no peek lines and the climb refuses: safe refusal,
# pinned rather than silently accepting a stripped stream.
refuse_case crlf "$CLIMBM" FAKE_CRLF=1 0xa1500000 4 "$work/refuse4.bin"
refuse_case skipoff "$CLIMBM" FAKE_STREAM=skipoff 0xa1500000 6 "$work/refuse4.bin"
refuse_case dupoff "$CLIMBM" FAKE_STREAM=dupoff 0xa1500000 4 "$work/refuse4.bin"
refuse_case overlong "$CLIMBM" FAKE_STREAM=overlong 0xa1500000 2 "$work/refuse4.bin"
echo "fetch: pass: climb transition/offset/overrun guards refuse by name"

# Heads walk: a wrong second-chunk address, an over-claimed count, and
# under-claimed counts that still cover the total all refuse.
refuse_case wrongaddr "$HEADSM" FAKE_STREAM=wrongaddr CHUNK=4 0xa1500000 8 "$work/refuse4.bin"
refuse_case count4 "$HEADSM" FAKE_STREAM=count4 0xa1500000 2 "$work/refuse4.bin"
refuse_case shortcounts "$HEADSM" FAKE_STREAM=shortcounts CHUNK=4 0xa1500000 8 "$work/refuse4.bin"
# A 17-digit header address wraps mod 2^64 to the expected one in
# shell arithmetic; the length cap refuses it before the compare.
refuse_case wrapaddr "$HEADSM" FAKE_STREAM=wrapaddr 0xa1500000 4 "$work/refuse4.bin"
echo "fetch: pass: heads address/count guards refuse by name"

# A spaced output path reads and reports literally end to end.
_rc=0
_out=$(ADB=$fake "$fetch" 0xa1500000 4 "$work/spaced out.bin" 2>"$work/spacedout.err") || _rc=$?
if [ "$_rc" -ne 0 ] || [ "$_out" != "fetch: 4 bytes from 0xa1500000 -> $work/spaced out.bin" ] ||
   [ -s "$work/spacedout.err" ] ||
   [ "$(od -An -tu1 "$work/spaced out.bin" | tr -d ' \n')" != "0123" ]; then
    echo "fetch: FAIL: a spaced output path gave rc=$_rc out='$_out' (want the literal success line and bytes 0123)" >&2; exit 1
fi
no_tmp_leftovers "the spaced-output read"
# The stale sweep removes a spaced output and its .hex sidecar even
# when the call then refuses on the address.
printf 'stale' >"$work/spaced stale.bin"
printf 'stale' >"$work/spaced stale.bin.hex"
_rc=0
_out=$(ADB=$fake "$fetch" nothex 4096 "$work/spaced stale.bin" 2>"$work/spacedsweep.err") || _rc=$?
if [ "$_rc" -ne 2 ] || [ -n "$_out" ] ||
   [ "$(cat "$work/spacedsweep.err")" != "fetch: ADDRESS is not hexadecimal" ] ||
   [ -e "$work/spaced stale.bin" ] || [ -e "$work/spaced stale.bin.hex" ]; then
    echo "fetch: FAIL: a spaced stale sweep gave rc=$_rc (want rc2 refusal with both files gone)" >&2; exit 1
fi
echo "fetch: pass: spaced output paths read and sweep literally"

# M62: the heads-awk failure path must also show the device tail
# after its exact first line (rerun here: $awk_out above was reused
# by the climb case).
_rc=0
_heads_out=$(FAKE_AWK_FAIL=heads PATH="$work/fakebin4:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/heads2.bin" 2>&1 >/dev/null) || _rc=$?
case $_heads_out in
*"device output (tail)"*) ;;
*) echo "fetch: FAIL: a failing heads awk showed no device tail" >&2; exit 1 ;;
esac
echo "fetch: pass: a failing heads awk shows the device tail"

# M65: SIGINT exits through the cleanup trap silently: rc1, stderr
# empty (not the climb refusal an unhandled signal falls through to).
sigfake2=$out/fake-adb-sig2
cat >"$sigfake2" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
kill -INT "$PPID"
exit 0
EOF
chmod +x "$sigfake2"
_rc=0
ADB=$sigfake2 "$fetch" 0xa1500000 4096 "$work/sigint.bin" >"$work/sigint.out" 2>"$work/sigint.err" || _rc=$?
rm -f "$sigfake2"
{ [ "$_rc" -eq 1 ] && [ ! -s "$work/sigint.err" ] && [ ! -e "$work/sigint.bin" ]; } ||
    { echo "fetch: FAIL: SIGINT gave rc=$_rc err='$(cat "$work/sigint.err")' (want silent rc1)" >&2; exit 1; }
no_tmp_leftovers "the SIGINT read"
echo "fetch: pass: SIGINT cleans up silently"

# Round-7: SIGQUIT is NOT trapped: the read falls through to the climb
# refusal (rc1 with that message), never a silent trap exit.
sigfake3=$out/fake-adb-sig3
cat >"$sigfake3" <<'EOF'
#!/bin/sh
if [ "$1" = get-state ]; then
    echo device
    exit 0
fi
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
kill -QUIT "$PPID"
exit 0
EOF
chmod +x "$sigfake3"
_rc=0
ADB=$sigfake3 "$fetch" 0xa1500000 4096 "$work/sigquit.bin" >"$work/sigquit.out" 2>"$work/sigquit.err" || _rc=$?
rm -f "$sigfake3"
{ [ "$_rc" -eq 1 ] && [ ! -s "$work/sigquit.out" ] && [ ! -e "$work/sigquit.bin" ] &&
  grep -qF "fetch: peek lines are out of order or incomplete within a chunk" "$work/sigquit.err"; } ||
    { echo "fetch: FAIL: SIGQUIT gave rc=$_rc (want rc1 climb refusal)" >&2; exit 1; }
no_tmp_leftovers "the SIGQUIT read"
echo "fetch: pass: SIGQUIT falls through to the climb refusal"

# Round-8: the shebang is /bin/sh: a BASH_ENV startup file never runs.
printf 'echo bash-env-loaded >&2\n' >"$work/bashenv"
_rc=0
_out=$(BASH_ENV=$work/bashenv "$fetch" --plan 0xa1500000 4096 2>"$work/bashenv.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ ! -s "$work/bashenv.err" ] &&
  printf '%s' "$_out" | grep -qF "peek_bytes=4096" &&
  [ "$(printf '%s\n' "$_out" | wc -l | tr -d ' ')" = 5 ]; } ||
    { echo "fetch: FAIL: the BASH_ENV plan gave rc=$_rc err='$(cat "$work/bashenv.err")' (want rc0, silent, 5 lines)" >&2; exit 1; }
no_tmp_leftovers "the BASH_ENV plan"
echo "fetch: pass: BASH_ENV never runs under the /bin/sh shebang"

# Round-8: the adb path is quoted: a spaced ADB still reads.
mkdir -p "$work/with space"
cp "$fake" "$work/with space/adb"
chmod +x "$work/with space/adb"
_rc=0
_out=$(ADB="$work/with space/adb" "$fetch" 0xa1500000 4 "$work/spaceadb.bin" 2>"$work/spaceadb.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/spaceadb.bin" ] &&
  [ ! -s "$work/spaceadb.err" ] &&
  [ "$(od -An -tx1 "$work/spaceadb.bin" | tr -d ' \n')" = 00010203 ]; } ||
    { echo "fetch: FAIL: a spaced ADB gave rc=$_rc out='$_out' err='$(cat "$work/spaceadb.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the spaced-adb read"
echo "fetch: pass: a spaced ADB path still reads"

# Round-8: host-side adb stderr reaches the operator (the main read's
# stderr is not silenced).
_rc=0
_out=$(FAKE_MAINERR=1 ADB=$fake "$fetch" 0xa1500000 4 "$work/warn.bin" 2>"$work/warn.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/warn.bin" ] &&
  [ "$(cat "$work/warn.err")" = "adb host warn" ] &&
  [ "$(od -An -tx1 "$work/warn.bin" | tr -d ' \n')" = 00010203 ]; } ||
    { echo "fetch: FAIL: the host-warn read gave rc=$_rc err='$(cat "$work/warn.err")' (want rc0, warn shown)" >&2; exit 1; }
no_tmp_leftovers "the host-warn read"
echo "fetch: pass: host-side adb stderr reaches the operator"

# Round-8: the heads walk advances by the counted bytes, not the chunk
# size: a trailing zero-count header at the exact end still reads.
_rc=0
_out=$(FAKE_STREAM=extra0 ADB=$fake "$fetch" 0xa1500000 4 "$work/extra0.bin" 2>"$work/extra0.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/extra0.bin" ] &&
  [ "$(od -An -tx1 "$work/extra0.bin" | tr -d ' \n')" = aabbccdd ]; } ||
    { echo "fetch: FAIL: the extra0 read gave rc=$_rc err='$(cat "$work/extra0.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the extra0 read"
echo "fetch: pass: a trailing zero-count header at the exact end reads"

# Round-8: the success line is literal (printf, not echo): a backslash
# in the output path prints as-is, never as an escape.
_rc=0
_out=$(ADB=$fake "$fetch" 0xa1500000 4 "$work/back\\t.bin" 2>"$work/back.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/back\\t.bin" ] &&
  [ "$(od -An -tx1 "$work/back\\t.bin" 2>/dev/null | tr -d ' \n')" = 00010203 ]; } ||
    { echo "fetch: FAIL: the backslash-out read gave rc=$_rc out='$_out' (want the literal path)" >&2; exit 1; }
no_tmp_leftovers "the backslash-out read"
echo "fetch: pass: the success line prints the output path literally"

# Round-10: the heads walk strips ALL leading zeros (a 17-digit
# stripped length refuses); the wrap guard refuses the exact edge
# ADDRESS+BYTES == 2^64; the extraction captures accept a 5-digit
# data offset, a 66-hex-digit data line and a 7-digit header count.
_rc=0
_out=$(FAKE_STREAM=leadzero ADB=$fake "$fetch" 0x8000000000000101 4 "$work/leadzero.bin" 2>"$work/leadzero.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0x8000000000000101 -> $work/leadzero.bin" ] &&
  [ "$(od -An -tx1 "$work/leadzero.bin" | tr -d ' \n')" = aabbccdd ]; } ||
    { echo "fetch: FAIL: the leading-zero header read gave rc=$_rc out='$_out' err='$(cat "$work/leadzero.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the leading-zero header read"
echo "fetch: pass: a zero-padded 64-bit header address reads"

_rc=0
_out=$("$fetch" --plan 0xffffffffffffffff 2 2>"$work/wrapplan.err") || _rc=$?
{ [ "$_rc" -eq 2 ] && [ -z "$_out" ] &&
  [ "$(cat "$work/wrapplan.err")" = "fetch: ADDRESS+BYTES wraps past the 64-bit address space" ]; } ||
    { echo "fetch: FAIL: the top-of-address-space plan gave rc=$_rc out='$_out' err='$(cat "$work/wrapplan.err")' (want rc2 wrap refusal)" >&2; exit 1; }
echo "fetch: pass: ADDRESS+BYTES reaching 2^64 is refused in the plan"

_rc=0
_out=$(FAKE_STREAM=doff5 ADB=$fake "$fetch" 0xa1500000 4 "$work/doff5.bin" 2>"$work/doff5.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/doff5.bin" ] &&
  [ "$(od -An -tx1 "$work/doff5.bin" | tr -d ' \n')" = aabbccdd ]; } ||
    { echo "fetch: FAIL: the 5-digit offset read gave rc=$_rc out='$_out' err='$(head -n 1 "$work/doff5.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the 5-digit offset read"
echo "fetch: pass: a 5-digit data offset still extracts"

# Round-11: one digit past doff5 -- the capture is \+, not {1,5}.
_rc=0
_out=$(FAKE_STREAM=doff6 ADB=$fake "$fetch" 0xa1500000 4 "$work/doff6.bin" 2>"$work/doff6.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/doff6.bin" ] &&
  [ "$(od -An -tx1 "$work/doff6.bin" | tr -d ' \n')" = aabbccdd ]; } ||
    { echo "fetch: FAIL: the 6-digit offset read gave rc=$_rc out='$_out' err='$(head -n 1 "$work/doff6.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the 6-digit offset read"
echo "fetch: pass: a 6-digit data offset still extracts"

_rc=0
_exp66=""; _i=0
while [ "$_i" -lt 33 ]; do _exp66="${_exp66}aa"; _i=$((_i + 1)); done
_out=$(FAKE_STREAM=dlen66 ADB=$fake "$fetch" 0xa1500000 33 "$work/dlen66.bin" 2>"$work/dlen66.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 33 bytes from 0xa1500000 -> $work/dlen66.bin" ] &&
  [ "$(od -v -An -tx1 "$work/dlen66.bin" | tr -d ' \n')" = "$_exp66" ]; } ||
    { echo "fetch: FAIL: the 66-digit data read gave rc=$_rc out='$_out' err='$(head -n 1 "$work/dlen66.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the 66-digit data read"
echo "fetch: pass: a 66-hex-digit data line still extracts"

_rc=0
_out=$(FAKE_STREAM=hoff5 ADB=$fake "$fetch" 0xa1500000 4 "$work/hoff5.bin" 2>"$work/hoff5.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/hoff5.bin" ] &&
  [ "$(od -An -tx1 "$work/hoff5.bin" | tr -d ' \n')" = aabbccdd ]; } ||
    { echo "fetch: FAIL: the 7-digit count read gave rc=$_rc out='$_out' err='$(head -n 1 "$work/hoff5.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the 7-digit count read"
echo "fetch: pass: a zero-padded 7-digit header count still extracts"

# Round-19: source pins for five proven-equivalent lines (integer-domain,
# preset-count, uninitialized-bad, zero-strip and leading-zero compare
# equivalents); pinned against silent refactor drift.
grep -qxF -- '[ "$total" -gt 0 ] || { echo "fetch: BYTES must be positive" >&2; exit 2; }' "$fetch" &&
grep -qxF -- '        if [ $((total - offset)) -lt "$chunk" ]; then' "$fetch" &&
grep -qxF -- '        exit bad ? 1 : 0' "$fetch" &&
grep -qxF -- '    _ha=$(printf '"'"'%s'"'"' "$h_addr" | sed '"'"'s/^0*//'"'"')' "$fetch" &&
grep -qxF -- '    if [ $((0x$h_addr)) -ne "$exp_addr" ] || [ "$h_count" -ne "$exp_count" ]; then' "$fetch" ||
    { echo "fetch: FAIL: a round-19 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-19 pins present"

# Round-20: source pins for four more proven-equivalent lines (CHUNK
# length, wrap guard, status compare, heads remaining compare).
grep -qxF -- 'if [ "${#chunk}" -gt 5 ] || [ "$chunk" -lt 1 ] || [ "$chunk" -gt 32768 ]; then' "$fetch" &&
grep -qxF -- 'if [ "$base" -lt 0 ] && [ "$base" -gt $((-total)) ]; then' "$fetch" &&
grep -qxF -- 'if [ "$status" -ne 0 ]; then' "$fetch" &&
grep -qxF -- '    if [ $((total - exp_off)) -lt "$chunk" ]; then' "$fetch" ||
    { echo "fetch: FAIL: a round-20 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-20 pins present"

# Round-21: source pins for four proven-equivalent lines (plan offset
# advance, BYTES/heads zero fallbacks, final exp_off compare).
grep -qxF -- '        offset=$((offset + count))' "$fetch" &&
grep -qxF -- '    [ -n "$bytes" ] || bytes=0' "$fetch" &&
grep -qxF -- '    [ -n "$_ha" ] || _ha=0' "$fetch" &&
grep -qxF -- 'if [ "$heads_bad" -ne 0 ] || [ "$exp_off" -ne "$total" ]; then' "$fetch" ||
    { echo "fetch: FAIL: a round-21 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-21 pins present"

# Round-22: source pins for three proven-equivalent lines (bhex and
# chunk zero fallbacks, success line $out).
grep -qxF -- '    [ -n "$bhex" ] || bhex=0' "$fetch" &&
grep -qxF -- '[ -n "$chunk" ] || chunk=0' "$fetch" &&
grep -qxF -- 'printf '"'"'fetch: %s bytes from %s -> %s\n'"'"' "$total" "$address" "$out"' "$fetch" ||
    { echo "fetch: FAIL: a round-22 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-22 pins present"

# Round-23: source pins for three proven-equivalent lines (set -eu,
# climb empty-length compare, heads read -r).
grep -qxF -- 'set -eu' "$fetch" &&
grep -qxF -- '        if (!inchunk || hexval($2) != expect || length($3) == 0) bad = 1' "$fetch" &&
grep -qxF -- 'while read -r h_addr h_count; do' "$fetch" ||
    { echo "fetch: FAIL: a round-23 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-23 pins present"

# Round-24: source pins for seven proven-equivalent lines (ADDRESS
# strip and length, base assignment, plan loop compare, EXIT trap,
# hexval alphabet, exp_off init).
grep -qxF -- 'hex=$(printf '"'"'%s'"'"' "$hex" | sed '"'"'s/^0*//'"'"')' "$fetch" &&
grep -qxF -- '[ "${#hex}" -le 16 ] || { echo "fetch: ADDRESS is too large" >&2; exit 2; }' "$fetch" &&
grep -qxF -- 'base=$((address))' "$fetch" &&
grep -qxF -- '    while [ "$offset" -lt "$total" ]; do' "$fetch" &&
grep -qxF -- 'trap cleanup_fetch 0' "$fetch" &&
grep -qxF -- '            d = index("0123456789abcdef", substr(s, i, 1))' "$fetch" &&
grep -qxF -- 'exp_off=0' "$fetch" ||
    { echo "fetch: FAIL: a round-24 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-24 pins present"

# Round-25: source pins for three proven-equivalent lines (plan
# offset/count init, status init).
grep -qxF -- '    offset=0' "$fetch" &&
grep -qxF -- '        count=$chunk' "$fetch" &&
grep -qxF -- 'status=0' "$fetch" ||
    { echo "fetch: FAIL: a round-25 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-25 pins present"

# Round-26: source pins for four proven-equivalent lines (plan init,
# hexval loop bound, H/D next count, decimal total arithmetic).
grep -qxF -- 'plan=0' "$fetch" &&
grep -qxF -- '        for (i = 1; i <= length(s); i++) {' "$fetch" &&
[ "$(grep -cxF '        next' "$fetch")" = 2 ] &&
grep -qxF -- '    total=$((bytes)) ;;' "$fetch" ||
    { echo "fetch: FAIL: a round-26 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-26 pins present"

# Round-27: source pins for four proven-equivalent lines (hexval
# locals, exp_addr advance, total bound compare, bytes strip anchor).
grep -qxF -- '    function hexval(s,    v, i, d) {' "$fetch" &&
grep -qxF -- '    exp_addr=$((exp_addr + exp_count))' "$fetch" &&
grep -qxF -- '[ "$total" -le 4611686018427387903 ] ||' "$fetch" &&
grep -qxF -- '    bytes=$(printf '"'"'%s'"'"' "$bytes" | sed '"'"'s/^0*//'"'"')' "$fetch" ||
    { echo "fetch: FAIL: a round-27 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-27 pins present"

# Round-28: source pins for six proven-equivalent lines (two sed
# strip anchors, two integer-length compares, both stream seds).
grep -qxF -- '    bhex=$(printf '"'"'%s'"'"' "$bhex" | sed '"'"'s/^0*//'"'"')' "$fetch" &&
grep -qxF -- 'chunk=$(printf '"'"'%s'"'"' "$chunk" | sed '"'"'s/^0*//'"'"')' "$fetch" &&
grep -qxF -- '    [ "${#bytes}" -le 18 ] || { echo "fetch: BYTES is too large" >&2; exit 2; }' "$fetch" &&
grep -qxF -- '    if [ "${#_ha}" -gt 16 ]; then' "$fetch" &&
grep -qxF -- 'if ! sed -n -e '"'"'s/^.*pa1q: peek \([0-9a-f]\+\)+\([0-9]\+\)$/H \1 \2/p'"'"' \' "$fetch" &&
grep -qxF -- '            -e '"'"'s/^.*pa1q: \([0-9a-f]\+\): \([0-9a-f]*\)$/D \1 \2/p'"'"' \' "$fetch" ||
    { echo "fetch: FAIL: a round-28 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-28 pins present"

# Round-29: source pins for three proven-equivalent lines (the
# --plan parameter form, the plan compare at both sites, the
# argument count compare).
grep -qxF -- 'if [ "${1:-}" = --plan ]; then' "$fetch" &&
[ "$(grep -cxF 'if [ "$plan" = 1 ]; then' "$fetch")" = 2 ] &&
grep -qxF -- '    if [ $# -ge 3 ]; then' "$fetch" ||
    { echo "fetch: FAIL: a round-29 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-29 pins present"

# Round-30: source pins for eleven proven-equivalent lines (SU
# case quoting, hex prefix order, bhex length compare, cleanup
# operand order, trap list order, redirection order, hexval
# arithmetic grouping, H assignments, D compare side, print/acc
# order, exp_off addition order).
grep -qxF -- 'case "$su" in' "$fetch" &&
grep -qxF -- '0x*|0X*)' "$fetch" &&
grep -qxF -- '    [ "${#bhex}" -le 16 ] || { echo "fetch: BYTES is too large" >&2; exit 2; }' "$fetch" &&
grep -qxF -- '    rm -f "$script" "$raw" "$stream" "$hexdata" "$heads" "$statusfile"' "$fetch" &&
grep -qxF -- 'trap '"'exit 1'"' INT TERM HUP' "$fetch" &&
grep -qxF -- '    head -c "$stream_cap" >"$raw" || pipe_rc=$?' "$fetch" &&
grep -qxF -- '            v = v * 16 + (d - 1)' "$fetch" &&
grep -qxF -- '        inchunk = 1; acc = 0; chunkn = $3; expect = 0' "$fetch" &&
grep -qxF -- '    $1 == "D" {' "$fetch" &&
grep -qxF -- '        else { print $3; acc += length($3) / 2; expect = acc }' "$fetch" &&
grep -qxF -- '    exp_off=$((exp_off + exp_count))' "$fetch" ||
    { echo "fetch: FAIL: a round-30 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-30 pins present"

# Round-31: source pins for nine proven-equivalent lines (module
# case quoting, sweep operand order, ADDRESS arm order, the hex
# fallback form, hexval init, generate_plan redirection, stream
# redirection order, xxd flag order).
grep -qxF -- 'case "$module" in' "$fetch" &&
grep -qxF -- '        rm -f -- "$3" "$3.hex"' "$fetch" &&
grep -qxF -- '0x*) hex=${address#0x} ;;' "$fetch" &&
grep -qxF -- '0X*) hex=${address#0X} ;;' "$fetch" &&
grep -qxF -- '[ -n "$hex" ] || hex=0' "$fetch" &&
grep -qxF -- '        v = 0' "$fetch" &&
grep -qxF -- 'generate_plan >"$script"' "$fetch" &&
grep -qxF -- '        <"$raw" >"$stream"; then' "$fetch" &&
grep -qxF -- 'xxd -r -p "$hexdata" >"$out" || {' "$fetch" ||
    { echo "fetch: FAIL: a round-31 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-31 pins present"

# Round-32: source pins for five proven-equivalent lines (hex
# constant case, tail form, climb compare side, generate_plan
# call form, heads_bad init), plus the heads awk print form.
grep -qxF -- '    total=$((0x$bhex)) ;;' "$fetch" &&
grep -qxF -- '        tail -20 "$raw" >&2' "$fetch" &&
grep -qxF -- '        if (inchunk && acc != chunkn) bad = 1' "$fetch" &&
grep -qxF -- '    generate_plan' "$fetch" &&
grep -qxF -- 'heads_bad=0' "$fetch" &&
grep -qxF -- 'if ! awk '"'"'$1 == "H" { print $2, $3 }'"'"' "$stream" >"$heads"; then' "$fetch" ||
    { echo "fetch: FAIL: a round-32 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-32 pins present"

# Round-33: source pins for seven proven-equivalent lines (case
# word quoting, plan assignment quoting, shift default, count
# quoting, sentinel compare quoting, mktemp-guard rm order,
# printf form).
grep -qxF -- 'case $address in' "$fetch" &&
grep -qxF -- '    plan=1' "$fetch" &&
grep -qxF -- '    shift' "$fetch" &&
grep -qxF -- '    [ $# -eq 3 ] || usage' "$fetch" &&
grep -qxF -- '[ "$hex" != 0 ] || { echo "fetch: ADDRESS 0 is the module'"'"'s no-peek sentinel; refusing" >&2; exit 2; }' "$fetch" &&
grep -qxF -- 'hexdata=$(mktemp) || { rm -f "$script" "$raw" "$stream"; echo "fetch: mktemp failed" >&2; exit 1; }' "$fetch" &&
grep -qxF -- '        printf '"'"'dmesg -C\n'"'"'' "$fetch" ||
    { echo "fetch: FAIL: a round-33 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-33 pins present"

# Round-34: source pins for thirteen proven-equivalent lines (case
# word quoting x2, ADDRESS arm order, address assignment quoting,
# module printf quoting, rmmod printf form, hexval return parens,
# END operand order, climb awk operand form, exp_addr quoting,
# count arithmetic spacing, count compare quoting, done spacing).
grep -qxF -- 'case $hex in' "$fetch" &&
grep -qxF -- 'case $bytes in' "$fetch" &&
grep -qxF -- ''"'"''"'"'|*[!0-9a-fA-F]*) echo "fetch: ADDRESS is not hexadecimal" >&2; exit 2 ;;' "$fetch" &&
grep -qxF -- 'address=$1' "$fetch" &&
grep -qxF -- '            "$module" $((base + offset)) "$count"' "$fetch" &&
grep -qxF -- '        printf '"'"'rmmod pa1q_handoff\n'"'"'' "$fetch" &&
grep -qxF -- '        return v' "$fetch" &&
grep -qxF -- '        if (!inchunk || acc != chunkn) bad = 1' "$fetch" &&
grep -qxF -- ''"'"' "$stream" >"$hexdata"; then' "$fetch" &&
grep -qxF -- 'exp_addr=$base' "$fetch" &&
grep -qxF -- '            count=$((total - offset))' "$fetch" &&
grep -qxF -- '    [ $# -eq 2 ] || usage' "$fetch" &&
grep -qxF -- 'done <"$heads"' "$fetch" ||
    { echo "fetch: FAIL: a round-34 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-34 pins present"

# Round-35: source pins for thirteen proven-equivalent lines
# (assignment quoting x7, case word quoting x2, the dmesg
# printf form, awk spacing x2, exp_count quoting).
grep -qxF -- 'bytes=$2' "$fetch" &&
grep -qxF -- '*) hex=$address ;;' "$fetch" &&
grep -qxF -- 'address=0x$hex' "$fetch" &&
grep -qxF -- '    bhex=${bytes#0x}' "$fetch" &&
grep -qxF -- '    0X*) bhex=${bytes#0X} ;;' "$fetch" &&
grep -qxF -- 'case $chunk in' "$fetch" &&
grep -qxF -- '    case $bhex in' "$fetch" &&
grep -qxF -- 'out=$3' "$fetch" &&
grep -qxF -- 'script=$(mktemp) || { echo "fetch: mktemp failed" >&2; exit 1; }' "$fetch" &&
grep -qxF -- '        printf '"'"'dmesg\n'"'"'' "$fetch" &&
grep -qxF -- '    $1 == "H" {' "$fetch" &&
grep -qxF -- '    END {' "$fetch" &&
grep -qxF -- '    exp_count=$chunk' "$fetch" ||
    { echo "fetch: FAIL: a round-35 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-35 pins present"

# Round-36/37/38: behavioral class pins landed in the bad lists
# and CHUNK blocks above. Round-38 source pins for seven
# proven-equivalent lines (mktemp-guard rm orders x3, exp_count
# spacing, insmod printf quoting, tail echo form, function
# definition spacing).
grep -qxF -- 'stream=$(mktemp) || { rm -f "$script" "$raw"; echo "fetch: mktemp failed" >&2; exit 1; }' "$fetch" &&
grep -qxF -- 'heads=$(mktemp) || { rm -f "$script" "$raw" "$stream" "$hexdata"; echo "fetch: mktemp failed" >&2; exit 1; }' "$fetch" &&
grep -qxF -- 'raw=$(mktemp) || { rm -f "$script"; echo "fetch: mktemp failed" >&2; exit 1; }' "$fetch" &&
grep -qxF -- '        exp_count=$((total - exp_off))' "$fetch" &&
grep -qxF -- '        printf '"'"'insmod %s peek=0x%x peek_bytes=%d\n'"'"' \' "$fetch" &&
grep -qxF -- '        echo "fetch: device output (tail):" >&2' "$fetch" &&
grep -qxF -- 'generate_plan() {' "$fetch" ||
    { echo "fetch: FAIL: a round-38 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-38 pins present"

# Round-39: source pins for seven proven-equivalent sites (two
# indented case subjects unquoted, the CHUNK class without an
# empty alternative, su-precheck redirect order, cleanup_fetch
# definition spacing, heads_bad=1 in both branches, the decode
# failure rm operand once, adb assignment unquoted).
[ "$(grep -cxF '    case $bytes in' "$fetch")" = 2 ] &&
grep -qxF -- '*[!0-9]*) echo "fetch: CHUNK must be a decimal number" >&2; exit 2 ;;' "$fetch" &&
grep -qxF -- '"$adb" shell "$su -c id" >/dev/null 2>&1 || {' "$fetch" &&
grep -qxF -- 'cleanup_fetch() {' "$fetch" &&
[ "$(grep -cxF '        heads_bad=1' "$fetch")" = 2 ] &&
grep -qxF -- '    rm -f -- "$out"' "$fetch" &&
grep -qxF -- 'adb=${ADB:-adb}' "$fetch" ||
    { echo "fetch: FAIL: a round-39 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-39 pins present"

# Round-40: source pins for seven proven-equivalent sites (su and
# module assignments unquoted, usage and show_device_tail
# definitions unspaced, CHUNK cap echo double-quoted, bhex refusal
# alternatives in order, plan exit spacing).
grep -qxF -- 'su=${SU:-su}' "$fetch" &&
grep -qxF -- 'module=${MODULE:-/data/local/tmp/pa1q_handoff.ko}' "$fetch" &&
grep -qxF -- 'usage() {' "$fetch" &&
grep -qxF -- 'show_device_tail() {' "$fetch" &&
grep -qxF -- '    echo "fetch: CHUNK must be 1..32768" >&2' "$fetch" &&
grep -qxF -- '    '"'"''"'"'|*[!0-9a-fA-F]*) echo "fetch: BYTES is not a number" >&2; exit 2 ;;' "$fetch" &&
grep -qxF -- '    exit 0' "$fetch" ||
    { echo "fetch: FAIL: a round-40 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-40 pins present"

# Round-41: source pins for seven proven-equivalent sites (chunk
# assignment unquoted, decimal BYTES alternatives in order,
# $status unbraced, wrap echo double-quoted, three indented
# exit 2 lines, four indented awk closings, usage $0 unbraced).
grep -qxF -- 'chunk=${CHUNK:-32768}' "$fetch" &&
grep -qxF -- '    '"'"''"'"'|*[!0-9]*) echo "fetch: BYTES is not a number" >&2; exit 2 ;;' "$fetch" &&
grep -qxF -- '    echo "fetch: the device read failed (adb exit $status)" >&2' "$fetch" &&
grep -qxF -- '    echo "fetch: ADDRESS+BYTES wraps past the 64-bit address space" >&2' "$fetch" &&
[ "$(grep -cxF '    exit 2' "$fetch")" = 3 ] &&
[ "$(grep -cxF '    }' "$fetch")" = 4 ] &&
grep -qxF -- '    echo "       $0 --plan ADDRESS BYTES" >&2' "$fetch" ||
    { echo "fetch: FAIL: a round-41 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-41 pins present"

# Round-42: source pins for eleven proven-equivalent sites ($0
# unbraced, SU/MODULE class range order, six refusal echos
# double-quoted, ${su} braced form, plan loop done indent).
grep -qxF -- '    echo "usage: $0 ADDRESS BYTES OUTPUT.bin" >&2' "$fetch" &&
grep -qxF -- "''|*[!A-Za-z0-9/._-]*) echo \"fetch: SU must be a bare command: \$su\" >&2; exit 2 ;;" "$fetch" &&
grep -qxF -- "''|*[!A-Za-z0-9/._-]*) echo \"fetch: MODULE must be a plain path: \$module\" >&2; exit 2 ;;" "$fetch" &&
grep -qxF -- '# only keeps the cap arithmetic defined if generation ever finished.' "$fetch" &&
grep -qxF -- '    { echo "fetch: BYTES is too large" >&2; exit 2; }' "$fetch" &&
grep -qxF -- '    echo "fetch: no root shell ($su -c id failed); is the phone booted and Magisk up?" >&2' "$fetch" &&
grep -qxF -- '    echo "fetch: could not extract the peek lines from the device output" >&2' "$fetch" &&
grep -qxF -- '    echo "fetch: peek lines are out of order or incomplete within a chunk" >&2' "$fetch" &&
grep -qxF -- '    echo "fetch: could not read the peek chunk headers" >&2' "$fetch" &&
grep -qxF -- '    echo "fetch: the device answered with the wrong chunk addresses" >&2' "$fetch" &&
grep -qxF -- '    echo "fetch: xxd failed to decode the read; output removed" >&2' "$fetch" &&
grep -qxF -- '    done' "$fetch" ||
    { echo "fetch: FAIL: a round-42 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-42 pins present"

# Round-43: source pins for fourteen proven-equivalent sites
# (brace expansion, blank runs, trailing blanks, indented
# keywords — shells and awk discard them all), pinned by exact
# line and whole-file counts.
grep -qxF -- '    if [ -s "$raw" ]; then' "$fetch" &&
grep -qxF -- "if ! awk '" "$fetch" &&
[ "$(grep -cxF '*)' "$fetch")" = 1 ] &&
[ "$(grep -cxF '    esac' "$fetch")" = 4 ] &&
grep -qxF -- '        }' "$fetch" &&
grep -qxF -- '        fi' "$fetch" &&
[ "$(grep -cxF 'fi' "$fetch")" = 13 ] &&
[ "$(grep -cxF '}' "$fetch")" = 7 ] ||
    { echo "fetch: FAIL: a round-43 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-43 pins present"

# Round-44: source pins for seven proven-equivalent whitespace
# sites by whole-file line counts (col0 esac, indented fi,
# empty lines, bare comment lines, the single else, indented
# exit 1 lines, indented show_device_tail calls).
[ "$(grep -cxF 'esac' "$fetch")" = 8 ] &&
[ "$(grep -cxF '    fi' "$fetch")" = 5 ] &&
[ "$(grep -cxF '' "$fetch")" = 14 ] &&
[ "$(grep -cxF '#' "$fetch")" = 3 ] &&
[ "$(grep -cxF 'else' "$fetch")" = 2 ] &&
[ "$(grep -cxF '    exit 1' "$fetch")" = 10 ] &&
[ "$(grep -cxF '    show_device_tail' "$fetch")" = 6 ] ||
    { echo "fetch: FAIL: a round-44 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-44 pins present"

# Round-45: source pins for fourteen proven-equivalent sites
# (shebang spacing and comment text — comments are ignored in
# parsing, and binfmt_script skips blanks after #!).
grep -qxF -- '#!/bin/sh' "$fetch" &&
grep -qxF -- '# Read a physical range off the phone through the module'"'"'s peek diagnostic.' "$fetch" &&
grep -qxF -- '#   ./fetch.sh ADDRESS BYTES OUTPUT.bin' "$fetch" &&
grep -qxF -- '# The range is read in 32 KiB chunks: one peek prints 32-byte hex lines to' "$fetch" &&
grep -qxF -- '# no address is computed on the phone.' "$fetch" &&
grep -qxF -- '    # Remove stale output before every validation below: a refusal must' "$fetch" &&
grep -qxF -- '# SU and MODULE land unquoted in the device shell text (the su -c string,' "$fetch" &&
grep -qxF -- '# Strip one optional 0x, then demand digits only: "0x" and "1x2" passed the' "$fetch" &&
grep -qxF -- '# peek=0 is the module'"'"'s no-peek sentinel (the `if (peek)` gate in handoff.c):' "$fetch" &&
grep -qxF -- '    # Decimal, not the shell'"'"'s leading-zero octal: 0100 must be 100 bytes' "$fetch" &&
grep -qxF -- '# su is Magisk'"'"'s. On a freshly booted phone it is not up yet, and every peek' "$fetch" &&
grep -qxF -- '# Header address/count and data offset are \+ (the module always prints' "$fetch" &&
grep -qxF -- '# three. Payload goes to $hexdata only for lines in sequence.' "$fetch" &&
grep -qxF -- '# chunks to cover exactly total, so the digit total is already 2*total.' "$fetch" ||
    { echo "fetch: FAIL: a round-45 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-45 pins present"

# Round-46: source pins for fourteen proven-equivalent sites
# (comment text — '#' discards to newline, POSIX token rule 9).
grep -qxF -- '#   ./fetch.sh --plan ADDRESS BYTES            (print the device script)' "$fetch" &&
grep -qxF -- '# dmesg (about 77 bytes per line), and this kernel'"'"'s ring is 128 KiB' "$fetch" &&
grep -qxF -- '# (CONFIG_LOG_BUF_SHIFT=17), so a 64 KiB chunk prints ~154 KiB and overwrites' "$fetch" &&
grep -qxF -- '# its own oldest lines before the host reads them. 32 KiB is ~79 KiB. Between' "$fetch" &&
grep -qxF -- '# chunks the device clears the ring, which is why the whole loop runs as one' "$fetch" &&
grep -qxF -- '# shell and addresses arrive as literals: toybox sh wraps 32-bit arithmetic, so' "$fetch" &&
grep -qxF -- '# ADB, SU, MODULE and CHUNK override the defaults. Requires adb and xxd.' "$fetch" &&
grep -qxF -- '    # leave no old file readable as this run'"'"'s evidence. A call with extra' "$fetch" &&
grep -qxF -- '    # arguments names its output at $3 too, so sweep that before refusing.' "$fetch" &&
grep -qxF -- '# the generated insmod lines), so a metacharacter in either runs on the' "$fetch" &&
grep -qxF -- '# phone as root instead of refusing here. Same bare-command rule as run.sh.' "$fetch" &&
grep -qxF -- '# old character class and died later as a shell arithmetic error instead.' "$fetch" &&
grep -qxF -- '# More than 16 significant hex digits wraps in shell arithmetic and would' "$fetch" &&
grep -qxF -- '# silently read a different range than the one named.' "$fetch" ||
    { echo "fetch: FAIL: a round-46 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-46 pins present"

# Round-47: source pins for fourteen proven-equivalent sites
# (comment text — '#' discards to newline, POSIX 2.3 rule 9).
grep -qxF -- '# a 0 address would load the module normally, print no lines, and only fail' "$fetch" &&
grep -qxF -- '    # (and 08 must not die as an invalid octal digit).' "$fetch" &&
grep -qxF -- '# full read reports as short (or the plan loops on a wrapped offset).' "$fetch" &&
grep -qxF -- '# Length first: a CHUNK with more digits than int64 makes `[` error out instead' "$fetch" &&
grep -qxF -- '# ADDRESS+BYTES past 2^64 wraps the generated peek= addresses into a different' "$fetch" &&
grep -qxF -- '# base < 0 (address >= 2^63) with base > -total. total was bounded above.' "$fetch" &&
grep -qxF -- '# The device stream keeps each chunk'"'"'s header (peek ADDR+COUNT) and each' "$fetch" &&
grep -qxF -- '# would then fail with an empty log instead of an error.' "$fetch" &&
grep -qxF -- '# Intermediates are mktemp files, never $out-derived names: those shared one' "$fetch" &&
grep -qxF -- '# The device'"'"'s own words are the diagnosis (insmod'"'"'s refusal, su'"'"'s error):' "$fetch" &&
grep -qxF -- '# at least one digit): an empty field would reach $((0x)) arithmetic or' "$fetch" &&
grep -qxF -- '# Offsets restart at 0 in every chunk and climb by each line'"'"'s byte count;' "$fetch" &&
grep -qxF -- '# Chunk headers must answer in plan order, at the plan addresses: a chunk' "$fetch" &&
grep -qxF -- '# No aggregate hex-digit count here: the climb above forces each chunk'"'"'s' "$fetch" ||
    { echo "fetch: FAIL: a round-47 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-47 pins present"

# Round-48: source pins for fourteen proven-equivalent sites
# (comment text — '#' discards to newline, POSIX 2.3 rule 9).
grep -qxF -- '# as a short read after an unintended insmod. Refuse it like the --plan line.' "$fetch" &&
grep -qxF -- '# BYTES is decimal, or hex with a 0x prefix (the documented calls pass' "$fetch" &&
grep -qxF -- '# plain decimals like 70000); ADDRESS above is always hex.' "$fetch" &&
grep -qxF -- '# want below doubles total to count hex digits: past 2^62-1 that product' "$fetch" &&
grep -qxF -- '# wraps negative, the length check compares against a wrapped want, and a' "$fetch" &&
grep -qxF -- '# of comparing, and the error status is false in this condition, so the cap' "$fetch" &&
grep -qxF -- '# was bypassed and the plan printed a wrapped peek_bytes.' "$fetch" &&
grep -qxF -- '# region than the one named, silently reading the wrong memory as evidence.' "$fetch" &&
grep -qxF -- '# Shell arithmetic and %x work modulo 2^64, so mid-range values above 2^63 are' "$fetch" &&
grep -qxF -- '# fine; only the range end crossing 2^64 corrupts. In signed terms that is' "$fetch" &&
grep -qxF -- '# data line'"'"'s offset, as H/D records. Validating only the aggregate hex' "$fetch" &&
grep -qxF -- '# count let a duplicated earlier chunk (dmesg -C failed to clear, its' "$fetch" &&
grep -qxF -- '# insmod failed, the next dmesg reprinted chunk 1) pass as a full read:' "$fetch" &&
grep -qxF -- '# two equal chunks total the same with chunk 1'"'"'s bytes written twice.' "$fetch" ||
    { echo "fetch: FAIL: a round-48 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-48 pins present"

# Round-49: source pins for fourteen proven-equivalent sites
# (comment text — '#' discards to newline, POSIX 2.3 rule 9).
grep -qxF -- '# The header records pin which chunk answered; the D offsets pin the' "$fetch" &&
grep -qxF -- '# order inside it (see the validation below).' "$fetch" &&
grep -qxF -- '# Run the chunk loop from a file so the adb exit status is visible: in a' "$fetch" &&
grep -qxF -- '# pipeline the shell reports sed'"'"'s status, and a failed chunk would look clean.' "$fetch" &&
grep -qxF -- '# path between concurrent runs with the same $out (each truncating the' "$fetch" &&
grep -qxF -- '# other'"'"'s script/raw, so one extracted the other'"'"'s bytes) and followed a' "$fetch" &&
grep -qxF -- '# preplanted symlink at the name. The EXIT trap also covers the set -e exits' "$fetch" &&
grep -qxF -- '# and a SIGTERM during the adb read, which used to bypass the rm calls below' "$fetch" &&
grep -qxF -- '# and leave partial intermediates readable as evidence.' "$fetch" &&
grep -qxF -- '# adb merges the phone'"'"'s stdout and stderr into $raw, so show its tail' "$fetch" &&
grep -qxF -- '# before deleting it. An exit 255 with the evidence thrown away is how the' "$fetch" &&
grep -qxF -- '# first phone run failed blind.' "$fetch" &&
grep -qxF -- '# A failed extraction must not exit past the cleanup under set -e and' "$fetch" &&
grep -qxF -- '# leave the partial hex and raw device output readable as evidence.' "$fetch" ||
    { echo "fetch: FAIL: a round-49 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-49 pins present"

# Round-50: source pins for the last nine proven-equivalent
# sites (comment text — '#' discards to newline, POSIX 2.3
# rule 9). With these, every non-blank fetch.sh line is
# pinned by exact text or whole-file count.
grep -qxF -- '# a `[ "" -ne N ]` test that errors false. Data stays * so an empty' "$fetch" &&
grep -qxF -- '# payload line still extracts and the climb'"'"'s length clause refuses it.' "$fetch" &&
grep -qxF -- '# a swapped, duplicated or dropped line breaks that climb (or the chunk'"'"'s' "$fetch" &&
grep -qxF -- '# promised count) here, where the old aggregate digit count passed all' "$fetch" &&
grep -qxF -- '# whose dmesg -C failed reprints the previous chunk'"'"'s header and lines,' "$fetch" &&
grep -qxF -- '# which the offset climb above accepts (it restarts cleanly) and only the' "$fetch" &&
grep -qxF -- '# address sequence exposes. Compared in shell arithmetic, so addresses' "$fetch" &&
grep -qxF -- '# past 2^53 keep their exact 64-bit values (awk doubles would round).' "$fetch" &&
grep -qxF -- '# accumulated bytes to its promised count and the header walk forces the' "$fetch" ||
    { echo "fetch: FAIL: a round-50 source pin line moved or vanished" >&2; exit 1; }
echo "fetch: pass: round-50 pins present"

# Round-11: one digit past hoff5 -- the capture is \+, not {1,7}.
_rc=0
_out=$(FAKE_STREAM=coff8 ADB=$fake "$fetch" 0xa1500000 4 "$work/coff8.bin" 2>"$work/coff8.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/coff8.bin" ] &&
  [ "$(od -An -tx1 "$work/coff8.bin" | tr -d ' \n')" = aabbccdd ]; } ||
    { echo "fetch: FAIL: the 8-digit count read gave rc=$_rc out='$_out' err='$(head -n 1 "$work/coff8.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the 8-digit count read"
echo "fetch: pass: an 8-digit header count still extracts"

# Round-25: a zero-padded 0008 count extracts (heads advance uses the
# parsed count, never the raw padded string in shell arithmetic).
_rc=0
_out=$(FAKE_STREAM=pad8cnt ADB=$fake "$fetch" 0xa1500000 8 "$work/pad8cnt.bin" 2>"$work/pad8cnt.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 8 bytes from 0xa1500000 -> $work/pad8cnt.bin" ] &&
  [ "$(od -An -tx1 "$work/pad8cnt.bin" | tr -d ' \n')" = 0011223344556677 ]; } ||
    { echo "fetch: FAIL: the zero-padded 0008 count read gave rc=$_rc out='$_out' err='$(head -n 1 "$work/pad8cnt.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the pad8cnt read"
echo "fetch: pass: a zero-padded 0008 header count still extracts"

# Round-25: a data line with no timestamp prefix still extracts
# (^.* allows an empty prefix).
_rc=0
_out=$(FAKE_STREAM=baredata ADB=$fake "$fetch" 0xa1500000 4 "$work/baredata.bin" 2>"$work/baredata.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/baredata.bin" ] &&
  [ "$(od -An -tx1 "$work/baredata.bin" | tr -d ' \n')" = aabbccdd ]; } ||
    { echo "fetch: FAIL: the bare-line data read gave rc=$_rc out='$_out' err='$(head -n 1 "$work/baredata.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the baredata read"
echo "fetch: pass: a prefix-less data line still extracts"

# Round-26: a header line with no timestamp prefix still extracts
# (^.* allows an empty prefix on the header sed too).
_rc=0
_out=$(FAKE_STREAM=barehdr ADB=$fake "$fetch" 0xa1500000 4 "$work/barehdr.bin" 2>"$work/barehdr.err") || _rc=$?
{ [ "$_rc" -eq 0 ] && [ "$_out" = "fetch: 4 bytes from 0xa1500000 -> $work/barehdr.bin" ] &&
  [ "$(od -An -tx1 "$work/barehdr.bin" | tr -d ' \n')" = aabbccdd ]; } ||
    { echo "fetch: FAIL: the bare-header read gave rc=$_rc out='$_out' err='$(head -n 1 "$work/barehdr.err")' (want rc0 read)" >&2; exit 1; }
no_tmp_leftovers "the barehdr read"
echo "fetch: pass: a prefix-less header line still extracts"

rm -rf "$work"
rm -f "$fake" "$short" "$dying" "$noroot"
echo "fetch: pass"
