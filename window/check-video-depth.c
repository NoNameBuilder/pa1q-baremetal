// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// Host test for the two frame refusals pa1q_video_setup owes every caller:
// a depth other than the 32 the renderer writes, and a frame that wraps
// the address space. Kept apart from video-check.c (which covers the rest
// of the geometry) so this contract has a check that cannot drift with it.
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

static void base_request(struct pa1q_video_request *request)
{
    memset(request, 0, sizeof(*request));
    request->address = 0xf0000000;
    request->width = PA1Q_PANEL_WIDTH;
    request->height = PA1Q_PANEL_HEIGHT;
}

// Every field, not only base/bytes: a refusal that leaves width, height,
// row_bytes or depth stale would hand XNU a frame the check never cleared.
#define FRAME_EMPTY(v)                                                        \
    ((v).base == 0 && (v).bytes == 0 && (v).row_bytes == 0 &&                 \
     (v).width == 0 && (v).height == 0 && (v).depth == 0)

int main(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;
    uint64_t frame_bytes = (uint64_t)PA1Q_PANEL_WIDTH * PA1Q_PANEL_HEIGHT * 4;
    // 288 is 32 with XNU's packed rotate byte set (1 << 8): Video[5] is
    // packed by XNU, so a masked low-byte check would store 288 and read
    // back a rotated/scaled mode. 131104 is 32 with the scale byte set.
    static const uint64_t bad_depths[] = {16, 24, 33, 255, 288, 131104};
    uint32_t index;

    // The renderer writes 32-bit pixels and the frame size is width * 4, so
    // any other depth is a geometry the fill does not write. Zero is the
    // default, not a depth.
    for (index = 0; index < sizeof(bad_depths) / sizeof(bad_depths[0]); index++) {
        base_request(&request);
        request.depth = bad_depths[index];
        // Poison first: an uninitialised frame could read as already-empty
        // on a fresh stack even if the refused setup never cleared it.
        memset(&video, 0xa5, sizeof(video));
        CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
              "a non-32 depth is refused");
        CHECK(FRAME_EMPTY(video), "a refused depth leaves the frame fully empty");
    }

    request.depth = 0;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "a zero depth takes the panel default");
    CHECK(video.depth == PA1Q_PANEL_DEPTH, "the default depth is 32");

    request.depth = 32;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "an explicit 32-bit depth is accepted");

    // A frame ending exactly at the top of the address space fits; one byte
    // further and base + bytes wraps, which every later range check would
    // read as a short frame at the bottom of the space.
    base_request(&request);
    request.depth = 32;
    request.address = ~(uint64_t)0 - frame_bytes;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "a frame ending at the top of the address space is accepted");
    request.address++;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a frame wrapping the address space is refused");
    CHECK(FRAME_EMPTY(video), "a wrapping frame is left fully empty");

    // A missing request is the one refusal that used to return before
    // zeroing: poisoned stale fields would survive into boot_args.
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(NULL, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a missing request is refused");
    CHECK(FRAME_EMPTY(video), "a missing request leaves the frame fully empty");
    CHECK(pa1q_video_setup(&request, NULL) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a missing output is refused");

    // boot_args with no block must not dereference it, and a missing
    // frame still zeroes the block it was given.
    {
        uint64_t block[6];
        uint32_t i;

        pa1q_video_boot_args(&video, NULL);
        for (i = 0; i < 6; i++) { block[i] = 0xa5; }
        pa1q_video_boot_args(NULL, block);
        for (i = 0; i < 6; i++) {
            CHECK(block[i] == 0, "a missing frame zeroes the video block");
        }
    }

    if (failures) {
        printf("video-depth: %d failure(s)\n", failures);
        return 1;
    }
    printf("video-depth: pass\n");
    return 0;
}
