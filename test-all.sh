#!/bin/sh
# Run every harness that does not need the phone.
#
#   ./test-all.sh
#
# window/  the Mach-O window layout, boot_args and ADT placeholders (host C),
#          the framebuffer decision, and the stage renderer's fill and bounds
#          (real-kernel checks skipped without PA1Q_KERNEL)
# adt/     the pa1q Apple device tree, encoded and decoded back (host C)
# board/   the pa1q overlay compiles and its numbers are the ones measured (dtc;
#          skipped without it)
#          with PA1Q_DEVICE set, also that the kernel's board header agrees
# payload/ the first-jump Mach-O payload and the window it lays out (aarch64 asm, host C;
#          skipped without its clang/ld.lld/llvm-objcopy/host-cc tool set)
# injector/test-params.sh  the module parameter string pa1qgo builds (host C)
# injector/test-fetch.sh   the peek readback split into chunks, with a fake adb
# injector/test-panic-log.sh  the embedded panic header and its log, host-side
# injector/test-run.sh     the run script's readback proof, with a fake adb:
#          a painted frame passes; unchanged, the stub bar and no reboot fail
# injector/check-live-dt.sh  the live preflight on a real phone DTB
#          (opt-in: only runs with PA1Q_LIVE_DTB set)
# injector/test-live-dt.sh a phone-shaped DTB passes the live preflight; a
#          reversed two-cell stride is refused (dtc)
# injector/test-build.sh the injector build driver under fake tools (host)
# injector/test-go.sh    go.c's argument/validation driver, host-built
# injector/test-load.sh  load.c's load-ladder driver, host-built
# scanout/ the DRM UAPI sizes and ioctl numbers pa1qscan sends (host C)
# safety/  no register, block-device or file-write primitive on the phone side
# kernel/  the image fixes a native-only build needs (kalloc views, POST seal)
# test.sh  the EL1 stub, under QEMU (skipped unless qemu, the aarch64 cross
#          tools and timeout are present)
# harness/qemu/test.sh  the real kernel through pa1q_layout(), under QEMU
#          (needs PA1Q_KERNEL, a host cc, an aarch64 cross compiler+linker
#          and python3; skipped otherwise)
# harness/qemu/boot.sh  the real kernel through the real stub, to BSD autoconf
#          (same switches, plus injector/stub.bin from injector/build.sh)
# harness/linux/run.sh  the phone's Linux kernel, running the real module's dry
#          run (needs PA1Q_KERNEL for the XNU image run.sh stages, or the
#          default out/kernel/pa1q-kernel.macho; defaults to the built kernel
#          + module; PA1Q_LINUX_IMAGE selects the phone image + shipped
#          module; skipped otherwise, except an explicit PA1Q_LINUX_IMAGE or
#          PA1Q_MODULE naming no file -- or naming one whose run's other
#          prerequisites are missing -- fails by name, as does a partial
#          default setup: a built harness/linux/out kernel tree, Image or
#          module (or a resolved PA1Q_KERNEL) with a conjunct missing)
# harness/linux/test-build-scripts.sh build-kernel.sh/build-module.sh under
#          a fake tree (host; no real kernel build runs)
set -eu

here=$(cd "$(dirname "$0")" && pwd)

# The built payload is the default subject of the real-kernel checks and of the
# QEMU load test, so they run without setting PA1Q_KERNEL by hand.
# Remember whether it was explicit first: an explicit PA1Q_KERNEL whose
# gates then skip for missing tools is a failed run, not a documented skip.
kernel_explicit=0
[ -n "${PA1Q_KERNEL:-}" ] && kernel_explicit=1
if [ -z "${PA1Q_KERNEL:-}" ] && [ -f "$here/out/kernel/pa1q-kernel.macho" ]; then
    PA1Q_KERNEL=$here/out/kernel/pa1q-kernel.macho
    export PA1Q_KERNEL
fi
fail=0

# One CC cannot be host cc, payload assembler and stub cross-compiler at
# once: a global CC=aarch64-... used to poison the host gates (and CC=clang
# the stub gate). Scope each role at its invocation instead: HOSTCC
# (default cc) is the host compiler, CROSS_CC/CROSS_LD the stub/boot cross
# tools, and the payload assembler is PAYLOAD_CC (default clang).
host_cc=${HOSTCC:-cc}
cross_cc=${CROSS_CC:-aarch64-linux-gnu-gcc}
cross_ld=${CROSS_LD:-aarch64-linux-gnu-ld}

# Bound every suite: a hung suite fails the run instead of hanging it.
# TEST_ALL_TIMEOUT seconds per suite (default 600); timeout's rc 124
# aggregates through each invocation's || fail=1 like any failure.
# When timeout is absent suites run unwrapped: the stub and linux
# gates already name timeout as a conjunct, and the host suites have
# no timeout conjunct today, so absence keeps their documented runs.
suite_timeout=""
if command -v timeout >/dev/null 2>&1; then
    suite_timeout="timeout ${TEST_ALL_TIMEOUT:-600}"
fi

# An env var that explicitly names a tool which does not exist is a failed
# gate, not a skip: DTC=nope used to skip the board compile, QEMU=nope every
# QEMU gate, and the suite still printed all: pass. An unset var (or a
# default that is absent) keeps the documented skip.
explicit_missing() {
    missing=0
    for kv in "$@"; do
        name=${kv%%=*}
        value=${kv#*=}
        if [ -n "$value" ] && ! command -v "$value" >/dev/null 2>&1; then
            echo "all: FAIL: $name=$value names no tool" >&2
            fail=1
            missing=1
        fi
    done
    [ "$missing" = 1 ]
}
if explicit_missing "HOSTCC=${HOSTCC:-}" "CROSS_CC=${CROSS_CC:-}" \
        "CROSS_LD=${CROSS_LD:-}" "PAYLOAD_CC=${PAYLOAD_CC:-}" \
        "DTC=${DTC:-}" "QEMU=${QEMU:-}" "LD=${LD:-}" "OBJCOPY=${OBJCOPY:-}"; then
    :
fi

# adt/test.sh writes under ${OUT:-adt/out}; follow it to the pa1q.adt the
# real-kernel checks read, instead of a hardcoded adt/out path that a fresh
# OUT= build never creates (or a stale tree satisfies).
adt_path=${PA1Q_ADT:-${OUT:-$here/adt/out}/pa1q.adt}

CC="$host_cc" $suite_timeout "$here/window/test.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/adt/test.sh" || fail=1
if command -v "${DTC:-dtc}" >/dev/null 2>&1; then
    CC="$host_cc" $suite_timeout "$here/board/check.sh" || fail=1
else
    echo "board: skipped (no ${DTC:-dtc})"
fi
CC="$host_cc" $suite_timeout "$here/board/test-kernel-args.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/board/test-check.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/injector/test-params.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/injector/test-fetch.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/injector/test-panic-log.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/injector/test-run.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/injector/test-live-dt.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/injector/test-build.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/injector/test-go.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/injector/test-load.sh" || fail=1
if [ -n "${PA1Q_LIVE_DTB:-}" ]; then
    CC="$host_cc" $suite_timeout "$here/injector/check-live-dt.sh" "$PA1Q_LIVE_DTB" || fail=1
else
    echo "live-dt: skipped (set PA1Q_LIVE_DTB to a phone DTB)"
fi
CC="$host_cc" $suite_timeout "$here/scanout/test.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/safety/check.sh" || fail=1
CC="$host_cc" $suite_timeout "$here/kernel/test.sh" || fail=1

payload_cc=${PAYLOAD_CC:-clang}
if command -v "$payload_cc" >/dev/null 2>&1 && command -v "${LD:-ld.lld}" >/dev/null 2>&1 &&
   command -v "${OBJCOPY:-llvm-objcopy}" >/dev/null 2>&1 &&
   command -v "$host_cc" >/dev/null 2>&1; then
    CC="$payload_cc" HOSTCC="$host_cc" $suite_timeout "$here/payload/test.sh" || fail=1
else
    echo "payload: skipped (needs $payload_cc, ${LD:-ld.lld}, ${OBJCOPY:-llvm-objcopy} and $host_cc)"
fi

if [ -n "${PA1Q_DEVICE:-}" ]; then
    CC="$host_cc" $suite_timeout "$here/board/check-kernel.sh" || fail=1
else
    echo "board: kernel constants skipped (set PA1Q_DEVICE to the kernel device repo)"
fi

if [ -n "${PA1Q_KERNEL:-}" ]; then
    CC="$host_cc" $suite_timeout "$here/window/check-real.sh" "$PA1Q_KERNEL" "$adt_path" || fail=1
    CC="$host_cc" $suite_timeout "$here/window/check-bootstrap.sh" "$PA1Q_KERNEL" "$adt_path" || fail=1
    CC="$host_cc" $suite_timeout "$here/window/check-args.sh" "$PA1Q_KERNEL" "$adt_path" || fail=1
else
    echo "window: real kernel skipped (set PA1Q_KERNEL to kernel.macho)"
fi

if command -v "${QEMU:-qemu-system-aarch64}" >/dev/null 2>&1 &&
   command -v "$cross_cc" >/dev/null 2>&1 &&
   command -v "$cross_ld" >/dev/null 2>&1 &&
   command -v "${OBJCOPY:-aarch64-linux-gnu-objcopy}" >/dev/null 2>&1 &&
   command -v timeout >/dev/null 2>&1; then
    CC="$cross_cc" LD="$cross_ld" OBJCOPY="${OBJCOPY:-aarch64-linux-gnu-objcopy}" $suite_timeout "$here/test.sh" || fail=1
else
    echo "stub: skipped (needs ${QEMU:-qemu-system-aarch64}, $cross_cc, $cross_ld, ${OBJCOPY:-aarch64-linux-gnu-objcopy} and timeout)"
fi

# The real kernel, laid out by the injector's own code and booted on QEMU virt.
# It needs the kernel image and the host/cross tool set, so it is skipped
# unless all are present (boot additionally needs the stub blob); PA1Q_KERNEL
# is the same switch the real-layout checks above use.
if [ -n "${PA1Q_KERNEL:-}" ] &&
   command -v "${QEMU:-qemu-system-aarch64}" >/dev/null 2>&1 &&
   command -v "$host_cc" >/dev/null 2>&1 &&
   command -v "$cross_cc" >/dev/null 2>&1 &&
   command -v "$cross_ld" >/dev/null 2>&1 &&
   command -v python3 >/dev/null 2>&1; then
    # Pin the qemu suite's own switches: an ambient PA1Q_CPUS/MEM/DRAM
    # would silently change the machine under test, an ambient
    # PA1Q_PANIC_LOG/PA1Q_ADT would trip (or dodge) its refusal pair,
    # and an ambient PA1Q_QEMU_PROBE_DONE=1 would silently skip its
    # whole probe section.
    env -u PA1Q_PANIC_LOG -u PA1Q_ADT -u PA1Q_QEMU_PROBE_DONE -u PA1Q_CMDLINE -u PA1Q_VIDEO -u BOOT_MPIDR PA1Q_CPUS=1 PA1Q_MEM=1024 PA1Q_DRAM=0x20000000 \
        CC="$host_cc" CROSS_CC="$cross_cc" CROSS_LD="$cross_ld" $suite_timeout "$here/harness/qemu/test.sh" || fail=1
    if [ -f "$here/injector/stub.bin" ]; then
        # boot.sh's knobs too: an ambient NVRAM_SIZE=0 would switch it to
        # the deliberate-panic channel (no BSD-autoconf lines needed to
        # pass) and VIDEO_PA=0 would silently drop the paint check.
        env -u PA1Q_PANIC_LOG -u PA1Q_ADT -u PA1Q_QEMU_PROBE_DONE -u VIDEO_PA -u NVRAM_SIZE -u SMP \
            -u ADT_CPUS -u BOOT_SECONDS -u ADT_FILE -u PANIC_PA \
            -u WINDOW_BASE -u WINDOW_SIZE -u QEMU_MEM -u KEEP -u STUB_BIN \
            -u CMDLINE -u PA1Q_VIDEO -u PA1Q_CMDLINE -u BOOT_MPIDR \
            PA1Q_CPUS=1 PA1Q_MEM=1024 PA1Q_DRAM=0x20000000 \
            CC="$host_cc" CROSS_CC="$cross_cc" CROSS_LD="$cross_ld" $suite_timeout "$here/harness/qemu/boot.sh" || fail=1
    else
        echo "qemu-boot: skipped (needs injector/stub.bin, built by injector/build.sh)"
    fi
elif [ "$kernel_explicit" = 1 ]; then
    # PA1Q_KERNEL was named, so the run was asked for; missing tools are a
    # failure by name, not the documented default skip.
    echo "qemu-load: FAIL: PA1Q_KERNEL=$PA1Q_KERNEL named but ${QEMU:-qemu-system-aarch64}, $host_cc, $cross_cc/$cross_ld or python3 is missing" >&2
    fail=1
else
    echo "qemu-load: skipped (needs PA1Q_KERNEL, ${QEMU:-qemu-system-aarch64}, $host_cc, $cross_cc/$cross_ld and python3)"
    echo "qemu-boot: skipped (needs PA1Q_KERNEL, ${QEMU:-qemu-system-aarch64}, $host_cc, $cross_cc/$cross_ld, python3 and injector/stub.bin)"
fi

CC="$host_cc" $suite_timeout "$here/harness/linux/test-build-scripts.sh" || fail=1

# The phone's Linux kernel (or the one build-kernel.sh built), running the real
# module's dry run. It needs an image, a module built against that kernel and a
# small tool set, so it skips cleanly when a default is absent; an explicit
# PA1Q_LINUX_IMAGE/PA1Q_MODULE naming no file fails instead of skipping.
linux_image=${PA1Q_LINUX_IMAGE:-$here/harness/linux/out/Image}
if [ -n "${PA1Q_MODULE:-}" ]; then
    linux_module=$PA1Q_MODULE
elif [ -n "${PA1Q_LINUX_IMAGE:-}" ]; then
    linux_module=$here/injector/pa1q_handoff.ko
else
    linux_module=$here/harness/linux/out/pa1q_handoff.ko
    [ -f "$linux_module" ] || linux_module=$here/injector/pa1q_handoff.ko
fi
# A partial default setup is a failed run, not the documented skip: if
# build-kernel.sh or build-module.sh left any of its outputs behind (or
# the default kernel.macho resolved), the gate above failed only because
# a conjunct is missing, and silently skipping would print all: pass for
# a run that was half-configured. The injector/*.ko fallback alone does
# not count: it is shipped for the phone image, not this harness's pair.
partial_setup=""
if [ -d "$here/harness/linux/out/kernel" ]; then
    partial_setup="$partial_setup harness/linux/out/kernel"
fi
if [ -f "$here/harness/linux/out/Image" ]; then
    partial_setup="$partial_setup harness/linux/out/Image"
fi
if [ -f "$here/harness/linux/out/pa1q_handoff.ko" ]; then
    partial_setup="$partial_setup harness/linux/out/pa1q_handoff.ko"
fi
if [ "$kernel_explicit" = 0 ] && [ -n "${PA1Q_KERNEL:-}" ]; then
    partial_setup="$partial_setup PA1Q_KERNEL=$PA1Q_KERNEL"
fi
# The gate conjuncts that are actually missing, named in the refusals
# below: everything else being present is not missing, and listing the
# whole tool set sends the reader hunting for tools that are installed.
linux_patch=0
[ -n "${PA1Q_LINUX_IMAGE:-}" ] && linux_patch=1
linux_missing=""
[ -n "${PA1Q_KERNEL:-}" ] || linux_missing="$linux_missing PA1Q_KERNEL"
[ -f "$linux_image" ] || linux_missing="$linux_missing $linux_image"
[ -f "$linux_module" ] || linux_missing="$linux_missing $linux_module"
command -v "${QEMU:-qemu-system-aarch64}" >/dev/null 2>&1 || linux_missing="$linux_missing ${QEMU:-qemu-system-aarch64}"
command -v "$cross_cc" >/dev/null 2>&1 || linux_missing="$linux_missing $cross_cc"
command -v "$host_cc" >/dev/null 2>&1 || linux_missing="$linux_missing $host_cc"
command -v python3 >/dev/null 2>&1 || linux_missing="$linux_missing python3"
command -v cpio >/dev/null 2>&1 || linux_missing="$linux_missing cpio"
command -v gzip >/dev/null 2>&1 || linux_missing="$linux_missing gzip"
command -v xxd >/dev/null 2>&1 || linux_missing="$linux_missing xxd"
command -v timeout >/dev/null 2>&1 || linux_missing="$linux_missing timeout"
linux_missing=${linux_missing# }
# Ambient wall-clock limits would false-fail the linux runs on timeout:
# run.sh reads LINUX_BOOT_SECONDS/GO_SECONDS, so drop any ambient values
# and let its own defaults (180/45) apply to every invocation below.
unset LINUX_BOOT_SECONDS GO_SECONDS
if [ -n "${PA1Q_KERNEL:-}" ] && [ -f "$linux_image" ] && [ -f "$linux_module" ] &&
   command -v "${QEMU:-qemu-system-aarch64}" >/dev/null 2>&1 &&
   command -v "$cross_cc" >/dev/null 2>&1 &&
   command -v "$host_cc" >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 &&
   command -v cpio >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1 &&
   command -v xxd >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
    # Pin the run's own switches here: an ambient PA1Q_BAR/PA1Q_GO would
    # turn the plain dry run into a bar/go run (or mask a bar failure),
    # an ambient PA1Q_SMP=1 would make CPU parking vacuous, and an ambient
    # PA1Q_LINUX_PATCH opposite to the image's own default would patch (or
    # not patch) the wrong image. PA1Q_ADT and PA1Q_MODULE are the paths
    # this script already resolved (adt_path follows OUT; run.sh otherwise
    # re-derives a stale adt/out tree).
    PA1Q_BAR=0 PA1Q_GO=0 PA1Q_SMP=8 PA1Q_MEM=2048 PA1Q_LINUX_PATCH="$linux_patch" PA1Q_ADT="$adt_path" \
        PA1Q_MODULE="$linux_module" \
        CC="$host_cc" CROSS_CC="$cross_cc" $suite_timeout "$here/harness/linux/run.sh" || fail=1
    # The phone image is paired with the shipped module, which has the
    # no-jump bar path. The built-image module may predate it, so these gates
    # only run against the phone image: paint an address, and refuse to paint
    # when none is named.
    if [ -n "${PA1Q_LINUX_IMAGE:-}" ]; then
        PA1Q_BAR=1 PA1Q_GO=0 PA1Q_SMP=8 PA1Q_MEM=2048 PA1Q_LINUX_PATCH="$linux_patch" PA1Q_ADT="$adt_path" \
            PA1Q_MODULE="$linux_module" \
            CC="$host_cc" CROSS_CC="$cross_cc" $suite_timeout "$here/harness/linux/run.sh" || fail=1
        PA1Q_BAR=2 PA1Q_GO=0 PA1Q_SMP=8 PA1Q_MEM=2048 PA1Q_LINUX_PATCH="$linux_patch" PA1Q_ADT="$adt_path" \
            PA1Q_MODULE="$linux_module" \
            CC="$host_cc" CROSS_CC="$cross_cc" $suite_timeout "$here/harness/linux/run.sh" || fail=1
        # Geometry arrives as module parameters, so it can be any 64-bit value.
        # These two are the shapes that would wrap the frame size or skew the
        # bar; the module must refuse them before it maps anything.
        PA1Q_BAR=3 PA1Q_GO=0 PA1Q_SMP=8 PA1Q_MEM=2048 PA1Q_LINUX_PATCH="$linux_patch" PA1Q_ADT="$adt_path" \
            PA1Q_MODULE="$linux_module" \
            CC="$host_cc" CROSS_CC="$cross_cc" $suite_timeout "$here/harness/linux/run.sh" || fail=1
        PA1Q_BAR=4 PA1Q_GO=0 PA1Q_SMP=8 PA1Q_MEM=2048 PA1Q_LINUX_PATCH="$linux_patch" PA1Q_ADT="$adt_path" \
            PA1Q_MODULE="$linux_module" \
            CC="$host_cc" CROSS_CC="$cross_cc" $suite_timeout "$here/harness/linux/run.sh" || fail=1
        # fb_pid/fb_va on a normal anonymous mapping: the module must take the
        # get_user_pages_remote() path, not follow_pfn(), and still dry-run.
        PA1Q_BAR=5 PA1Q_GO=0 PA1Q_SMP=8 PA1Q_MEM=2048 PA1Q_LINUX_PATCH="$linux_patch" PA1Q_ADT="$adt_path" \
            PA1Q_MODULE="$linux_module" \
            CC="$host_cc" CROSS_CC="$cross_cc" $suite_timeout "$here/harness/linux/run.sh" || fail=1
        # fb_pid/fb_va on a dma-buf PFNMAP mapping: the phone's VMA shape, so
        # the module must take follow_pfn() and still dry-run.
        PA1Q_BAR=6 PA1Q_GO=0 PA1Q_SMP=8 PA1Q_MEM=2048 PA1Q_LINUX_PATCH="$linux_patch" PA1Q_ADT="$adt_path" \
            PA1Q_MODULE="$linux_module" \
            CC="$host_cc" CROSS_CC="$cross_cc" $suite_timeout "$here/harness/linux/run.sh" || fail=1
        # The armed path itself, in the phone's own kernel: the module maps the
        # panel buffer, parks the CPUs and enters the stub. No guest process
        # survives that, so the harness reads XNU's early log and text console
        # straight out of guest RAM. This is the only gate that runs --go; it
        # never touches the phone.
        PA1Q_BAR=0 PA1Q_GO=1 PA1Q_SMP=8 PA1Q_MEM=2048 PA1Q_LINUX_PATCH="$linux_patch" PA1Q_ADT="$adt_path" \
            PA1Q_MODULE="$linux_module" \
            CC="$host_cc" CROSS_CC="$cross_cc" $suite_timeout "$here/harness/linux/run.sh" || fail=1
    fi
elif [ -n "${PA1Q_LINUX_IMAGE:-}" ] && [ ! -f "$linux_image" ]; then
    echo "linux-boot: FAIL: PA1Q_LINUX_IMAGE=$linux_image is not a file" >&2
    fail=1
elif [ -n "${PA1Q_LINUX_IMAGE:-}" ] && [ ! -f "$linux_module" ]; then
    # The phone image is paired with injector/pa1q_handoff.ko by default:
    # naming the image asked for the run, so a missing module is a failure,
    # not a skip. An explicit PA1Q_MODULE names its own file instead.
    if [ -n "${PA1Q_MODULE:-}" ]; then
        echo "linux-boot: FAIL: PA1Q_MODULE=$linux_module is not a file" >&2
    else
        echo "linux-boot: FAIL: PA1Q_LINUX_IMAGE=$linux_image pairs with $linux_module, which is not a file" >&2
    fi
    fail=1
elif [ -n "${PA1Q_MODULE:-}" ] && [ ! -f "$linux_module" ]; then
    echo "linux-boot: FAIL: PA1Q_MODULE=$linux_module is not a file" >&2
    fail=1
elif [ -n "${PA1Q_MODULE:-}" ] && [ ! -f "$linux_image" ]; then
    echo "linux-boot: FAIL: PA1Q_MODULE=$linux_module pairs with $linux_image, which is not a file" >&2
    fail=1
elif [ -n "${PA1Q_LINUX_IMAGE:-}" ] || [ -n "${PA1Q_MODULE:-}" ]; then
    # Explicitly configured and the named files exist, so the gate above
    # skipped only on a missing conjunct (PA1Q_KERNEL or a tool). That is
    # a failed run by name, not the documented default skip: an explicit
    # image/module must never print all: pass without running.
    echo "linux-boot: FAIL: PA1Q_LINUX_IMAGE/PA1Q_MODULE configured but missing: $linux_missing" >&2
    fail=1
elif [ -n "$partial_setup" ]; then
    echo "linux-boot: FAIL: partial default setup:$partial_setup present, but missing: $linux_missing" >&2
    fail=1
else
    echo "linux-boot: skipped (needs PA1Q_KERNEL, run harness/linux/build-kernel.sh"
    echo "             and build-module.sh, or set PA1Q_LINUX_IMAGE; needs"
    echo "             ${QEMU:-qemu-system-aarch64}, $cross_cc, $host_cc,"
    echo "             python3, cpio, gzip, xxd and timeout)"
fi

if [ "$fail" -ne 0 ]; then
    echo "all: FAIL" >&2
    exit 1
fi
echo "all: pass"
