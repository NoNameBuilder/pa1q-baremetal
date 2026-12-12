#!/bin/sh
# One phone session: push, jump, wait for the reset, read back what the jump left.
#
#   ./run.sh             jump with the screen band; read back the painted frame
#   ./run.sh --screen    jump with the screen band and no readback: the panic
#                        is on the panel (WDT=1 keeps it past the watchdog)
#   ./run.sh --headless  jump with no framebuffer: only the embedded panic log
#   ./run.sh --plan      print the commands without touching the phone
#
# The readback is the whole point. XNU prints its panic to the framebuffer in
# drivers/BootProgress and, headless, writes the text to the embedded log at
# --panic-log; neither survives a second jump, so a run fetches its channel
# before the next one. The two channels are exclusive: with a framebuffer
# BootProgress paints the panic screen and halts (or the hypervisor watchdog
# resets), so XNU never reaches the code that fills the log. --headless turns
# the framebuffer off, the handler returns, and XNU writes the whole panic --
# message, backtrace, assert site -- into the log. That is the run to make when
# the screen is only "panic entry reached" and the message is what is needed.
# Addresses and geometry come from the probe work and are overridable:
#
#   PANIC, PANIC_SIZE   the embedded-log mailbox. Default: the phone's
#                       ramoops region, named by the module's own
#                       "pa1q: ramoops <pa>+<bytes>" line on a bare load
#                       (firmware allocates it, so no host file knows it);
#                       the size comes from pram.reg in the ADT. PANIC
#                       overrides with a deliberate other range.
#   FB_PID, FB_VA       the scanout mapping pa1qscan --hold prints: the live
#                       panel. Use this for text on the screen; FB is only the
#                       bootloader splash and is not what the DPU scans.
#   FB (0xa1500000)     the spare window, not the bootloader splash
#                       (0xfc800000) and not scanned. It defaults to refusing
#                       a painted readback run: that slice sits inside the
#                       ADSP firmware image, and a blind peek there can
#                       abort the phone. Set FB= deliberately to override.
#   FB_ROW 4352 is --fb-row: the frame's pitch in bytes, 1088 * 4, not a row
#   W 1088, H 1470, DEPTH 32               the panic screen's frame, 35 rows
#                       With FB_PID/FB_VA these must be the pitch, width and
#                       height pa1qscan prints for the held buffer, not 1088.
#   CMDLINE                                boot-args handed to XNU; default is
#                       the board package's [payload] kernel_args (serial=0,
#                       cpus=8, sheng-smp, offline-legacy-*), because a run
#                       with only -v is not the kernel the board was built for.
#                       A missing board package refuses; pass CMDLINE=-v
#                       deliberately for exactly that experiment
#   PA1Q_DEVICE         the board package (default ~/pa1q-kernel-build/device)
#   KLN                                    unexported symbol addresses to pass
#                       verbatim, e.g. "--kln-idmap 0x.. \
#                       --kln-clean 0x.. --kln-font 0x.. --kln-random 0x..".
#                       The dry run prints these; replaying them skips the
#                       kprobe, which patches kernel text.
#   KICK=1                                  flush the DPU after each painted
#                       frame. --screen sets it; set it yourself when FB names
#                       the live scanout and the paint has to be visible.
#   LINUX=1                                 Linux payload mode (Milestone 1):
#                       LINUX_BLOB names a PA1QLIN1 packed blob or a raw
#                       arm64 Image, LINUX_DTB the device tree for a raw
#                       Image. Both are freshness-checked, then the run
#                       refuses: the handoff module has no linux entry yet.
#   WAIT 150                                seconds to wait for the reboot after
#                       the jump, and again for the root shell after it
#   WDT (0)                                 0 leaves the Gunyah watchdog armed;
#                       1 passes --wdt 1 to disable it before the jump
#   ADB, SU, CC, LOADER, KERNEL, ADT, MODULE, OUT
#                       host-tool and staged-input overrides; defaults are
#                       adb, su, cc, pa1qgo-static, out/kernel/pa1q-kernel.macho,
#                       adt/out/pa1q.adt, pa1q_handoff.ko and out/phone
#
# H=1470 reaches the MESSAGE line (row 11/12) and the register block (rows
# 21-24); the panic log does not overlap the frame below the pram region.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)

adb=${ADB:-adb}
su=${SU:-su}
device=/data/local/tmp

loader=${LOADER:-$here/pa1qgo-static}
kernel=${KERNEL:-$root/out/kernel/pa1q-kernel.macho}
adt=${ADT:-$root/adt/out/pa1q.adt}
module=${MODULE:-$here/pa1q_handoff.ko}
out=${OUT:-$here/out/phone}

# A non-plan run replaces the readback evidence at the end, and either
# baseline is scratch consumed by the check it feeds. Drop the previous
# run's files and install the baseline cleanup now, before any check
# below can refuse (stale build, missing board package, bad geometry,
# unknown argument): a refusal must not leave the old evidence — or a
# leftover baseline — readable as this run's. --plan touches neither.
cleanup() {
    # A plan touches neither baseline (see the comment above): the EXIT
    # trap must not delete what the plan run never consumed.
    [ "${is_plan:-}" = 1 ] || rm -f "$out/panic.before" "$out/screen.before"
}
trap cleanup EXIT
is_plan=0
for _arg in "$@"; do
    [ "$_arg" = --plan ] && is_plan=1
done
# A plan prints commands only: it must not even create the OUT directory.
# The execution path creates it below (and again after the plan block).
if [ "$is_plan" != 1 ]; then
    mkdir -p "$out"
    rm -f "$out/panic.bin" "$out/panic.txt" "$out/panic.err" \
          "$out/screen.bin" "$out/screen.png" \
          "$out/panic.before" "$out/screen.before"
fi

fb=${FB:-0xa1500000}
fb_row=${FB_ROW:-4352}
width=${W:-1088}
height=${H:-1470}
depth=${DEPTH:-32}

# The default ADT is generated, not shipped: a missing file stops the run
# and a stale one pushes a tree built from older generator sources. Rebuild
# it the way adt/test.sh does when it is absent or older than a source, before
# anything reads pram.reg from it (adt-check below is rebuilt unconditionally
# for the same reason). A caller-named ADT (ADT=) is theirs to keep fresh;
# this never touches it.
if [ -z "${ADT:-}" ]; then
    adt_stale=0
    [ -f "$adt" ] || adt_stale=1
    if [ "$adt_stale" = 0 ]; then
        for src in "$here/run.sh" "$root"/adt/adt.c "$root"/adt/pa1q_adt.c "$root"/adt/gen.c \
                   "$root"/adt/*.h "$root"/window/pa1q_window.c \
                   "$root"/window/pa1q_window.h; do
            [ "$src" -nt "$adt" ] && adt_stale=1
        done
    fi
    if [ "$adt_stale" = 1 ]; then
        mkdir -p "$root/adt/out"
        cc=${CC:-cc}
        "$cc" -std=c11 -O2 -I"$root/adt" -I"$root/window" \
            -o "$root/adt/out/adtgen" \
            "$root/adt/adt.c" "$root/adt/pa1q_adt.c" "$root/adt/gen.c" ||
            { echo "run: cannot build adtgen" >&2; exit 1; }
        "$root/adt/out/adtgen" --output "$adt" --memory 0x10000000 --cpus 8 \
            --panic-log 0xa1b80000 --panic-log-size 0x80000 \
            --seed 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f ||
            { echo "run: cannot generate $adt" >&2; exit 1; }
        echo "run: generated $adt"
    fi
fi

# The default module and loader are build products, and build.sh needs the
# phone kernel tree, so this script cannot rebuild them -- but it can refuse
# to push ones older than their sources, which would jump with yesterday's
# handoff while saying so nowhere. A caller-named MODULE=/LOADER= is theirs
# to keep fresh; this never touches it.
check_fresh() {
    # check_fresh ARTIFACT BUILD-HINT KIND SOURCE...
    artifact=$1
    hint=$2
    kind=$3
    shift 3
    if [ ! -f "$artifact" ]; then
        echo "run: missing $artifact; build it first: $hint" >&2
        exit 1
    fi
    # Order matters: a stale artifact is named before its own emptiness
    # (a dummy planted by a caller can be both), an empty or non-ELF
    # artifact is named rc2 next, and only then does a missing source
    # refuse -- a deleted source must not pass silently, but must not
    # mask either more specific refusal above.
    for src in "$@"; do
        if [ -e "$src" ] && [ "$src" -nt "$artifact" ]; then
            echo "run: $artifact is older than $src; rebuild it first: $hint" >&2
            exit 1
        fi
    done
    if [ ! -s "$artifact" ]; then
        echo "run: $artifact is empty; rebuild it first: $hint" >&2
        exit 2
    fi
    if [ "$kind" = elf ]; then
        # A valid ELF64 binary is at least a 64-byte Elf64_Ehdr: the magic
        # alone would pass a 4-byte stub of a truncated build.
        if [ "$(wc -c < "$artifact")" -lt 64 ] ||
           [ "$(od -An -tx1 -N4 "$artifact" | tr -d ' \n')" != 7f454c46 ]; then
            echo "run: $artifact is not an ELF binary; rebuild it first: $hint" >&2
            exit 2
        fi
    fi
    for src in "$@"; do
        if [ ! -e "$src" ]; then
            echo "run: missing source $src needed to vouch for $artifact; rebuild it first: $hint" >&2
            exit 1
        fi
    done
}
if [ -z "${MODULE:-}" ]; then
    check_fresh "$module" \
        "KERNEL_DIR=/path/android15-6.6 SYMVERS=/path/Module.symvers $here/build.sh" elf \
        "$here"/handoff.c "$here"/pa1q_el1.c "$here"/dpu_kick.c "$here"/dpu_kick.h "$here"/enter.S \
        "$here"/params.h "$here"/compat.h "$here"/stub_img.h \
        "$here"/window_kernel.c "$here"/video_kernel.c "$here"/screen_kernel.c \
        "$here"/Makefile "$here"/build.sh \
        "$root"/window/pa1q_window.c "$root"/window/pa1q_window.h \
        "$root"/window/pa1q_video.c "$root"/window/pa1q_video.h \
        "$root"/window/pa1q_screen.c "$root"/window/pa1q_screen.h \
        "$root"/stub/entry.S "$root"/stub/handoff.inc "$root"/stub/blob.ld
fi
if [ -z "${LOADER:-}" ]; then
    check_fresh "$loader" \
        "KERNEL_DIR=/path/android15-6.6 SYMVERS=/path/Module.symvers $here/build.sh" elf \
        "$here"/go.c "$here"/params.h "$here"/go_img.h "$here"/build.sh "$module"
fi
# The default kernel is the same kind of build product (kernel/build.sh ->
# out/kernel/pa1q-kernel.macho, then prepare.py fixes it in place), so it
# gets the same stale refusal the module and loader get. A caller-named
# KERNEL= is theirs to keep fresh.
if [ -z "${KERNEL:-}" ]; then
    check_fresh "$kernel" \
        "$root/kernel/build.sh" plain \
        "$root/kernel/build.sh" "$root/kernel/prepare.py"
fi

# The panic mailbox is the phone's ramoops region: AP-owned reserved RAM
# firmware allocates from alloc-ranges at boot, so its address exists only
# at runtime. The module resolves it on every load and prints it; a
# headless run reads that line (discovery below, after the push) and
# peeks there. The ADT's pram.reg pair is a host placeholder -- the module
# rewrites it to the same region before the jump -- so only its size is
# taken from the file here. PANIC and PANIC_SIZE together override both,
# for a deliberate look at some other range; PANIC_SIZE alone (discovery)
# may not shrink the fetched size below the tree's pram size.
panic_discover=0
[ -n "${PANIC:-}" ] || panic_discover=1
panic=${PANIC:-}
# The tree's pram size is what XNU maps (embedded-panic-log-size equals it in
# the generator), so a discovered fetch must read exactly that many bytes.
# PANIC_SIZE alone (discovery on) may not shrink it -- a smaller fetch
# truncates a valid long panic and panic-log.sh then rejects the fit -- nor
# grow it. The full override is PANIC+PANIC_SIZE together, for a deliberate
# look at some other range. The comparison happens below, once PANIC_SIZE
# has passed address().
tree_size=
if [ "$panic_discover" = 1 ] || [ -z "${PANIC_SIZE:-}" ]; then
    adt_check=$root/adt/out/adt-check
    # Rebuilt unconditionally: a checker left by an older build would read
    # pram.reg with pre-edit sources and name a different size than the
    # ADT this run hands the phone (test-run.sh plants a stale one).
    mkdir -p "$root/adt/out"
    cc=${CC:-cc}
    "$cc" -std=c11 -O2 -I"$root/adt" -I"$root/window" -o "$adt_check" \
        "$root/adt/adt.c" "$root/adt/pa1q_adt.c" "$root/adt/check.c" \
        "$root/window/pa1q_window.c" ||
        { echo "run: cannot build $adt_check" >&2; exit 1; }
    reg=$("$adt_check" --reg "$adt" /device-tree/pram) ||
        { echo "run: cannot read pram.reg from $adt; set PANIC and PANIC_SIZE" >&2
          exit 1; }
    tree_size=${reg#* }
fi
if [ -n "${PANIC_SIZE:-}" ]; then
    panic_size=$PANIC_SIZE
else
    panic_size=$tree_size
fi
# A framebuffer makes boot_progress_panic() paint and halt, so the embedded
# log is never written and a ramoops area would only collect bytes no reader
# in this tree decodes. Leave both out: the panel is the record, and the
# hypervisor watchdog resets the phone for the readback.
#
# The boot args are not ours to invent. The board package's kernel_args are the
# configuration the kernel and its drivers were built for (serial=0 so XNU does
# not hunt for a console that is not there, cpus=8/sheng-smp for the secondaries,
# and the offline-legacy-* set that lets NativeMobileDisplay register and
# flip). Taking them from the package keeps the late load on the same kernel
# the board port measured; CMDLINE still overrides for a deliberate experiment.
if [ -n "${CMDLINE:-}" ]; then
    cmdline=$CMDLINE
else
    # Unset HOME must refuse by name here (set -u would otherwise kill
    # the expansion with a bare "HOME: unbound variable").
    if [ -z "${PA1Q_DEVICE:-}" ] && [ -z "${HOME:-}" ]; then
        echo "run: HOME is not set and PA1Q_DEVICE is not set; set PA1Q_DEVICE, or pass CMDLINE deliberately" >&2
        exit 1
    fi
    board_toml=${PA1Q_DEVICE:-$HOME/pa1q-kernel-build/device}/board.toml
    args_tool=$root/board/kernel-args.sh
    if [ -f "$board_toml" ] && [ -x "$args_tool" ]; then
        cmdline=$("$args_tool" "$board_toml") ||
            { echo "run: cannot read kernel_args from $board_toml" >&2; exit 1; }
        [ -n "$cmdline" ] ||
            { echo "run: $board_toml has no kernel_args" >&2; exit 1; }
    else
        # No board package, no invented boot args: a bare -v jump is not
        # the kernel the board was built for (serial hunt, no SMP, no
        # mobile-display set), and it used to leave here behind a warning
        # nobody reads at jump time. CMDLINE=-v remains the deliberate
        # way to ask for exactly that.
        echo "run: no board package at $board_toml (or $args_tool not executable); set PA1Q_DEVICE, or pass CMDLINE deliberately" >&2
        exit 1
    fi
fi
wait=${WAIT:-150}

# Every value below is interpolated into a root `su -c` command; a typo must
# not become a second shell command on the phone.
number() {
    case "$2" in
    ''|*[!0-9]*) echo "run: $1 must be a decimal number: $2" >&2; exit 2 ;;
    esac
}
# Shell arithmetic reads a leading zero as octal (04352 is 2282, 08 an error),
# so strip them from every decimal value before it is multiplied or passed on.
decimal() {
    v=$1
    while [ "${#v}" -gt 1 ]; do
        case $v in 0*) v=${v#0} ;; *) break ;; esac
    done
    printf '%s' "$v"
}
address() {
    case "$2" in
    0x*|0X*) hex=${2#0[xX]} ;;
    *) hex=$2 ;;
    esac
    case "$hex" in
    ''|*[!0-9a-fA-F]*) echo "run: $1 must be a hex address: $2" >&2; exit 2 ;;
    esac
    # Significant digits decide: leading zeros are spelling, not size.
    # More than 16 cannot fit in 64 bits — fetch.sh bounds the same way
    # and the loader's strtoul would wrap silently, aliasing a long FB
    # onto the default slice. Zero names no byte: fetch.sh refuses
    # ADDRESS 0, so refuse it here instead of failing after the push.
    while [ "${#hex}" -gt 1 ]; do
        case $hex in 0*) hex=${hex#0} ;; *) break ;; esac
    done
    [ "${#hex}" -le 16 ] ||
        { echo "run: $1 is too large for a 64-bit address: $2" >&2; exit 2; }
    [ "$hex" != 0 ] ||
        { echo "run: $1 must not be zero: $2" >&2; exit 2; }
}
address fb "$fb"
# The loader reads --fb with strtoul base 0, where bare a1500000 stops at
# the a and 0100 is octal 64; fetch.sh reads the same spelling as hex.
# Normalize a bare address to 0x hex here so both consumers name one
# address. PANIC is fetch-only and keeps the bare-hex spelling.
case "$fb" in
0x*|0X*) ;;
*) fb="0x$fb" ;;
esac
number FB_ROW "$fb_row"
number W "$width"
number H "$height"
number DEPTH "$depth"
number WAIT "$wait"
# A discovered PANIC is validated when it is read off the device below.
[ "$panic_discover" = 1 ] || address PANIC "$panic"
address PANIC_SIZE "$panic_size"
# fetch.sh takes BYTES as decimal or 0x hex, so a bare PANIC_SIZE must be
# decimal digits: address() alone lets bare hex letters through to the
# $((panic_size)) comparisons below, where they are a dash syntax error.
# Leading zeros are stripped like every other decimal here, or shell
# arithmetic reads 080000 as (invalid) octal instead of decimal 80000.
case "$panic_size" in
0x*|0X*)
    # Strip leading zeros before the length bound below, like fetch.sh:
    # 0x000...0080000 is the same size, not a different one.
    hex_digits=${panic_size#0[xX]}
    while [ "${#hex_digits}" -gt 1 ]; do
        case $hex_digits in 0*) hex_digits=${hex_digits#0} ;; *) break ;; esac
    done
    panic_size="0x$hex_digits"
    ;;
*[!0-9]*)
    echo "run: PANIC_SIZE must be decimal or 0x hex: $panic_size" >&2
    exit 2
    ;;
*) panic_size=$(decimal "$panic_size") ;;
esac
# fetch.sh bounds BYTES at 2^62-1 (its doubling loop wraps past it) and
# refuses a base whose range wraps 64 bits; mirror both here so a plan
# cannot name a fetch.sh refusal. Only the deliberate override is gated:
# discovery resets the size to the tree's below regardless.
if [ "$panic_discover" = 0 ]; then
    if [ "$((panic_size))" -lt 0 ] ||
       [ "$((panic_size))" -gt 4611686018427387903 ]; then
        echo "run: PANIC_SIZE is too large: $panic_size" >&2
        exit 2
    fi
    panic_hex=$panic
    case $panic_hex in
    0x*) panic_hex=${panic_hex#0x} ;;
    0X*) panic_hex=${panic_hex#0X} ;;
    esac
    while [ "${#panic_hex}" -gt 1 ]; do
        case $panic_hex in 0*) panic_hex=${panic_hex#0} ;; *) break ;; esac
    done
    panic_base=$((0x$panic_hex))
    if [ "$panic_base" -lt 0 ] &&
       [ "$panic_base" -gt $((0 - panic_size)) ]; then
        echo "run: PANIC+PANIC_SIZE wraps past the 64-bit address space: $panic+$panic_size" >&2
        exit 2
    fi
fi
# 18 digits is fetch.sh's bound and stays inside int64 for the comparisons.
[ "${#panic_size}" -le 18 ] ||
    { echo "run: PANIC_SIZE is too large: $panic_size" >&2; exit 2; }
# Discovery fetches the tree's pram size, the bytes XNU mapped. A PANIC_SIZE
# below it would fetch a prefix of a valid panic and lose the rest; refuse
# it here rather than decode a truncated dump after the jump.
if [ "$panic_discover" = 1 ]; then
    if [ -n "${PANIC_SIZE:-}" ] && [ "$((panic_size))" -lt "$((tree_size))" ]; then
        echo "run: PANIC_SIZE $PANIC_SIZE is smaller than the tree pram size $tree_size; the fetch would truncate the panic XNU mapped" >&2
        exit 1
    fi
    panic_size=$tree_size
fi
number WDT "${WDT:-0}"
number KICK "${KICK:-0}"
number LINUX "${LINUX:-0}"
# Linux Milestone 1: this gate is the whole host-side mode for now. The
# payload and tree are staged inputs like KERNEL=, so a caller-named
# LINUX_BLOB is theirs to keep fresh -- but the plain freshness kind
# still refuses a missing or empty file by name here, where the refusal
# is cheap, instead of on the phone. A PA1QLIN1 magic needs no LINUX_DTB
# (the tree rides inside the blob); a raw Image does. Then refuse before
# anything is pushed: handoff.c declares no linux/dtb parameters, so the
# jump string below cannot express this mode without booting the blob
# down the XNU path.
if [ "$(decimal "${LINUX:-0}")" = 1 ]; then
    [ -n "${LINUX_BLOB:-}" ] ||
        { echo "run: LINUX=1 needs LINUX_BLOB naming the packed blob or arm64 Image" >&2; exit 2; }
    check_fresh "$LINUX_BLOB" "the linux packer (linux/)" plain
    if [ "$(od -An -tx1 -N8 "$LINUX_BLOB" | tr -d ' \n')" != 504131514c494e31 ]; then
        [ -n "${LINUX_DTB:-}" ] ||
            { echo "run: LINUX=1 with a raw Image needs LINUX_DTB naming the device tree" >&2; exit 2; }
        check_fresh "$LINUX_DTB" "the linux packer (linux/)" plain
    fi
    echo "run: linux mode is blocked on the handoff module (no linux/dtb parameters yet); refusing before any push" >&2
    exit 1
fi
[ -n "${FB_PID:-}" ] && number FB_PID "$FB_PID"
[ -n "${FB_VA:-}" ] && address FB_VA "$FB_VA"
[ -n "${FB_VA:-}" ] || FB_VA=
case "${FB_VA:-}" in
0x*|0X*|'') ;;
*) FB_VA="0x$FB_VA" ;;
esac
fb_row=$(decimal "$fb_row")
width=$(decimal "$width")
height=$(decimal "$height")
depth=$(decimal "$depth")
wait=$(decimal "$wait")
# The reboot-wait loop compares against WAIT in `[`: more digits than int64
# holds makes that test error out (rc 2, false), so the loop is skipped and a
# jumped run reports "did not reboot" with no readback. Five digits is ~27 h,
# far past any reboot wait.
[ "${#wait}" -gt 5 ] &&
    { echo "run: WAIT must be at most five digits" >&2; exit 2; }
[ -n "${FB_PID:-}" ] && FB_PID=$(decimal "$FB_PID")
# The loader casts fb_pid to pid_t (handoff.c), so over INT_MAX it aliases
# onto another process; 0 names none. Length first: a longer digit string
# would overflow the numeric test below and slip the bound.
if [ -n "${FB_PID:-}" ]; then
    [ "$FB_PID" != 0 ] ||
        { echo "run: FB_PID must not be zero: $FB_PID" >&2; exit 2; }
    [ "${#FB_PID}" -le 10 ] ||
        { echo "run: FB_PID is too large: $FB_PID" >&2; exit 2; }
    [ "$FB_PID" -le 2147483647 ] ||
        { echo "run: FB_PID is too large: $FB_PID" >&2; exit 2; }
fi
case "$su" in
''|*[!A-Za-z0-9/._-]*) echo "run: SU must be a bare command: $su" >&2; exit 2 ;;
esac
# ADB is argv[0] only (always quoted), so a metacharacter cannot
# inject -- but a bare multiword spelling ("adb -s x") can never run
# and used to surface as a misleading "no device on adb". Refuse that
# by name here, like SU, instead of after the push plan has printed.
# A space inside a path ("/with space/adb") is one quoted argv[0] and
# stays allowed: the head before the first space carries a slash.
case "$adb" in
*\"*|*\'*|*\$*|*\`*|*\\*|*\|*|*\&*|*\<*|*\>*|*\(*|*\)*|*";"*|*"	"*|*"
"*) echo "run: ADB must be a bare command: $adb" >&2; exit 2 ;;
esac
case "$adb" in
*" "*)
    adb_head=${adb%% *}
    case "$adb_head" in
    */*) ;;
    *) echo "run: ADB must be a bare command: $adb" >&2; exit 2 ;;
    esac
    ;;
esac
case "$module" in
''|*[!A-Za-z0-9/._-]*) echo "run: MODULE must be a plain path: $module" >&2; exit 2 ;;
esac
# The device shell parses this string again inside `su -c`, so a metacharacter
# here runs on the phone as root. Spaces are the only separator allowed.
case "$cmdline" in
*\"*|*\'*|*\$*|*\`*|*\\*|*\;*|*\|*|*\&*|*\<*|*\>*|*\(*|*\)*)
    echo "run: CMDLINE must not contain shell metacharacters" >&2
    exit 2 ;;
esac
case "$cmdline" in
*"	"*|*"
"*) echo "run: CMDLINE must not contain tabs or newlines" >&2; exit 2 ;;
esac
# \v, \f and \r are whitespace to the shell and to the kernel's parameter
# parser but not to XNU, whose isargsep() separates on space/tab only: they
# would ride through quoting into one boot-args token no consumer matches.
# The range adds the other control bytes and DEL. The whitespace bytes are
# also listed explicitly: under a UTF-8 locale grep's collating range skips
# them (verified: a bare [\001-\037] pattern misses \v\f\r there), while
# tab/newline already refused above.
if printf '%s' "$cmdline" | grep -aq "$(printf '[\t\v\f\r\001-\037\177]')"; then
    echo "run: CMDLINE must not contain tabs or newlines" >&2; exit 2
fi
# The loader's parameter string holds at most 1023 bytes (params.h,
# PA1Q_CMDLINE_BYTES): a longer CMDLINE plans fine here and refuses only
# on the phone, after the push. The board path is already capped by
# kernel-args.sh; a caller CMDLINE is not. Count bytes, not characters:
# ${#cmdline} is a character count under a UTF-8 locale, so 512
# multibyte characters (1024 bytes) passed the old gate.
cmdline_bytes=$(printf '%s' "$cmdline" | wc -c | tr -d ' ')
[ "$cmdline_bytes" -le 1023 ] ||
    { echo "run: CMDLINE is longer than 1023 bytes: $cmdline_bytes" >&2; exit 2; }
# XNU-hostile token shapes (the same alphabet kernel-args.sh refuses at
# the source): an empty value "key=", a second '=' in a value, a
# leading-zero/octal-or-uppercase-base number ("=0<digit>", "=-0<digit>",
# "=0X.."/"=0B..", "=-0X.."), a '+'-signed value (XNU's getval reads it
# as a string, not a number), a duplicate key, and a space-adjacent '='
# ("serial =0" / "serial= 0"), which XNU ignores. Lowercase 0x/0b and a
# bare 0 / -0 are the forms XNU parses as intended, so they pass.
# Split on spaces by hand so a token's glob characters are never
# expanded against the caller's directory.
cmd_rest=$cmdline
seen_keys=
while [ -n "$cmd_rest" ]; do
    case $cmd_rest in
    *' '*)
        cmd_tok=${cmd_rest%% *}
        cmd_rest=${cmd_rest#* }
        ;;
    *)
        cmd_tok=$cmd_rest
        cmd_rest=
        ;;
    esac
    [ -n "$cmd_tok" ] || continue
    case $cmd_tok in
    =*|*=|*=*=?*|*=0[0-9]*|*=-0[0-9]*|*=0[XB]*|*=-0[XB]*|*=+*)
        echo "run: CMDLINE has a malformed boot-arg token: $cmd_tok" >&2
        exit 2 ;;
    *=*)
        cmd_key=${cmd_tok%%=*}
        if printf '%s\n' "$seen_keys" | grep -Fxq -- "$cmd_key"; then
            echo "run: CMDLINE has a malformed boot-arg token: $cmd_tok" >&2
            exit 2
        fi
        seen_keys="$seen_keys
$cmd_key"
        ;;
    *)
        # A bare token is its own key in XNU (last-wins: "cpus=8 cpus"
        # reads cpus as 1), so register/check it exactly like a keyed
        # token's name: bare+keyed and bare+bare duplicates refuse.
        cmd_key=$cmd_tok
        if printf '%s\n' "$seen_keys" | grep -Fxq -- "$cmd_key"; then
            echo "run: CMDLINE has a malformed boot-arg token: $cmd_tok" >&2
            exit 2
        fi
        seen_keys="$seen_keys
$cmd_key"
        ;;
    esac
done
# A blank CMDLINE reaches the jump as an empty quoted token: no boot
# args at all, which neither the board package nor a deliberate -v asks
# for by spelling it with spaces.
if [ -z "$(printf '%s' "$cmdline" | tr -d ' ')" ]; then
    echo "run: CMDLINE must not be blank" >&2; exit 2
fi
if [ -n "${KLN:-}" ]; then
    # grep checks one line at a time: a KLN whose first line matches but
    # which carries a second line would pass and put a newline -- a command
    # separator in the su -c string -- into the jump command. Refuse the
    # separator itself, as CMDLINE is refused above.
    case "$KLN" in
    *"	"*|*"
"*) echo "run: KLN must not contain tabs or newlines" >&2; exit 2 ;;
    esac
    # The decimal alternative refuses a leading zero: go.c's number() feeds
    # a bare address to strtoul base 0, where 0100 is octal 64, not 100.
    printf '%s' "$KLN" | grep -Eq \
        '^(--kln-(idmap|clean|font|random) (0x[0-9a-fA-F]+|0|[1-9][0-9]*))( +--kln-(idmap|clean|font|random) (0x[0-9a-fA-F]+|0|[1-9][0-9]*))*$' ||
        { echo "run: KLN must be '--kln-NAME ADDRESS' pairs" >&2; exit 2; }
    # Bound each address here: go.c's strtoul refuses overflow only on the
    # phone, after the push. Hex: at most 16 significant digits fit 64 bits.
    # Decimal: at most 20 digits and at most 2^64-1; for equal-length digit
    # strings lexicographic order is numeric order, so a string \> test
    # compares 20-digit values that overflow shell arithmetic (no [[ ]] in
    # sh, and -gt would error past int64).
    kln_rest=$KLN
    kln_flag=
    seen_kln=
    while [ -n "$kln_rest" ]; do
        case $kln_rest in
        *' '*)
            kln_tok=${kln_rest%% *}
            kln_rest=${kln_rest#* }
            ;;
        *)
            kln_tok=$kln_rest
            kln_rest=
            ;;
        esac
        [ -n "$kln_tok" ] || continue
        if [ -z "$kln_flag" ]; then
            case " $seen_kln " in
            *" $kln_tok "*)
                echo "run: KLN has a duplicate flag: $kln_tok" >&2; exit 2 ;;
            esac
            seen_kln="$seen_kln $kln_tok"
            kln_flag=$kln_tok
            continue
        fi
        case $kln_tok in
        0x*)
            kln_hex=${kln_tok#0x}
            while [ "${#kln_hex}" -gt 1 ]; do
                case $kln_hex in 0*) kln_hex=${kln_hex#0} ;; *) break ;; esac
            done
            [ "${#kln_hex}" -le 16 ] ||
                { echo "run: KLN address is too large: $kln_tok" >&2; exit 2; }
            ;;
        *)
            if [ "${#kln_tok}" -gt 20 ] ||
               { [ "${#kln_tok}" -eq 20 ] &&
                 [ "$kln_tok" \> "18446744073709551615" ]; }; then
                echo "run: KLN address is too large: $kln_tok" >&2; exit 2
            fi
            ;;
        esac
        kln_flag=
    done
fi

plan=0
headless=0
watch=0
for arg in "$@"; do
    case "$arg" in
    --plan) plan=1 ;;
    --headless) headless=1 ;;
    --screen) watch=1 ;;
    *) echo "run: unknown argument: $arg" >&2; exit 2 ;;
    esac
done

[ "$headless" = 1 ] && [ "$watch" = 1 ] &&
    { echo "run: --headless and --screen are exclusive" >&2; exit 2; }

# Headless, the embedded log is the only record, and XNU fills it in
# SavePanicInfo AFTER boot_progress_panic returns. Pagani's
# pagani-panic-reset / pagani-reset-after make that call wait, then
# reset_now("panic") instead of returning, so the log is never written;
# pagani-ramoops* instead writes Pagani's own zones at its own PA
# (0x880000000 default, another board's RAM), not this mailbox. Refuse
# all of them here, where the refusal is readable.
if [ "$headless" = 1 ]; then
    case " $cmdline " in
    *" pagani-panic-reset="*|*" pagani-reset-after="*|*" pagani-ramoops="*|*" pagani-ramoops"-*)
        echo "run: CMDLINE names a Pagani panic-reset/ramoops arg (pagani-panic-reset, pagani-reset-after, pagani-ramoops*); headless it resets or misdirects before SavePanicInfo fills the embedded log this run reads back -- drop it or use a painted run" >&2; exit 2 ;;
    esac
fi

# The fetch size below is height * fb_row in shell arithmetic. A geometry with
# more digits than the module's own maxima (16384 wide/tall, 65536 pitch: all
# five digits) wraps that product modulo 2^64, so --plan printed a fetch for a
# different size than the run names. Refuse here, at the same bound the module
# enforces; two five-digit values multiply to under 10^10 and cannot wrap.
if [ "$headless" != 1 ]; then
    if [ "${#width}" -gt 5 ] || [ "${#height}" -gt 5 ] || [ "${#fb_row}" -gt 5 ]; then
        echo "run: W, H and FB_ROW must be at most five digits (the module's bound: 16384, 16384, 65536)" >&2
        exit 2
    fi
    # Zero geometry is a free slot in the module (it substitutes its own
    # defaults), but fetch size here is height*fb_row: 0 fetches after the
    # jump what the module never agreed to. Refuse before the jump.
    if [ "$width" = 0 ] || [ "$height" = 0 ] || [ "$fb_row" = 0 ]; then
        echo "run: W, H and FB_ROW must be positive: W=$width H=$height FB_ROW=$fb_row" >&2
        exit 2
    fi
    # The painted unchanged-proof compares a 32768-byte baseline head
    # against the fetched frame; a frame smaller than the baseline can
    # never compare equal, so the proof would pass vacuously. Refuse it
    # here where the geometry is still a choice, not after a jump.
    if [ "$watch" != 1 ] && [ $((height * fb_row)) -lt 32768 ]; then
        echo "run: H*FB_ROW is smaller than the 32768-byte baseline: H=$height FB_ROW=$fb_row" >&2
        exit 2
    fi
    # The digit bound above is looser than the module's own maxima: a
    # five-digit value can still exceed them, and the module then refuses
    # BAD_GEOMETRY only after the push and the baseline peek. Same for a
    # pitch shorter than W*4 or not a whole number of pixels, a frame over
    # the module's byte cap, and any depth but the 32 the renderer writes
    # (pa1qgo refuses it on the phone, after the push). Refuse here, where
    # the geometry is still a choice.
    if [ "$width" -gt 16384 ] || [ "$height" -gt 16384 ] || [ "$fb_row" -gt 65536 ]; then
        echo "run: W, H and FB_ROW exceed the module maxima (16384, 16384, 65536): W=$width H=$height FB_ROW=$fb_row" >&2
        exit 2
    fi
    if [ "$fb_row" -lt $((width * 4)) ]; then
        echo "run: FB_ROW $fb_row is smaller than W*4 $((width * 4))" >&2
        exit 2
    fi
    if [ $((fb_row % 4)) -ne 0 ]; then
        echo "run: FB_ROW $fb_row is not a whole number of pixels" >&2
        exit 2
    fi
    if [ $((height * fb_row)) -gt 268435456 ]; then
        echo "run: H*FB_ROW exceeds the module's 256 MiB frame cap: H=$height FB_ROW=$fb_row" >&2
        exit 2
    fi
    if [ "$depth" != 32 ]; then
        echo "run: DEPTH must be 32 (the renderer writes 32-bit pixels): $depth" >&2
        exit 2
    fi
    # BootProgress (XNU's early console) refuses geometry outside its own
    # limits and paints nothing there. The module refuses a go jump there
    # too (its BP gate is go-only; bar/dry runs only warn), and run.sh
    # always jumps with --go, so the behaviour matches at the module; a
    # painted readback would then report "XNU never painted" for a
    # console that was never allowed to. Refuse here instead, before the
    # push, by name.
    if [ "$width" -gt 8192 ] || [ "$height" -gt 8192 ] || [ "$fb_row" -gt 32768 ] ||
       [ $((height * fb_row)) -gt 67108864 ] || [ "$width" -lt 18 ] || [ "$height" -lt 294 ]; then
        echo "run: fb ${width}x${height} pitch $fb_row is outside the BootProgress limits; BootProgress would paint nothing and switch to the headless log this painted run never reads -- fix the geometry or use --headless" >&2; exit 2
    fi
    # The loader and module refuse a framebuffer that is not 4096 aligned
    # only on the phone, after the push (go.c --fb/--fb-va, handoff.c fb_pa
    # and fb_va). A page-aligned hex address ends in three zeros. The frame
    # ending past 2^64 wraps the same way fetch.sh bounds its peek range:
    # in signed terms a negative base greater than -frame.
    case "$fb" in
    *000) ;;
    *) echo "run: fb must be 4096 aligned: $fb" >&2; exit 2 ;;
    esac
    fb_hex=$fb
    case $fb_hex in
    0x*) fb_hex=${fb_hex#0x} ;;
    0X*) fb_hex=${fb_hex#0X} ;;
    esac
    while [ "${#fb_hex}" -gt 1 ]; do
        case $fb_hex in 0*) fb_hex=${fb_hex#0} ;; *) break ;; esac
    done
    fb_base=$((0x$fb_hex))
    if [ "$fb_base" -lt 0 ] &&
       [ "$fb_base" -gt $((0 - height * fb_row)) ]; then
        echo "run: fb+frame wraps past the 64-bit address space: $fb" >&2; exit 2
    fi
    if [ -n "${FB_VA:-}" ]; then
        case "$FB_VA" in
        *000) ;;
        *) echo "run: FB_VA must be 4096 aligned: $FB_VA" >&2; exit 2 ;;
        esac
        va_hex=$FB_VA
        case $va_hex in
        0x*) va_hex=${va_hex#0x} ;;
        0X*) va_hex=${va_hex#0X} ;;
        esac
        while [ "${#va_hex}" -gt 1 ]; do
            case $va_hex in 0*) va_hex=${va_hex#0} ;; *) break ;; esac
        done
        va_base=$((0x$va_hex))
        if [ "$va_base" -lt 0 ] &&
           [ "$va_base" -gt $((0 - height * fb_row)) ]; then
            echo "run: FB_VA+frame wraps past the 64-bit address space: $FB_VA" >&2; exit 2
        fi
    fi
fi

# WAIT=0 jumps first and then polls zero times: the readback loop below
# never runs and the run reports not-rebooted with no fetch, after the
# phone is already taken. A watch run never waits, so it is exempt.
if [ "$watch" != 1 ] && [ "$wait" = 0 ]; then
    echo "run: WAIT must be positive for a readback run: $wait" >&2
    exit 2
fi

# The default FB slice (0xa1500000) sits inside the ADSP firmware image:
# the painted readback peeks it before and after the jump, and a peek into
# a firmware-owned slice is exactly what killed the phone on the old panic
# slice. Refuse the blind default; --headless peeks ramoops instead,
# --screen with FB_PID/FB_VA never peeks, and FB= set deliberately names
# the range knowingly.
if [ "$plan" != 1 ] && [ "$headless" != 1 ] && [ "$watch" != 1 ] && [ -z "${FB_PID:-}" ] &&
   [ -z "${FB_VA:-}" ] && [ -z "${FB:-}" ]; then
    echo "run: FB defaults to 0xa1500000 inside the ADSP firmware image; a blind peek there can abort the phone. Use --headless, --screen with FB_PID/FB_VA, or set FB= deliberately" >&2
    exit 2
fi

# The default FB slice (0xa1500000) is not the buffer the panel scans;
# painting it is invisible. Say so rather than let a screen run look like a
# failed port.
# address() accepts bare hex, and $((fb)) on that reads a variable (unset,
# and fatal under set -u), so compare the stripped digits numerically: after
# leading zeros go, only an eight-digit value can equal that base, and
# eight digits cannot overflow the arithmetic.
fb_hex=$fb
case $fb_hex in
0x*) fb_hex=${fb#0x} ;;
0X*) fb_hex=${fb#0X} ;;
esac
while [ "${#fb_hex}" -gt 1 ]; do
    case $fb_hex in 0*) fb_hex=${fb_hex#0} ;; *) break ;; esac
done
if [ "$watch" = 1 ] && [ -z "${FB_PID:-}" ] && [ -z "${FB_VA:-}" ] &&
   [ "${#fb_hex}" -eq 8 ] && [ $((0x$fb_hex)) -eq $((0xa1500000)) ]; then
    echo "run: --screen without FB_PID/FB_VA paints a buffer the panel does not scan" >&2
    exit 2
fi

# The live scanout has no readback address the shell can name: the module
# resolves the held mapping to a physical run itself. Fetching the default
# splash would read a different buffer, so refuse a readback of FB_PID/FB_VA.
if [ -n "${FB_VA:-}" ] && [ "$watch" != 1 ] && [ "$headless" != 1 ]; then
    echo "run: FB_PID/FB_VA name the live scanout and have no readback; use --screen" >&2
    exit 2
fi

fb_args=""
if [ "$headless" = 1 ]; then
    fb_args=
elif [ -n "${FB_PID:-}" ] || [ -n "${FB_VA:-}" ]; then
    # The live scanout buffer from pa1qscan --hold: the module walks the
    # held mapping and turns it into one physical run. Exclusive with fb=.
    [ -n "${FB_PID:-}" ] && [ -n "${FB_VA:-}" ] ||
        { echo "run: FB_PID and FB_VA must be set together" >&2; exit 2; }
    fb_args="--fb-pid $FB_PID --fb-va $FB_VA --fb-row $fb_row --fb-width $width --fb-height $height --fb-depth $depth"
else
    fb_args="--fb $fb --fb-row $fb_row --fb-width $width --fb-height $height --fb-depth $depth"
fi

# --screen does not fetch, so the panel is what it is about. The hypervisor
# watchdog still resets the phone about 25 s after the jump; WDT=1 disables it
# before the branch (the Gunyah SMC) if the screen has to stay longer.
wdt=$(decimal "${WDT:-0}")
# The loader refuses --wdt other than 0 or 1 on the phone, after the push.
case "$wdt" in
0|1) ;;
*) echo "run: WDT must be 0 or 1: $wdt" >&2; exit 2 ;;
esac
kick=$(decimal "${KICK:-0}")
case "$kick" in
0|1) ;;
*) echo "run: KICK must be 0 or 1: $kick" >&2; exit 2 ;;
esac
# A headless readback run is rebooted by the Gunyah watchdog after
# SavePanicInfo halts the CPUs. WDT=1 disables that watchdog before the
# jump; without pagani-halt=1/2 (PEHaltRestart -> BootProgress reset)
# nothing resets the phone, so the run times out at "did not reboot"
# and never fetches the log it just wrote. Refuse unless pagani-halt
# gives the halted kernel a way back.
if [ "$headless" = 1 ] && [ "$wdt" = 1 ]; then
    case " $cmdline " in
    *" pagani-halt=1 "*|*" pagani-halt=2 "*) ;;
    *) echo "run: WDT=1 with --headless disables the watchdog that reboots the phone for readback; add pagani-halt=1 or 2 to CMDLINE or use WDT=0" >&2; exit 2 ;;
    esac
fi

# A command-mode panel keeps the frame the display driver latched until the
# DPU pipes are flushed for the new one. --screen paints the live scanout and
# stays up, so it kicks; a caller who names that scanout with FB sets KICK=1.
# A readback does not need the flush.
kick_arg=""
if [ "$watch" = 1 ] || [ "$kick" = 1 ]; then
    kick_arg=--kick
fi

jump="$device/pa1qgo --image $device/pa1q-kernel.macho --adt $device/pa1q.adt \
${fb_args:+$fb_args }${kick_arg:+$kick_arg }${KLN:+$KLN }--wdt $wdt --cmdline \"$cmdline\" --go"

# fetch.sh insmods $MODULE on the phone, so it must name the pushed
# device copy — never the caller's ambient MODULE, which here is the
# host path this script stages from.
# Bounded retry: a transient insmod denial (su still settling, ring not
# yet clear) must not lose a completed jump to a single-shot fetch.
# fetch.sh removes its stale output on every attempt, so a retry can
# never resurrect the previous run's bytes. Three attempts, 3 s apart.
fetch_panic() {
    _fetch_try=0
    while :; do
        MODULE="$device/pa1q_handoff.ko" "$here/fetch.sh" "$panic" "$panic_size" "$out/panic.bin" && return 0
        _fetch_try=$((_fetch_try + 1))
        [ "$_fetch_try" -ge 3 ] && return 1
        sleep 3
    done
}
# Belt and suspenders for a painted run that never painted (below): a
# framebuffer normally makes BootProgress halt before SavePanicInfo
# fills the mailbox, so this fetches stale bytes -- but a geometry edge
# the gates missed, or a future BootProgress change, can switch
# channels, and the mailbox is then the only record. Best-effort: the
# painted verdict stands either way, so callers test this in a
# condition and exit 1 regardless. With no PANIC preset the address is
# discovered from the module here, after the reboot -- the pre-jump
# discovery block is headless-only and stays so, because a painted run
# must still jump with no ramoops line to learn from.
fetch_panic_mailbox() {
    if [ "$panic_discover" = 1 ] && [ -z "$panic" ]; then
        found=$("$adb" shell "$su -c 'dmesg -C; insmod $device/pa1q_handoff.ko; dmesg'" 2>/dev/null |
            sed -n 's/.*pa1q: ramoops \([0-9a-fA-F][0-9a-fA-F]*\)+\([0-9a-fA-F][0-9a-fA-F]*\).*/\1 \2/p' |
            tail -n 1)
        [ -n "$found" ] ||
            { echo "run: the module named no ramoops region; cannot fetch the panic mailbox" >&2; return 1; }
        panic=0x${found%% *}
        ramoops_size=$((0x${found#* }))
        [ "$ramoops_size" -ge "$((panic_size))" ] ||
            { echo "run: ramoops slice $ramoops_size bytes is smaller than the tree pram size $panic_size; cannot fetch the panic mailbox" >&2; return 1; }
    fi
    fetch_panic
}
fetch_screen() {
    _fetch_try=0
    while :; do
        MODULE="$device/pa1q_handoff.ko" "$here/fetch.sh" "$fb" "$((height * fb_row))" "$out/screen.bin" && return 0
        _fetch_try=$((_fetch_try + 1))
        [ "$_fetch_try" -ge 3 ] && return 1
        sleep 3
    done
}
# A painted run has no log, so its proof is the frame: one chunk before the
# jump must differ afterwards. The stub writes its bar over the first 1/16, so
# a frame that still starts with it means the stub ran and XNU never painted.
fetch_screen_head() { MODULE="$device/pa1q_handoff.ko" "$here/fetch.sh" "$fb" 32768 "$out/screen.before"; }
screen_unchanged() {
    dd if="$out/screen.bin" bs=32768 count=1 2>/dev/null | cmp -s - "$out/screen.before"
}
screen_is_stub_bar() {
    [ "$(od -An -tx1 -N4 "$out/screen.bin" | tr -d ' \n')" = "563412ff" ]
}

# A plan that names files that are not there describes a run that cannot
# happen. Check the inputs first, then print it.
for file in "$loader" "$module" "$kernel" "$adt"; do
    [ -f "$file" ] || { echo "run: missing $file" >&2; exit 1; }
done

# A headless run's only record is the embedded panic log, and XNU writes it
# only when the DT panic region path is compiled in (check_for_panic_log's
# "embedded-panic-log-size" lookup; pa1q_defconfig sets
# CONFIG_XNU_DT_PANIC_REGION=y for exactly this). Without the string the
# jump would panic into a mailbox nothing fills. Refuse here, before the
# plan prints a run that cannot happen and before anything is pushed.
if [ "$headless" = 1 ]; then
    grep -a -q 'embedded-panic-log-size' "$kernel" ||
        { echo "run: $kernel has no DT panic region (embedded-panic-log-size); rebuild it with CONFIG_XNU_DT_PANIC_REGION=y" >&2; exit 1; }
fi
# Plan lines are printed to be copy-pasted into the host shell, so every
# caller-named value interpolated below is single-quoted when it holds a
# shell-special character (space, $, ', ...): raw, a LOADER named
# 'x $(touch pwned)' would execute when the plan is replayed. Safe values
# stay bare, so a normal plan reads exactly as before. Execution paths
# above need no quoting (every expansion there is already quoted) and
# are deliberately untouched.
sq() {
    case $1 in
    ''|*[!A-Za-z0-9_@%+=:,./-]*)
        _sq=$(printf '%s' "$1" | sed "s/'/'\\\\''/g")
        printf "'%s'" "$_sq" ;;
    *) printf '%s' "$1" ;;
    esac
}

if [ "$plan" = 1 ]; then    echo "$(sq "$adb") push $(sq "$loader") $device/pa1qgo"
    echo "$(sq "$adb") push $(sq "$module") $device/pa1q_handoff.ko"
    echo "$(sq "$adb") push $(sq "$kernel") $device/pa1q-kernel.macho"
    echo "$(sq "$adb") push $(sq "$adt") $device/pa1q.adt"
    if [ "$watch" = 1 ]; then
        echo "$(sq "$adb") shell $(sq "$su") -c '$jump'"
        echo "# no readback: read the panel before the watchdog resets it (WDT=1 keeps it)"
        exit 0
    fi
    if [ "$headless" = 1 ]; then
        if [ "$panic_discover" = 1 ]; then
            echo "$(sq "$adb") shell $(sq "$su") -c 'dmesg -C; insmod $device/pa1q_handoff.ko; dmesg'  # read the 'pa1q: ramoops <pa>+<bytes>' line"
            echo "MODULE=$device/pa1q_handoff.ko $(sq "$here/fetch.sh") <ramoops-pa> $panic_size $(sq "$out/panic.before")"
        else
            echo "MODULE=$device/pa1q_handoff.ko $(sq "$here/fetch.sh") $panic $panic_size $(sq "$out/panic.before")"
        fi
    else
        echo "MODULE=$device/pa1q_handoff.ko $(sq "$here/fetch.sh") $fb 32768 $(sq "$out/screen.before")"
    fi
    echo "$(sq "$adb") shell $(sq "$su") -c '$jump'"
    echo "# waits: poll the boot id for up to WAIT=${wait}s in 3s sleeps (last sleep capped at the remainder), then poll su the same way"
    if [ "$headless" = 1 ]; then
        if [ "$panic_discover" = 1 ]; then
            echo "MODULE=$device/pa1q_handoff.ko $(sq "$here/fetch.sh") <ramoops-pa> $panic_size $(sq "$out/panic.bin")"
        else
            echo "MODULE=$device/pa1q_handoff.ko $(sq "$here/fetch.sh") $panic $panic_size $(sq "$out/panic.bin")"
        fi
        echo "# cmp $out/panic.before $out/panic.bin: an unchanged region refuses as no new panic"
        echo "$(sq "$here/panic-log.sh") $(sq "$out/panic.bin")"
    else
        echo "MODULE=$device/pa1q_handoff.ko $(sq "$here/fetch.sh") $fb $((height * fb_row)) $(sq "$out/screen.bin")"
        echo "dd if=$(sq "$out/screen.bin") bs=32768 count=1 | cmp - $(sq "$out/screen.before")"
        echo "# the frame must also differ from the stub's bar (56 34 12 ff)"
        echo "# if the frame is unchanged or still the stub bar: fetch the panic mailbox to $out/panic.bin before exiting 1"
        if [ "$fb_row" -eq $((width * 4)) ]; then
            echo "magick -size ${width}x$height -depth 8 bgra:$(sq "$out/screen.bin") $(sq "$out/screen.png")"
        else
            echo "# pitched frame (FB_ROW $fb_row != width*4 $((width * 4))): packed bgra would skew it; decode row-wise from $out/screen.bin"
        fi
    fi
    exit 0
fi

mkdir -p "$out"

# get-state's rc alone passed unauthorized/offline (rc0 with the state
# named on stdout): name the state instead of dying later at the root
# shell with a Magisk diagnosis. On rc1 a second capture names adb's
# own error line (more than one device); the rc0 path keeps adb's
# stderr (daemon-start lines) discarded.
adb_state=$("$adb" get-state 2>/dev/null) || {
    adb_err=$("$adb" get-state 2>&1 >/dev/null | head -n 1)
    echo "run: no device on adb (${adb_err:-adb get-state failed})" >&2
    exit 1
}
adb_state=$(printf '%s' "$adb_state" | tr -d '\r')
[ "$adb_state" = device ] ||
    { echo "run: adb device state is '$adb_state', not 'device'; authorize the phone and pick one device (adb devices)" >&2; exit 1; }
"$adb" shell "$su -c id" >/dev/null 2>&1 ||
    { echo "run: no root shell; boot the phone and let Magisk come up" >&2; exit 1; }

# Freshness (check_fresh above) is a point-in-time check: a source
# touched, or an artifact replaced, between that check and these pushes
# is not rechecked -- the push sends whatever bytes are at the path
# then. The window covers argument parsing, the adt-check rebuild and
# the preflight round-trips; rechecking here would only move it.
push() {
    "$adb" push "$1" "$2" >/dev/null ||
        { echo "run: cannot push $1 to $2" >&2; exit 1; }
    # adb push can exit 0 over a truncated transfer (full /data, dropped
    # connection): the loader would then jump on a short image instead
    # of a named push refusal. Compare the device-side size before the
    # next file goes out.
    want=$(wc -c <"$1" | tr -d ' ')
    got=$("$adb" shell "wc -c < $2" 2>/dev/null | tr -d ' \r')
    [ "$got" = "$want" ] ||
        { echo "run: cannot verify push of $1 to $2 (device size ${got:-unreadable}, want $want); refusing a truncated transfer" >&2; exit 1; }
}

# A boot id is a kernel UUID (36 chars, hex and dashes). Anything else
# -- empty, a banner line, multi-line junk -- is no proof of anything:
# accepting it would let garbage stand as boot_before and a later
# different garbage line pass as the reboot.
valid_boot_id() {
    [ "${#1}" -eq 36 ] || return 1
    case $1 in
    *[!0-9a-f-]*) return 1 ;;
    ????????-????-????-????-????????????) ;;
    *) return 1 ;;
    esac
}

boot_id_now() {
    "$adb" shell "cat /proc/sys/kernel/random/boot_id" 2>/dev/null | tr -d '\r'
}
push "$loader" "$device/pa1qgo"
push "$module" "$device/pa1q_handoff.ko"
push "$kernel" "$device/pa1q-kernel.macho"
push "$adt" "$device/pa1q.adt"
"$adb" shell "chmod 755 $device/pa1qgo" ||
    { echo "run: cannot make $device/pa1qgo executable" >&2; exit 1; }

# Learn the mailbox address from the module itself: a bare load resolves
# ramoops and prints it before refusing the missing image/adt, so this
# costs one failed insmod and no peek. The fetched size is the tree's pram
# size -- the slice the module points pram at before the jump -- and a
# ramoops slice smaller than that is refused below. No ramoops line means no discovery: refuse
# here rather than fall back to peeking the placeholder ADSP slice.
if [ "$headless" = 1 ] && [ "$panic_discover" = 1 ]; then
    found=$("$adb" shell "$su -c 'dmesg -C; insmod $device/pa1q_handoff.ko; dmesg'" 2>/dev/null |
        sed -n 's/.*pa1q: ramoops \([0-9a-fA-F][0-9a-fA-F]*\)+\([0-9a-fA-F][0-9a-fA-F]*\).*/\1 \2/p' |
        tail -n 1)
    [ -n "$found" ] ||
        { echo "run: the module named no ramoops region; refusing to peek the placeholder slice" >&2; exit 1; }
    panic=0x${found%% *}
    ramoops_size=$((0x${found#* }))
    # A slice smaller than the tree pram size makes the module refuse the
    # jump, so refuse here instead of fetching a prefix of nothing.
    [ "$ramoops_size" -ge "$((panic_size))" ] ||
        { echo "run: ramoops slice $ramoops_size bytes is smaller than the tree pram size $panic_size; the module would refuse the jump" >&2; exit 1; }
fi

# The panic region is not cleared by a reboot: ramoops keeps its bytes, so
# a valid header there can be from an older jump. Record the current
# content and the boot id; a readback proves a new takeover only if both
# changed. A dump that fails here would leave no baseline, so stop instead of
# reporting a stale log as this run's.
if [ "$watch" = 0 ]; then
    boot_before=$(boot_id_now)
    valid_boot_id "$boot_before" ||
        { echo "run: cannot read the phone's boot id" >&2; exit 1; }
    # Only the headless channel uses the region, so only it needs a baseline.
    if [ "$headless" = 1 ]; then
        MODULE="$device/pa1q_handoff.ko" "$here/fetch.sh" "$panic" "$panic_size" "$out/panic.before" ||
            { echo "run: cannot read the panic region before the jump" >&2; exit 1; }
    else
        fetch_screen_head ||
            { echo "run: cannot read the frame before the jump" >&2; exit 1; }
    fi
fi

# The jump powers every other CPU off (loader sysfs writes) and branches into XNU. In the default run the
# Gunyah watchdog resets the phone about 25 s later, which is what makes the
# readback possible. If the loader returns instead, the module loaded and did
# not branch, which is a failed run, not a quiet success. adb exits 255 when
# the jump takes the device off the bus; any other nonzero is the loader (or
# su) failing while the phone is still alive -- a refusal before the branch.
# --screen used to exit 0 on those, claiming a jump that never happened.
jump_status=0
"$adb" shell "$su -c '$jump'" || jump_status=$?
if [ "$jump_status" -eq 0 ]; then
    echo "run: the loader returned; the module did not jump" >&2
    exit 1
fi
if [ "$jump_status" -ne 255 ]; then
    echo "run: the loader failed before the branch (adb exit $jump_status); no jump" >&2
    exit 1
fi

if [ "$watch" = 1 ]; then
    echo "run: jumped; the panic is on the panel (resets ~25 s unless WDT=1)."
    exit 0
fi

# adb comes back roughly 27-42 s after the jump. Wait for the boot id to change,
# not merely for a shell to answer: a jump that never happened leaves the old
# boot id, and the old shell answers on the first poll.
# Sleeps are capped at the remaining WAIT so the polls never overshoot
# by a whole step; per-poll adb latency is untimed on top of the sleeps.
waited=0
boot_after=""
while [ "$waited" -lt "$wait" ]; do
    seg=3
    if [ $((wait - waited)) -lt 3 ]; then seg=$((wait - waited)); fi
    sleep "$seg"
    waited=$((waited + seg))
    boot_now=$(boot_id_now)
    # One differing answer can be a stale adb reply or a flapping id
    # (A -> B -> A), neither of which is the phone coming back: an
    # immediate re-read must repeat it before it counts as the reboot.
    if valid_boot_id "$boot_now" && [ "$boot_now" != "$boot_before" ]; then
        if [ "$(boot_id_now)" = "$boot_now" ]; then
            boot_after=$boot_now
            break
        fi
    fi
done
# An empty boot_after (adb answered nothing all WAIT: the phone is still
# halted or gone) is no reboot proof either: "" != boot_before must not
# pass through as a false "phone back" into the root wait below.
if [ -z "$boot_after" ] || [ "$boot_after" = "$boot_before" ]; then
    echo "run: the phone did not reboot within ${wait}s (boot id ${boot_after:-unreadable}); no readback" >&2
    exit 1
fi
echo "run: phone back after ${waited}s"

# boot_id answers as soon as adbd is up, before Magisk/KernelSU has published
# su. Fetching then would fail at fetch.sh's one-shot su check and lose the
# readback even though the panic bytes are still in RAM. Wait for the root
# shell itself, for up to another WAIT, before either readback channel.
root_wait=0
while ! "$adb" shell "$su -c id" >/dev/null 2>&1; do
    if [ "$root_wait" -ge "$wait" ]; then
        echo "run: no root shell within ${wait}s of the reboot; no readback" >&2
        exit 1
    fi
    seg=3
    if [ $((wait - root_wait)) -lt 3 ]; then seg=$((wait - root_wait)); fi
    sleep "$seg"
    root_wait=$((root_wait + seg))
done

# The two channels are exclusive: a framebuffer makes BootProgress paint the
# panic and halt before SavePanicInfo runs, so only a headless jump fills the
# embedded log. Requiring a log from a painted run would fail every real panic.
if [ "$headless" = 1 ]; then
    fetch_panic || exit 1

    if cmp -s "$out/panic.before" "$out/panic.bin"; then
        echo "run: the panic region is unchanged from before the jump; no new panic" >&2
        exit 1
    fi

    # The panic log sits at the offset its header names, and the header is also
    # the only thing that says whether XNU panicked at all. A region with no
    # panic is a failed takeover, so its decode failure is fatal.
    # panic-log rc1 is "no panic in this region"; rc2 is usage/read-fail
    # (reachable via a deliberate PANIC_SIZE below the header size). Both
    # refuse rc1 here, but only rc1 may be labelled "holds no panic".
    _pl_rc=0
    "$here/panic-log.sh" "$out/panic.bin" >"$out/panic.txt" 2>"$out/panic.err" || _pl_rc=$?
    if [ "$_pl_rc" = 0 ]; then
        echo "--- panic text ($out/panic.txt)"
        head -40 "$out/panic.txt"
    else
        cat "$out/panic.err"
        if [ "$_pl_rc" = 1 ]; then
            echo "run: the region holds no panic; kept $out/panic.bin" >&2
        else
            echo "run: cannot decode the panic region (panic-log exit $_pl_rc); kept $out/panic.bin" >&2
        fi
        exit 1
    fi
else
    echo "run: framebuffer run: the embedded log is empty by design; the panel is the record"
fi

if [ "$headless" = 0 ]; then
    fetch_screen || exit 1
    # The frame is the only proof a painted run produced: the loader did not
    # return and the boot id changed, but a refused jump or an unrelated reset
    # also satisfies that. A frame still equal to its baseline, or still
    # starting with the stub's bar, means XNU never painted it.
    if screen_unchanged; then
        echo "run: the frame is unchanged from before the jump; no takeover" >&2
        if fetch_panic_mailbox; then
            echo "run: fetched panic mailbox -> $out/panic.bin" >&2
        fi
        exit 1
    fi
    if screen_is_stub_bar; then
        echo "run: the frame still holds the stub bar; XNU never painted" >&2
        if fetch_panic_mailbox; then
            echo "run: fetched panic mailbox -> $out/panic.bin" >&2
        fi
        exit 1
    fi
    if [ "$fb_row" -ne $((width * 4)) ]; then
        # bgra import is packed W*4 rows; with a padded pitch it would
        # skew every row after the first and still look like evidence.
        # Keep the pitched raw frame and say no png was written.
        echo "run: FB_ROW $fb_row is a pitched stride, not packed width*4 $((width * 4)); keeping pitched $out/screen.bin, no png written"
    elif command -v magick >/dev/null 2>&1; then
        # Decode to a temp and publish only a non-empty PNG: magick
        # under set -e used to exit with magick's own rc and a
        # truncated screen.png readable as this run's evidence.
        if magick -size "${width}x$height" -depth 8 bgra:"$out/screen.bin" "$out/.screen.tmp.png" &&
           [ -s "$out/.screen.tmp.png" ]; then
            mv "$out/.screen.tmp.png" "$out/screen.png"
            echo "run: screen -> $out/screen.png"
        else
            rm -f "$out/.screen.tmp.png" "$out/screen.png"
            echo "run: magick could not decode $out/screen.bin (${width}x${height} bgra); keeping the raw frame" >&2
            exit 1
        fi
    else
        echo "run: no magick; decode with  magick -size ${width}x$height -depth 8 bgra:$out/screen.bin $out/screen.png"
    fi
fi

echo "run: done"
