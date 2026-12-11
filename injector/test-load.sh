#!/bin/sh
# Host driver for load.c (pa1qload): builds it with test-fakes.c (--wrap
# syscall/open/fopen/stat/sched_setaffinity/execve) and a scratch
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
--wrap=mmap 2> "$work/build.log"; then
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
[ "$second" = "init len=$(wc -c < "$kop" | tr -d ' ') params=" ]
check $? "init_module carries the embedded image length and empty params (line [$second])"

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

# --- write_ko symlink pin ---------------------------------------------------

setup_root
printf 'keepme' > "$work/target.txt"
ln -s "$work/target.txt" "$kop"
load_run "$bin"
expect_rc 1 "a symlinked KO_PATH refuses in write_ko"
has "cannot create $kop: Too many levels of symbolic links" "write_ko symlink refusal"
[ "$(cat "$work/target.txt")" = "keepme" ]
check $? "write_ko symlink target is untouched"
cap_lines 0 "write_ko refusal makes no syscall attempt"
rm -f "$kop"

setup_root
printf 'swapcontent-of-a-different-size' > "$root/swap.ko"
load_run FAKE_KO_SWAP=1 "$bin"
expect_rc 1 "a swapped reopen refuses in write_ko"
has "cannot reopen $kop read-only as written: Input/output error" "reopen mismatch reports EIO, not stale errno"
cap_lines 0 "reopen mismatch makes no syscall attempt"
rm -f "$kop"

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

if [ "$fail" -eq 0 ]; then
    rm -rf "$work"
    echo "load: PASS"
else
    echo "load: FAIL (kept $work)" >&2
fi
exit $fail
