// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// The harness's stand-in for XNU: the first code to run after the stub. It
// checks the state the stub promised and the data the host left in the window,
// then switches the machine off. Every check is one the real payload depends
// on, and every failure names itself on the UART.

    .include "handoff.inc"

    .section .payload, "ax", %progbits
    .globl payload_entry
payload_entry:
    mov     x20, x0

    mrs     x9, CurrentEL
    lsr     x9, x9, #2
    cmp     x9, #1
    b.ne    fail_el
    mrs     x9, sctlr_el1
    tst     x9, #1
    b.ne    fail_mmu
    tst     x9, #4
    b.ne    fail_dcache
    tst     x9, #(1 << 12)
    b.ne    fail_icache
    // And the RES1/promised bits of INIT_SCTLR_EL1_MMU_OFF are still set:
    // LSMAOE (29) | nTLSMD (28) | EIS (22) | TSCXT (20) | EOS (11). Clearing
    // only M/C/I would hand XNU Linux's A/SA/WXN state for the MMU-off window.
    ldr     x10, =0x30500800
    and     x11, x9, x10
    cmp     x11, x10
    b.ne    fail_sctlr
    // Forbidden bits must be clear, not merely absent from the subset
    // check above: A (1), SA (3) and WXN (19) are the hazards entry.S
    // warns about handing to the next kernel for the MMU-off window.
    ldr     x10, =0x8000a
    tst     x9, x10
    b.ne    fail_sctlr

    // Every interrupt is masked: no exception may land on the vector table
    // Linux left behind. 0x3c0 is D, A, I and F.
    mrs     x9, daif
    and     x9, x9, #0x3c0
    cmp     x9, #0x3c0
    b.ne    fail_daif

    // A valid AAPCS64 stack, and not on top of the window's own bytes.
    mov     x9, sp
    tst     x9, #0xf
    b.ne    fail_sp
    ldr     x10, =WINDOW_PA
    cmp     x9, x10
    b.lo    sp_ok
    ldr     x11, =WINDOW_SIZE
    add     x10, x10, x11
    cmp     x9, x10
    b.lo    fail_sp
sp_ok:

    // The first instruction of the payload is in the window it was laid out in.
    adr     x9, payload_entry
    ldr     x10, =WINDOW_PA
    cmp     x9, x10
    b.lo    fail_entry
    ldr     x10, =ARGS_PA
    cmp     x9, x10
    b.hs    fail_entry

#ifdef PA1Q_HOST_PAINTS
    // The caller passed x4 = 0, so the stub must not have painted. A stray write
    // would land at VA 0, which the host pointed at SCRATCH_PA; clean the line
    // first (with the MMU off a VA is a PA) so a dirty line cannot hide it.
    ldr     x9, =SCRATCH_PA
    dc      civac, x9
    dsb     sy
    ldr     x10, [x9]
    ldr     x11, =SCRATCH_SENTINEL
    cmp     x10, x11
    b.ne    fail_no_frame
#endif

    ldr     x9, =ARGS_PA
    cmp     x20, x9
    b.ne    fail_args
    ldrh    w9, [x20, #BA_REVISION]
    cmp     w9, #2
    b.ne    fail_revision
    ldrh    w9, [x20, #BA_VERSION]
    cmp     w9, #2
    b.ne    fail_version
    ldr     x9, [x20, #BA_PHYSICALBASE]
    ldr     x10, =WINDOW_PA
    cmp     x9, x10
    b.ne    fail_base
    ldr     x9, [x20, #BA_MEMORYSIZE]
    ldr     x10, =WINDOW_SIZE
    cmp     x9, x10
    b.ne    fail_size
    ldr     x9, [x20, #BA_MEMORYSIZEACTUAL]
    cmp     x9, x10
    b.ne    fail_size_actual
    ldr     w9, [x20, #BA_COMMANDLINE]
    ldr     w10, =0x0000762d         // "-v"
    cmp     w9, w10
    b.ne    fail_cmdline
    tst     x20, #0xf
    b.ne    fail_args_align

    // The panel the boot_args name: what XNU's display will scan out. The
    // module's pa1q_video_boot_args() builds these six words; a wrong offset
    // here is a black first boot, not a failed handoff.
    ldr     x9, [x20, #BA_VIDEO]
    ldr     x10, =FB_PA
    cmp     x9, x10
    b.ne    fail_video
    ldr     x9, [x20, #(BA_VIDEO + 8)]
    cmp     x9, #0
    b.ne    fail_video
    ldr     x9, [x20, #(BA_VIDEO + 16)]
    ldr     x10, =FB_ROW_BYTES
    cmp     x9, x10
    b.ne    fail_video
    ldr     x9, [x20, #(BA_VIDEO + 24)]
    ldr     x10, =FB_WIDTH
    cmp     x9, x10
    b.ne    fail_video
    ldr     x9, [x20, #(BA_VIDEO + 32)]
    ldr     x10, =FB_HEIGHT
    cmp     x9, x10
    b.ne    fail_video
    ldr     x9, [x20, #(BA_VIDEO + 40)]
    cmp     x9, #32
    b.ne    fail_video

    // TopOfKernelData: after the args, inside the window.
    ldr     x9, [x20, #BA_TOP_OF_KERNEL_DATA]
    cmp     x9, x20
    b.lo    fail_top
    ldr     x10, =WINDOW_PA
    ldr     x11, =WINDOW_SIZE
    add     x10, x10, x11
    cmp     x9, x10
    b.hi    fail_top

    // The tree pointer and its length are both there or both zero.
    ldr     x9, [x20, #BA_DEVICETREE]
    ldr     w10, [x20, #BA_DEVICETREELENGTH]
    cbnz    x9, tree_present
    cbnz    w10, fail_tree_len
    b       tree_ok
tree_present:
    cbz     w10, fail_tree_len
tree_ok:

    // The window: written with the caches on, so it is here only if the stub
    // cleaned it to the point of coherency.
    ldr     x9, =MAGIC_PA
    ldr     x10, [x9]
    ldr     x11, =0x004b4f2d51314150 // "PA1Q-OK\0"
    cmp     x10, x11
    b.ne    fail_magic

    // The breadcrumb: the bar is in memory, and the word after it is not.
#ifdef PA1Q_TINY_FB
    // A frame smaller than 128 bytes rounds the bar to nothing: the stub
    // must skip the store entirely (the frame is zero-filled), not write
    // one pair into a buffer the caller sized exactly.
    ldr     x9, =FB_PA
    ldr     w10, [x9]
    cbnz    w10, fail_bar
    b       bar_done
#endif
    ldr     x9, =FB_PA
    ldr     w10, [x9]
    ldr     w11, =PA1Q_BAR_COLOR
    cmp     w10, w11
    b.ne    fail_bar
    // The bar's last pair and its midpoint, not only its first word: a
    // stub that paints one pair and clean-skips the rest must fail here.
    // Bar bytes are (FB_BYTES/16) rounded down to a word pair, as in entry.S.
    ldr     x10, =(FB_BYTES / 16)
    bic     x10, x10, #7
    sub     x12, x10, #8
    add     x12, x9, x12
    ldr     w10, [x12]
    cmp     w10, w11
    b.ne    fail_bar
    // (x10 holds the colour word now, so reload the bar size for the
    // midpoint instead of reusing the register.)
    ldr     x12, =(FB_BYTES / 16)
    bic     x12, x12, #7
    lsr     x12, x12, #1
    bic     x12, x12, #7
    add     x12, x9, x12
    ldr     w10, [x12]
    cmp     w10, w11
    b.ne    fail_bar
    ldr     x10, =(FB_BYTES / 16)
    add     x9, x9, x10
    ldr     w10, [x9]
    cbnz    w10, fail_bar_past
bar_done:

    ldr     x0, =msg_pass
    bl      puts
    b       poweroff

fail_el:         ldr x0, =tag_el;         b fail
fail_mmu:        ldr x0, =tag_mmu;        b fail
fail_dcache:     ldr x0, =tag_dcache;     b fail
fail_icache:     ldr x0, =tag_icache;     b fail
fail_sctlr:      ldr x0, =tag_sctlr;      b fail
fail_daif:       ldr x0, =tag_daif;       b fail
fail_sp:         ldr x0, =tag_sp;         b fail
fail_entry:      ldr x0, =tag_entry;      b fail
fail_args:       ldr x0, =tag_args;       b fail
fail_args_align: ldr x0, =tag_args_align; b fail
fail_revision:   ldr x0, =tag_revision;   b fail
fail_version:    ldr x0, =tag_version;    b fail
fail_base:       ldr x0, =tag_base;       b fail
fail_size:       ldr x0, =tag_size;       b fail
fail_size_actual: ldr x0, =tag_size_actual; b fail
fail_tree_len:   ldr x0, =tag_tree_len;   b fail
fail_video:      ldr x0, =tag_video;      b fail
fail_top:        ldr x0, =tag_top;        b fail
fail_cmdline:    ldr x0, =tag_cmdline;    b fail
fail_magic:      ldr x0, =tag_magic;      b fail
fail_bar:        ldr x0, =tag_bar;        b fail
fail_bar_past:   ldr x0, =tag_bar_past;   b fail
fail_no_frame:   ldr x0, =tag_no_frame;   b fail

fail:
    mov     x21, x0
    ldr     x0, =msg_fail
    bl      puts
    mov     x0, x21
    bl      puts
    mov     w0, #10
    bl      putc

poweroff:
    ldr     x0, =0x84000008          // PSCI SYSTEM_OFF
    hvc     #0
1:  wfi
    b       1b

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

// putc: w0 = character. Clobbers x9, x11.
putc:
    ldr     x9, =0x09000000
1:  ldr     w11, [x9, #0x18]
    tbnz    w11, #5, 1b
    str     w0, [x9]
    ret

    .section .rodata
msg_pass: .asciz "PA1Q PASS: EL1, MMU and caches off, boot_args, window clean, breadcrumb\n"
msg_fail: .asciz "PA1Q FAIL: "
tag_el:          .asciz "not at EL1"
tag_mmu:         .asciz "MMU still on"
tag_dcache:      .asciz "D-cache still on"
tag_icache:      .asciz "I-cache still on"
tag_sctlr:       .asciz "SCTLR_EL1 lost its INIT_SCTLR_EL1_MMU_OFF bits"
tag_daif:        .asciz "interrupts are not masked"
tag_sp:          .asciz "the stack is not a usable stack"
tag_entry:       .asciz "the payload is not in the window"
tag_args:        .asciz "x0 is not boot_args"
tag_args_align:  .asciz "boot_args is not 16-byte aligned"
tag_revision:    .asciz "revision"
tag_version:     .asciz "version"
tag_base:        .asciz "PhysicalBase"
tag_size:        .asciz "MemorySize"
tag_size_actual: .asciz "MemorySizeActual"
tag_tree_len:    .asciz "DeviceTree and its length disagree"
tag_video:       .asciz "the Video block"
tag_top:         .asciz "TopOfKernelData"
tag_cmdline:     .asciz "command line"
tag_magic:       .asciz "the window was not cleaned"
tag_bar:         .asciz "the breadcrumb is not in memory"
tag_bar_past:    .asciz "the breadcrumb wrote past its bar"
tag_no_frame:    .asciz "the stub painted with no framebuffer"
