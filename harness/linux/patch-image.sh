#!/bin/sh
# Apply the QEMU-only stubs to a *copy* of the phone's Linux Image.
#
#   patch-image.sh IMAGE OUT
#
# The phone image is never touched. The offsets and the original bytes are for
# the DZIF build the module is loaded against:
#
#   Linux version 6.6.127-android15-8-p33f4ffe-abogkiS931BXXUCDZIF-4k
#   sha256 07d0d3fab360b97c6f71ff1c7fca4395945bb725364b8ed4ad52ee036f003e63
#
# Every stub replaces code QEMU cannot provide, not code the module uses:
#
#   0x037874  uh_call's SMC. QEMU virt has no Gunyah, so SMC #0 is undefined
#             (or, with PSCI, loops on the not-supported return). Make the call
#             a no-op that returns 0.
#   0x1eebd6c map_kernel_text_segment's page-table allocation. Samsung asks
#             RKP for read-only page tables; with RKP gone, use the kernel's own
#             early_pgtable_alloc, which is what a non-Samsung kernel does.
#   0x1ee0634 start_kernel sets kdp_enable = 1 unconditionally after rkp_init.
#             Leave it 0 so the KDP credential path is not entered.
#   0x072b000 is_boot_state_unlocked returns the bootloader's state byte, which
#             no QEMU tree provides. Report "unlocked", the state in which DEFEX
#             deliberately does not load its rules or enforce them.
#
# Each site is checked before anything is written, so a different kernel image
# fails loudly instead of being patched at the wrong offset.
set -eu

src=${1:?usage: patch-image.sh IMAGE OUT}
dst=${2:?usage: patch-image.sh IMAGE OUT}

[ -f "$src" ] || { echo "patch-image: missing $src" >&2; exit 1; }
# cp onto itself truncates the source first: the phone image must never be
# the output, whatever the paths resolve to.
if [ "$dst" -ef "$src" ]; then
    echo "patch-image: $dst is the input image; refusing to patch it in place" >&2
    exit 1
fi
cp "$src" "$dst"

bytes_at()
{
    dd if="$dst" bs=1 skip=$(($1)) count="$2" 2>/dev/null | od -An -tx1 | tr -d ' \n'
}

check()
{
    got=$(bytes_at "$1" $((${#2} / 2)))
    if [ "$got" != "$2" ]; then
        echo "patch-image: $dst+$1 is $got, want $2" >&2
        echo "patch-image: not the DZIF image this harness was written for" >&2
        exit 1
    fi
}

poke()
{
    printf '%b' "$2" | dd of="$dst" bs=1 seek=$(($1)) conv=notrunc 2>/dev/null
}

check 0x037874  030000d4
check 0x1eebd6c e577ff90a5d01891
check 0x1ee0634 68823f39
check 0x072b000 288700d000a15439

# mov x0, #0
poke 0x037874  '\000\000\200\322'
# adrp x5, early_pgtable_alloc; add x5, x5, #0xe90
poke 0x1eebd6c '\005\000\000\220\245\100\072\221'
# nop
poke 0x1ee0634 '\037\040\003\325'
# mov w0, #1; ret
poke 0x072b000 '\040\000\200\122\300\003\137\326'

check 0x037874  000080d2
check 0x1eebd6c 05000090a5403a91
check 0x1ee0634 1f2003d5
check 0x072b000 20008052c0035fd6
