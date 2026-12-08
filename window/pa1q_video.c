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
    if (!request || !video) {
        return PA1Q_VIDEO_BAD_GEOMETRY;
    }
    zero_video(video);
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
    if (!video->width || !video->height ||
        video->width > PA1Q_VIDEO_MAX_DIM ||
        video->height > PA1Q_VIDEO_MAX_DIM) {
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

    for (index = 0; index < 6; index++) {
        video_block[index] = 0;
    }
    if (!video || !video->base) {
        return;
    }
    // Mark the address physical. initialize_screen() treats v_baseAddr as an
    // already-mapped virtual address unless bit 0 is set, in which case it
    // clears the low bits, takes the rest as physical and maps it itself. The
    // boot console is created before kernel_map exists, so it maps either way
    // there; the mark matters when a display driver re-initializes the console
    // later, after the VM is up.
    video_block[0] = video->base | 1;
    // Zero selects kPETextMode: PE_create_console() turns on the built-in 8x16
    // text console, so every kprintf is painted. Non-zero selects graphics
    // boot, which draws the logo and progress bar and, with no serial console,
    // turns text output off -- the panel then shows no logs at all.
    video_block[1] = 0;
    video_block[2] = video->row_bytes;
    video_block[3] = video->width;
    video_block[4] = video->height;
    video_block[5] = video->depth;
}
