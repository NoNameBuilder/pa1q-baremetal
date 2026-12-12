#!/bin/sh
# Host driver for load.c (pa1qload): builds it with test-fakes.c (--wrap
# syscall/open/fopen/stat/sched_setaffinity/execve/fork) and a scratch
# KO_PATH, so the four-step load ladder (finit, init_module, setcon
# vendor finit, exec insmod), the errname goldens, the kernel-log dump
# and the verdict/exit-code mapping all run on the host without ever
# asking the host kernel to load a module. Needs a host C compiler
# (CC, defaults to cc) only: no phone, no NDK, no QEMU.
#
#   ./test-load.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
cc=${CC:-cc}
out=${OUT:-"$here/out"}
work=$out/test-load-work
fail=0
rm -rf "$work"
mkdir -p "$work/ko"

bin=$work/pa1qload-test
kop=$work/ko/pa1q_el1.ko
if ! "$cc" -O2 -Wall -Wextra -Werror -U_FORTIFY_SOURCE \
        -D_FORTIFY_SOURCE=0 \
        -DKO_PATH="\"$kop\"" -o "$bin" "$here/load.c" \
        "$here/test-fakes.c" \
        -Wl,--wrap=syscall,--wrap=open,--wrap=fopen,--wrap=stat,\
--wrap=sched_setaffinity,--wrap=execve,--wrap=fstat,--wrap=close,\
--wrap=mmap,--wrap=write,--wrap=read,--wrap=getuid,--wrap=geteuid,\
--wrap=fork \
    2> "$work/build.log"; then
    echo "load: FAIL: host build of load.c failed" >&2
    cat "$work/build.log" >&2
    exit 1
fi

root=$work/root
log=$work/log
capture=$root/capture
rc=0

setup_root() {
    rm -rf "$root"
    mkdir -p "$root/proc/self/attr" "$root/proc/sys/kernel" \
        "$root/sys/fs/selinux" "$root/sys/devices/system/cpu"
    printf 'testctx\n' > "$root/proc/self/attr/current"
    : > "$root/proc/self/attr/exec"
    printf '1\n' > "$root/sys/fs/selinux/enforce"
    printf '0\n' > "$root/proc/sys/kernel/modules_disabled"
    printf '0\n' > "$root/sys/devices/system/cpu/online"
    rm -f "$kop"
}

# load_run [NAME=value ...] -- runs $bin with the fake root; sets $rc, $log.
load_run() {
    rc=0
    env FAKE_ROOT="$root" FAKE_CAPTURE="$capture" "$@" \
        > "$log" 2>&1 || rc=$?
}

check() { # check <condition-rc> <name>
    if [ "$1" -eq 0 ]; then
        echo "load: pass: $2"
    else
        echo "load: FAIL: $2" >&2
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

cap_lines() { # cap_lines <n> <name>
    n=0
    [ -f "$capture" ] && n=$(wc -l < "$capture")
    [ "$n" -eq "$1" ]
    check $? "$2 (capture lines=$n want $1)"
}

cap_order() { # cap_order <kinds> <name>: capture line prefixes in order
    kinds=$1; name=$2
    got=""
    if [ -f "$capture" ]; then
        got=$(sed 's/ .*//' "$capture" | tr '\n' ' ')
    fi
    want="$kinds "
    [ "$got" = "$want" ]
    check $? "$name (got [$got] want [$want])"
}

setup_root

# --- preloaded and straight success ---------------------------------------

setup_root
: > "$root/.module-loaded"
load_run "$bin"
expect_rc 0 "an already-loaded module exits 0 without probing"
has "module pa1q_el1 already loaded: yes" "preloaded line"
has "RESULT: module loading already works on this boot" "preloaded verdict"
cap_lines 0 "preloaded run makes no syscall attempt"

setup_root
load_run "$bin"
expect_rc 0 "finit success exits 0"
has "    -> 0 OK" "finit success line"
has "MODULE INJECTION WORKS (finit_module, current context)" "finit success verdict"
has "delete_module -> 0 OK" "module unloaded afterwards"
cap_order "finit delete" "finit then delete, nothing else"
first=$(sed -n '1p' "$capture")
[ "$first" = "finit accmode=0 params= flags=0" ]
check $? "finit fd is read-only with empty params and zero flags (line [$first])"
second=$(sed -n '2p' "$capture")
[ "$second" = "delete name=pa1q_el1 flags=2048" ]
check $? "delete_module names the module nonblocking (line [$second])"

setup_root
load_run FAKE_DELETE_ERR=16 "$bin"
expect_rc 0 "a failed unload still exits 0 (the load worked)"
has "delete_module -> -1 Device or resource busy" "delete failure line"
has "WARNING: still loaded; reboot clears it" "still-loaded warning"
has "MODULE INJECTION WORKS (finit_module, current context)" "still-loaded verdict"

# --- ladder steps and errname goldens -------------------------------------

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_FINIT_FAILS=1 "$bin"
expect_rc 0 "init_module success after finit EPERM exits 0"
has "    -> 1 EPERM (permission / DEFEX / SELinux / caps)" "step 1 EPERM golden"
has "MODULE INJECTION WORKS (init_module, current context)" "init_module verdict"
cap_order "finit init delete" "finit, init, delete in order"
first=$(sed -n '1p' "$capture")
[ "$first" = "finit accmode=0 params= flags=0" ]
check $? "init-path finit line exact (line [$first])"
second=$(sed -n '2p' "$capture")
want_head=$(od -An -tx1 -N16 "$kop" | tr -d ' \n')
[ "$second" = "init len=$(wc -c < "$kop" | tr -d ' ') params= head=$want_head" ]
check $? "init_module carries the embedded image length, empty params and image head (line [$second])"

goldens() { # <errno> <errname text>
    setup_root
    load_run FAKE_FINIT_ERR="$1" FAKE_FINIT_FAILS=1 "$bin"
    has "    -> $1 $2" "errname golden for errno $1"
}

goldens 1 "EPERM (permission / DEFEX / SELinux / caps)"
goldens 13 "EACCES (permission)"
goldens 8 "ENOEXEC (bad image / vermagic)"
goldens 129 "EKEYREJECTED (signature)"
goldens 17 "EEXIST (already loaded)"
goldens 22 "EINVAL"
goldens 9 "EBADF"
goldens 12 "ENOMEM"
goldens 2 "ENOENT"
goldens 5 "EIO (insmod child failed; its own error is above)"
goldens 38 "ENOSYS (no syscall support)"
goldens 95 "EOPNOTSUPP"
goldens 999 "other"

# Step 2 (init_module) names its errno through the same errname table;
# the goldens above only exercise the step-1 finit line.
goldens2() { # <errno> <errname text>
    setup_root
    load_run FAKE_FINIT_ERR=1 FAKE_FINIT_FAILS=1 FAKE_INIT_ERR="$1" "$bin"
    has "    -> $1 $2" "errname golden at step 2 for errno $1"
    expect_rc 0 "step-2 errno $1 still reaches the vendor finit step"
}
goldens2 13 "EACCES (permission)"
goldens2 2 "ENOENT"
goldens2 38 "ENOSYS (no syscall support)"
goldens2 8 "ENOEXEC (bad image / vermagic)"
goldens2 129 "EKEYREJECTED (signature)"
goldens2 17 "EEXIST (already loaded)"
goldens2 95 "EOPNOTSUPP"
goldens2 999 "other"

# --- vendor finit and exec-insmod steps ------------------------------------

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_FINIT_FAILS=1 FAKE_INIT_ERR=1 "$bin"
expect_rc 0 "vendor-context finit success exits 0"
has "MODULE INJECTION WORKS (finit_module as vendor_modprobe)" "vendor finit verdict"
cap_order "finit init finit delete" "vendor finit is the third attempt"

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 \
    FAKE_SYSCALL_FILE="$work/syscalls" "$bin"
expect_rc 0 "exec-insmod success exits 0"
has "MODULE INJECTION WORKS (insmod as vendor_modprobe)" "insmod verdict"
cap_order "finit init finit delete" "insmod success unloads by name afterwards"
execline=$(sed -n '1p' "$work/syscalls")
[ "$execline" = "exec path=/vendor/bin/insmod argv=/vendor/bin/insmod,$kop envp=PATH=/system/bin:/vendor/bin" ]
check $? "execve carries the vendor insmod path, KO and PATH envp (line [$execline])"

# An insmod flooding stdout past a pipe buffer (200 KiB of xs) must not
# deadlock the parent's wait: the child is drained while it runs and
# its tail replayed, so the run completes and the verdict lands.
setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 FAKE_INSMOD_FLOOD=1 "$bin"
expect_rc 0 "a flooding insmod does not deadlock step 4"
has "MODULE INJECTION WORKS (insmod as vendor_modprobe)" "flooding insmod still loads"
grep -q 'xxxxxxxx' "$log"
check $? "the flooding insmod's tail is replayed to the loader output"

setup_root
rm -f "$work/syscalls"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 FAKE_INSMOD_FAILS=1 \
    FAKE_SYSCALL_FILE="$work/syscalls" "$bin"
expect_rc 0 "exec-insmod succeeds on the /system/bin retry after ENOENT"
has "MODULE INJECTION WORKS (insmod as vendor_modprobe)" "insmod retry verdict"
pipeexecs=$(grep -c '^exec ' "$work/syscalls")
[ "$pipeexecs" = 2 ]
check $? "ENOENT on the vendor insmod retries exactly once (execs=$pipeexecs)"
execline=$(sed -n '2p' "$work/syscalls")
[ "$execline" = "exec path=/system/bin/insmod argv=/system/bin/insmod,$kop envp=PATH=/system/bin:/vendor/bin" ]
check $? "the retry uses the /system/bin insmod (line [$execline])"

setup_root
rm -f "$work/syscalls"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 FAKE_INSMOD_FAILS=1 \
    FAKE_INSMOD_ERRNO=13 FAKE_SYSCALL_FILE="$work/syscalls" "$bin"
expect_rc 1 "a non-ENOENT exec failure does not retry"
has "    exec /vendor/bin/insmod: Permission denied" "non-ENOENT exec failure is named on the vendor path"
pipeexecs=$(grep -c '^exec ' "$work/syscalls")
[ "$pipeexecs" = 1 ]
check $? "EACCES on the vendor insmod makes no second attempt (execs=$pipeexecs)"

setup_root
rm -f "$work/syscalls"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=13 \
    FAKE_SYSCALL_FILE="$work/syscalls" "$bin"
expect_rc 1 "every step refused exits 1"
has "[4] exec insmod with exec transition" "step 4 reached"
has "    -> failed (ENOENT)" "insmod child errno ENOENT named, not collapsed"
pipeexecs=$(grep -c '^exec ' "$work/syscalls")
[ "$pipeexecs" = 2 ]
check $? "both insmod paths are attempted before the refusal (execs=$pipeexecs)"
grep -qF "exec path=/system/bin/insmod" "$work/syscalls"
check $? "the /system/bin insmod fallback is attempted second"
has "MODULE INJECTION BLOCKED before init: EPERM (permission / DEFEX / SELinux / caps)" "blocked verdict names the first errno"
has "    exec /system/bin/insmod: No such file or directory" "both-fail run names the /system/bin insmod in its exec errno line"
has "klog: unavailable (syslog=-1 errno=1)" "syslog EPERM is named when no log is served"
cap_order "finit init finit" "blocked run never deletes"

setup_root
load_run FAKE_LIE=1 "$bin"
expect_rc 1 "syscall success without a live module exits 1"
has "syscall returned success but no /sys/module/pa1q_el1" "not-loaded success is called unexpected"
has "MODULE INJECTION BLOCKED before init: EPERM (permission / DEFEX / SELinux / caps)" "not-loaded success verdict is BLOCKED"
cap_order "finit" "not-loaded success attempts no delete"

setup_root
rm -f "$root/proc/self/attr/exec"
mkdir "$root/proc/self/attr/exec"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "an unwritable attr/exec still exits 1"
has "attr/exec setcon failed: Is a directory" "attr/exec failure names its errno"

# The vendor finit child's own errno line: step 1 and step 3 both
# print "-> 13 EACCES" (step 2 is init EPERM), twice, then step 4 runs.
setup_root
load_run FAKE_FINIT_ERR=13 FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "vendor finit child errno still exits 1"
n13=$(grep -cF '    -> 13 EACCES (permission)' "$log")
[ "$n13" = 2 ]
check $? "finit errno prints at step 1 and in the vendor child (count=$n13)"
has "MODULE INJECTION BLOCKED before init: EACCES (permission)" "blocked verdict names the step-1 finit errno"
cap_order "finit init finit" "vendor child makes the third finit attempt"

# A failing setcon (attr/current write) in the step-3 child: no finit
# attempt is made there, the failure is named, and step 4 still runs.
setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_WRITE_FAULT="attr/current:fail" "$bin"
expect_rc 1 "a failing setcon still exits 1"
has "    setcon failed: Input/output error" "setcon failure names its errno"
has "[4] exec insmod with exec transition" "setcon failure falls through to step 4"
cap_lines 2 "setcon failure makes no vendor finit attempt"

# A failing close of the attr/exec fd: write_file reports it, the child
# setup fails with that EIO, and insmod never execs.
setup_root
rm -f "$work/syscalls"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 \
    FAKE_CLOSEFAIL_SUB="attr/exec" FAKE_SYSCALL_FILE="$work/syscalls" "$bin"
expect_rc 1 "a failing attr/exec close refuses the insmod step"
has "    attr/exec setcon failed: Input/output error" "attr/exec close failure names its errno"
has "    -> failed (EIO (insmod child failed; its own error is above))" "attr/exec close failure surfaces as step-4 EIO"
grep -qF "exec path=" "$work/syscalls" 2>/dev/null; [ $? -ne 0 ]
check $? "attr/exec close failure never execs insmod"

# The error-pipe read EINTRs once: the retry still delivers the
# child's ENOENT, not a collapsed EIO.
setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=13 FAKE_PIPE_READ_EINTR=1 "$bin"
expect_rc 1 "pipe-read EINTR run still exits 1"
has "    -> failed (ENOENT)" "child errno survives a pipe-read EINTR"

# The insmod child dies by signal, and (separately) exits nonzero
# without writing the pipe: both read back as step-4 EIO.
setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_SIGNAL=9 "$bin"
expect_rc 1 "a signalled insmod child exits 1"
has "    -> failed (EIO (insmod child failed; its own error is above))" "signalled insmod child reads back as EIO"
cap_order "finit init finit" "signalled insmod child attempts no delete"

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_EXIT=3 "$bin"
expect_rc 1 "a nonzero-exit insmod child exits 1"
has "    -> failed (EIO (insmod child failed; its own error is above))" "nonzero-exit insmod child reads back as EIO"

# The insmod child dies by signal AFTER the module loaded (marker set
# first): step 4 keys on module_loaded(), so this still works and is
# cleaned up -- the contrast with the signal-before-marker case above.
setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_SIGNAL_AFTER_LOAD=1 "$bin"
expect_rc 0 "a signal after insmod load still exits 0"
has "    -> 5 EIO (insmod child failed; its own error is above) (module loaded anyway)" "signalled-after-load insmod line"
has "MODULE INJECTION WORKS (insmod as vendor_modprobe)" "signalled-after-load verdict"
has "delete_module -> 0 OK" "signalled-after-load module unloaded afterwards"
cap_order "finit init finit delete" "signalled-after-load insmod then delete"

# Step-3 fork failure: no vendor finit attempt, no setcon, step 4 still
# runs, and the verdict is driven by the earlier rungs' errno.
setup_root
rm -f "$work/syscalls"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_STEP3_FORK_FAIL=1 \
    FAKE_SYSCALL_FILE="$work/syscalls" "$bin"
expect_rc 1 "step-3 fork failure exits 1"
has "    fork failed: Resource temporarily unavailable" "step-3 fork failure line"
has "[4] exec insmod with exec transition" "step-3 fork failure falls through to step 4"
pipeexecs=$(grep -c '^exec ' "$work/syscalls")
[ "$pipeexecs" = 2 ]
check $? "step-3 fork failure leaves the step-4 fork working (execs=$pipeexecs)"
rm -f "$work/syscalls"
has "MODULE INJECTION BLOCKED before init: EPERM (permission / DEFEX / SELinux / caps)" "step-3 fork failure verdict keys on the step-1 errno"
cap_order "finit init" "step-3 fork failure makes no vendor finit attempt"
[ "$(cat "$root/proc/self/attr/current")" = "testctx" ]
check $? "step-3 fork failure never runs setcon"

# Step-3 child killed by signal at its finit attempt (after setcon,
# before the marker): named by signal number, step 4 still runs, and
# the verdict is driven by the earlier rungs' errno.
setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_STEP3_SIGNAL=9 "$bin"
expect_rc 1 "a signalled vendor finit child exits 1"
has "    vendor finit child killed by signal 9" "signalled vendor finit line"
has "[4] exec insmod with exec transition" "signalled vendor finit falls through to step 4"
has "MODULE INJECTION BLOCKED before init: EPERM (permission / DEFEX / SELinux / caps)" "signalled vendor finit verdict keys on the step-1 errno"
cap_order "finit init finit" "signalled vendor finit attempt is captured, no delete"
[ "$(cat "$root/proc/self/attr/current")" = "u:r:vendor_modprobe:s0" ]
check $? "vendor finit child setcon ran before the signal"

# A signal killing the loader while the step-3 child sits at its
# setcon write must not orphan the child into loading after the
# abort: PDEATHSIG takes the child with the parent (the go.c vendor
# child has the same guard). FAKE_VENDOR_SLEEP holds the child after
# the step-1/step-2 captures, before its finit; kill in that window,
# settle past the sleep, and no third capture line nor marker may
# appear. Before the guard the orphan finit landed the module.
setup_root
env FAKE_ROOT="$root" FAKE_CAPTURE="$capture" FAKE_FINIT_ERR=1 \
    FAKE_FINIT_FAILS=1 FAKE_INIT_ERR=1 FAKE_VENDOR_SLEEP=1 \
    "$bin" > "$log" 2>&1 &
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
check $? "a SIGTERM during step 3 exits 143 (rc=$orphan_rc)"
cap_lines 2 "the orphaned step-3 child never reaches finit after parent death"
[ ! -e "$root/.module-loaded" ]
check $? "the orphaned step-3 child loads nothing after parent death"

# Same parent-death orphan guard at the step-4 exec boundary: the
# insmod child sits in its (faked) execve when the loader is killed;
# PDEATHSIG must take it before the marker lands.
setup_root
rm -f "$work/syscalls"
env FAKE_ROOT="$root" FAKE_CAPTURE="$capture" FAKE_FINIT_ERR=1 \
    FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 FAKE_INSMOD_SLEEP=1 \
    FAKE_SYSCALL_FILE="$work/syscalls" \
    "$bin" > "$log" 2>&1 &
orphan_pid=$!
tries=0
while [ "$tries" -lt 100 ]; do
    [ -f "$work/syscalls" ] && grep -q '^exec ' "$work/syscalls" && break
    sleep 0.05
    tries=$((tries + 1))
done
kill -TERM "$orphan_pid"
wait "$orphan_pid"
orphan_rc=$?
sleep 4
[ "$orphan_rc" -eq 143 ]
check $? "a SIGTERM during step 4 exits 143 (rc=$orphan_rc)"
[ ! -e "$root/.module-loaded" ]
check $? "the orphaned insmod child loads nothing after parent death"
rm -f "$work/syscalls"

# --- write_ko symlink pin ---------------------------------------------------

setup_root
printf 'keepme' > "$work/target.txt"
ln -s "$work/target.txt" "$kop"
load_run FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "a symlinked KO_PATH refuses in write_ko"
has "cannot create $kop: Too many levels of symbolic links" "write_ko symlink refusal"
[ "$(cat "$work/target.txt")" = "keepme" ]
check $? "write_ko symlink target is untouched"
cap_lines 1 "write_ko refusal attempts only init_module"
rm -f "$kop"

setup_root
mkfifo "$kop"
load_run FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "a FIFO KO_PATH refuses in write_ko"
has "cannot prepare $kop: not a regular file" "FIFO refusal named"
cap_lines 1 "FIFO refusal attempts only init_module"
rm -f "$kop"

setup_root
printf 'swapcontent-of-a-different-size' > "$root/swap.ko"
load_run FAKE_KO_SWAP=1 FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "a swapped reopen refuses in write_ko"
has "cannot reopen $kop read-only as written: Input/output error" "reopen mismatch reports EIO, not stale errno"
cap_lines 1 "reopen mismatch attempts only init_module"
rm -f "$kop"

setup_root
printf 'swapcontent-of-a-different-size' > "$root/swap.ko"
load_run FAKE_KO_SWAP_LATE=1 FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "a KO swapped after the pin refuses at the insmod step"
has "$kop contents unreadable or differ from the embedded image" "insmod content mismatch named"
has "    -> failed (EIO (insmod child failed; its own error is above))" "content mismatch surfaces as step-4 EIO"
cap_order "finit init finit" "content mismatch attempts no delete"
! grep -qF "exec path=/vendor/bin/insmod" "$work/syscalls"
check $? "content mismatch never execs insmod"
rm -f "$kop"

# A FIFO swapped in after the pin: ko_path_matches opens O_NONBLOCK
# and refuses on fstat (not a regular file) instead of blocking.
setup_root
rm -f "$work/syscalls"
mkfifo "$root/swap.ko"
load_run FAKE_KO_SWAP_LATE=1 FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 \
    FAKE_SYSCALL_FILE="$work/syscalls" "$bin"
expect_rc 1 "a FIFO KO swapped after the pin refuses at the insmod step"
has "$kop contents unreadable or differ from the embedded image" "insmod FIFO mismatch named as unreadable contents"
has "    -> failed (EIO (insmod child failed; its own error is above))" "FIFO mismatch surfaces as step-4 EIO"
cap_order "finit init finit" "FIFO mismatch attempts no delete"
! grep -qF "exec path=/vendor/bin/insmod" "$work/syscalls"
check $? "FIFO mismatch never execs insmod"
rm -f "$kop"

# --- write-loop faults ----------------------------------------------------------

setup_root
load_run "$bin"
want_size=$(wc -c < "$kop" | tr -d ' ')
want_sha=$(sha256sum "$kop" | cut -d' ' -f1)

# Round-8: the KO writer truncates (a longer pre-existing file does
# not keep its tail).
setup_root
head -c 50000 /dev/zero | tr '\0' 'X' > "$kop"
load_run "$bin"
expect_rc 0 "a pre-existing longer KO file is truncated and still loads"
[ "$(wc -c < "$kop" | tr -d ' ')" = "$want_size" ]
check $? "truncated KO has exact image size"
[ "$(sha256sum "$kop" | cut -d' ' -f1)" = "$want_sha" ]
check $? "truncated KO has exact image bytes"

setup_root
load_run FAKE_WRITE_FAULT="pa1q_el1.ko:partial" "$bin"
expect_rc 0 "one-byte partial KO writes still load (loop advances)"
[ "$(wc -c < "$kop" | tr -d ' ')" = "$want_size" ]
check $? "partial writes produce the full image"
[ "$(sha256sum "$kop" | cut -d' ' -f1)" = "$want_sha" ]
check $? "partial writes produce the exact image bytes"

setup_root
load_run FAKE_WRITE_FAULT="pa1q_el1.ko:eintr1" "$bin"
expect_rc 0 "an EINTR during the KO write is retried"
[ "$(wc -c < "$kop" | tr -d ' ')" = "$want_size" ]
check $? "the EINTR-retried write produces the full image"
[ "$(sha256sum "$kop" | cut -d' ' -f1)" = "$want_sha" ]
check $? "the EINTR-retried write produces the exact image bytes"

setup_root
load_run FAKE_WRITE_FAULT="pa1q_el1.ko:fail" "$bin"
expect_rc 0 "a failing KO write still loads via init_module"
has "short write to $kop (Input/output error)" "KO write failure is named"
has "MODULE INJECTION WORKS (init_module, current context)" "write-fail init_module verdict"
cap_order "init delete" "write-fail reaches init_module, skipping file rungs 1/3/4"
rm -f "$kop"

setup_root
load_run FAKE_WRITE_FAULT="pa1q_el1.ko:zero" FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "a zero-byte KO write with init_module refused exits 1"
has "short write to $kop (Input/output error)" "zero-byte KO write maps to EIO"
cap_lines 1 "zero-byte KO write attempts only init_module"
rm -f "$kop"

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 \
    FAKE_WRITE_FAULT="attr/exec:eintr1" "$bin"
expect_rc 0 "an EINTR on attr/exec is retried by write_file"
has "MODULE INJECTION WORKS (insmod as vendor_modprobe)" "EINTR-retried attr/exec reaches insmod"

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 \
    FAKE_WRITE_FAULT="attr/exec:fail" "$bin"
expect_rc 1 "a failing attr/exec write refuses the insmod step"
has "attr/exec setcon failed: Input/output error" "attr/exec write failure names its errno"
has "    -> failed (EIO (insmod child failed; its own error is above))" "attr/exec failure surfaces as step-4 EIO"

setup_root
load_run FAKE_READ_FAULT="attr/current:partial" "$bin"
expect_rc 0 "one-byte partial attr/current reads still load"
has "selinux ctx: testctx" "partial attr/current read assembles the ctx line"

setup_root
load_run FAKE_READ_FAULT="attr/current:eintr1" "$bin"
expect_rc 0 "an EINTR during the attr/current read is retried"
has "selinux ctx: testctx" "EINTR-retried attr/current read assembles the ctx line"

setup_root
load_run FAKE_READ_FAULT="attr/current:fail" "$bin"
expect_rc 0 "a failing attr/current read does not stop the probe"
grep -qF "selinux ctx:" "$log"; [ $? -ne 0 ]
check $? "a failing attr/current read prints no ctx line (error is not EOF)"

# The enforce line: read_file trims CRLF, and a missing enforce file
# prints nothing (the >= 0 gate), unlike the ctx line above.
setup_root
printf '1\r\n' > "$root/sys/fs/selinux/enforce"
load_run "$bin"
expect_rc 0 "a CRLF enforce fixture still loads"
grep -qxF "selinux enforce: 1" "$log"
check $? "enforce line reads trimmed value (exact line, no stray CR)"
grep -qxF "modules_disabled: 0" "$log"
check $? "modules_disabled line reads trimmed value (exact line)"

setup_root
rm -f "$root/sys/fs/selinux/enforce" "$root/proc/sys/kernel/modules_disabled"
load_run "$bin"
expect_rc 0 "missing enforce and modules_disabled files still load"
grep -qF "selinux enforce:" "$log"; [ $? -ne 0 ]
check $? "a missing enforce file prints no enforce line"
grep -qF "modules_disabled:" "$log"; [ $? -ne 0 ]
check $? "a missing modules_disabled file prints no modules_disabled line"

# uname and uid/euid lines, with distinct fake ids so a swapped
# print is visible.
setup_root
load_run FAKE_UID=1000 FAKE_EUID=2000 "$bin"
expect_rc 0 "uid/euid fixture still loads"
has "uname: Linux" "uname line prints"
has "uname: $(uname -s) $(uname -r) $(uname -m)" "uname prints sysname release machine in order"
has "uid=1000 euid=2000" "uid and euid print in their own slots"

# Empty (but present) probe files print empty values: the >= 0 gate
# admits a zero-length read, unlike the missing-file cases above.
setup_root
: > "$root/proc/self/attr/current"
: > "$root/sys/fs/selinux/enforce"
: > "$root/proc/sys/kernel/modules_disabled"
load_run "$bin"
expect_rc 0 "empty probe files still load"
grep -qxF "selinux ctx: " "$log"
check $? "an empty ctx file prints an empty ctx line"
grep -qxF "selinux enforce: " "$log"
check $? "an empty enforce file prints an empty enforce line"
grep -qxF "modules_disabled: " "$log"
check $? "an empty modules_disabled file prints an empty line"

# KO write/reopen pins: each perturbed field on the reopened fd, a
# failing writer fstat, a failing reopen and a failing reopened
# fstat all refuse the file rungs; only init_module is attempted.
for pinmode in dev ino size reopenfail afterfstatfail; do
    setup_root
    load_run FAKE_KO_PIN_MODE=$pinmode FAKE_INIT_ERR=1 "$bin"
    expect_rc 1 "KO pin mode $pinmode refuses"
    has "cannot reopen $kop read-only as written: Input/output error" "KO pin mode $pinmode reopen refusal"
    cap_lines 1 "KO pin mode $pinmode attempts only init_module"
    rm -f "$kop"
done

setup_root
load_run FAKE_KO_PIN_MODE=fstatfail FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "KO writer fstat failure refuses"
has "cannot prepare $kop: Input/output error" "KO writer fstat failure refusal"
cap_lines 1 "KO writer fstat failure attempts only init_module"
rm -f "$kop"

# The written KO is forced to 0644 even under a restrictive umask (the
# open mode alone would leave it 0600 under umask 077).
setup_root
rc=0
(umask 077; env FAKE_ROOT="$root" FAKE_CAPTURE="$capture" "$bin" \
    > "$log" 2>&1) || rc=$?
expect_rc 0 "umask 077 run still loads"
[ "$(stat -c %a "$kop")" = 644 ]
check $? "the KO is forced to mode 644 under umask 077"

# --- kernel log dump ----------------------------------------------------------

setup_root
: > "$work/klog-empty.txt"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_SYSLOG_FILE="$work/klog-empty.txt" "$bin"
expect_rc 1 "an empty kernel log still exits 1"
has "klog: unavailable (syslog=0 errno=0)" "empty kernel log line"

setup_root
{
    i=1
    while [ "$i" -le 30 ]; do
        printf 'module line %02d\n' "$i"
        printf 'noise %02d\n' "$i"
        i=$((i + 1))
    done
    printf 'MODULE lastline-no-newline'
} > "$work/klog.txt"
{
    i=7
    while [ "$i" -le 30 ]; do
        printf 'module line %02d\n' "$i"
        i=$((i + 1))
    done
    printf 'MODULE lastline-no-newline\n'
} > "$work/klog-want.txt"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_SYSLOG_FILE="$work/klog.txt" \
    FAKE_SYSCALL_FILE="$work/syscalls" "$bin"
expect_rc 1 "the klog run exits 1"
grep -qxF "syslog type=3 len=262143" "$work/syscalls"
check $? "klog reads READ_ALL with the full ring buffer length"
has "-- kernel log (module-related) --" "klog header"
sed -n '/-- kernel log (module-related) --/{n;:top;p;n;/^$/q;b top}' \
    "$log" > "$work/klog-got.txt"
cmp -s "$work/klog-got.txt" "$work/klog-want.txt"
check $? "klog keeps the last 25 matching lines oldest-first, case-insensitive, final line without newline"

# Every keyword matches on its own line (the fixture above only carries
# "module"): pa1q, vermagic, defex (case-insensitive) and sig as a
# substring of "signature"; a noise line is dropped.
setup_root
printf 'pa1q first hit\nvermagic second\nDefex third\nsignature fourth\nnoise only\n' \
    > "$work/klog-kw.txt"
printf 'pa1q first hit\nvermagic second\nDefex third\nsignature fourth\n' \
    > "$work/klog-kw-want.txt"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_SYSLOG_FILE="$work/klog-kw.txt" "$bin"
sed -n '/-- kernel log (module-related) --/{n;:top;p;n;/^$/q;b top}' \
    "$log" > "$work/klog-kw-got.txt"
cmp -s "$work/klog-kw-got.txt" "$work/klog-kw-want.txt"
check $? "klog matches pa1q/vermagic/defex/sig lines and drops noise"

# A keyword ending exactly at end-of-line matches (the scan bound is
# inclusive); a line shorter than the keyword does not.
setup_root
printf 'trailing module\nmodul\nsig\n' > "$work/klog-end.txt"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_SYSLOG_FILE="$work/klog-end.txt" "$bin"
has "trailing module" "klog keyword at end of line matches"
has "sig" "klog three-letter keyword whole-line matches"
grep -qxF "modul" "$log"; [ $? -ne 0 ]
check $? "klog line shorter than the keyword does not match"

setup_root
printf 'only noise\nsecond noise\n' > "$work/klog-noise.txt"
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_SYSLOG_FILE="$work/klog-noise.txt" "$bin"
has "(no matching lines)" "a log with no keyword line says so"

# --- round-8 pins: ctx value, reopen errno, insmod-no-module, KO close ---

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_FINIT_FAILS=1 FAKE_INIT_ERR=1 "$bin"
expect_rc 0 "vendor finit run for ctx-value check still loads"
[ "$(cat "$root/proc/self/attr/current")" = "u:r:vendor_modprobe:s0" ]
check $? "set_current writes the exact vendor ctx"

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_OK=1 "$bin"
expect_rc 0 "insmod run for ctx-value check still loads"
[ "$(cat "$root/proc/self/attr/exec")" = "u:r:vendor_modprobe:s0" ]
check $? "attr/exec writes the exact vendor ctx"

setup_root
load_run FAKE_KO_PIN_MODE=afterfstatfail FAKE_KO_PIN_ERR=13 FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "reopened-KO fstat failure with EACCES refuses"
has "cannot reopen $kop read-only as written: Permission denied" "reopened-KO fstat errno is preserved, not preset EIO"
cap_lines 1 "reopened-KO fstat EACCES failure attempts only init_module"

setup_root
load_run FAKE_FINIT_ERR=1 FAKE_INIT_ERR=1 FAKE_INSMOD_EXIT=0 "$bin"
expect_rc 1 "insmod exit 0 without a loaded module still exits 1"
has "    -> failed (OK)" "insmod exit 0 with no module is reported as step-4 failure"
grep -qF "syscall returned success but no /sys/module/pa1q_el1" "$log"; [ $? -ne 0 ]
check $? "insmod exit 0 with no module is not reported as unexpected syscall success"

setup_root
load_run FAKE_KO_PIN_MODE=closefail FAKE_INIT_ERR=1 "$bin"
expect_rc 1 "a failing KO writer close refuses before reopening"
has "cannot prepare $kop: Input/output error" "KO writer close failure is named"
cap_lines 1 "KO writer close failure attempts only init_module"

if [ "$fail" -eq 0 ]; then
    rm -rf "$work"
    echo "load: PASS"
else
    echo "load: FAIL (kept $work)" >&2
fi
exit $fail
