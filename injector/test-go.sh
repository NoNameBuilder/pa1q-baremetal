#!/bin/sh
# Host driver for go.c (pa1qgo): builds it with test-fakes.c (--wrap
# syscall/open/fopen/stat/sched_setaffinity/execve) so argument parsing,
# validation refusals, the handoff_params wiring and the
# finit/init_module/vendor fallback chain all run on the host without
# ever asking the host kernel to load a module. Needs a host C compiler
# (CC, defaults to cc) only: no phone, no NDK, no QEMU.
#
#   ./test-go.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
cc=${CC:-cc}
out=${OUT:-"$here/out"}
work=$out/test-go-work
fail=0
rm -rf "$work"
mkdir -p "$work/in"

bin=$work/pa1qgo-test
if ! "$cc" -O2 -Wall -Wextra -Werror -U_FORTIFY_SOURCE \
        -D_FORTIFY_SOURCE=0 -o "$bin" "$here/go.c" \
        "$here/test-fakes.c" \
        -Wl,--wrap=syscall,--wrap=open,--wrap=fopen,--wrap=stat,\
--wrap=sched_setaffinity,--wrap=execve,--wrap=fstat,--wrap=close,\
--wrap=mmap,--wrap=write,--wrap=read,--wrap=getuid,--wrap=geteuid \
    2> "$work/build.log"; then
    echo "go: FAIL: host build of go.c failed" >&2
    cat "$work/build.log" >&2
    exit 1
fi

# Inputs of known sizes: image 4000, adt 3000, trust 2000, ramdisk 1000.
head -c 4000 /dev/zero | tr '\0' 'I' > "$work/in/image.bin"
head -c 3000 /dev/zero | tr '\0' 'A' > "$work/in/adt.bin"
head -c 2000 /dev/zero | tr '\0' 'T' > "$work/in/trust.bin"
head -c 1000 /dev/zero | tr '\0' 'R' > "$work/in/ramdisk.bin"
: > "$work/in/empty.bin"
image=$work/in/image.bin
adt=$work/in/adt.bin

# Linux Milestone-1 fixtures: a raw arm64 Image (magic at 56), an XNU
# macho, FDTs (good header, bad magic, totalsize past EOF) and a
# PA1QLIN1 packed blob (linux/pack.py layout: image at 4096 len 4096,
# dtb at 2048 len 40, no initrd, total 8192) plus a range-busted copy.
linuximg=$work/in/linux-image.bin
head -c 4096 /dev/zero | tr '\0' 'L' > "$linuximg"
printf 'ARM\144' | dd of="$linuximg" bs=1 seek=56 conv=notrunc 2>/dev/null
printf '\000\000\000\000\000\000\000\000' | dd of="$linuximg" bs=1 seek=8 conv=notrunc 2>/dev/null
printf '\000\000\000\000\000\000\000\000' | dd of="$linuximg" bs=1 seek=24 conv=notrunc 2>/dev/null
machoimg=$work/in/xnu-macho.bin
printf '\317\372\355\376' > "$machoimg"
head -c 4092 /dev/zero | tr '\0' 'X' >> "$machoimg"
gooddtb=$work/in/good.dtb
head -c 40 /dev/zero > "$gooddtb"
printf '\320\015\376\355' | dd of="$gooddtb" bs=1 seek=0 conv=notrunc 2>/dev/null
printf '\000\000\000\050' | dd of="$gooddtb" bs=1 seek=4 conv=notrunc 2>/dev/null
printf '\000\000\000\021' | dd of="$gooddtb" bs=1 seek=20 conv=notrunc 2>/dev/null
baddtb=$work/in/bad.dtb
head -c 40 /dev/zero > "$baddtb"
truncdtb=$work/in/trunc.dtb
cp "$gooddtb" "$truncdtb"
printf '\000\000\020\000' | dd of="$truncdtb" bs=1 seek=4 conv=notrunc 2>/dev/null
packed=$work/in/packed.bin
head -c 8192 /dev/zero | tr '\0' 'P' > "$packed"
printf 'PA1QLIN1' | dd of="$packed" bs=1 seek=0 conv=notrunc 2>/dev/null
printf '\200\000\000\000' | dd of="$packed" bs=1 seek=8 conv=notrunc 2>/dev/null
printf '\001\000\000\000' | dd of="$packed" bs=1 seek=12 conv=notrunc 2>/dev/null
printf '\000\020\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=16 conv=notrunc 2>/dev/null
printf '\000\020\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=24 conv=notrunc 2>/dev/null
printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=32 conv=notrunc 2>/dev/null
printf '\000\010\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=48 conv=notrunc 2>/dev/null
printf '\050\000\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=56 conv=notrunc 2>/dev/null
printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=64 conv=notrunc 2>/dev/null
printf '\000\040\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=80 conv=notrunc 2>/dev/null
printf '\010\000\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=88 conv=notrunc 2>/dev/null
printf 'ARM\144' | dd of="$packed" bs=1 seek=4152 conv=notrunc 2>/dev/null
printf '\000\000\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=4104 conv=notrunc 2>/dev/null
printf '\000\000\000\000\000\000\000\000' | dd of="$packed" bs=1 seek=4120 conv=notrunc 2>/dev/null
dd if="$gooddtb" of="$packed" bs=1 seek=2048 conv=notrunc 2>/dev/null
packedbad=$work/in/packed-bad.bin
cp "$packed" "$packedbad"
printf '\377\377\377\377\000\000\000\000' | dd of="$packedbad" bs=1 seek=24 conv=notrunc 2>/dev/null

root=$work/root
log=$work/log
capture=$root/capture
rc=0

setup_root() {
    rm -rf "$root"
    mkdir -p "$root/data/local/tmp" "$root/proc/self/attr" \
        "$root/proc/sys/vm" "$root/proc/sys/kernel" \
        "$root/sys/devices/system/cpu" "$root/sys/fs/selinux"
    printf 'testctx\n' > "$root/proc/self/attr/current"
    printf '1\n' > "$root/sys/fs/selinux/enforce"
    printf '0\n' > "$root/proc/sys/kernel/modules_disabled"
    : > "$root/proc/sys/vm/drop_caches"
    : > "$root/proc/sys/vm/compact_memory"
    printf '0-3\n' > "$root/sys/devices/system/cpu/online"
    # Hermetic /proc fixtures: the remap sends these exact paths here, so
    # the loaders never read the host's kallsyms/meminfo. The zero
    # addresses are kptr_restrict=2's view of the phone: no symbols.
    printf 'MemTotal: 16384000 kB\nMemFree: 123456 kB\nMemFreeFake: 111 kB\n' \
        > "$root/proc/meminfo"
    printf 'MemAvailable: 654321 kB\nCmaFree: 7777 kB\nCmaFreeFake: 222 kB\n' >> "$root/proc/meminfo"
    printf '0000000000000000 T trans_pgd_idmap_page\n' \
        > "$root/proc/kallsyms"
    printf '0000000000000000 T dcache_clean_inval_poc\n' >> "$root/proc/kallsyms"
    printf '0000000000000000 T font_vga_8x16\n' >> "$root/proc/kallsyms"
    printf '0000000000000000 T get_random_bytes\n' >> "$root/proc/kallsyms"
}

# go_run [NAME=value ...] -- runs $bin with the fake root; sets $rc, $log.
go_run() {
    rc=0
    env FAKE_ROOT="$root" FAKE_CAPTURE="$capture" "$@" \
        > "$log" 2>&1 || rc=$?
}

check() { # check <condition-rc> <name>
    if [ "$1" -eq 0 ]; then
        echo "go: pass: $2"
    else
        echo "go: FAIL: $2" >&2
        fail=1
    fi
}

expect_rc() { # expect_rc <want> <name>
    [ "$rc" -eq "$1" ]
    check $? "$2 (rc=$rc want $1)"
}

has() { # has <needle> <name>: $log contains the exact string
    grep -qF -e "$1" "$log"
    check $? "$2"
}

cap_has() { # cap_has <token> <name>: first capture line contains token
    line=$(sed -n '1p' "$capture" 2>/dev/null || true)
    case "$line" in
        *"$1"*) check 0 "$2" ;;
        *) check 1 "$2 (token [$1] not in first capture line)" ;;
    esac
}

cap_lines() { # cap_lines <n> <name>
    n=0
    [ -f "$capture" ] && n=$(wc -l < "$capture")
    [ "$n" -eq "$1" ]
    check $? "$2 (capture lines=$n want $1)"
}

usage_first() { # usage_first <name>
    first=$(sed -n '1p' "$log")
    case "$first" in
        "usage: "*" --image FILE --adt FILE [options]") check 0 "$1" ;;
        *) check 1 "$1 (first line [$first])" ;;
    esac
}

setup_root

# --- argument parsing and validation refusals ---------------------------

go_run "$bin"
expect_rc 2 "no arguments prints usage"
usage_first "no-arguments usage line"

go_run "$bin" --bogus x
expect_rc 2 "an unknown option prints usage"

go_run "$bin" --fb
expect_rc 2 "a trailing option without a value prints usage, no crash"

go_run "$bin" --image "$work/in/nope.bin" --adt "$adt"
expect_rc 1 "a missing image file is refused"
has "$work/in/nope.bin: No such file or directory" "missing image names the path and errno"

go_run "$bin" --image "$work/in/empty.bin" --adt "$adt"
expect_rc 1 "an empty image file is refused"
has "$work/in/empty.bin: not a file with bytes" "empty image message"

go_run "$bin" --image "$work/in" --adt "$adt"
expect_rc 1 "a directory as the image is refused"
has "$work/in: mmap: " "directory image names the mmap failure"

printf 'x' > "$work/in/noperm.bin"
chmod 000 "$work/in/noperm.bin"
go_run "$bin" --image "$work/in/noperm.bin" --adt "$adt"
expect_rc 1 "an unreadable image file is refused"
has "$work/in/noperm.bin: Permission denied" "unreadable image names path and errno"
chmod 600 "$work/in/noperm.bin"

go_run "$bin" --image "$image"
expect_rc 2 "an image without an ADT prints usage"

for bad in x -1 +1 " 1" 1x 99999999999999999999999999 ""; do
    go_run "$bin" --image "$image" --adt "$adt" --window "$bad"
    expect_rc 2 "malformed --window [$bad] exits 2"
    has "pa1qgo: not a number: $bad" "malformed --window [$bad] is named"
done

tabwin=$(printf '\t1')
go_run "$bin" --image "$image" --adt "$adt" --window "$tabwin"
expect_rc 2 "a tab-prefixed --window exits 2"
has "pa1qgo: not a number: $tabwin" "tab-prefixed --window is named"

setup_root
go_run "$bin" --image "$image" --adt "$adt" --window 010000000
expect_rc 0 "--window 010000000 reads octal"
cap_has "window=0x200000 " "--window 010000000 wires window=0x200000, not decimal 10000000"

# A set window must be 2 MiB aligned (handoff.c refuses it late); the
# octal pin above uses the aligned 0x200000 so it still reaches the load.
go_run "$bin" --image "$image" --adt "$adt" --window 0x1000
expect_rc 2 "an unaligned --window exits 2"
has "pa1qgo: --window 1000 is not 2 MiB aligned" "unaligned --window message"

for bad in 0x10 12x -1 +1 " 1" "" 99999999999999999999999999; do
    go_run "$bin" --image "$image" --adt "$adt" --fb-pid "$bad" --fb-va 0x1000
    expect_rc 2 "malformed --fb-pid [$bad] exits 2"
    has "pa1qgo: not a decimal number: $bad" "malformed --fb-pid [$bad] is named as decimal"
done

go_run "$bin" --image "$image" --adt "$adt" --wdt 08
expect_rc 2 "--wdt 08 reads decimal 8 and refuses"
has "pa1qgo: --wdt takes 0 or 1, not 8" "--wdt 08 refusal names 8"

go_run "$bin" --image "$image" --adt "$adt" --wdt 2
expect_rc 2 "--wdt 2 exits 2"
has "pa1qgo: --wdt takes 0 or 1, not 2" "--wdt 2 refusal message"

setup_root
go_run "$bin" --image "$image" --adt "$adt" --wdt 1
expect_rc 0 "an explicit --wdt 1 loads"
cap_has "wdt=1 " "explicit --wdt 1 wires wdt=1"

# Every remaining numeric option refuses a malformed value at its own
# parser, named as number() or number_dec() accordingly: a silently
# zeroed address or geometry value would jump with the wrong layout.
for spec in "--ram-end number" "--fb number" "--fb-va number" \
            "--fb-row decimal" "--fb-width decimal" "--fb-height decimal" \
            "--fb-depth decimal" "--kln-idmap number" "--kln-clean number" \
            "--kln-font number" "--kln-random number" "--wdt decimal"; do
    # Word splitting of the pair is intentional.
    set -- $spec
    go_run "$bin" --image "$image" --adt "$adt" "$1" 12x
    expect_rc 2 "malformed $1 exits 2"
    case $2 in
        number) needle="pa1qgo: not a number: 12x" ;;
        decimal) needle="pa1qgo: not a decimal number: 12x" ;;
    esac
    has "$needle" "malformed $1 is named"
done

go_run "$bin" --image "$image" --adt "$adt" --cmdline ""
expect_rc 2 "an empty --cmdline exits 2"
has "pa1qgo: --cmdline must not be empty" "empty --cmdline message"

go_run "$bin" --image "$image" --adt "$adt" --cmdline 'a"b'
expect_rc 2 "a quoted --cmdline exits 2"
has "pa1qgo: --cmdline must not contain quotes or whitespace other than space" "quoted --cmdline message"

tab=$(printf 'a\tb')
go_run "$bin" --image "$image" --adt "$adt" --cmdline "$tab"
expect_rc 2 "a tabbed --cmdline exits 2"
has "pa1qgo: --cmdline must not contain quotes or whitespace other than space" "tabbed --cmdline message"

go_run "$bin" --image "$image" --adt "$adt" --cmdline "a'b"
expect_rc 2 "a single-quoted --cmdline exits 2"

# The rest of the rejected whitespace set, one char at a time: newline,
# vertical tab (013), form feed (014), carriage return. (Tab and CR/LF
# spellings above pin the named escapes; octal keeps dash printf honest
# about the two control chars it may not name.)
for wsname in newline vtab formfeed cr; do
    case $wsname in
        newline) bad=$(printf 'a\nb') ;;
        vtab) bad=$(printf 'a\013b') ;;
        formfeed) bad=$(printf 'a\014b') ;;
        cr) bad=$(printf 'a\rb') ;;
    esac
    go_run "$bin" --image "$image" --adt "$adt" --cmdline "$bad"
    expect_rc 2 "a $wsname --cmdline exits 2"
    has "pa1qgo: --cmdline must not contain quotes or whitespace other than space" "$wsname --cmdline message"
done

go_run "$bin" --image "$image" --adt "$adt" --fb-pid 100
expect_rc 2 "--fb-pid without --fb-va exits 2"
has "pa1qgo: --fb-pid and --fb-va must be given together" "--fb-pid alone message"

go_run "$bin" --image "$image" --adt "$adt" --fb-va 0x1000
expect_rc 2 "--fb-va without --fb-pid exits 2"

go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500000 --fb-pid 100 --fb-va 0x1000
expect_rc 2 "--fb with --fb-pid/--fb-va exits 2"
has "pa1qgo: --fb is exclusive with --fb-pid/--fb-va" "--fb exclusivity message"

go_run "$bin" --image "$image" --adt "$adt" --fb-depth 24
expect_rc 2 "--fb-depth 24 exits 2"
has "pa1qgo: --fb-depth must be 32" "--fb-depth message"

go_run "$bin" --image "$image" --adt "$adt" --fb-row 100
expect_rc 2 "framebuffer geometry without --fb exits 2"
has "pa1qgo: framebuffer geometry and --kick need --fb or --fb-pid" "geometry-without-fb message"

go_run "$bin" --image "$image" --adt "$adt" --kick
expect_rc 2 "--kick without --fb exits 2"

# Geometry disjuncts one at a time: width, height and depth each alone
# without --fb refuse with the geometry message (depth 32 passes the
# depth check first, so this also pins the gate order).
for geom in "--fb-width 1080" "--fb-height 2340" "--fb-depth 32"; do
    # Word splitting of the pair is intentional.
    go_run "$bin" --image "$image" --adt "$adt" $geom
    expect_rc 2 "geometry [$geom] without --fb exits 2"
    has "pa1qgo: framebuffer geometry and --kick need --fb or --fb-pid" "geometry [$geom] message"
done

# Effective geometry mirrors the module's split: pa1q_video_setup bounds
# refuse in every mode, but the BootProgress subset (h<294 here) refuses
# only a jump (handoff.c BP gate is go-only). FLIP from round 1: a dry
# tiny height used to refuse rc2 here; it now warns and loads, exactly
# as the module paints anyway. The --go form below keeps the refusal.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500000 --fb-height 16
expect_rc 0 "a dry framebuffer height of 16 loads with a BootProgress warning"
has "pa1qgo: warning: framebuffer geometry 1080x16x4320 (69120 bytes) is outside the BootProgress limits; a jump would refuse, this dry run paints anyway" "dry tiny-height warning message"
cap_has "fb_height=16 " "dry tiny-height wires fb_height"

setup_root
go_run "$bin" --image "$image" --adt "$adt" --bar --kick --fb 0xa1500000 --fb-height 16
expect_rc 0 "a --bar framebuffer height of 16 loads with a BootProgress warning"
has "this bar run paints anyway" "bar tiny-height warning wording"

go_run "$bin" --image "$image" --adt "$adt" --go --fb 0xa1500000 --fb-height 16
expect_rc 2 "a --go framebuffer height of 16 exits 2"
has "pa1qgo: framebuffer geometry 1080x16x4320 is outside the BootProgress limits" "go tiny-height geometry message"

go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500000 --fb-width 1080 --fb-height 2340 --fb-row 100
expect_rc 2 "a pitch below width*4 exits 2"
has "pa1qgo: framebuffer geometry 1080x2340x100 is outside the module limits" "short-pitch geometry message"

# Overflow order: the dimension bound precedes width*4 and the row bound
# precedes row*height (by division), so huge values refuse by name
# instead of wrapping into a small passing frame.
go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500000 --fb-width 4611686018427387904
expect_rc 2 "a huge --fb-width exits 2"
has "pa1qgo: framebuffer geometry 4611686018427387904x2340 is outside the module limits" "huge-width geometry message"

go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500000 --fb-row 18446744073709551615
expect_rc 2 "a huge --fb-row exits 2"
has "pa1qgo: framebuffer geometry 1080x2340x18446744073709551615 is outside the module limits" "huge-row geometry message"

go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500800
expect_rc 2 "an unaligned --fb exits 2"
has "pa1qgo: --fb a1500800 is not 4096 aligned" "unaligned --fb message"

go_run "$bin" --image "$image" --adt "$adt" --fb-pid 100 --fb-va 0x1800
expect_rc 2 "an unaligned --fb-va exits 2"
has "pa1qgo: --fb-va 1800 is not 4096 aligned" "unaligned --fb-va message"

go_run "$bin" --image "$image" --adt "$adt" --fb-pid 2147483648 --fb-va 0x1000
expect_rc 2 "a --fb-pid over INT_MAX exits 2"
has "pa1qgo: --fb-pid 2147483648 exceeds INT_MAX" "fb-pid overflow message"

# D1: a frame ending past ULONG_MAX wraps; the module refuses it only
# after the --go sweep, so refuse here with no load attempt. Default
# frame is 1080*4*2340 = 10108800 bytes; 0xffffffffff65d000 is the first
# 4096-aligned --fb whose 10108800-byte frame runs past ULONG_MAX.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --fb 0xffffffffff65d000
expect_rc 2 "a wrapping --fb exits 2"
has "pa1qgo: --fb ffffffffff65d000 + 10108800 bytes wraps" "wrapping --fb message"
cap_lines 0 "wrapping --fb loads nothing"

# The --fb-va span is page-rounded: 10108800 rounds to 10108928, and
# 0xffffffffff65c000 is the first aligned va that span overruns.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --fb-pid 100 --fb-va 0xffffffffff65c000
expect_rc 2 "a wrapping --fb-va exits 2"
has "pa1qgo: --fb-va ffffffffff65c000 + 10108928 bytes wraps" "wrapping --fb-va message"
cap_lines 0 "wrapping --fb-va loads nothing"

# Boundary: fb == ULONG_MAX-frame would accept (frame > ULONG_MAX-fb is
# false) but that value is never 4096-aligned (frame is a multiple of 4,
# so ULONG_MAX-frame cannot be), so the greatest aligned --fb below it
# is the accept boundary; the next aligned value refuses, pinned above.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --fb 0xffffffffff65c000
expect_rc 0 "the boundary --fb below ULONG_MAX-frame loads"
cap_has "fb=0xffffffffff65c000 " "boundary --fb value wired"

# D2: with both named, --window must sit below the seeded bank's high end
# (--ram-end); at or above it the module can only fail late with -ENOMEM.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --window 0x400000 --ram-end 0x200000
expect_rc 2 "a --window above --ram-end exits 2"
has "pa1qgo: --window 400000 must be below --ram-end 200000" "window-above-ram-end message"
cap_lines 0 "window-above-ram-end loads nothing"

go_run "$bin" --image "$image" --adt "$adt" --window 0x400000 --ram-end 0x400000
expect_rc 2 "a --window equal to --ram-end exits 2"
has "pa1qgo: --window 400000 must be below --ram-end 400000" "window-equal-ram-end message"
cap_lines 0 "window-equal-ram-end loads nothing"

setup_root
go_run "$bin" --image "$image" --adt "$adt" --window 0x200000 --ram-end 0x400000
expect_rc 0 "a --window below --ram-end loads"
cap_has "window=0x200000 " "window below ram-end wired"
cap_has "ram_end=0x400000 " "ram-end below-window case wired"

# --bar without a framebuffer paints nothing and the module returns 0:
# refuse here (rc2, no load). FLIP: the bar window/ram-end case below
# named no --fb and pinned rc0; it now carries --fb so it still pins the
# D2 exemption it was written for.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --bar
expect_rc 2 "--bar without --fb exits 2"
has "pa1qgo: --bar needs --fb or --fb-pid; nothing would be painted" "bar-without-fb message"
cap_lines 0 "bar-without-fb loads nothing"

# --bar with a framebuffer but no --kick writes memory only; the panel
# is never asked to re-fetch. Warn and load (kick is not forced: the
# harness bar path has no DPU).
setup_root
go_run "$bin" --image "$image" --adt "$adt" --bar --fb 0xa1500000
expect_rc 0 "--bar with --fb and no --kick loads with a warning"
has "pa1qgo: warning: --bar without --kick; the panel will not show the memory-only paint" "bar-without-kick warning"
cap_has "bar=1 " "bar-without-kick wires bar=1"

# --bar returns before any window work in the module, so D2 exempts it.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --bar --fb 0xa1500000 --window 0x400000 --ram-end 0x200000
expect_rc 0 "--bar with --window at or above --ram-end loads"
has ", bar only" "bar window/ram-end banner"
cap_has "bar=1 " "bar window/ram-end wires bar=1"
cap_has "window=0x400000 " "bar window/ram-end wires window"
cap_has "ram_end=0x200000 " "bar window/ram-end wires ram_end"

# Window alignment is likewise ignored under --bar (the module returns
# before window work); a --go jump still refuses it here, before the sweep.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --bar --fb 0xa1500000 --window 0x1000
expect_rc 0 "--bar with an unaligned --window loads"
has ", bar only" "bar unaligned-window banner"

go_run "$bin" --image "$image" --adt "$adt" --go --window 0x1000
expect_rc 2 "a --go unaligned --window exits 2"
has "pa1qgo: --window 1000 is not 2 MiB aligned" "go unaligned-window message"

# --kick is satisfied by the --fb-pid/--fb-va pair too, not only --fb.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --fb-pid 100 --fb-va 0x1000 --kick
expect_rc 0 "--kick with the pid/va pair loads"
cap_has "kick=1 " "--kick with pid/va wires kick=1"

# Flags trailing the value options: --kick/--bar as the last argument
# still parse as flags (the missing-value usage check runs after the
# flag checks), and a trailing value option without a value is usage.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500000 --kick
expect_rc 0 "trailing --kick loads"
cap_has "kick=1 " "trailing --kick wires kick=1"

setup_root
go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500000 --bar
expect_rc 0 "trailing --bar loads"
has ", bar only" "trailing --bar banner"
cap_has "bar=1 " "trailing --bar wires bar=1"

go_run "$bin" --image "$image" --adt "$adt" --cmdline
expect_rc 2 "a trailing --cmdline without a value prints usage"
usage_first "trailing --cmdline usage line"

setup_root
long=$(head -c 1100 /dev/zero | tr '\0' 'a')
go_run "$bin" --image "$image" --adt "$adt" --cmdline "$long"
expect_rc 2 "an over-long --cmdline exits 2"
has "pa1qgo: the parameter string does not fit" "over-long --cmdline message"

# The token cap is exactly 1023 bytes: 1023 loads, 1024 refuses.
setup_root
long=$(head -c 1023 /dev/zero | tr '\0' 'a')
go_run "$bin" --image "$image" --adt "$adt" --cmdline "$long"
expect_rc 0 "a 1023-byte --cmdline loads"
cap_has "cmdline=$long " "1023-byte --cmdline carries whole"

setup_root
long=$(head -c 1024 /dev/zero | tr '\0' 'a')
go_run "$bin" --image "$image" --adt "$adt" --cmdline "$long"
expect_rc 2 "a 1024-byte --cmdline exits 2"
has "pa1qgo: the parameter string does not fit" "1024-byte --cmdline message"

setup_root
: > "$root/.module-loaded"
go_run "$bin" --image "$image" --adt "$adt"
expect_rc 1 "an already-loaded module is refused"
has "pa1q_handoff is already loaded; rmmod it first" "already-loaded message"
cap_lines 0 "already-loaded refusal loads nothing"

# --- parameter wiring through the fake finit_module ----------------------

setup_root
go_run FAKE_SYSCALL_FILE="$work/syscalls" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a dry run loads through finit_module"
has "pa1qgo: module loaded; see dmesg, then rmmod it" "dry-run success line"
mmapline=$(sed -n '1p' "$work/syscalls")
case "$mmapline" in
    "mmap len=4000 prot=1 flags=2 fd="?*" off=0 addr="?*) check 0 "inputs mmap PROT_READ/MAP_PRIVATE at offset 0" ;;
    *) check 1 "inputs mmap PROT_READ/MAP_PRIVATE at offset 0 (line [$mmapline])" ;;
esac
has "pa1qgo: memory before: MemFree: 123456 kB MemAvailable: 654321 kB CmaFree: 7777 kB" "meminfo fixture line exact"
# Round-8: decoy lines sharing the field-name prefix must not be
# picked up (a shortened prefix match would read the Fake values).
if grep -qF "111 kB" "$log"; then
    echo "go: FAIL: the MemFreeFake decoy value was read" >&2; fail=1
else
    echo "go: pass: the MemFreeFake decoy is ignored"
fi
if grep -qF "222 kB" "$log"; then
    echo "go: FAIL: the CmaFreeFake decoy value was read" >&2; fail=1
else
    echo "go: pass: the CmaFreeFake decoy is ignored"
fi
has "pa1qgo: no symbol addresses; the module will use a kprobe" "zero kallsyms fixture yields no symbols"
cap_lines 1 "dry run makes exactly one finit call"
line=$(sed -n '1p' "$capture")
case "$line" in
    "finit accmode=0 params=image=0x"*) check 0 "finit fd is read-only and image is hex" ;;
    *) check 1 "finit fd is read-only and image is hex (line [$line])" ;;
esac
# The params carry the exact mmap bases, not a swapped or offset pair:
# the fake logs each mmap result address beside its length.
imgaddr=$(sed -n '1p' "$work/syscalls" | sed 's/.*addr=//')
adtaddr=$(sed -n '2p' "$work/syscalls" | sed 's/.*addr=//')
case "$line" in
    *"image=$imgaddr image_len=4000 adt=$adtaddr adt_len=3000 "*) check 0 "image/adt params are the mmap bases" ;;
    *) check 1 "image/adt params are the mmap bases (img=$imgaddr adt=$adtaddr)" ;;
esac
has "pa1qgo: pa1q_handoff, image 4000 bytes, adt 3000 bytes, dry run" "dry-run banner exact"
has "pa1qgo: loading the module (attempt 1)" "attempt 1 line exact"
for tok in image_len=4000 adt_len=3000 "trust=0x0 " trust_len=0 \
           "ramdisk=0x0 " ramdisk_len=0 "window=0x0 " "ram_end=0x0 " \
           "fb=0x0 " fb_pid=0 "fb_va=0x0 " fb_row=0 fb_width=0 \
           fb_height=0 fb_depth=0 cmdline=debug=0x14e go=0 bar=0 kick=0 wdt=1 \
           kln_idmap=0x0 kln_clean=0x0 kln_font=0x0; do
    cap_has "$tok" "default params carry $tok"
done
case "$line" in
    *" kln_random=0x0 flags=0") check 0 "default params end with kln_random=0x0 flags=0" ;;
    *) check 1 "default params end with kln_random=0x0 flags=0" ;;
esac

setup_root
go_run "$bin" --image "$image" --adt "$adt" \
    --trust "$work/in/trust.bin" --ramdisk "$work/in/ramdisk.bin" \
    --window 0x100000000 --ram-end 0x200000000 --fb 0xa1500000 \
    --fb-row 04352 --fb-width 1080 --fb-height 2340 --fb-depth 32 \
    --kick --bar --wdt 0 --cmdline "a b c" \
    --kln-idmap 0x1111 --kln-clean 0x2222 --kln-font 0x3333 \
    --kln-random 0x4444
expect_rc 0 "a fully-optioned bar run loads"
has "pa1qgo: symbols passed in: idmap 1111 clean 2222 font 3333 random 4444" "symbols-passed line"
has ", bar only" "bar-only banner"
for tok in trust_len=2000 ramdisk_len=1000 window=0x100000000 \
           ram_end=0x200000000 fb=0xa1500000 fb_row=4352 fb_width=1080 \
           fb_height=2340 fb_depth=32 'cmdline="a b c"' go=0 bar=1 \
           kick=1 wdt=0 kln_idmap=0x1111 kln_clean=0x2222 \
           kln_font=0x3333; do
    cap_has "$tok" "full params carry $tok"
done
case "$line" in
    *" adt=0x"*) check 0 "full params carry the adt base" ;;
    *) check 1 "full params carry the adt base (line [$line])" ;;
esac
case "$line" in
    *" trust=0x"*" ramdisk=0x"*) check 0 "full params carry trust and ramdisk bases" ;;
    *) check 1 "full params carry trust and ramdisk bases (line [$line])" ;;
esac
case "$line" in
    *" trust=0x0 "*" ramdisk=0x0 "*) check 1 "trust/ramdisk bases must be the mapped inputs, not the zero default" ;;
    *) check 0 "trust/ramdisk bases are not the zero default" ;;
esac
line=$(sed -n '1p' "$capture")
case "$line" in
    *" kln_random=0x4444 flags=0") check 0 "full params end with kln_random=0x4444 flags=0" ;;
    *) check 1 "full params end with kln_random=0x4444 flags=0" ;;
esac

# R5: the exact painted jump line run.sh emits (fb geometry, depth,
# wdt 0, quoted cmdline, --go terminator) parses and wires in one
# invocation; the fake module then returns, which is rc1 by design.
setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run "$bin" --image "$image" --adt "$adt" --fb 0xa1500000 --fb-row 512 --fb-width 64 --fb-height 384 --fb-depth 32 --wdt 0 --cmdline "serial=0" --go
expect_rc 1 "the run.sh painted jump line loads and the returned jump refuses"
for tok in fb=0xa1500000 fb_row=512 fb_width=64 fb_height=384 fb_depth=32 \
           wdt=0 'cmdline=serial=0' go=1 bar=0 kick=0; do
    cap_has "$tok" "painted jump line wires $tok"
done

# Round-8: trust/ramdisk params carry their own mmap bases exactly,
# not each other's (the swapped-base mutant passed the nonzero pins).
setup_root
go_run FAKE_SYSCALL_FILE="$work/syscalls" "$bin" --image "$image" --adt "$adt" \
    --trust "$work/in/trust.bin" --ramdisk "$work/in/ramdisk.bin"
expect_rc 0 "trust/ramdisk base run loads"
trustaddr=$(grep -m1 'len=2000 ' "$work/syscalls" | sed 's/.*addr=//')
ramaddr=$(grep -m1 'len=1000 ' "$work/syscalls" | sed 's/.*addr=//')
line=$(sed -n '1p' "$capture")
case "$line" in
    *"trust=$trustaddr trust_len=2000 ramdisk=$ramaddr ramdisk_len=1000 "*) check 0 "trust/ramdisk bases are their mmap bases" ;;
    *) check 1 "trust/ramdisk bases are their mmap bases (line [$line], trust=$trustaddr ramdisk=$ramaddr)" ;;
esac

# --- kallsyms fixture: symbols, partial table, CLI wins --------------------

setup_root
printf 'ffff000080000000 T trans_pgd_idmap_page\n' > "$root/proc/kallsyms"
printf 'ffff000080001000 T dcache_clean_inval_poc\n' >> "$root/proc/kallsyms"
printf 'ffff000080002000 T font_vga_8x16\n' >> "$root/proc/kallsyms"
printf 'ffff000080003000 T get_random_bytes\n' >> "$root/proc/kallsyms"
go_run "$bin" --image "$image" --adt "$adt"
expect_rc 0 "kallsyms fixture symbols pass to the module"
has "pa1qgo: symbols passed in: idmap ffff000080000000 clean ffff000080001000 font ffff000080002000 random ffff000080003000" "kallsyms fixture line exact"
cap_has "kln_idmap=0xffff000080000000 " "kallsyms idmap wired"
cap_has "kln_clean=0xffff000080001000 " "kallsyms clean wired"
cap_has "kln_font=0xffff000080002000 " "kallsyms font wired"
cap_has "kln_random=0xffff000080003000 " "kallsyms random wired"

setup_root
printf 'ffff000080002000 T font_vga_8x16\n' > "$root/proc/kallsyms"
printf 'ffff000080003000 T get_random_bytes\n' >> "$root/proc/kallsyms"
go_run "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a partial kallsyms table still loads"
has "pa1qgo: no symbol addresses; the module will use a kprobe" "partial kallsyms leaves the pair unset"
cap_has "kln_random=0xffff000080003000 " "partial kallsyms still seeds random"
cap_has "kln_idmap=0x0 " "partial kallsyms leaves idmap zero"
cap_has "kln_font=0x0 " "partial kallsyms leaves font zero"

# A kallsyms read error (not EOF) discards the whole table via the
# ferror branch: no symbols wire through, even from a full fixture.
setup_root
printf 'ffff000080000000 T trans_pgd_idmap_page\n' > "$root/proc/kallsyms"
printf 'ffff000080001000 T dcache_clean_inval_poc\n' >> "$root/proc/kallsyms"
printf 'ffff000080002000 T font_vga_8x16\n' >> "$root/proc/kallsyms"
printf 'ffff000080003000 T get_random_bytes\n' >> "$root/proc/kallsyms"
go_run FAKE_READ_FAULT="kallsyms:fail" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a failing kallsyms read still loads"
has "pa1qgo: no symbol addresses; the module will use a kprobe" "failing kallsyms read discards the partial table"
cap_has "kln_idmap=0x0 " "failing kallsyms read leaves idmap zero"
cap_has "kln_clean=0x0 " "failing kallsyms read leaves clean zero"
cap_has "kln_font=0x0 " "failing kallsyms read leaves font zero"
cap_has "kln_random=0x0 " "failing kallsyms read leaves random zero"

# Round-8: exactly one pair member in kallsyms (idmap without clean)
# still leaves the pair unset; the gate is OR, not AND.
setup_root
printf 'ffff000080000000 T trans_pgd_idmap_page\n' > "$root/proc/kallsyms"
printf 'ffff000080003000 T get_random_bytes\n' >> "$root/proc/kallsyms"
go_run "$bin" --image "$image" --adt "$adt"
expect_rc 0 "idmap-only kallsyms still loads"
has "pa1qgo: no symbol addresses; the module will use a kprobe" "idmap-only kallsyms leaves pair unset"
cap_has "kln_idmap=0x0 " "idmap-only kallsyms leaves idmap zero"
cap_has "kln_random=0xffff000080003000 " "idmap-only kallsyms still seeds random"

setup_root
printf 'ffff000080000000 T trans_pgd_idmap_page\n' > "$root/proc/kallsyms"
printf 'ffff000080001000 T dcache_clean_inval_poc\n' >> "$root/proc/kallsyms"
printf 'ffff000080002000 T font_vga_8x16\n' >> "$root/proc/kallsyms"
printf 'ffff000080003000 T get_random_bytes\n' >> "$root/proc/kallsyms"
go_run "$bin" --image "$image" --adt "$adt" --kln-font 0x9999
expect_rc 0 "CLI symbol values win over kallsyms"
has "pa1qgo: symbols passed in: idmap ffff000080000000 clean ffff000080001000 font 9999 random ffff000080003000" "CLI font wins, rest from kallsyms"

# Round-8: the CLI idmap/clean guards themselves (only font was pinned).
setup_root
printf 'ffff000080000000 T trans_pgd_idmap_page\n' > "$root/proc/kallsyms"
printf 'ffff000080001000 T dcache_clean_inval_poc\n' >> "$root/proc/kallsyms"
printf 'ffff000080002000 T font_vga_8x16\n' >> "$root/proc/kallsyms"
printf 'ffff000080003000 T get_random_bytes\n' >> "$root/proc/kallsyms"
go_run "$bin" --image "$image" --adt "$adt" --kln-idmap 0x1111
expect_rc 0 "CLI idmap wins over kallsyms"
has "pa1qgo: symbols passed in: idmap 1111 clean ffff000080001000 font ffff000080002000 random ffff000080003000" "CLI idmap wins, rest from kallsyms"
cap_has "kln_idmap=0x1111 " "CLI idmap wired"

setup_root
printf 'ffff000080000000 T trans_pgd_idmap_page\n' > "$root/proc/kallsyms"
printf 'ffff000080001000 T dcache_clean_inval_poc\n' >> "$root/proc/kallsyms"
printf 'ffff000080002000 T font_vga_8x16\n' >> "$root/proc/kallsyms"
printf 'ffff000080003000 T get_random_bytes\n' >> "$root/proc/kallsyms"
go_run "$bin" --image "$image" --adt "$adt" --kln-clean 0x2222
expect_rc 0 "CLI clean wins over kallsyms"
has "pa1qgo: symbols passed in: idmap ffff000080000000 clean 2222 font ffff000080002000 random ffff000080003000" "CLI clean wins, rest from kallsyms"
cap_has "kln_clean=0x2222 " "CLI clean wired"

# One CLI symbol alone (hidden kallsyms completes nothing) is an
# incomplete replay: refuse before formatting, naming the missing half.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --kln-idmap 0x1111
expect_rc 2 "a single CLI --kln-idmap exits 2"
has "pa1qgo: incomplete --kln-* replay; missing: --kln-clean" "single CLI idmap names missing clean"
cap_lines 0 "single CLI idmap loads nothing"

go_run "$bin" --image "$image" --adt "$adt" --kln-font 0x3333
expect_rc 2 "a lone --kln-font exits 2"
has "pa1qgo: incomplete --kln-* replay; missing: --kln-idmap --kln-clean" "lone font names both missing"

# kln_random alone is exempt: it seeds independently of the replay pair.
setup_root
go_run "$bin" --image "$image" --adt "$adt" --kln-random 0x4444
expect_rc 0 "a lone --kln-random still loads"
cap_has "kln_random=0x4444 " "lone random still wired"

setup_root
go_run "$bin" --image "$image" --adt "$adt" --fb-pid 0100 --fb-va 0x7f000000
expect_rc 0 "a --fb-pid/--fb-va run loads"
cap_has "fb_pid=100 " "--fb-pid 0100 reads decimal 100, not octal 64"
cap_has "fb_va=0x7f000000 " "--fb-va hex value wired"

# --- load fallback chain --------------------------------------------------

setup_root
go_run FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "finit EINVAL refuses the load"
cap_lines 1 "finit EINVAL does not fall back to init_module"
has "pa1qgo: load failed: Invalid argument (22); " "finit EINVAL failure line"
has "ctx=testctx modules_disabled=0" "failure line describes context and modules_disabled"

# read_text trim and absence, through the same failure line: CRLF and
# repeated terminators do not leak into the printed values, and an
# empty or missing proc file reads as "?" rather than an empty field.
setup_root
printf 'testctx\r\r\n' > "$root/proc/self/attr/current"
printf '0\r\n' > "$root/proc/sys/kernel/modules_disabled"
go_run FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "CRLF context fixtures still refuse at finit"
has "ctx=testctx modules_disabled=0" "CRLF terminators are trimmed from ctx and modules_disabled"

# Round-8: a 31-char modules_disabled fills its buffer exactly (a
# halved buffer would truncate the printed value).
setup_root
printf '1234567890123456789012345678901\n' > "$root/proc/sys/kernel/modules_disabled"
go_run FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "31-char modules_disabled still refuses at finit"
has "ctx=testctx modules_disabled=1234567890123456789012345678901" "31-char modules_disabled printed whole"

setup_root
: > "$root/proc/self/attr/current"
: > "$root/proc/sys/kernel/modules_disabled"
go_run FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt"
has "ctx=? modules_disabled=?" "empty ctx/modules_disabled read as ?"

setup_root
rm -f "$root/proc/self/attr/current" "$root/proc/sys/kernel/modules_disabled"
go_run FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt"
has "ctx=? modules_disabled=?" "missing ctx/modules_disabled read as ?"

setup_root
go_run FAKE_UID=1000 FAKE_EUID=2000 FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt"
has "uid=1000 euid=2000 ctx=" "uid and euid print in their own slots"

# --- read/write loop faults ---------------------------------------------------

setup_root
go_run FAKE_READ_FAULT="meminfo:partial" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "one-byte partial meminfo reads still load"
has "pa1qgo: memory before: MemFree: 123456 kB MemAvailable: 654321 kB CmaFree: 7777 kB" "partial meminfo reads assemble the full line"

setup_root
go_run FAKE_READ_FAULT="meminfo:eintr1" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "an EINTR during the meminfo read is retried"
has "pa1qgo: memory before: MemFree: 123456 kB MemAvailable: 654321 kB CmaFree: 7777 kB" "EINTR-retried meminfo read assembles the full line"

setup_root
go_run FAKE_READ_FAULT="meminfo:fail" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a failing meminfo read does not stop the load"
grep -qF "memory before:" "$log"; [ $? -ne 0 ]
check $? "a failing meminfo read prints no memory line (error is not EOF)"

setup_root
go_run FAKE_READ_FAULT="meminfo:zero" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "an empty meminfo read still loads"
grep -qxF "pa1qgo: memory before:" "$log"
check $? "a zero-byte meminfo read prints the bare memory line"

setup_root
go_run FAKE_FINIT_ERR=22 FAKE_READ_FAULT="attr/current:partial" "$bin" --image "$image" --adt "$adt"
expect_rc 1 "partial ctx reads still refuse at finit"
has "ctx=testctx modules_disabled=0" "partial attr/current read assembles the full ctx"

setup_root
go_run FAKE_WRITE_FAULT="drop_caches:partial" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "one-byte partial drop_caches writes still load"
has "pa1qgo: reclaim: drop_caches ok, compact_memory ok" "partial drop_caches write reports ok"

setup_root
go_run FAKE_WRITE_FAULT="drop_caches:eintr1" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "an EINTR during the drop_caches write is retried"
has "pa1qgo: reclaim: drop_caches ok, compact_memory ok" "EINTR-retried drop_caches write reports ok"

setup_root
go_run FAKE_WRITE_FAULT="drop_caches:fail" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a failing drop_caches write does not stop the load"
has "pa1qgo: reclaim: drop_caches Input/output error, compact_memory ok" "drop_caches write failure names its errno"

setup_root
go_run FAKE_CLOSEFAIL_SUB="drop_caches" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a failing drop_caches close does not stop the load"
has "pa1qgo: reclaim: drop_caches Input/output error, compact_memory ok" "drop_caches close failure names its errno"

# Round-8: a distinct close errno survives write_text (the close
# failure is reported by name, not collapsed to EIO).
setup_root
go_run FAKE_CLOSEFAIL_SUB="drop_caches" FAKE_CLOSEFAIL_ERR=16 "$bin" --image "$image" --adt "$adt"
expect_rc 0 "an EBUSY drop_caches close does not stop the load"
has "pa1qgo: reclaim: drop_caches Device or resource busy, compact_memory ok" "close EBUSY reported by name"

setup_root
go_run "$bin" --image "$image" --adt "$adt"
expect_rc 0 "reclaim-bytes dry run loads"
has "pa1qgo: reclaim: drop_caches ok, compact_memory ok" "reclaim line exact"
[ "$(od -An -tx1 "$root/proc/sys/vm/drop_caches" | tr -d ' \n')" = 330a ]
check $? "drop_caches receives exactly 3 and a newline"
[ "$(od -An -tx1 "$root/proc/sys/vm/compact_memory" | tr -d ' \n')" = 310a ]
check $? "compact_memory receives exactly 1 and a newline"

setup_root
go_run FAKE_FINIT_ERR=1 "$bin" --image "$image" --adt "$adt"
expect_rc 0 "finit EPERM falls back to init_module"
cap_lines 2 "finit EPERM then init_module"
second=$(sed -n '2p' "$capture")
golen=$(grep -o '0x[0-9a-f][0-9a-f]' "$here/go_img.h" | wc -l | tr -d ' ')
case "$second" in
    "init len=$golen params=image=0x"*) check 0 "second attempt is init_module with the embedded KO, len exact" ;;
    *) check 1 "second attempt is init_module with the embedded KO, len exact (line [$second], want len $golen)" ;;
esac

# The rest of the finit fallback set lands on init_module too: EACCES,
# ENOENT, ENOSYS and ETXTBSY (file state, not an image verdict: a
# writer still holding KO_PATH) each try init next, unlike other errno.
for err in 13 2 38 26; do
    setup_root
    go_run FAKE_FINIT_ERR=$err "$bin" --image "$image" --adt "$adt"
    expect_rc 0 "finit errno $err falls back to init_module"
    cap_lines 2 "finit errno $err then init_module"
    second=$(sed -n '2p' "$capture")
    case "$second" in
        "init "*) check 0 "finit errno $err lands on init_module" ;;
        *) check 1 "finit errno $err lands on init_module (line [$second])" ;;
    esac
done

setup_root
go_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=13 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "finit+init refusal reaches the vendor fallback and fails there"
cap_lines 3 "vendor fallback makes a third finit attempt"
first=$(sed -n '1p' "$capture"); second=$(sed -n '2p' "$capture")
third=$(sed -n '3p' "$capture")
case "$first" in "finit "*) check 0 "attempt 1 is finit" ;; *) check 1 "attempt 1 is finit" ;; esac
case "$second" in "init "*) check 0 "attempt 2 is init" ;; *) check 1 "attempt 2 is init" ;; esac
case "$third" in "finit "*) check 0 "attempt 3 is the vendor finit" ;; *) check 1 "attempt 3 is the vendor finit" ;; esac
has "pa1qgo: load failed: Operation not permitted (1); " "vendor errno travels back over the pipe, not the exit code"
[ "$(cat "$root/proc/self/attr/current")" = "u:r:vendor_modprobe:s0" ]
check $? "vendor child switches its label to vendor_modprobe"
firstp=$(printf '%s' "$first" | sed 's/^[^ ]* [^ ]* //')
thirdp=$(printf '%s' "$third" | sed 's/^[^ ]* [^ ]* //')
[ -n "$firstp" ] && [ "$firstp" = "$thirdp" ]
check $? "vendor attempt carries the same params as attempt 1"


# The pipe read EINTRs once before the child's EIO arrives: the retry
# must still deliver the child's errno (5), not collapse to EPERM.
setup_root
go_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=13 FAKE_WRITE_FAULT="attr/current:fail" \
    FAKE_PIPE_READ_EINTR=1 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "vendor child setup failure after a pipe-read EINTR"
has "pa1qgo: load failed: Input/output error (5); " "vendor child errno survives a pipe-read EINTR"

# The vendor child cannot write the module image: that EIO travels
# back over the pipe, not a silent fall-through to finit.
setup_root
go_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=13 FAKE_WRITE_FAULT="pa1q_handoff.ko:fail" \
    "$bin" --image "$image" --adt "$adt"
expect_rc 1 "vendor child KO write failure reaches the fallback refusal"
has "pa1qgo: load failed: Input/output error (5); " "vendor child KO write failure travels back over the pipe"

# A signal killing the loader during the vendor fallback must not
# orphan the child into loading after the abort: PDEATHSIG takes the
# child with the parent. FAKE_VENDOR_SLEEP holds the child at its
# setcon write (after the finit+init captures, before its finit);
# kill at that window, settle past the sleep, and the third capture
# line must never appear. Before the guard it did (orphan finit).
setup_root
env FAKE_ROOT="$root" FAKE_CAPTURE="$capture" FAKE_FINIT_ERR=1 \
    FAKE_INIT_ERR=13 FAKE_VENDOR_SLEEP=1 \
    "$bin" --image "$image" --adt "$adt" > "$log" 2>&1 &
orphan_pid=$!
tries=0
while [ "$tries" -lt 100 ]; do
    [ -f "$capture" ] && [ "$(wc -l < "$capture")" -ge 2 ] && break
    sleep 0.05
    tries=$((tries + 1))
done
sleep 0.3
kill -TERM "$orphan_pid"
wait "$orphan_pid"
orphan_rc=$?
sleep 4
[ "$orphan_rc" -eq 143 ]
check $? "a SIGTERM during the vendor fallback exits 143 (rc=$orphan_rc)"
cap_lines 2 "the orphaned vendor child never reaches finit after parent death"

# Round-8: a KO written in 1-byte writes still lands whole (the
# short-write loop must accumulate, not complete on the first step).
setup_root
go_run FAKE_WRITE_FAULT="pa1q_handoff.ko:partial" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "partial KO write still loads via finit"
first=$(sed -n '1p' "$capture")
case "$first" in
    "finit "*) check 0 "partial KO write lands on finit" ;;
    *) check 1 "partial KO write lands on finit (line [$first])" ;;
esac

setup_root
go_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=22 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "init EINVAL refuses without the vendor fallback"
cap_lines 2 "init EINVAL makes no vendor attempt"
has "pa1qgo: load failed: Invalid argument (22); " "init EINVAL failure line"

# Round-8: init ENOSYS refuses by name (it is not in init's
# EPERM/EACCES vendor-fallback set, unlike finit's wider set).
setup_root
go_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=38 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "init ENOSYS refuses the load"
cap_lines 2 "init ENOSYS makes no vendor attempt"
has "pa1qgo: load failed: Function not implemented (38); " "init ENOSYS reported by name"

# EBUSY and ENOMEM are retryable: exactly three attempts, two compactions
# between them, then the refusal names the errno.
for err in 16 12; do
    setup_root
    go_run FAKE_FINIT_ERR=$err "$bin" --image "$image" --adt "$adt"
    expect_rc 1 "finit errno $err retries then refuses"
    cap_lines 3 "finit errno $err makes three attempts"
    [ "$(grep -c 'compacting and retrying' "$log")" = 2 ]
    check $? "finit errno $err compacts exactly twice"
    has "pa1qgo: loading the module (attempt 3)" "finit errno $err reaches attempt 3"
    case $err in
        16) retryline="pa1qgo: no window (Device or resource busy), compacting and retrying"
            failline="pa1qgo: load failed: Device or resource busy (16); " ;;
        12) retryline="pa1qgo: no window (Cannot allocate memory), compacting and retrying"
            failline="pa1qgo: load failed: Cannot allocate memory (12); " ;;
    esac
    has "$retryline" "finit errno $err retry line exact"
    has "$failline" "finit errno $err failure line exact"
    if [ "$(id -u)" != 0 ]; then
        has "pa1qgo: not root; run this under su" "finit errno $err not-root line"
    fi
done

setup_root
printf 'keepme' > "$root/target.txt"
ln -s "$root/target.txt" "$root/data/local/tmp/pa1q_handoff.ko"
go_run FAKE_INIT_ERR=1 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "a symlinked KO_PATH is refused by both opens"
has "load failed: Too many levels of symbolic links (40); " "symlink refusal is ELOOP from O_NOFOLLOW"
cap_lines 1 "symlink refusal never reaches finit_module"
[ "$(cat "$root/target.txt")" = "keepme" ]
check $? "symlink target is untouched"

setup_root
printf 'swapcontent-of-a-different-size' > "$root/swap.ko"
go_run FAKE_KO_SWAP=1 "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a swapped reopen falls back to init_module"
cap_lines 1 "swapped reopen skips finit_module"
first=$(sed -n '1p' "$capture")
case "$first" in "init "*) check 0 "the one attempt is init_module" ;; *) check 1 "the one attempt is init_module" ;; esac

# Crafted single-field pin failures: each mode perturbs exactly one
# clause of the dev+ino+size reopen pin (or the writer fstat/close),
# so deleting any one clause lets that mode reach finit_module.
for mode in dev ino size fstatfail closefail; do
    setup_root
    go_run FAKE_KO_PIN_MODE=$mode "$bin" --image "$image" --adt "$adt"
    expect_rc 0 "KO pin mode $mode falls back to init_module"
    cap_lines 1 "KO pin mode $mode skips finit_module"
    first=$(sed -n '1p' "$capture")
    case "$first" in
        "init "*) check 0 "KO pin mode $mode lands on init_module" ;;
        *) check 1 "KO pin mode $mode lands on init_module (line [$first])" ;;
    esac
done

setup_root
go_run FAKE_KO_PIN_MODE=ino FAKE_INIT_ERR=1 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "a KO pin failure through the whole ladder exits 1"
has "pa1qgo: load failed: Input/output error (5); " "KO pin mismatch reports EIO end to end"

# Round-8: a distinct second-fstat errno survives ko_read_fd (the
# reopened fd's fstat failure is reported by name, not as EIO).
setup_root
go_run FAKE_KO_PIN_MODE=afterfstatfail FAKE_KO_PIN_ERR=13 FAKE_INIT_ERR=1 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "an EACCES second-fstat failure exits 1"
has "pa1qgo: load failed: Permission denied (13); " "second-fstat EACCES reported by name"

# --- --go CPU power-off wiring --------------------------------------------

setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a module that returns instead of jumping is a failed jump"
has "pa1qgo: cpu1 off" "cpu1 powered off"
has "pa1qgo: cpu3 off" "cpu3 powered off"
has "pa1qgo: the module returned instead of jumping" "returned-jump refusal"
cap_has "go=1 " "--go wires go=1 into the parameters"
for cpu in 1 2 3; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu is brought back online after the refusal"
done

# A load refusal after the power-off sweep restores every CPU it took.
setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a refused --go load exits 1"
has ", ARMED" "armed banner"
cap_lines 1 "refused --go load makes one finit attempt"
for cpu in 1 2 3; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu restored after the refused --go load"
done

# EBUSY retries re-run the offline sweep with the CPUs still off: the
# re-sweep skips the already-off CPUs (the first sweep's restore list
# is retained, not duplicated), and the terminal refusal restores all.
setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run FAKE_FINIT_ERR=16 "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "an EBUSY --go load retries then refuses"
cap_lines 3 "EBUSY --go makes three attempts"
[ "$(grep -c 'compacting and retrying' "$log")" = 2 ]
check $? "EBUSY --go compacts exactly twice"
for cpu in 1 2 3; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu restored after the EBUSY --go retries"
done

setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
aff=$work/affinity
go_run FAKE_AFFINITY_FILE="$aff" "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "affinity-capture --go run still refuses the returned jump"
affline=$(cat "$aff")
case "$affline" in
    "affinity pid=0 size="?*" cpus=0") check 0 "affinity pins pid 0 to the primary cpu only" ;;
    *) check 1 "affinity pins pid 0 to the primary cpu only (line [$affline])" ;;
esac
case "$affline" in
    *"size=128 "*) check 0 "affinity mask size is exactly 128" ;;
    *) check 1 "affinity mask size is exactly 128 (line [$affline])" ;;
esac

setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run FAKE_AFFINITY_ERR=1 "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "an affinity failure refuses the jump"
has "pa1qgo: cannot pin to cpu0: Operation not permitted" "affinity failure named with errno"
cap_lines 0 "affinity failure loads nothing"
for cpu in 1 2 3; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu untouched after the affinity refusal"
done

setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu1" \
    "$root/sys/devices/system/cpu/cpu2/online"
printf '1\n' > "$root/sys/devices/system/cpu/cpu1/online"
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "an unreadable CPU state refuses the jump"
has "pa1qgo: CPUs not powered off; refusing the jump" "unreadable-CPU refusal"
cap_lines 0 "unreadable-CPU refusal loads nothing"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "1" ]
check $? "cpu1 restored after the unreadable-CPU refusal"

# The primary is the first ONLINE cpu from the aggregate file, not
# cpu0: with cpu2 primary, affinity pins cpu2 and cpu0 is powered off
# like every other non-primary CPU; cpu2 itself is never written.
setup_root
for cpu in 0 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
printf '2\n' > "$root/sys/devices/system/cpu/online"
aff=$work/affinity
go_run FAKE_AFFINITY_FILE="$aff" "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a cpu2-primary sweep still refuses the returned jump"
has "pa1qgo: cpu0 off" "cpu0 powered off when cpu2 is primary"
has "pa1qgo: cpu1 off" "cpu1 powered off when cpu2 is primary"
has "pa1qgo: cpu3 off" "cpu3 powered off when cpu2 is primary"
if grep -qF "pa1qgo: cpu2 off" "$log"; then
    echo "go: FAIL: the primary cpu2 was powered off" >&2; fail=1
else
    echo "go: pass: the primary cpu2 is never powered off"
fi
affline=$(cat "$aff")
case "$affline" in
    "affinity pid=0 size="?*" cpus=2") check 0 "affinity pins pid 0 to cpu2" ;;
    *) check 1 "affinity pins pid 0 to cpu2 (line [$affline])" ;;
esac
for cpu in 0 1 2 3; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu online after the cpu2-primary refusal"
done

# An aggregate primary at the CPU count cap is unparseable, not a CPU:
# nothing is pinned, powered off, or loaded.
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu1"
printf '1\n' > "$root/sys/devices/system/cpu/cpu1/online"
printf '64\n' > "$root/sys/devices/system/cpu/online"
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a primary of 64 (the cap) refuses the jump"
has "pa1qgo: cannot parse /sys/devices/system/cpu/online (64" "cap primary named as unparseable"
cap_lines 0 "cap-primary refusal loads nothing"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "1" ]
check $? "cpu1 untouched after the cap-primary refusal"

# One below the cap parses and pins: with cpu63 primary the sweep finds
# no other CPU, loads, and refuses only the returned jump.
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu63"
printf '1\n' > "$root/sys/devices/system/cpu/cpu63/online"
printf '63\n' > "$root/sys/devices/system/cpu/online"
aff=$work/affinity
go_run FAKE_AFFINITY_FILE="$aff" "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a primary of 63 loads and refuses the returned jump"
has "pa1qgo: the module returned instead of jumping" "primary 63 reaches the load"
cap_lines 1 "primary 63 makes the load attempt"
affline=$(tail -n 1 "$aff")
case "$affline" in
    "affinity pid=0 size=128 cpus=63") check 0 "affinity pins pid 0 to cpu63 at size 128" ;;
    *) check 1 "affinity pins pid 0 to cpu63 at size 128 (line [$affline])" ;;
esac

# A CPU already off is not ours: skipped by the sweep and NOT brought
# back online by the restore.
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu1" "$root/sys/devices/system/cpu/cpu2"
printf '0\n' > "$root/sys/devices/system/cpu/cpu1/online"
printf '1\n' > "$root/sys/devices/system/cpu/cpu2/online"
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "an already-off cpu1 still refuses the returned jump"
if grep -qF "pa1qgo: cpu1 off" "$log"; then
    echo "go: FAIL: an already-off cpu1 was written" >&2; fail=1
else
    echo "go: pass: an already-off cpu1 is not written"
fi
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "0" ]
check $? "cpu1 stays off after the refusal (not ours to restore)"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu2/online")" = "1" ]
check $? "cpu2 restored after the refusal"

# An empty per-CPU state file is an unknown state: the sweep refuses
# and restores the CPUs it already powered off.
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu1" "$root/sys/devices/system/cpu/cpu2"
printf '1\n' > "$root/sys/devices/system/cpu/cpu1/online"
: > "$root/sys/devices/system/cpu/cpu2/online"
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "an empty cpu2 state refuses the sweep"
has "pa1qgo: cannot read /sys/devices/system/cpu/cpu2/online: empty" "empty state named"
cap_lines 0 "empty-state refusal loads nothing"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "1" ]
check $? "cpu1 restored after the empty-state refusal"

# A refused power-off write aborts the sweep and restores the rest.
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu1" "$root/sys/devices/system/cpu/cpu2"
printf '1\n' > "$root/sys/devices/system/cpu/cpu1/online"
printf '1\n' > "$root/sys/devices/system/cpu/cpu2/online"
chmod 400 "$root/sys/devices/system/cpu/cpu2/online"
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a refused cpu2 power-off aborts the sweep"
has "pa1qgo: cannot power off cpu2: Permission denied" "power-off refusal named with errno"
cap_lines 0 "power-off refusal loads nothing"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "1" ]
check $? "cpu1 restored after the power-off refusal"
chmod 644 "$root/sys/devices/system/cpu/cpu2/online"

# Round-8: a close failure on the cpu2 power-off write aborts the
# sweep and restores cpu2 (readback records it as ours first).
setup_root
for cpu in 1 2; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run FAKE_CLOSEFAIL_SUB="cpu2/online" "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "close-failed cpu2 power-off aborts the sweep"
has "pa1qgo: cannot power off cpu2: Input/output error" "close-failed power-off named"
cap_lines 0 "close-failed power-off loads nothing"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu2/online")" = "1" ]
check $? "cpu2 restored after the close-failed power-off"

# Round-8: the sweep reaches cpu63 (the last non-primary index).
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu63"
printf '1\n' > "$root/sys/devices/system/cpu/cpu63/online"
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a cpu63 sweep still refuses the returned jump"
has "pa1qgo: cpu63 off" "cpu63 powered off"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu63/online")" = "1" ]
check $? "cpu63 restored after the refusal"

# Round-8: an EINTR on the per-cpu state read is retried.
setup_root
for cpu in 1 2; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run FAKE_READ_FAULT="cpu1/online:eintr1" "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "an EINTR-retried sweep still refuses the returned jump"
has "pa1qgo: cpu1 off" "EINTR-retried cpu1 read powers off"

# Round-8: an aggregate that drifts mid-sweep refuses the jump and
# restores every CPU the sweep took (final verify, not just setup).
setup_root
for cpu in 1 2; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run FAKE_CPU_FLIP="0,3" "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a mid-sweep aggregate drift refuses the jump"
cap_lines 0 "aggregate drift loads nothing"
has "pa1qgo: still online: 0,3" "aggregate drift named in the final verify"
for cpu in 1 2; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu restored after the aggregate drift"
done

# --- round-6 pins: describe/read bounds, reclaim zero-write, meminfo
# prefix length, banner precedence, dry-run CPU gating, KO write
# retries/mode, ENOENT exception, kallsyms first match, restore
# status sense, vendor finit success -----------------------------------

# describe() must not halve its output buffer: a 120-char ctx still
# leaves room for " modules_disabled=0" in the failure line.
setup_root
head -c 120 /dev/zero | tr '\0' 'x' > "$root/proc/self/attr/current"
ctx120=$(head -c 120 /dev/zero | tr '\0' 'x')
go_run FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "a 120-char ctx load failure refuses"
has "ctx=$ctx120 modules_disabled=0" "a 120-char ctx is not truncated in the failure line"

# read_text must fill all but the NUL: a 127-char ctx (no newline)
# reads back whole, not one char short.
setup_root
head -c 127 /dev/zero | tr '\0' 'x' > "$root/proc/self/attr/current"
ctx127=$(head -c 127 /dev/zero | tr '\0' 'x')
go_run FAKE_FINIT_ERR=22 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "a 127-char ctx load failure refuses"
has "ctx=$ctx127 modules_disabled=0" "a 127-char ctx reads back whole"

# A zero-length write returns 0 from write(), which write_text must
# report as EIO, not ok.
setup_root
go_run FAKE_WRITE_FAULT=drop_caches:zero "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a zero-length drop_caches write still loads"
has "pa1qgo: reclaim: drop_caches Input/output error, compact_memory ok" "zero-length write reports EIO"

# The meminfo scan matches "MemAvailable:" (13 chars incl. colon):
# a MemAvailableFake line is not the real field.
setup_root
printf 'MemAvailableFake: 111 kB\n' >> "$root/proc/meminfo"
go_run "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a decoy MemAvailableFake line still loads"
if grep -qF "111 kB" "$log"; then
    echo "go: FAIL: the decoy MemAvailableFake value was printed" >&2; fail=1
else
    echo "go: pass: the decoy MemAvailableFake value is not printed"
fi
has "MemAvailable: 654321 kB" "the real MemAvailable field is printed"

# go+bar are exclusive, refused in validation before the offline sweep:
# no CPU is powered off and nothing loads (the module would refuse both
# only after offlining every other CPU).
setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run "$bin" --image "$image" --adt "$adt" --go --bar
expect_rc 2 "go+bar exits 2"
has "pa1qgo: --go and --bar are exclusive" "go+bar exclusivity message"
cap_lines 0 "go+bar loads nothing"
if grep -qF "cpu1 off" "$log"; then
    echo "go: FAIL: go+bar powered cpu1 off before refusing" >&2; fail=1
else
    echo "go: pass: go+bar powers no CPU off"
fi
for cpu in 1 2 3; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu untouched after the go+bar refusal"
done

# Dry runs never touch CPUs: no affinity pin, no power-off sweep.
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu1"
printf '1\n' > "$root/sys/devices/system/cpu/cpu1/online"
aff=$work/affinity
rm -f "$aff"
go_run FAKE_AFFINITY_FILE="$aff" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a dry run with cpu1 online still loads"
[ ! -e "$aff" ]
check $? "a dry run pins no affinity"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "1" ]
check $? "a dry run leaves cpu1 online"
if grep -qF "pa1qgo: cpu1 off" "$log"; then
    echo "go: FAIL: a dry run powered cpu1 off" >&2; fail=1
else
    echo "go: pass: a dry run does not power cpu1 off"
fi

# An EINTR on the KO write is retried by write_all: finit still loads.
setup_root
go_run FAKE_WRITE_FAULT="pa1q_handoff.ko:eintr1" "$bin" --image "$image" --adt "$adt"
expect_rc 0 "an EINTR during the KO write still loads"
cap_has "finit" "first load attempt is finit after the EINTR retry"

# The main KO writer creates the file 0644 regardless of umask.
setup_root
umask 0
go_run "$bin" --image "$image" --adt "$adt"
umask 022
expect_rc 0 "an umask-0 dry run loads"
[ "$(stat -c %a "$root/data/local/tmp/pa1q_handoff.ko")" = "644" ]
check $? "the KO is mode 644 under umask 0"

# init_module ENOENT is terminal like finit ENOENT: no vendor attempt.
setup_root
go_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=2 "$bin" --image "$image" --adt "$adt"
expect_rc 1 "finit EPERM + init ENOENT refuses"
cap_lines 2 "init ENOENT makes no vendor attempt"
has "No such file or directory (2)" "init ENOENT is reported by name"

# Kallsyms duplicates: the first trans_pgd_idmap_page line wins.
setup_root
printf 'ffff000080000000 T trans_pgd_idmap_page\n' > "$root/proc/kallsyms"
printf 'ffff000080009999 T trans_pgd_idmap_page\n' >> "$root/proc/kallsyms"
printf 'ffff000080001000 T dcache_clean_inval_poc\n' >> "$root/proc/kallsyms"
printf 'ffff000080002000 T font_vga_8x16\n' >> "$root/proc/kallsyms"
printf 'ffff000080003000 T get_random_bytes\n' >> "$root/proc/kallsyms"
go_run "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a duplicated idmap symbol still loads"
has "idmap ffff000080000000 clean" "the first idmap address wins"

# A successful restore prints nothing: "could not bring cpuN back"
# appears only when the online write actually failed.
setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a cpu1-3 sweep still refuses the returned jump"
if grep -qF "could not bring" "$log"; then
    echo "go: FAIL: a successful restore reported a failure" >&2; fail=1
else
    echo "go: pass: a successful restore says nothing"
fi

# The vendor child's finit succeeds on its second try (FAKE_FINIT_FAILS=1
# fails only the first): the load reports success, not the init errno.
setup_root
go_run FAKE_FINIT_ERR=1 FAKE_FINIT_FAILS=1 FAKE_INIT_ERR=1 \
    "$bin" --image "$image" --adt "$adt"
expect_rc 0 "a vendor finit retry success loads"
cap_lines 3 "init, vendor finit, vendor success all captured"
has "pa1qgo: module loaded" "vendor success is reported loaded"

# --- Linux Milestone-1 pins: loader-side validation, load refused ---
# handoff.c has no linux/dtb parameters yet, so a validated payload
# refuses before the banner, the sweep and any load; malformed shapes
# refuse rc2 by name. XNU mode is untouched (pins above and below).

setup_root
go_run "$bin" --image "$machoimg" --linux
expect_rc 2 "linux mode refuses an XNU macho image"
has "is an XNU macho" "macho refusal names the shape"
cap_lines 0 "macho refusal loads nothing"

setup_root
go_run "$bin" --image "$linuximg" --linux
expect_rc 2 "a raw linux Image without --dtb refuses"
has "--linux needs --dtb FILE" "raw-image dtb refusal"

setup_root
go_run "$bin" --image "$linuximg" --dtb "$gooddtb" --linux --adt "$adt"
expect_rc 2 "linux mode refuses --adt"
has "--adt names an XNU tree" "adt refusal"

setup_root
go_run "$bin" --image "$linuximg" --dtb "$gooddtb" --linux --bar --fb 0xa1500000
expect_rc 2 "linux mode refuses --bar"
has "--linux and --bar are exclusive" "bar refusal"

setup_root
go_run "$bin" --image "$linuximg" --dtb "$gooddtb" --linux --fb 0xa1500000
expect_rc 2 "linux mode refuses framebuffer arguments"
has "takes no framebuffer arguments" "fb refusal"

setup_root
go_run "$bin" --image "$linuximg" --dtb "$gooddtb" --linux --cmdline "linux"
expect_rc 2 "linux mode refuses --cmdline"
has "--cmdline is XNU boot-args" "cmdline refusal"

setup_root
go_run "$bin" --image "$linuximg" --dtb "$baddtb" --linux
expect_rc 2 "a bad-magic DTB refuses"
has "is not an FDT (bad magic)" "dtb magic refusal"

setup_root
go_run "$bin" --image "$linuximg" --dtb "$truncdtb" --linux
expect_rc 2 "an FDT totalsize past its file refuses"
has "FDT totalsize" "dtb totalsize refusal"

setup_root
for cpu in 1 2; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
aff=$work/affinity
rm -f "$aff"
go_run FAKE_AFFINITY_FILE="$aff" "$bin" --image "$linuximg" --dtb "$gooddtb" --linux --go
expect_rc 1 "a validated linux payload still refuses to load"
has "linux payload ok: raw arm64 Image" "raw linux summary line"
has "no linux/dtb parameters yet" "linux unsupported refusal"
cap_lines 0 "linux refusal loads nothing"
[ ! -e "$aff" ]
check $? "linux refusal pins no affinity (no sweep)"
for cpu in 1 2; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu untouched after the linux refusal"
done

setup_root
go_run "$bin" --image "$packed" --dtb "$gooddtb" --linux
expect_rc 2 "a packed blob refuses a separate --dtb"
has "DTB is inside the PA1QLIN1 blob" "packed dtb refusal"

setup_root
go_run "$bin" --image "$packed" --linux --go
expect_rc 1 "a packed linux payload still refuses to load"
has "linux packed payload ok" "packed summary line"
has "no linux/dtb parameters yet" "packed unsupported refusal"
cap_lines 0 "packed linux refusal loads nothing"

setup_root
go_run "$bin" --image "$packedbad" --linux
expect_rc 2 "a packed blob claiming past its file refuses"
has "outside the" "packed range refusal"
cap_lines 0 "packed range refusal loads nothing"

setup_root
go_run "$bin" --image "$image" --adt "$adt" --dtb "$gooddtb"
expect_rc 2 "--dtb without --linux refuses"
has "--dtb needs --linux" "dtb-without-linux refusal"
cap_lines 0 "dtb-without-linux loads nothing"

# --- round-7 pins: bar rerun census, aggregate shapes, hotplug races ---

# Barpath census: a first --bar leaves the module loaded (init returns
# 0, module stays until rmmod), so a standalone --bar rerun hits the
# same is_loaded refusal as dry/go, before the banner and before any
# load: no second paint, no double init. The fix for a repaint is an
# operator rmmod, never a loader-side unload of a module this process
# did not load.
setup_root
: > "$root/.module-loaded"
go_run "$bin" --image "$image" --adt "$adt" --bar --kick --fb 0xa1500000
expect_rc 1 "a --bar rerun with the module loaded refuses"
has "pa1q_handoff is already loaded; rmmod it first" "bar-rerun refusal message"
cap_lines 0 "bar rerun loads nothing (no double paint)"
if grep -qF ", bar only" "$log"; then
    echo "go: FAIL: a refused bar rerun printed the bar banner" >&2; fail=1
else
    echo "go: pass: a refused bar rerun prints no banner"
fi

# --go with the module loaded refuses before the offline sweep: no
# affinity pin, no CPU powered off, nothing loaded (the loader-rerun
# path through run.sh sees exactly this rc1).
setup_root
for cpu in 1 2 3; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
: > "$root/.module-loaded"
aff=$work/affinity
rm -f "$aff"
go_run FAKE_AFFINITY_FILE="$aff" "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a --go rerun with the module loaded refuses"
has "pa1q_handoff is already loaded; rmmod it first" "go-rerun refusal message"
cap_lines 0 "go rerun loads nothing"
[ ! -e "$aff" ]
check $? "go rerun pins no affinity (refusal precedes the sweep)"
for cpu in 1 2 3; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu untouched after the go-rerun refusal"
done

# An empty aggregate online file parses as no primary: the sweep
# refuses before pinning or writing anything.
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu1"
printf '1\n' > "$root/sys/devices/system/cpu/cpu1/online"
: > "$root/sys/devices/system/cpu/online"
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "an empty aggregate online file refuses the sweep"
has "pa1qgo: cannot parse /sys/devices/system/cpu/online ()" "empty aggregate named as unparseable"
cap_lines 0 "empty-aggregate refusal loads nothing"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "1" ]
check $? "cpu1 untouched after the empty-aggregate refusal"

# Per-CPU state without the trailing newline (a write-shaped file):
# '1' reads online and is swept, '0' reads off and is left alone.
setup_root
mkdir -p "$root/sys/devices/system/cpu/cpu1" "$root/sys/devices/system/cpu/cpu2"
printf '1' > "$root/sys/devices/system/cpu/cpu1/online"
printf '0' > "$root/sys/devices/system/cpu/cpu2/online"
go_run "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a no-newline sweep still refuses the returned jump"
has "pa1qgo: cpu1 off" "no-newline '1' cpu1 is powered off"
if grep -qF "pa1qgo: cpu2 off" "$log"; then
    echo "go: FAIL: a no-newline '0' cpu2 was powered off" >&2; fail=1
else
    echo "go: pass: a no-newline '0' cpu2 is not written"
fi
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "1" ]
check $? "cpu1 restored after the no-newline sweep refusal"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu2/online")" = "0" ]
check $? "cpu2 stays off (never ours) after the no-newline sweep"

# A per-CPU write the kernel accepts but does not apply (FAKE_CPU_LIE):
# the loader believes each write and records the CPUs, so only the
# final aggregate verify sees them still online and refuses.
setup_root
for cpu in 1 2; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run FAKE_CPU_LIE=1 "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a lied-to power-off sweep refuses at the aggregate verify"
has "pa1qgo: cpu1 off" "lied cpu1 write is believed by the sweep"
has "pa1qgo: cpu2 off" "lied cpu2 write is believed by the sweep"
has "pa1qgo: still online: 0-2" "aggregate verify names the still-online CPUs"
cap_lines 0 "lied-write refusal loads nothing"
for cpu in 1 2; do
    [ "$(head -c 1 "$root/sys/devices/system/cpu/cpu$cpu/online")" = "1" ]
    check $? "cpu$cpu online after the lied-write refusal"
done

# Hotplug removal mid-sweep (FAKE_CPU_VANISH): cpu2's online file
# vanishes after cpu1's write. The sweep skips the vanished CPU as
# "no such CPU", but the aggregate still names it, so the final
# verify refuses and restores cpu1.
setup_root
for cpu in 1 2; do
    mkdir -p "$root/sys/devices/system/cpu/cpu$cpu"
    printf '1\n' > "$root/sys/devices/system/cpu/cpu$cpu/online"
done
go_run FAKE_CPU_VANISH=cpu2 "$bin" --image "$image" --adt "$adt" --go
expect_rc 1 "a cpu vanishing mid-sweep refuses at the aggregate verify"
has "pa1qgo: still online: 0,2" "vanished cpu2 named by the stale aggregate"
cap_lines 0 "vanish refusal loads nothing"
[ ! -e "$root/sys/devices/system/cpu/cpu2/online" ]
check $? "cpu2 online file vanished mid-sweep"
[ "$(head -c 1 "$root/sys/devices/system/cpu/cpu1/online")" = "1" ]
check $? "cpu1 restored after the vanish refusal"

if [ "$fail" -eq 0 ]; then
    rm -rf "$work"
    echo "go: PASS"
else
    echo "go: FAIL (kept $work)" >&2
fi
exit $fail
