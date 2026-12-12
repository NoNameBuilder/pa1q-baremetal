// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// The framebuffer decision, shared by the module and the host test.

#include "pa1q_video.h"

static void zero_video(struct pa1q_video *video)
{
    video->base = 0;
    video->bytes = 0;
    video->row_bytes = 0;
    video->width = 0;
    video->height = 0;
    video->depth = 0;
}

int pa1q_video_setup(const struct pa1q_video_request *request, struct pa1q_video *video)
{
    // Zero before the request check too: a missing request must leave the
    // frame empty like every other refusal, not stale poison a caller
    // could hand to pa1q_video_boot_args.
    if (!video) {
        return PA1Q_VIDEO_BAD_GEOMETRY;
    }
    zero_video(video);
    if (!request) {
        return PA1Q_VIDEO_BAD_GEOMETRY;
    }
    if (!request->address) {
        return PA1Q_VIDEO_NONE;
    }

    video->base = request->address;
    video->width = request->width ? request->width : PA1Q_PANEL_WIDTH;
    video->height = request->height ? request->height : PA1Q_PANEL_HEIGHT;
    video->depth = request->depth ? request->depth : PA1Q_PANEL_DEPTH;

    // These are module parameters. Bound the geometry before any multiply: a
    // stride times a height wraps 64 bits into a small "frame" that the panel
    // and the boot_args then disagree about, and XNU would map one size and
    // paint another. No real panel is anywhere near these limits.
    if (video->width > PA1Q_VIDEO_MAX_DIM ||
        video->height > PA1Q_VIDEO_MAX_DIM ||
        video->depth != PA1Q_PANEL_DEPTH) {
        zero_video(video);
        return PA1Q_VIDEO_BAD_GEOMETRY;
    }
    video->row_bytes = request->row_bytes ? request->row_bytes : video->width * 4;

    // A row shorter than its own pixels is a wrong stride, not a narrow screen:
    // painting through it would write the bar skewed across the frame. A row
    // that is not a whole number of pixels also leaves the word fill ragged.
    if (video->row_bytes > PA1Q_VIDEO_MAX_ROW || (video->row_bytes & 3) ||
        video->row_bytes < video->width * 4) {
        zero_video(video);
        return PA1Q_VIDEO_BAD_GEOMETRY;
    }
    // row_bytes is nonzero here, so the division is safe and the multiply
    // below cannot overflow.
    if (video->height > PA1Q_VIDEO_MAX_BYTES / video->row_bytes) {
        zero_video(video);
        return PA1Q_VIDEO_BAD_GEOMETRY;
    }
    video->bytes = video->row_bytes * video->height;
    // The frame must not wrap the address space: a base within one frame of
    // 2^64 would butt against the top while the bytes run past it, and every
    // later range check (overlap, RAM, memremap) would read the wrapped end.
    if (video->bytes > ~(uint64_t)0 - video->base) {
        zero_video(video);
        return PA1Q_VIDEO_BAD_GEOMETRY;
    }

    // A region read from the tree has a known size: one frame has to fit, or the
    // bar would run off the end of the buffer the bootloader reserved.
    if (request->region_bytes && video->bytes > request->region_bytes) {
        zero_video(video);
        return PA1Q_VIDEO_TOO_SMALL;
    }
    return PA1Q_VIDEO_OK;
}

int pa1q_video_overlaps(const struct pa1q_video *video, uint64_t window_base,
                        uint64_t window_size, uint64_t stack_reserve)
{
    uint64_t low;
    uint64_t window_end;
    uint64_t video_end;

    if (!video || !video->base || !video->bytes) {
        return 0;
    }
    if (!window_size && !stack_reserve) {
        return 0;
    }
    // Half-open ranges: [base - reserve, base + size) is the handoff's memory.
    // Saturate each end instead of wrapping: a reserve larger than the
    // window base underflowed the low end to the top of the address space
    // (hiding a real overlap), and a base near 2^64 wrapped the high end.
    low = stack_reserve > window_base ? 0 : window_base - stack_reserve;
    window_end = window_size > ~(uint64_t)0 - window_base
                     ? ~(uint64_t)0
                     : window_base + window_size;
    video_end = video->bytes > ~(uint64_t)0 - video->base
                    ? ~(uint64_t)0
                    : video->base + video->bytes;
    return video->base < window_end && video_end > low;
}

void pa1q_video_boot_args(const struct pa1q_video *video, uint64_t video_block[6])
{
    int index;

    if (!video_block) {
        return;
    }
    for (index = 0; index < 6; index++) {
        video_block[index] = 0;
    }
    // Revalidate against BootProgress geometry(): setup() already
    // enforces most of this, but a handmade struct must not write a
    // block BootProgress will reject (it then switches panic output
    // to the headless log). Zero block stays on any refusal.
    if (!video || !video->base || (video->base & (PA1Q_BP_ALIGN - 1)) ||
        video->width < PA1Q_BP_MIN_WIDTH || video->width > PA1Q_BP_MAX_DIM ||
        video->height < PA1Q_BP_MIN_HEIGHT || video->height > PA1Q_BP_MAX_DIM ||
        video->row_bytes > PA1Q_BP_MAX_ROW ||
        (video->row_bytes & (PA1Q_BP_ALIGN - 1)) ||
        video->row_bytes < video->width * 4 ||
        video->depth != PA1Q_PANEL_DEPTH ||
        video->row_bytes > PA1Q_BP_MAX_BYTES / video->height ||
        video->base > ~(uint64_t)0 - video->row_bytes * video->height) {
        return;
    }
    // Plain physical address. initialize_screen() treats v_baseAddr as a
    // virtual address unless bit 0 is set, but at PE_create_console() the VM is
    // not up yet (kernel_map is NULL), so it maps the physical address either
    // way. BootProgress, the early screen console, reads this field before any
    // mapping exists and refuses a base whose low bits are set, so the marker
    // must stay off.
    // shortcut: a display driver that re-initializes the console after the VM
    // is up needs the address marked physical, add that when a driver exists.
    video_block[0] = video->base;
    // Word 1 stays 0 from the loop above: it selects kPETextMode, so
    // PE_create_console() turns on the built-in 8x16 text console and
    // every kprintf is painted. Non-zero selects graphics boot, which
    // draws the logo and progress bar and, with no serial console,
    // turns text output off -- the panel then shows no logs at all.
    video_block[2] = video->row_bytes;
    video_block[3] = video->width;
    video_block[4] = video->height;
    video_block[5] = video->depth;
}
