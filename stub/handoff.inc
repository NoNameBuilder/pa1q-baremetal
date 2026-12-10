// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// The handoff ABI, as XNU takes it (Darwin 23+ pexpert/pexpert/arm64/boot.h).
// Every field is little-endian; the offsets are the ones Pagani's loader
// asserts, and the harness checks them byte for byte.
//
// In registers:
//   x0 = boot_args, physical          x1 = payload entry, physical
//   x2 = the window, virtual          x3 = its size in bytes
//   x4 = framebuffer, virtual (0)     x5 = its size in bytes
// x2/x4 are used only while the MMU is on, then dropped; x0/x1 are physical.
// At the branch: EL1, MMU off, D-cache off, I-cache off, DAIF masked, one
// core running. Nothing else is promised; only x0 is meaningful to XNU.

// The colour of the bar: BGRA 0xFF0000FF, opaque blue, the one the stub paints.
// The harness's module-side run has the host paint it green instead, so a stub
// that painted on a zero x4 is caught by the payload's colour check.
#ifndef PA1Q_BAR_COLOR
#define PA1Q_BAR_COLOR 0xFF0000FF
#endif

.equ BA_REVISION,          0x000   // u16
.equ BA_VERSION,           0x002   // u16
.equ BA_VIRTUALBASE,       0x008   // u64
.equ BA_PHYSICALBASE,      0x010   // u64
.equ BA_MEMORYSIZE,        0x018   // u64
.equ BA_TOP_OF_KERNEL_DATA,0x020   // u64
.equ BA_VIDEO,             0x028   // u64[6]: base, row-pixels?, row-bytes, width, height, depth
.equ BA_MACHINETYPE,       0x058   // u32
.equ BA_DEVICETREE,        0x060   // u64, the ADT
.equ BA_DEVICETREELENGTH,  0x068   // u32
.equ BA_COMMANDLINE,       0x06c   // char[1024]
.equ BA_BOOTFLAGS,         0x470   // u64
.equ BA_MEMORYSIZEACTUAL,  0x478   // u64
.equ BA_SIZE,              0x480

// The window this harness hands over. On the phone the injector picks it; the
// numbers here are only the harness's.
.equ WINDOW_PA,            0x48000000
#ifndef WINDOW_SIZE
.equ WINDOW_SIZE,          0x00100000
#endif
.equ ARGS_PA,              0x48070000
.equ MAGIC_PA,             0x48080000
.equ FB_PA,                0x47000000
#ifndef FB_BYTES
.equ FB_BYTES,             0x00010000
#endif

// The harness maps physical 0x40000000..0x80000000 a second time at
// 0x80000000..0xC0000000, so the window and the framebuffer have a virtual
// address that is not their physical one. The injector's memremap is the same
// idea: the stub writes and cleans through the MMU, then branches physical.
.equ VA_OFFSET,            0x40000000
.equ WINDOW_VA,            (WINDOW_PA + VA_OFFSET)
.equ FB_VA,                (FB_PA + VA_OFFSET)
.equ FB_ROW_BYTES,         0x00000200
.equ FB_WIDTH,             128
.equ FB_HEIGHT,            128

// The harness's trap for a stub that paints when the caller said there is no
// framebuffer (x4 = 0). It maps VA 0 at this block and puts a sentinel in it, so
// a stray paint lands somewhere the payload can see. "NOBAR" little-endian.
.equ SCRATCH_PA,           0x4A000000
.equ SCRATCH_SENTINEL,     0x0000005241424F4E
