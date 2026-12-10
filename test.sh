#!/bin/sh
# Build and run the handoff harness.
#
# A small EL1 image ("the host", standing in for Linux) turns the MMU and the
# caches on, builds the boot_args, writes a magic into the window with the
# caches on, and calls the stub like a module would. The stub drops the MMU and
# the caches and branches into the payload, which checks every promise and
# switches QEMU off.
#
# It runs twice, because the caller has two ways to get the bar on screen:
#
#   stub    x4/x5 name the framebuffer and the stub paints and cleans it
#   module  the caller painted it through its own write-combining mapping and
#           passes x4 = 0, which is what pa1q_handoff does on the phone
#
# The payload checks the same bytes either way, so a stub that painted on a
# zero x4 (or skipped the clean on a real one) fails in one of the two runs.
#
#   ./test.sh            build, run both, assert the payload's PASS line
#
# Needs aarch64-linux-gnu-gcc, aarch64-linux-gnu-ld, aarch64-linux-gnu-objcopy,
# qemu-system-aarch64 and timeout. CC/LD/OBJCOPY/QEMU override the tool names;
# OUT names the build directory. Nothing here touches a phone.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-aarch64-linux-gnu-gcc}
ld=${LD:-aarch64-linux-gnu-ld}
objcopy=${OBJCOPY:-aarch64-linux-gnu-objcopy}
qemu=${QEMU:-qemu-system-aarch64}

for tool in "$cc" "$ld" "$objcopy" "$qemu" timeout; do
    command -v "$tool" >/dev/null 2>&1 || { echo "baremetal: missing $tool" >&2; exit 1; }
done

mkdir -p "$out"
flags="-c -nostdlib -ffreestanding -fno-pic -fno-stack-protector"
"$cc" $flags -o "$out/entry.o" "$here/stub/entry.S"

# The module embeds the .stub section alone, so it has to be linked before it
# is cut out: on the relocatable object the two calls to pa1q_clean are still
# zero-offset and would branch to themselves inside the phone's window.
"$ld" -T "$here/stub/blob.ld" -e pa1q_handoff -o "$out/stub.elf" "$out/entry.o"
"$objcopy" -O binary --only-section=.stub "$out/stub.elf" "$out/stub.bin"
if [ ! -s "$out/stub.bin" ]; then
    echo "baremetal: FAIL: the stub blob is empty" >&2
    exit 1
fi
# od gets its own file and status check: in a pipeline under /bin/sh the
# grep alone decides, and a failed od (short read) would look exactly like
# "no unresolved branch".
od_status=0
od -An -tx4 -v "$out/stub.bin" >"$out/stub.dump" || od_status=$?
if [ "$od_status" != 0 ]; then
    echo "baremetal: FAIL: cannot dump the stub blob (od exit $od_status)" >&2
    exit 1
fi
if grep -qwE '94000000|14000000' "$out/stub.dump"; then
    echo "baremetal: FAIL: the stub blob has an unresolved branch" >&2
    exit 1
fi
# The I-cache invalidate and the TLB invalidate are the two instructions the
# runs below cannot observe (the harness leaves no stale line to catch), so
# their encodings are pinned in the blob: ic ialluis, tlbi vmalle1(is).
for word in d508751f d508871f; do
    grep -qw "$word" "$out/stub.dump" || {
        echo "baremetal: FAIL: the stub blob is missing $word (ic iallu / tlbi vmalle1)" >&2
        exit 1
    }
done
stub_bytes=$(wc -c < "$out/stub.bin")
echo "baremetal: stub blob $stub_bytes bytes, linked"

# -smp 1 is the contract's "one core running"; QEMU parks nothing else for us,
# so parking is the injector's job, not the stub's.
run_case() { # NAME, extra cppflags
    name=$1
    shift
    "$cc" $flags "$@" -I"$here/stub" -o "$out/host-$name.o" "$here/harness/host.S"
    "$cc" $flags "$@" -I"$here/stub" -o "$out/payload-$name.o" "$here/harness/payload.S"
    "$ld" -T "$here/harness/link.ld" -o "$out/pa1q-$name.elf" \
        "$out/host-$name.o" "$out/payload-$name.o" "$out/entry.o"

    set +e
    timeout 30 "$qemu" -M virt -cpu cortex-a76 -m 1024 -smp 1 -nographic -no-reboot \
        -kernel "$out/pa1q-$name.elf" >"$out/serial-$name.log" 2>&1
    status=$?
    set -e

    # A PASS followed by a hang (timeout 124) or a crash is not a pass: the
    # payload switches QEMU off, so a clean run exits 0.
    if grep -q "PA1Q PASS" "$out/serial-$name.log" && [ "$status" = 0 ]; then
        grep "PA1Q" "$out/serial-$name.log" | sed "s/^/[$name] /"
        echo "baremetal: $name: pass (qemu exit $status)"
    else
        cat "$out/serial-$name.log"
        echo "baremetal: FAIL ($name, qemu exit $status); log in $out/serial-$name.log" >&2
        exit 1
    fi
}

# The stub's own run: blue bar, painted by the stub, cleaned by the stub.
# The module's run: the host paints green, passes x4 = 0, and the payload wants
# green back -- so a stub that painted anyway (blue) fails.
run_case stub -DPA1Q_BAR_COLOR=0xFF0000FF
run_case module -DPA1Q_HOST_PAINTS -DPA1Q_BAR_COLOR=0xFF00FF00
# Edge shapes of the same contract: a frame too small for one bar pair (the
# stub must skip, not write), x3 = 0 (the caller cleaned the window itself),
# and sizes that are not multiples of the rounding the bar/window cleans use.
run_case tiny -DPA1Q_TINY_FB -DFB_BYTES=64 -DPA1Q_BAR_COLOR=0xFF0000FF
run_case cleaned -DPA1Q_HOST_CLEANED -DPA1Q_BAR_COLOR=0xFF0000FF
run_case unaligned -DFB_BYTES=0x10040 -DWINDOW_SIZE=0x100400 -DPA1Q_BAR_COLOR=0xFF0000FF
