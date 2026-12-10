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

int main(void)
{
    struct pa1q_video_request request;
    struct pa1q_video video;
    uint64_t frame_bytes = (uint64_t)PA1Q_PANEL_WIDTH * PA1Q_PANEL_HEIGHT * 4;

    // The renderer writes 32-bit pixels and the frame size is width * 4, so
    // any other depth is a geometry the fill does not write. Zero is the
    // default, not a depth.
    base_request(&request);
    request.depth = 24;
    // Poison first: an uninitialised frame could read as already-empty on a
    // fresh stack even if the refused setup never cleared it.
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a 24-bit depth is refused");
    CHECK(video.base == 0 && video.bytes == 0 && video.depth == 0,
          "a refused depth leaves the frame empty");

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
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a frame wrapping the address space is refused");
    CHECK(video.base == 0 && video.bytes == 0,
          "a wrapping frame is left empty");

    if (failures) {
        printf("video-depth: %d failure(s)\n", failures);
        return 1;
    }
    printf("video-depth: pass\n");
    return 0;
}
