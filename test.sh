#!/bin/sh
# Build and run the handoff harness.
#
# A small EL1 image ("the host", standing in for Linux) turns the MMU and the
# caches on, builds the boot_args, writes a magic into the window with the
# caches on, and calls the stub like a module would. The stub drops the MMU and
# the caches and branches into the payload, which checks every promise and
# switches QEMU off.
#
#   ./test.sh            build, run, assert the payload's PASS line
#   ./test.sh --keep     also keep out/ when it fails (it always does)
#
# Needs aarch64-linux-gnu-gcc, aarch64-linux-gnu-ld and qemu-system-aarch64.
# Nothing here touches a phone.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
out=${OUT:-"$here/out"}
cc=${CC:-aarch64-linux-gnu-gcc}
ld=${LD:-aarch64-linux-gnu-ld}
objcopy=${OBJCOPY:-aarch64-linux-gnu-objcopy}
qemu=${QEMU:-qemu-system-aarch64}

for tool in "$cc" "$ld" "$objcopy" "$qemu"; do
    command -v "$tool" >/dev/null 2>&1 || { echo "baremetal: missing $tool" >&2; exit 1; }
done

mkdir -p "$out"
flags="-c -nostdlib -ffreestanding -fno-pic -fno-stack-protector"
"$cc" $flags -o "$out/entry.o" "$here/stub/entry.S"
"$cc" $flags -I"$here/stub" -o "$out/host.o" "$here/harness/host.S"
"$cc" $flags -I"$here/stub" -o "$out/payload.o" "$here/harness/payload.S"
"$ld" -T "$here/harness/link.ld" -o "$out/pa1q-handoff.elf" \
    "$out/host.o" "$out/payload.o" "$out/entry.o"

# The module embeds the .stub section alone, so it has to be linked before it
# is cut out: on the relocatable object the two `bl pa1q_clean` are still
# zero-offset and would branch to themselves inside the phone's window.
"$ld" -T "$here/stub/blob.ld" -e pa1q_handoff -o "$out/stub.elf" "$out/entry.o"
"$objcopy" -O binary --only-section=.stub "$out/stub.elf" "$out/stub.bin"
if [ ! -s "$out/stub.bin" ]; then
    echo "baremetal: FAIL: the stub blob is empty" >&2
    exit 1
fi
if od -An -tx4 -v "$out/stub.bin" | grep -qw 94000000; then
    echo "baremetal: FAIL: the stub blob has an unresolved bl" >&2
    exit 1
fi
echo "baremetal: stub blob $(wc -c < "$out/stub.bin") bytes, linked"

# -smp 1 is the contract's "one core running"; QEMU parks nothing else for us,
# so parking is the injector's job, not the stub's.
set +e
timeout 30 "$qemu" -M virt -cpu cortex-a76 -m 1024 -smp 1 -nographic -no-reboot \
    -kernel "$out/pa1q-handoff.elf" >"$out/serial.log" 2>&1
status=$?
set -e

if grep -q "PA1Q PASS" "$out/serial.log"; then
    grep "PA1Q" "$out/serial.log"
    echo "baremetal: pass (qemu exit $status)"
else
    cat "$out/serial.log"
    echo "baremetal: FAIL (qemu exit $status); log in $out/serial.log" >&2
    exit 1
fi
