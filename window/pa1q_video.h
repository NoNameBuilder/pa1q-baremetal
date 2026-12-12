// The framebuffer the handoff bar is painted on.
//
// The module paints its progress bar into a framebuffer the caller names
// explicitly (fb=ADDR, or a live userspace mapping resolved to one physical
// run): a black screen then means "the stub never ran", and a bar means it
// did. The bootloader's splash region is reported, never painted -- Android's
// display driver owns it by the time a module loads. The caller may know the
// region's size but not the panel's geometry; this decides the frame from
// whatever it was given and refuses a frame that cannot be painted safely.
//
// Freestanding like the window code: the module and the host test compile the
// same functions.
#ifndef PA1Q_VIDEO_H
#define PA1Q_VIDEO_H

#ifdef __KERNEL__
#include <linux/types.h>
#else
#include <stdint.h>
#endif

// The panel's native mode: the S25 is 1080x2340 at @3x (360x780 points). These
// are only defaults for the bar; the image's own display path does not use them.
#define PA1Q_PANEL_WIDTH  1080u
#define PA1Q_PANEL_HEIGHT 2340u
#define PA1Q_PANEL_DEPTH  32u

// Sanity bounds for a frame described on the command line. The panel is
// 1080x2340; anything past these is a bad parameter, not a bigger screen, and
// the multiply that computes one frame's size must not wrap. These are the
// bar/scanout bounds only: XNU BootProgress paints a narrower subset (the
// PA1Q_BP_* limits below), so a frame inside these bounds can still be
// unpaintable there; consumers warn, setup does not tighten to BootProgress
// limits (the warn-only experiment stays legal).
#define PA1Q_VIDEO_MAX_DIM   16384u
#define PA1Q_VIDEO_MAX_ROW   65536u
#define PA1Q_VIDEO_MAX_BYTES (256ull << 20)

// BootProgress geometry() limits (drivers/BootProgress/BootProgress.c):
// the early XNU screen console binds only inside these; outside them it
// unbinds and panic output falls to the headless log. Single source for
// the module gate (handoff.c, go-only) and pa1q_video_boot_args; the
// loader keeps its own copy in go.c. Alignment: base and pitch are whole
// 32-bit pixels.
#define PA1Q_BP_MIN_WIDTH  18u
#define PA1Q_BP_MIN_HEIGHT 294u
#define PA1Q_BP_MAX_DIM    8192u
#define PA1Q_BP_MAX_ROW    32768u
#define PA1Q_BP_MAX_BYTES  (64ull << 20)
#define PA1Q_BP_ALIGN      4u

struct pa1q_video_request {
    uint64_t address;      // physical; 0: the caller has no framebuffer
    uint64_t region_bytes; // the reserved region's size, 0 when it is not known
    uint64_t row_bytes;    // 0: width * 4
    uint64_t width;        // 0: PA1Q_PANEL_WIDTH
    uint64_t height;       // 0: PA1Q_PANEL_HEIGHT
    uint64_t depth;        // 0: PA1Q_PANEL_DEPTH
};

struct pa1q_video {
    uint64_t base;
    uint64_t bytes; // one frame: row_bytes * height
    uint64_t row_bytes;
    uint64_t width;
    uint64_t height;
    uint64_t depth;
};

enum pa1q_video_result {
    PA1Q_VIDEO_OK = 0,
    PA1Q_VIDEO_NONE,         // no address: no bar, and that is not an error
    PA1Q_VIDEO_BAD_GEOMETRY, // no height, a row too short or too wide, a
                             // frame larger than PA1Q_VIDEO_MAX_BYTES, a
                             // depth other than the 32 the renderer writes,
                             // or a frame that wraps the address space
    PA1Q_VIDEO_TOO_SMALL,    // the region cannot hold one frame
};

// Fill `video` from `request`, applying the defaults. PA1Q_VIDEO_NONE leaves it
// zeroed. The result is the reason a frame was refused, for the caller's log.
int pa1q_video_setup(const struct pa1q_video_request *request, struct pa1q_video *video);

// True when painting the frame would write into the handoff's own memory: the
// window, or the stack reserve just below it. The caller drops the bar then.
int pa1q_video_overlaps(const struct pa1q_video *video, uint64_t window_base,
                        uint64_t window_size, uint64_t stack_reserve);

// The Video[6] block boot_args carries, in DarwinBoot's order.
void pa1q_video_boot_args(const struct pa1q_video *video, uint64_t video_block[6]);

#endif
