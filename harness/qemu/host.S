// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// The firmware-mimic host: an EL1 image that stands in for the module's last
// C call, then enters the *real* stub (stub/entry.S) with the layout's own
// boot_args, kernel entry and window.
//
// It differs from harness/qemu/entry.S on purpose: that fixture branches to
// the kernel itself, so it never exercises pa1q_enter's TTBR0 swap, the
// stub's cache clean, its SCTLR_EL1.M/C/I clear or its physical branch. This
// host does, because those are the instructions the phone actually runs.
//
// The window, the stub and the ramoops region are loaded by QEMU; the layout
// wrote the boot_args and the device tree. The host only turns the MMU on,
// passes the six registers and calls the stub.
//
// Defines: BOOT_ARGS_PA, ENTRY_PA, WINDOW_VA, STUB_PA, FB_PA, FB_BYTES.
    .section .text
    .globl _start
_start:
    ldr     x0, =stack_top
    mov     sp, x0
    bl      uart_init
    ldr     x0, =msg_start
    bl      puts

    // QEMU starts us at EL1 (secure=off, virtualization=off), EL2
    // (virtualization=on) or EL3 (secure=on). The phone's kernel runs at EL1
    // with Gunyah above it and the secure monitor above that, so drop to EL1
    // and leave the higher levels to the firmware, as the phone's boot does.
    mrs     x0, currentel
    lsr     x0, x0, #2
    cmp     x0, #3
    b.eq    from_el3
    cmp     x0, #2
    b.eq    from_el2
    b       el1_entry

from_el3:
    ldr     x0, =msg_el3
    bl      puts
    // SCR_EL3: NS=1 (EL1 is non-secure), RW=1 (EL2/EL1 are AArch64).
    mov     x0, #1
    orr     x0, x0, #(1 << 10)
    msr     scr_el3, x0
    // SPSR_EL3: EL1h with D, A, I and F masked.
    mov     x0, #0x3c5
    msr     spsr_el3, x0
    adr     x0, el1_entry
    msr     elr_el3, x0
    isb
    eret

from_el2:
    ldr     x0, =msg_el2
    bl      puts
    // HCR_EL2: RW=1 so EL1 is AArch64; no traps.
    mov     x0, #(1 << 31)
    msr     hcr_el2, x0
    // Let EL1 use the physical counter and timer (CNTHCTL_EL2.EL1PCTEN|EL1PCEN).
    mov     x0, #3
    msr     cnthctl_el2, x0
    mov     x0, #0x3c5
    msr     spsr_el2, x0
    adr     x0, el1_entry
    msr     elr_el2, x0
    isb
    eret

el1_entry:
    // _start set SP at the boot EL (EL2 under virtualization=on, and eret
    // to EL1h selects EL1's own SP bank, still at its reset value). Set it
    // again here so the bl/ret below push to the reserved stack, not VA 0.
    ldr     x0, =stack_top
    mov     sp, x0
    bl      mmu_on
    ldr     x0, =msg_mmu
    bl      puts
    ldr     x0, =msg_enter
    bl      puts

    // The module masks interrupts and parks the other CPUs before it calls
    // the stub. The stub masks them again, but enter the way the phone does.
    msr     daifset, #0xf
    ldr     x0, =BOOT_ARGS_PA
    ldr     x1, =ENTRY_PA
    ldr     x2, =WINDOW_VA
    mov     x3, #0              // the host did not dirty the window
#ifdef FB_PA
    ldr     x4, =FB_PA          // framebuffer VA (=PA, identity below), 0: none
    ldr     x5, =FB_BYTES
#else
    mov     x4, #0              // no framebuffer defined: stub skips the bar
    mov     x5, #0
#endif
    ldr     x9, =STUB_PA
    blr     x9

    ldr     x0, =msg_returned
    bl      puts
1:  wfi
    b       1b

// Identity map: L1[0] is 0x00000000 as Device-nGnRnE (the UART), L1[1] is
// 0x40000000 as Normal WB inner-shareable (RAM), L1[2] maps the same RAM at
// 0x80000000 so the window has a virtual address that is not its physical one,
// as the module's memremap does.
mmu_on:
    ldr     x0, =l1_table
    mov     x1, #0
    mov     x2, #(4096 / 16)
1:  stp     x1, x1, [x0], #16
    subs    x2, x2, #1
    b.ne    1b

    ldr     x0, =l1_table
    mov     x1, #0x401              // 0x00000000, block, AF, AttrIdx 0
    str     x1, [x0]
    ldr     x1, =0x40000705         // 0x40000000, block, AF, SH, AttrIdx 1
    str     x1, [x0, #8]
    str     x1, [x0, #16]           // the same RAM again at 0x80000000

    // The window's own 1 GiB block, at whatever address the layout chose. The
    // stub is entered through its physical address while the MMU is still on,
    // so a window outside the two blocks above must be mapped or the first
    // stub instruction is a translation fault. WINDOW_VA is a block base here
    // (the layout aligns the window), so the table entry is its own address
    // with the same Normal WB attributes.
    ldr     x1, =WINDOW_VA
    ldr     x3, =0x3fffffff
    bic     x1, x1, x3
    ldr     x4, =0x705
    orr     x1, x1, x4
    lsr     x2, x1, #30
    and     x2, x2, #0x1ff
    cmp     x2, #2                  // 0x0..0x80000000 are already identity
    b.lo    7f
    str     x1, [x0, x2, lsl #3]
7:
    // The stub's own block, same reasoning: the stub sits at the window's
    // last page, so a window whose used end crosses a 1 GiB boundary puts
    // the stub in the next block, which the window entry does not cover
    // (and L1[2]'s preset alias would fetch RAM at 0x40000000 instead).
    ldr     x1, =STUB_PA
    ldr     x3, =0x3fffffff
    bic     x1, x1, x3
    ldr     x4, =0x705
    orr     x1, x1, x4
    lsr     x2, x1, #30
    and     x2, x2, #0x1ff
    cmp     x2, #2
    b.lo    8f
    str     x1, [x0, x2, lsl #3]
8:
#ifdef FB_PA
    // The framebuffer's own block, identity VA=PA like the window block
    // above: the stub paints through x4 while the MMU is still on, so a
    // frame outside the preset blocks must be mapped or the bar is a
    // translation fault. FB_PA=0 lands on L1[0] and is skipped (b.lo).
    ldr     x1, =FB_PA
    ldr     x3, =0x3fffffff
    bic     x1, x1, x3
    ldr     x4, =0x705
    orr     x1, x1, x4
    lsr     x2, x1, #30
    and     x2, x2, #0x1ff
    cmp     x2, #2
    b.lo    9f
    str     x1, [x0, x2, lsl #3]
9:
#endif

    ldr     x1, =0xFF00             // MAIR: 0 = Device nGnRnE, 1 = Normal WB
    msr     mair_el1, x1
    ldr     x1, =0x803519           // T0SZ 25 (39-bit), WB/WB, inner, 4K, EPD1
    msr     tcr_el1, x1
    msr     ttbr0_el1, x0
    dsb     sy
    tlbi    vmalle1
    dsb     sy
    isb
    ic      iallu
    dsb     sy
    isb
    mrs     x1, sctlr_el1
    orr     x1, x1, #1              // M
    orr     x1, x1, #4              // C
    orr     x1, x1, #(1 << 12)      // I
    msr     sctlr_el1, x1
    isb
    ret

uart_init:
    ldr     x1, =0x09000000
    mov     w2, #0x301              // UARTEN | TXE | RXE
    str     w2, [x1, #0x30]
    mov     w2, #0x70               // 8N1, FIFOs
    str     w2, [x1, #0x2c]
    ret

// puts: x0 = NUL-terminated string, physical. Clobbers x9, x10, x11.
puts:
    ldr     x9, =0x09000000
1:  ldrb    w10, [x0], #1
    cbz     w10, 2f
3:  ldr     w11, [x9, #0x18]
    tbnz    w11, #5, 3b
    str     w10, [x9]
    b       1b
2:  ret

    .section .rodata
msg_start:    .asciz "MIMIC host: MMU off, about to turn it on\n"
msg_el3:      .asciz "MIMIC host: started at EL3, dropping to EL1 non-secure\n"
msg_el2:      .asciz "MIMIC host: started at EL2, dropping to EL1\n"
msg_mmu:      .asciz "MIMIC host: MMU and caches on, calling the real stub\n"
msg_enter:    .asciz "MIMIC host: entering the stub with the layout's boot_args\n"
msg_returned: .asciz "MIMIC host: FAIL, the stub returned\n"

    .section .bss
    .balign 4096
l1_table:
    .space 4096
    .balign 16
    .space 4096
stack_top:
