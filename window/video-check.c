// Host test for the framebuffer decision (pa1q_video.c).
//
// The module gets the splash address from the live tree and knows the region's
// size but usually not the panel's geometry, so this is the code that decides
// what a frame is and when it must be refused. Nothing here touches a phone:
// it is arithmetic over the request, so it is tested as one.
//
// The cases are the ones the phone can produce: an explicit address with a
// full geometry, a tree region with the panel defaults, a region too small for
// one frame, a stride shorter than its own row, no address at all, and a frame
// that would land in the window or on the stub's stack.
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "pa1q_video.h"

static int failures;

#define CHECK(condition, message)                                            \
    do {                                                                     \
        if (!(condition)) {                                                  \
            printf("FAIL: %s\n", message);                                   \
            failures++;                                                      \
        }                                                                    \
    } while (0)

static void test_no_address(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;

    memset(&request, 0, sizeof(request));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_NONE, "no address is not an error");
    CHECK(video.base == 0 && video.bytes == 0, "no address leaves the frame empty");

    request.region_bytes = 0x1000000;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_NONE, "a size alone is not an address");
}

static void test_explicit_geometry(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;
    uint64_t block[6];

    memset(&request, 0, sizeof(request));
    request.address = 0xfc800000;
    request.row_bytes = 5760;
    request.width = 1440;
    request.height = 3120;
    request.depth = 32;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "an explicit geometry is accepted");
    CHECK(video.base == 0xfc800000, "the base is the address");
    CHECK(video.bytes == 5760ull * 3120, "one frame is row_bytes * height");

    pa1q_video_boot_args(&video, block);
    CHECK(block[0] == (0xfc800000 | 1), "Video[0] is the base marked physical");
    CHECK(block[1] == 0, "Video[1] selects the text console");
    CHECK(block[2] == 5760, "Video[2] is the row stride");
    CHECK(block[3] == 1440, "Video[3] is the width");
    CHECK(block[4] == 3120, "Video[4] is the height");
    CHECK(block[5] == 32, "Video[5] is the depth");
}

static void test_panel_defaults(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;

    // What the module passes when the tree names the region and the caller gave
    // nothing else: the S25's own panel.
    memset(&request, 0, sizeof(request));
    request.address = 0xf0000000;
    request.region_bytes = (uint64_t)PA1Q_PANEL_WIDTH * PA1Q_PANEL_HEIGHT * 4;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "the panel defaults are accepted");
    CHECK(video.width == PA1Q_PANEL_WIDTH, "the width defaults to the panel");
    CHECK(video.height == PA1Q_PANEL_HEIGHT, "the height defaults to the panel");
    CHECK(video.row_bytes == PA1Q_PANEL_WIDTH * 4, "the stride defaults to width * 4");
    CHECK(video.depth == 32, "the depth defaults to 32");
    CHECK(video.bytes == (uint64_t)PA1Q_PANEL_WIDTH * PA1Q_PANEL_HEIGHT * 4,
          "the frame is 1080x2340x4");
}

static void test_region_too_small(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;

    memset(&request, 0, sizeof(request));
    request.address = 0xf0000000;
    request.region_bytes = (uint64_t)PA1Q_PANEL_WIDTH * PA1Q_PANEL_HEIGHT * 4 - 1;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_TOO_SMALL, "one byte short is refused");
    CHECK(video.base == 0 && video.bytes == 0, "a refused frame is left empty");

    // A region of unknown size cannot be checked, so it is not refused: the
    // caller named the address itself.
    request.region_bytes = 0;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "an unknown size is not a refusal");
}

static void test_bad_stride(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;

    memset(&request, 0, sizeof(request));
    request.address = 0xf0000000;
    request.width = 1080;
    request.height = 2340;
    request.row_bytes = 1080 * 4 - 4;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY, "a short stride is refused");
    CHECK(video.base == 0 && video.bytes == 0, "a bad geometry is left empty");

    // Zero means "not given", not "invalid": the height falls back to the panel.
    request.row_bytes = 0;
    request.height = 0;
    request.width = 1080;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "a zero height takes the panel default");
    CHECK(video.height == PA1Q_PANEL_HEIGHT, "the height default is the panel's");

    CHECK(pa1q_video_setup(NULL, &video) == PA1Q_VIDEO_BAD_GEOMETRY, "a missing request is refused");
    CHECK(pa1q_video_setup(&request, NULL) == PA1Q_VIDEO_BAD_GEOMETRY, "a missing output is refused");
}

// The geometry arrives as module parameters, so every field can be any 64-bit
// value. None of these may produce a nonzero "frame" whose size wrapped.
static void test_bounds(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;

    memset(&request, 0, sizeof(request));
    request.address = 0xf0000000;
    request.width = 1ull << 40;
    request.height = 2340;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY, "a huge width is refused");

    request.width = 1080;
    request.height = 1ull << 40;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY, "a huge height is refused");

    request.height = 0x100000000ull;
    request.row_bytes = 0x100000000ull;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY, "a 2^32 stride is refused");

    request.row_bytes = 1080 * 4 + 1;
    request.height = 2340;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY, "a stride that is not whole pixels is refused");

    request.row_bytes = 5760;
    request.height = 0x100000000ull;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY, "a frame larger than the ceiling is refused");
    CHECK(video.base == 0 && video.bytes == 0, "a refused frame is left empty");

    // The largest accepted shape: 16K x 16K at 64 KiB stride is 1 GiB, which
    // is over the ceiling; 16K x 4K is 256 MiB, which is exactly it.
    request.width = 16384;
    request.row_bytes = 65536;
    request.height = 4096;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "a frame at the ceiling is accepted");
    CHECK(video.bytes == PA1Q_VIDEO_MAX_BYTES, "the ceiling frame is exactly the ceiling");
    request.height = 4097;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY, "one row over the ceiling is refused");
}

static void test_overlap(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;
    const uint64_t window = 0x370000000ull;
    const uint64_t size = 0x10000000ull;
    const uint64_t stack = 16 * 4096ull;

    memset(&request, 0, sizeof(request));
    request.address = 0xf0000000;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "the far frame is accepted");
    CHECK(!pa1q_video_overlaps(&video, window, size, stack), "a frame below the window does not overlap");

    request.address = window + 0x1000;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "a frame inside the window is a valid frame");
    CHECK(pa1q_video_overlaps(&video, window, size, stack), "a frame inside the window overlaps");

    request.address = window + size - 0x1000;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "a frame at the top of the window is a valid frame");
    CHECK(pa1q_video_overlaps(&video, window, size, stack), "a frame at the top of the window overlaps");

    // The last frame byte below the window's stack reserve still counts as an
    // overlap; one byte further down does not.
    request.address = window - stack - video.bytes;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "a frame just below the stack is a valid frame");
    CHECK(!pa1q_video_overlaps(&video, window, size, stack), "a frame ending at the stack reserve does not overlap");

    request.address = window - stack - video.bytes + 1;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK, "a frame one byte into the stack is a valid frame");
    CHECK(pa1q_video_overlaps(&video, window, size, stack), "a frame one byte into the stack overlaps");

    request.address = 0;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_NONE, "no frame is no overlap");
    CHECK(!pa1q_video_overlaps(&video, window, size, stack), "no frame does not overlap");
}

int main(void)
{
    test_no_address();
    test_explicit_geometry();
    test_panel_defaults();
    test_region_too_small();
    test_bad_stride();
    test_bounds();
    test_overlap();

    if (failures) {
        printf("video: %d failure(s)\n", failures);
        return 1;
    }
    printf("video: pass\n");
    return 0;
}
