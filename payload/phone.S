// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// The first payload for the phone: a breadcrumb that proves the whole late
// load, with no XNU and no drivers in the way.
//
// The stub branches here with x0 = boot_args (physical), EL1, MMU, D-cache and
// I-cache off, DAIF masked, one core running. This payload paints a green bar
// in the middle of the panel through the framebuffer the boot_args name, then
// checks the state the stub promised, paints a yellow bar beside it, and
// halts. It never returns: the phone is brought back by a hard reboot, as
// every jump is.
//
// Colours on the panel, top to bottom:
//   blue    the injector painted it before it parked the CPUs
//   green   this payload is running, and boot_args' Video block is right
//   yellow  EL1, MMU/D-cache/I-cache off, DAIF masked: the stub contract held
//
// Position independent on purpose: the layout copies the segment to a window
// base it only learns at load time, so every address here is PC-relative or a
// register. No literal pool, no globals, no stack.

    .section .text, "ax", %progbits
    .globl _start
    .type _start, %function
_start:
    mov     x19, x0                 // boot_args, physical

    // Video: base, row bytes, width, height, depth (u64 each at 0x28).
    cbz     x19, halt
    ldr     x10, [x19, #0x28]       // framebuffer base
    cbz     x10, halt
    ldr     x11, [x19, #0x38]       // row bytes
    cbz     x11, halt
    ldr     x12, [x19, #0x48]       // height
    cmp     x12, #64                // room for the green and yellow bars
    b.lo    halt
    ldr     x13, [x19, #0x50]       // depth
    cmp     x13, #32
    b.ne    halt

    // The green bar: 16 rows from the middle of the panel. The blue bar is
    // the top sixteenth, so the two never overlap.
    lsr     x14, x12, #1
    mul     x15, x11, x14
    add     x15, x10, x15           // first green row
    mov     w16, #0x00FF
    movk    w16, #0xFF00, lsl #16   // BGRA 0xFF00FF00: opaque green
    mov     x17, #16                // rows
    mov     x18, x11
    lsr     x18, x18, #2            // words per row
paint_green_row:
    mov     x20, x18
    mov     x21, x15
paint_green_word:
    cbz     x20, green_row_done
    str     w16, [x21], #4
    subs    x20, x20, #1
    b.ne    paint_green_word
green_row_done:
    add     x15, x15, x11
    subs    x17, x17, #1
    b.ne    paint_green_row

    // The stub's promises. A failure keeps the green bar and no yellow one.
    mrs     x9, CurrentEL
    lsr     x9, x9, #2
    cmp     x9, #1
    b.ne    halt
    mrs     x9, sctlr_el1
    mov     x10, #1
    orr     x10, x10, #4
    orr     x10, x10, #(1 << 12)
    tst     x9, x10                 // M, C and I all clear
    b.ne    halt
    mrs     x9, daif
    and     x9, x9, #0x3c0
    cmp     x9, #0x3c0
    b.ne    halt

    // Yellow: the 16 rows after the green ones. x15 already points there.
    mov     w16, #0xFF00
    movk    w16, #0xFFFF, lsl #16   // BGRA 0xFFFFFF00: opaque yellow
    mov     x17, #16
paint_yellow_row:
    mov     x20, x18
    mov     x21, x15
paint_yellow_word:
    cbz     x20, yellow_row_done
    str     w16, [x21], #4
    subs    x20, x20, #1
    b.ne    paint_yellow_word
yellow_row_done:
    add     x15, x15, x11
    subs    x17, x17, #1
    b.ne    paint_yellow_row

    // The MMU and caches are off, so these stores were Device writes straight
    // to memory; the panel reads memory, not a cache. Nothing to clean.

halt:
    wfe
    b       halt
    .size _start, . - _start
