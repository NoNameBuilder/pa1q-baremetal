#!/bin/sh
# Read a physical range off the phone through the module's peek diagnostic.
#
#   ./fetch.sh ADDRESS BYTES OUTPUT.bin
#   ./fetch.sh --plan ADDRESS BYTES            (print the device script)
#
# The range is read in 32 KiB chunks: one peek prints 32-byte hex lines to
# dmesg (about 77 bytes per line), and this kernel's ring is 128 KiB
# (CONFIG_LOG_BUF_SHIFT=17), so a 64 KiB chunk prints ~154 KiB and overwrites
# its own oldest lines before the host reads them. 32 KiB is ~79 KiB. Between
# chunks the device clears the ring, which is why the whole loop runs as one
# shell and addresses arrive as literals: toybox sh wraps 32-bit arithmetic, so
# no address is computed on the phone.
#
# ADB, SU, MODULE and CHUNK override the defaults. Requires adb and xxd.
set -eu

# Byte-oriented parsing: in a UTF-8 locale sed's `.` will not match
# invalid bytes, silently dropping dmesg lines that carry any.
LC_ALL=C
export LC_ALL

adb=${ADB:-adb}
su=${SU:-su}
module=${MODULE:-/data/local/tmp/pa1q_handoff.ko}
chunk=${CHUNK:-32768}

usage() {
    echo "usage: $0 ADDRESS BYTES OUTPUT.bin" >&2
    echo "       $0 --plan ADDRESS BYTES" >&2
    exit 2
}

plan=0
if [ "${1:-}" = --plan ]; then
    plan=1
    shift
fi
if [ "$plan" = 1 ]; then
    [ $# -eq 2 ] || usage
else
    # Remove stale output before every validation below: a refusal must
    # leave no old file readable as this run's evidence. A call with extra
    # arguments names its output at $3 too, so sweep that before refusing.
    if [ $# -ge 3 ]; then
        rm -f -- "$3" "$3.hex"
    fi
    [ $# -eq 3 ] || usage
fi

# SU and MODULE land unquoted in the device shell text (the su -c string,
# the generated insmod lines), so a metacharacter in either runs on the
# phone as root instead of refusing here. Same bare-command rule as run.sh.
case "$su" in
''|*[!A-Za-z0-9/._-]*) echo "fetch: SU must be a bare command: $su" >&2; exit 2 ;;
esac
# ADB is argv[0] only, never interpolated, so a metacharacter cannot
# inject -- but a bare multiword spelling ("adb -s x") can never run
# and used to read as "no root shell". Refuse that by name, like SU.
# A space inside a path ("/with space/adb") is one quoted argv[0] and
# stays allowed: the head before the first space carries a slash.
case "$adb" in
*\"*|*\'*|*\$*|*\`*|*\\*|*\|*|*\&*|*\<*|*\>*|*\(*|*\)*|*";"*|*"	"*|*"
"*) echo "fetch: ADB must be a bare command: $adb" >&2; exit 2 ;;
esac
case "$adb" in
*" "*)
    adb_head=${adb%% *}
    case "$adb_head" in
    */*) ;;
    *) echo "fetch: ADB must be a bare command: $adb" >&2; exit 2 ;;
    esac
    ;;
esac
case "$module" in
''|*[!A-Za-z0-9/._-]*) echo "fetch: MODULE must be a plain path: $module" >&2; exit 2 ;;
esac

address=$1
bytes=$2
# Strip one optional 0x, then demand digits only: "0x" and "1x2" passed the
# old character class and died later as a shell arithmetic error instead.
case $address in
0x*) hex=${address#0x} ;;
0X*) hex=${address#0X} ;;
*) hex=$address ;;
esac
case $hex in
''|*[!0-9a-fA-F]*) echo "fetch: ADDRESS is not hexadecimal" >&2; exit 2 ;;
esac
# More than 16 significant hex digits wraps in shell arithmetic and would
# silently read a different range than the one named.
hex=$(printf '%s' "$hex" | sed 's/^0*//')
[ -n "$hex" ] || hex=0
[ "${#hex}" -le 16 ] || { echo "fetch: ADDRESS is too large" >&2; exit 2; }
address=0x$hex
# peek=0 is the module's no-peek sentinel (the `if (peek)` gate in handoff.c):
# a 0 address would load the module normally, print no lines, and only fail
# as a short read after an unintended insmod. Refuse it like the --plan line.
[ "$hex" != 0 ] || { echo "fetch: ADDRESS 0 is the module's no-peek sentinel; refusing" >&2; exit 2; }
# BYTES is decimal, or hex with a 0x prefix (the documented calls pass
# plain decimals like 70000); ADDRESS above is always hex.
case $bytes in
0x*|0X*)
    bhex=${bytes#0x}
    case $bytes in
    0X*) bhex=${bytes#0X} ;;
    esac
    case $bhex in
    ''|*[!0-9a-fA-F]*) echo "fetch: BYTES is not a number" >&2; exit 2 ;;
    esac
    bhex=$(printf '%s' "$bhex" | sed 's/^0*//')
    [ -n "$bhex" ] || bhex=0
    [ "${#bhex}" -le 16 ] || { echo "fetch: BYTES is too large" >&2; exit 2; }
    total=$((0x$bhex)) ;;
*)
    case $bytes in
    ''|*[!0-9]*) echo "fetch: BYTES is not a number" >&2; exit 2 ;;
    esac
    # Decimal, not the shell's leading-zero octal: 0100 must be 100 bytes
    # (and 08 must not die as an invalid octal digit).
    bytes=$(printf '%s' "$bytes" | sed 's/^0*//')
    [ -n "$bytes" ] || bytes=0
    [ "${#bytes}" -le 18 ] || { echo "fetch: BYTES is too large" >&2; exit 2; }
    total=$((bytes)) ;;
esac
[ "$total" -gt 0 ] || { echo "fetch: BYTES must be positive" >&2; exit 2; }
# want below doubles total to count hex digits: past 2^62-1 that product
# wraps negative, the length check compares against a wrapped want, and a
# full read reports as short (or the plan loops on a wrapped offset).
[ "$total" -le 4611686018427387903 ] ||
    { echo "fetch: BYTES is too large" >&2; exit 2; }
case $chunk in
*[!0-9]*) echo "fetch: CHUNK must be a decimal number" >&2; exit 2 ;;
esac
chunk=$(printf '%s' "$chunk" | sed 's/^0*//')
[ -n "$chunk" ] || chunk=0
# Length first: a CHUNK with more digits than int64 makes `[` error out instead
# of comparing, and the error status is false in this condition, so the cap
# was bypassed and the plan printed a wrapped peek_bytes.
if [ "${#chunk}" -gt 5 ] || [ "$chunk" -lt 1 ] || [ "$chunk" -gt 32768 ]; then
    echo "fetch: CHUNK must be 1..32768" >&2
    exit 2
fi
base=$((address))
# ADDRESS+BYTES past 2^64 wraps the generated peek= addresses into a different
# region than the one named, silently reading the wrong memory as evidence.
# Shell arithmetic and %x work modulo 2^64, so mid-range values above 2^63 are
# fine; only the range end crossing 2^64 corrupts. In signed terms that is
# base < 0 (address >= 2^63) with base > -total. total was bounded above.
if [ "$base" -lt 0 ] && [ "$base" -gt $((-total)) ]; then
    echo "fetch: ADDRESS+BYTES wraps past the 64-bit address space" >&2
    exit 2
fi

# The device stream keeps each chunk's header (peek ADDR+COUNT) and each
# data line's offset, as H/D records. Validating only the aggregate hex
# count let a duplicated earlier chunk (dmesg -C failed to clear, its
# insmod failed, the next dmesg reprinted chunk 1) pass as a full read:
# two equal chunks total the same with chunk 1's bytes written twice.
# The header records pin which chunk answered; the D offsets pin the
# order inside it (see the validation below).

generate_plan() {
    printf 'rmmod pa1q_handoff\n'
    offset=0
    while [ "$offset" -lt "$total" ]; do
        count=$chunk
        if [ $((total - offset)) -lt "$chunk" ]; then
            count=$((total - offset))
        fi
        printf 'dmesg -C\n'
        printf 'insmod %s peek=0x%x peek_bytes=%d\n' \
            "$module" $((base + offset)) "$count"
        printf 'rmmod pa1q_handoff\n'
        printf 'dmesg\n'
        offset=$((offset + count))
    done
}

if [ "$plan" = 1 ]; then
    generate_plan
    exit 0
fi

out=$3

# Name the adb device state before the root check: unauthorized and
# offline answer get-state rc0 with the state on stdout, and several
# devices fail it rc1. Both used to read as "no root shell" here.
# Daemon-start lines (a cold adb server) stay on the discarded stderr.
adb_state=$("$adb" get-state 2>/dev/null) || {
    adb_err=$("$adb" get-state 2>&1 >/dev/null | head -n 1)
    echo "fetch: no device on adb (${adb_err:-adb get-state failed})" >&2
    exit 1
}
adb_state=$(printf '%s' "$adb_state" | tr -d '\r')
[ "$adb_state" = device ] ||
    { echo "fetch: adb device state is '$adb_state', not 'device'" >&2; exit 1; }

# su is Magisk's. On a freshly booted phone it is not up yet, and every peek
# would then fail with an empty log instead of an error.
"$adb" shell "$su -c id" >/dev/null 2>&1 || {
    echo "fetch: no root shell ($su -c id failed); is the phone booted and Magisk up?" >&2
    exit 1
}

# Run the chunk loop from a file so the adb exit status is visible: in a
# pipeline the shell reports sed's status, and a failed chunk would look clean.
# Intermediates are mktemp files, never $out-derived names: those shared one
# path between concurrent runs with the same $out (each truncating the
# other's script/raw, so one extracted the other's bytes) and followed a
# preplanted symlink at the name. The EXIT trap also covers the set -e exits
# and a SIGTERM during the adb read, which used to bypass the rm calls below
# and leave partial intermediates readable as evidence.
script=$(mktemp) || { echo "fetch: mktemp failed" >&2; exit 1; }
raw=$(mktemp) || { rm -f "$script"; echo "fetch: mktemp failed" >&2; exit 1; }
stream=$(mktemp) || { rm -f "$script" "$raw"; echo "fetch: mktemp failed" >&2; exit 1; }
hexdata=$(mktemp) || { rm -f "$script" "$raw" "$stream"; echo "fetch: mktemp failed" >&2; exit 1; }
heads=$(mktemp) || { rm -f "$script" "$raw" "$stream" "$hexdata"; echo "fetch: mktemp failed" >&2; exit 1; }
statusfile=$(mktemp) || { rm -f "$script" "$raw" "$stream" "$hexdata" "$heads"; echo "fetch: mktemp failed" >&2; exit 1; }
# A signal between the xxd redirect opening $out and its completion
# exits through this trap with a partial $out readable as evidence,
# exactly what the stale-output sweep and the xxd-failure rm above
# refuse. fetch_done flips only after a whole decode lands.
fetch_done=0
cleanup_fetch() {
    rm -f "$script" "$raw" "$stream" "$hexdata" "$heads" "$statusfile"
    [ "$fetch_done" = 1 ] || rm -f -- "$out"
}
trap cleanup_fetch 0
trap 'exit 1' INT TERM HUP
generate_plan >"$script"
# Cap the read itself, not only the extraction after it: head -c stops
# the stream at the largest legitimate peek output (~140 bytes per
# payload byte at CHUNK=1, plus per-chunk slack), so a mutated device
# streaming forever fills at most that temp instead of the disk --
# the post-read gate below then names it. Past ~10^15 bytes the bound
# would wrap shell arithmetic; saturate the cap there (no device RAM
# range is that large, and extraction still refuses a short stream).
# The saturation is arithmetic hygiene only, not feasibility: the plan
# script above is generated in full before any read, one insmod line
# per chunk, so a total past ~10^12 bytes spends unbounded host time
# writing a script no device read can outrun. Such a total names no
# physical RAM range and is unreachable in practice; the saturation
# only keeps the cap arithmetic defined if generation ever finished.
chunks=$((total / chunk))
[ $((total % chunk)) -ne 0 ] && chunks=$((chunks + 1))
if [ "$total" -gt 1000000000000000 ]; then
    stream_cap=9223372036854775807
else
    stream_cap=$((total * 140 + chunks * 4096 + 16777216 + 1))
fi
# adb's exit status rides $statusfile: a pipeline reports only its
# last command (head), so without it adb's status would be lost. The
# reader subshell carries the
# main trap's own INT/TERM/HUP actions (a subshell resets traps):
# a signal killing it -- group Ctrl-C, or a harness killing the
# reader's parent -- exits it before the status write, and the
# missing status file below is that signal's silent rc1, through
# cleanup like the main trap. An adb killed by a signal still writes
# its 128+signo status and keeps the verbose refusal. SIGQUIT keeps
# the main shell's non-interactive ignore here too (a subshell would
# otherwise reset it to the default core-dump death and lose the
# climb refusal the QUIT path intentionally reaches).
status=0
pipe_rc=0
{ trap 'exit 1' INT TERM HUP; trap '' QUIT; "$adb" shell "$su -c 'sh -s'" <"$script"; printf '%s' "$?" >"$statusfile"; } |
    head -c "$stream_cap" >"$raw" || pipe_rc=$?
if [ -s "$statusfile" ]; then status=$(cat "$statusfile"); fi
# The device's own words are the diagnosis (insmod's refusal, su's error):
# adb merges the phone's stdout and stderr into $raw, so show its tail
# before deleting it. An exit 255 with the evidence thrown away is how the
# first phone run failed blind.
show_device_tail() {
    if [ -s "$raw" ]; then
        echo "fetch: device output (tail):" >&2
        tail -20 "$raw" >&2
        grep -E 'read fault|not RAM|not mappable|insmod:|rmmod:|Permission denied|ERROR' "$raw" | head -20 >&2 || true
    fi
}
# At the cap the stream was truncated by head, so adb's status is a
# SIGPIPE artifact of our own cap: name the oversize stream first.
# Below the cap head never truncates and the status (and any head
# write failure, e.g. disk full) keeps its own refusal. A stream of
# exactly the bound+1 bytes refuses here just as it did post-read.
rawsize=$(wc -c <"$raw" | tr -d ' ')
if [ "$rawsize" -ge "$stream_cap" ]; then
    echo "fetch: the device output is larger than the peek stream for this range; refusing" >&2
    show_device_tail
    exit 1
fi
if [ "$pipe_rc" -ne 0 ]; then
    echo "fetch: cannot write the device output (head exit $pipe_rc); is the disk full?" >&2
    exit 1
fi
# No status file: the reader subshell died by signal before writing
# it (see the trap above). Silent rc1 through cleanup, like the trap.
[ -s "$statusfile" ] || exit 1
if [ "$status" -ne 0 ]; then
    echo "fetch: the device read failed (adb exit $status)" >&2
    show_device_tail
    exit 1
fi
# A failed extraction must not exit past the cleanup under set -e and
# leave the partial hex and raw device output readable as evidence.
# Header address/count and data offset are \+ (the module always prints
# at least one digit): an empty field would reach $((0x)) arithmetic or
# a `[ "" -ne N ]` test that errors false. Data stays * so an empty
# payload line still extracts and the climb's length clause refuses it.
if ! sed -n -e 's/^.*pa1q: peek \([0-9a-f]\+\)+\([0-9]\+\)$/H \1 \2/p' \
            -e 's/^.*pa1q: \([0-9a-f]\+\): \([0-9a-f]*\)$/D \1 \2/p' \
        <"$raw" >"$stream"; then
    echo "fetch: could not extract the peek lines from the device output" >&2
    show_device_tail
    exit 1
fi
# Offsets restart at 0 in every chunk and climb by each line's byte count;
# a swapped, duplicated or dropped line breaks that climb (or the chunk's
# promised count) here, where the old aggregate digit count passed all
# three. Payload goes to $hexdata only for lines in sequence.
if ! awk '
    function hexval(s,    v, i, d) {
        v = 0
        for (i = 1; i <= length(s); i++) {
            d = index("0123456789abcdef", substr(s, i, 1))
            v = v * 16 + (d - 1)
        }
        return v
    }
    $1 == "H" {
        if (inchunk && acc != chunkn) bad = 1
        inchunk = 1; acc = 0; chunkn = $3; expect = 0
        next
    }
    $1 == "D" {
        if (!inchunk || hexval($2) != expect || length($3) == 0) bad = 1
        else { print $3; acc += length($3) / 2; expect = acc }
        next
    }
    END {
        if (!inchunk || acc != chunkn) bad = 1
        exit bad ? 1 : 0
    }
' "$stream" >"$hexdata"; then
    echo "fetch: peek lines are out of order or incomplete within a chunk" >&2
    show_device_tail
    exit 1
fi
# Chunk headers must answer in plan order, at the plan addresses: a chunk
# whose dmesg -C failed reprints the previous chunk's header and lines,
# which the offset climb above accepts (it restarts cleanly) and only the
# address sequence exposes. Compared in shell arithmetic, so addresses
# past 2^53 keep their exact 64-bit values (awk doubles would round).
if ! awk '$1 == "H" { print $2, $3 }' "$stream" >"$heads"; then
    echo "fetch: could not read the peek chunk headers" >&2
    show_device_tail
    exit 1
fi
exp_off=0
exp_addr=$base
heads_bad=0
while read -r h_addr h_count; do
    _ha=$(printf '%s' "$h_addr" | sed 's/^0*//')
    [ -n "$_ha" ] || _ha=0
    if [ "${#_ha}" -gt 16 ]; then
        heads_bad=1
    fi
    exp_count=$chunk
    if [ $((total - exp_off)) -lt "$chunk" ]; then
        exp_count=$((total - exp_off))
    fi
    if [ $((0x$h_addr)) -ne "$exp_addr" ] || [ "$h_count" -ne "$exp_count" ]; then
        heads_bad=1
    fi
    exp_off=$((exp_off + exp_count))
    exp_addr=$((exp_addr + exp_count))
done <"$heads"
if [ "$heads_bad" -ne 0 ] || [ "$exp_off" -ne "$total" ]; then
    echo "fetch: the device answered with the wrong chunk addresses" >&2
    show_device_tail
    exit 1
fi

# No aggregate hex-digit count here: the climb above forces each chunk's
# accumulated bytes to its promised count and the header walk forces the
# chunks to cover exactly total, so the digit total is already 2*total.
xxd -r -p "$hexdata" >"$out" || {
    echo "fetch: xxd failed to decode the read; output removed" >&2
    rm -f -- "$out"
    exit 1
}
fetch_done=1
printf 'fetch: %s bytes from %s -> %s\n' "$total" "$address" "$out"
