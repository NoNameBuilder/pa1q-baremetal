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

# A fake adb: one root check, and one `sh -s` that walks the plan, answers each
# insmod with the hex lines the module prints, and ignores everything else.
fake=$out/fake-adb
cat >"$fake" <<'EOF'
#!/bin/sh
if [ "$1" = shell ] && [ "$2" = "su -c id" ]; then
    echo "uid=0(root) gid=0(root)"
    exit 0
fi
[ "$1" = shell ] && [ "$2" = "su -c 'sh -s'" ] || exit 2
# Read the plan. Every dmesg line the module would print is 32 bytes of payload
# plus a header line that must not be harvested.
awk '
/^insmod .* peek=0x[0-9a-f]* peek_bytes=[0-9]*$/ {
    for (i = 1; i <= NF; i++) {
        if ($i ~ /^peek=/) { split($i, a, "="); at = a[2] }
        if ($i ~ /^peek_bytes=/) { split($i, b, "="); n = b[2] }
    }
    print "[    0.000000] pa1q: peek " at "+" n
    for (off = 0; off < n; off += 32) {
        line = ""
        for (j = 0; j < 32 && off + j < n; j++) {
            line = line sprintf("%02x", (off + j) % 256)
        }
        printf "[    0.000001] pa1q: %04x: %s\n", off, line
    }
}
'
EOF
chmod +x "$fake"

work=$out/fetch-test
rm -rf "$work"
mkdir -p "$work"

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
size=$(wc -c <"$work/ram.bin" | tr -d ' ')
# The last byte of chunk k is (sizeof chunk - 1) % 256, so any wrong chunk
# boundary shows up as a wrong byte, not just a wrong length.
last=$(od -An -tu1 -j $((chunk * 2 - 1)) -N1 "$work/ram.bin" | tr -d ' ')
tail=$(od -An -tu1 -j $((chunk * 2 + 999)) -N1 "$work/ram.bin" | tr -d ' ')
if [ "$size" -ne "$want" ] || [ "$last" -ne 255 ] || [ "$tail" -ne 231 ]; then
    echo "fetch: FAIL: got $size bytes, last=$last tail=$tail (want $want, 255, 231)" >&2
    exit 1
fi

# A chunk that overflows the 128 KiB ring must be refused, not silently
# evicted: the host would compare a short read against the full length.
if ADB=$fake CHUNK=65536 "$fetch" --plan 0xa1b80000 70000 >/dev/null 2>&1; then
    echo "fetch: FAIL: a 64 KiB chunk was accepted" >&2
    exit 1
fi

# The plan names the addresses the host computed, never a device-side sum.
# The default chunk is 32 KiB so one peek's 32-byte lines fit the 128 KiB ring.
ADB=$fake check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b80000 peek_bytes=32768' 0xa1b80000 70000
ADB=$fake check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b88000 peek_bytes=32768' 0xa1b80000 70000
ADB=$fake check_plan 'insmod /data/local/tmp/pa1q_handoff.ko peek=0xa1b90000 peek_bytes=4464' 0xa1b80000 70000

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
meta_rc=0
meta_out=$(SU='su;id' ADB=$fake "$fetch" 0xa1500000 4096 "$work/stale.bin" 2>&1 >/dev/null) || meta_rc=$?
{ [ "$meta_rc" -eq 2 ]; } ||
    { echo "fetch: FAIL: an SU with ';' gave rc=$meta_rc" >&2; exit 1; }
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
# even with show_device_tail removed.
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
[ ! -e "$work/dying.bin" ] ||
    { echo "fetch: FAIL: the dead read left an output file behind" >&2; exit 1; }

# An inherited `status` must not be read as this run's adb exit code: the
# success path never assigns it, so ${status:-0} kept the caller's value and
# reported a good read as "adb exit 9".
if ! status=9 ADB=$fake "$fetch" 0xa1500000 4096 "$work/status.bin" >/dev/null 2>&1; then
    echo "fetch: FAIL: an inherited status variable poisoned a good read" >&2
    exit 1
fi
[ -s "$work/status.bin" ] ||
    { echo "fetch: FAIL: the inherited-status read wrote no output" >&2; exit 1; }

# A failing decode (disk full) must not leave a partial output that reads
# as this run's evidence: set -e alone exited past the cleanup below it.
mkdir -p "$work/fakebin"
printf '#!/bin/sh\necho partial\nexit 1\n' >"$work/fakebin/xxd"
chmod +x "$work/fakebin/xxd"
if PATH="$work/fakebin:$PATH" ADB=$fake "$fetch" 0xa1500000 4096 "$work/decode.bin" >/dev/null 2>&1; then
    echo "fetch: FAIL: a failed xxd decode was accepted" >&2
    exit 1
fi
[ ! -e "$work/decode.bin" ] && [ ! -e "$work/decode.bin.hex" ] ||
    { echo "fetch: FAIL: the failed decode left output behind" >&2; exit 1; }

rm -rf "$work"
rm -f "$fake" "$short" "$dying"
echo "fetch: pass"
