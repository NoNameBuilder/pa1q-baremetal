// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// pa1q_enter: the module's last C call. It swaps TTBR0 for the identity map
// trans_pgd_idmap_page() built and sets TCR.T0SZ to match it, then loads the
// six registers the stub takes, points SP at a physical stack, and branches
// to the stub's physical address.
//
// It runs with the MMU on, so every load before `mov sp` is a kernel virtual
// address (TTBR1: code, data, stack) and every load after it would not be.
// There is none after it, and the branch target is physical because the
// identity map covers that one page. The stub touches no stack at all (its
// cleans return through x30, not bl), so the physical SP set here is only
// for a payload entry that pushes before installing its own stack.
//
//   x0 = ttbr0 (the identity map's table, already in phys_to_ttbr form)
//   x1 = t0sz for TCR_EL1.T0SZ
//   x2 = struct pa1q_jump:
//        +0  boot_args, physical   +8  entry, physical
//        +16 window, virtual       +24 window bytes
//        +32 framebuffer, virtual  +40 framebuffer bytes
//        +48 stack top, physical   +56 stub, physical
//
    .text
    .globl pa1q_enter
    .type pa1q_enter, %function
pa1q_enter:
    // Mask FIQ and SError too: from here until the stub runs, an exception
    // would take the physical SP as a virtual address under the new TTBR0.
    msr     daifset, #0xf
    // Clear EL1 debug state DAIF does not mask: Linux perf
    // hw-breakpoints leave MDSCR_EL1.MDE/KDE set with DBGBCRn
    // enables, and XNU only ORs MDSCR_TDCC into the inherited
    // value, so armed breakpoints would live through its entry.
    // With MDE=KDE=0 the breakpoint registers are inert.
    msr     mdscr_el1, xzr
    // Mask the virtual counter: Linux may leave CNTV_CTL.ENABLE set with
    // CVAL already past, and nothing masks it on the way in -- XNU only
    // rewrites CNTV_TVAL later, before enabling its own timer. Bit 1
    // (IMASK) set with ENABLE clear keeps it quiet until then.
    mov     x9, #2
    msr     cntv_ctl_el0, x9
    // Reset FP control/status: XNU never resets either in start.s and
    // runs only integer code before enabling FP itself, so a leaked
    // non-default FPCR from Linux EL1 would survive into its entry.
    msr     fpcr, xzr
    msr     fpsr, xzr
    msr     ttbr0_el1, x0
    mrs     x9, tcr_el1
    bic     x9, x9, #0x3f
    orr     x9, x9, x1
    msr     tcr_el1, x9
    isb
    tlbi    vmalle1
    dsb     sy
    isb

    mov     x9, x2
    ldp     x0, x1, [x9, #0]
    ldp     x2, x3, [x9, #16]
    ldp     x4, x5, [x9, #32]
    ldr     x6, [x9, #48]
    ldr     x7, [x9, #56]
    mov     sp, x6
    br      x7
    .size pa1q_enter, . - pa1q_enter

// The Linux variant: same TTBR0/TCR dance, same struct, but the stub must
// hand the payload x0 = DTB and x1 = x2 = x3 = 0 (arm64 booting.rst, primary
// CPU registers; a nonzero x1 only earns a pr_err from the kernel). The stub
// branches `br x1` after its MMU-off sequence, so x1 cannot simply be zeroed
// here --- it is the branch target. Instead this variant keeps the entry in
// x7, which the stub never touches (its cleans clobber x8-x11 and NZCV only;
// x0-x7 survive), and points x1 at a two-instruction trampoline the caller
// copied into the stub page at offset 256: `mov x1, xzr; br x7`. The
// trampoline sits in the same identity-mapped page as the stub, so it is
// still fetchable once the MMU is off. x2/x3 are zeroed here and preserved
// by the stub (the caller passes window_bytes = fb = 0 in linux mode, so
// neither clean runs). pa1q_enter above is unchanged: XNU keeps x1 = entry.
    .globl pa1q_enter_linux
    .type pa1q_enter_linux, %function
pa1q_enter_linux:
    msr     daifset, #0xf
    msr     mdscr_el1, xzr
    mov     x9, #2
    msr     cntv_ctl_el0, x9
    msr     fpcr, xzr
    msr     fpsr, xzr
    msr     ttbr0_el1, x0
    mrs     x9, tcr_el1
    bic     x9, x9, #0x3f
    orr     x9, x9, x1
    msr     tcr_el1, x9
    isb
    tlbi    vmalle1
    dsb     sy
    isb

    mov     x9, x2
    ldp     x0, x1, [x9, #0]
    ldp     x2, x3, [x9, #16]
    ldp     x4, x5, [x9, #32]
    ldr     x6, [x9, #48]
    ldr     x7, [x9, #56]
    mov     sp, x6
    // x8 = stub page, x7 = payload entry, x1 = trampoline in the stub page.
    mov     x8, x7
    mov     x7, x1
    add     x1, x8, #256
    mov     x2, xzr
    mov     x3, xzr
    br      x8
    .size pa1q_enter_linux, . - pa1q_enter_linux
