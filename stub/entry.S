// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// pa1q_handoff: the last few hundred instructions between a running Linux and
// a payload that believes iBoot just handed it the phone.
//
// Position independent on purpose: no globals, no literal pool, no stack, no
// return. The injector copies this blob anywhere executable, passes the six
// registers below and calls it like a function (a module can; an
// arbitrary-write injector jumps to it after cleaning its own code).
//
// In:  x0 = boot_args, physical      x1 = payload entry, physical
//      x2 = window, virtual          x3 = window bytes (0: already clean)
//      x4 = framebuffer, virtual     x5 = framebuffer bytes (x4 = 0: none)
// Out: never. x0 still holds boot_args at the branch.
//
// x2..x5 are the addresses the caller's page tables give for those bytes, and
// are used only while the MMU is still on: the bar is written through x4 and
// both ranges are cleaned through x2/x4. x0 and x1 are physical because XNU
// reads them after the switch, when a virtual address means nothing.
//
// What the caller must have done already, because none of it can be done from
// here once the MMU is off:
//   - powered the other CPUs off (PSCI CPU_OFF; a spin park is not enough:
//     CPU_ON on a spinning core answers ALREADY_ON and the core's memory
//     still runs this image);
//   - stopped or quiesced the DMA masters that write memory (the display's
//     scanout and UFS are the two that matter);
//   - copied the payload, the boot_args, the ADT, the ramdisk and the trust
//     cache into the window;
//   - cleaned the blob's own code out of the D-cache if it wrote it with the
//     MMU on (a module's text is already coherent).
//
// What it does: masks the interrupts, leaves a blue bar over the top sixteenth
// of the framebuffer (so a black screen is distinguishable from a stub that
// never ran), cleans the bar and the window to the point of coherency,
// invalidates the I-cache, sets SCTLR_EL1 to the kexec INIT_SCTLR_EL1_MMU_OFF
// value (cpu_soft_restart, arch/arm64/kernel/cpu-reset.S), and branches.
// No path here touches SP: the caller's stack page is not identity-mapped
// under the TTBR0 this runs with, so the cleans are reached by adr+b with
// the return address in x30, never by bl.

#include "handoff.inc"

    .section .stub, "ax", %progbits
    .globl pa1q_handoff
    .type  pa1q_handoff, %function
pa1q_handoff:
    // Landing pad: reached by the indirect `br x7` in pa1q_enter, which
    // faults under SCTLR_EL1.BT1 (FEAT_BTI) without a `bti j` here.
    // Dormant on kernels without BTI_KERNEL, one instruction either way.
    bti     j
    msr     daifset, #0xf

    // The breadcrumb: PA1Q_BAR_COLOR (BGRA), the same fraction of the frame
    // the UEFI loader used, rounded down to a pair of words. The injector
    // overrides the colour so its bar differs from every module stage; the
    // host test keeps the default.
    cbz     x4, 2f
    lsr     x9, x5, #4
    bic     x9, x9, #7
    // A frame smaller than 128 bytes rounds the bar to nothing; skip the store
    // rather than write one pair into a buffer the caller sized exactly.
    cbz     x9, 2f
    movz    w10, #(PA1Q_BAR_COLOR & 0xffff)
    movk    w10, #((PA1Q_BAR_COLOR >> 16) & 0xffff), lsl #16
    mov     x11, x4
1:  stp     w10, w10, [x11], #8
    subs    x9, x9, #8
    b.hi    1b
    // The panel reads memory, not our cache: clean the bar it must see. A
    // Device mapping has nothing to clean, and the caller passes x4 = 0 then.
    mov     x8, x4
    add     x9, x4, x5, lsr #4
    adr     x30, 2f
    b       pa1q_clean
2:
    // The window: the payload's code and the args the caller built with the
    // MMU and the caches on. x3 = 0 means the caller cleaned it itself.
    cbz     x3, 3f
    mov     x8, x2
    add     x9, x2, x3
    adr     x30, 3f
    b       pa1q_clean
3:

    // No instruction we are about to fetch may come from a stale I-cache line.
    ic      iallu
    dsb     sy
    isb

    // MMU, D-cache and I-cache off, the value cpu_soft_restart writes
    // (arch/arm64/kernel/cpu-reset.S:32-37): INIT_SCTLR_EL1_MMU_OFF
    // (arch/arm64/include/asm/sysreg.h:806) for this little-endian kernel
    // (CONFIG_CPU_BIG_ENDIAN unset, so ENDIAN_SET_EL1 is 0):
    // LSMAOE bit29 | nTLSMD bit28 | EIS bit22 | TSCXT bit20 | EOS bit11.
    // RES1 bits read as one whatever is written. Clearing only M/C/I would
    // hand the next kernel Linux's A/SA/WXN state for the MMU-off window.
    movz    x9, #0x0800
    movk    x9, #0x3050, lsl #16
    msr     sctlr_el1, x9
    isb

    // Every translation we made is gone; the branch is physical.
    tlbi    vmalle1
    dsb     sy
    isb

    br      x1
    .size pa1q_handoff, . - pa1q_handoff

// Clean the D-cache over [x8, x9) to the point of coherency. x8 is rounded
// down to a cache line; x9 is exclusive and rounded up by the loop. Clobbers
// x8 (rounded, then advanced to the end), x10, x11 and NZCV, so x0..x7 survive.
    .globl pa1q_clean
    .type  pa1q_clean, %function
pa1q_clean:
    // The stores above may still be in the store buffer; clean by VA does not
    // order against them without this.
    dsb     sy
    mrs     x10, ctr_el0
    ubfx    x10, x10, #16, #4
    mov     x11, #4
    lsl     x10, x11, x10           // DminLine bytes
    sub     x11, x10, #1
    bic     x8, x8, x11
1:  dc      civac, x8
    add     x8, x8, x10
    cmp     x8, x9
    b.lo    1b
    dsb     sy
    ret
    .size pa1q_clean, . - pa1q_clean
