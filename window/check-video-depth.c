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

    // The pre-multiply bounds are the only guard against width*4 wrapping:
    // width 2^62+1 wraps the row to 4 bytes and would sail past the row
    // checks. Each bound clause gets a case only that clause catches.
    base_request(&request);
    request.depth = 32;
    request.width = ((uint64_t)1 << 62) + 1;
    request.height = 0;
    request.row_bytes = 0;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a width that wraps width*4 is refused");
    CHECK(FRAME_EMPTY(video), "a wrapping width leaves the frame fully empty");

    // The dimension bound is inclusive at the bottom and the top: a
    // 1x1 frame is a legal (if useless) frame, and a height of exactly
    // the maximum dimension times a panel row still fits the byte
    // ceiling. Tightening either bound would refuse both.
    base_request(&request);
    request.depth = 32;
    request.width = 1080;
    request.height = PA1Q_VIDEO_MAX_DIM;
    request.row_bytes = 0;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "a height of exactly the maximum dimension is accepted");
    CHECK(video.bytes == 70778880ull,
          "the maximum-height frame carries its full byte count");

    base_request(&request);
    request.depth = 32;
    request.width = 1;
    request.height = 1;
    request.row_bytes = 4;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "a 1x1 frame is accepted");
    CHECK(video.bytes == 4 && video.row_bytes == 4,
          "the 1x1 frame is one pixel row");

    base_request(&request);
    request.depth = 32;
    request.width = 2;
    request.height = PA1Q_VIDEO_MAX_DIM + 1;
    request.row_bytes = 0;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a height past the maximum dimension is refused");
    CHECK(FRAME_EMPTY(video), "an oversized height leaves the frame fully empty");

    base_request(&request);
    request.depth = 32;
    request.height = 10;
    request.row_bytes = PA1Q_VIDEO_MAX_ROW + 4;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a row past the maximum stride is refused");
    CHECK(FRAME_EMPTY(video), "an oversized row leaves the frame fully empty");

    // One row past the 256 MiB ceiling: the refusal must zero the frame
    // like every other refusal, not leave the poisoned fields stale.
    base_request(&request);
    request.depth = 32;
    request.width = PA1Q_VIDEO_MAX_DIM;
    request.height = PA1Q_VIDEO_MAX_BYTES / PA1Q_VIDEO_MAX_ROW + 1;
    request.row_bytes = PA1Q_VIDEO_MAX_ROW;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a frame past the byte ceiling is refused");
    CHECK(FRAME_EMPTY(video), "an over-ceiling frame is left fully empty");

    // Row-short and region-short refusals zero every field, not only
    // base/bytes.
    base_request(&request);
    request.depth = 32;
    request.row_bytes = PA1Q_PANEL_WIDTH * 4 - 4;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a row shorter than its pixels is refused");
    CHECK(FRAME_EMPTY(video), "a short row leaves the frame fully empty");

    base_request(&request);
    request.depth = 32;
    request.region_bytes = frame_bytes - 1;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_TOO_SMALL,
          "a frame one byte past its region is refused");
    CHECK(FRAME_EMPTY(video), "a too-small frame is left fully empty");

    // Round-5 pins: both pointers missing must refuse, not crash in
    // zero_video; a zero address is the NONE path, not OK; zero
    // height defaults like zero width/depth; a row off by one or
    // two bytes is not a whole number of pixels; the maxima are
    // inclusive on every bound at once; an exact-fit region fits.
    CHECK(pa1q_video_setup(NULL, NULL) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a missing request and output are refused without crashing");

    memset(&request, 0, sizeof(request));
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_NONE,
          "a zero address takes the none path");
    CHECK(FRAME_EMPTY(video), "a none frame is left fully empty");

    // The none guard keys on the address alone: an explicit depth
    // must not turn a zero address into a frame at base 0.
    memset(&request, 0, sizeof(request));
    request.depth = 32;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_NONE,
          "a zero address with an explicit depth takes the none path");
    CHECK(FRAME_EMPTY(video),
          "a zero-address explicit-depth frame is left fully empty");

    base_request(&request);
    request.depth = 32;
    request.height = 0;
    request.row_bytes = 0;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "a zero height takes the panel default");
    CHECK(video.height == PA1Q_PANEL_HEIGHT && video.bytes == frame_bytes,
          "the default-height frame carries the panel byte count");

    base_request(&request);
    request.depth = 32;
    request.row_bytes = PA1Q_PANEL_WIDTH * 4 + 1;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a row one byte past its pixels is refused");
    CHECK(FRAME_EMPTY(video), "a +1 row leaves the frame fully empty");

    base_request(&request);
    request.depth = 32;
    request.row_bytes = PA1Q_PANEL_WIDTH * 4 + 2;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a row two bytes past its pixels is refused");
    CHECK(FRAME_EMPTY(video), "a +2 row leaves the frame fully empty");

    base_request(&request);
    request.depth = 32;
    request.width = PA1Q_VIDEO_MAX_DIM;
    request.height = PA1Q_VIDEO_MAX_BYTES / PA1Q_VIDEO_MAX_ROW;
    request.row_bytes = PA1Q_VIDEO_MAX_ROW;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "maximum width, row and an exact-ceiling frame are accepted");
    CHECK(video.bytes == PA1Q_VIDEO_MAX_BYTES,
          "the exact-ceiling frame carries the maximum byte count");

    base_request(&request);
    request.depth = 32;
    request.region_bytes = frame_bytes;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "a frame exactly fitting its region is accepted");
    CHECK(video.bytes == frame_bytes,
          "the exact-fit frame carries the panel byte count");

    // No alignment clause in setup, deliberately: handoff probes geometry
    // with address=1 and refuses alignment itself. A tightening here
    // would silently break that path.
    memset(&request, 0, sizeof(request));
    request.address = 1;
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
          "address 1 with panel defaults is accepted");
    CHECK(video.base == 1 && video.bytes == frame_bytes,
          "address 1 takes the full panel frame");
    // boot_args revalidates against BootProgress geometry(), which
    // refuses a low-bit base: an odd probe base zeroes the block
    // instead of writing a base BootProgress would reject (and then
    // switch panic output to the unread headless log). The probe
    // path itself only reads probe.bytes, never this block.
    {
        uint64_t block[6];
        int slot;
        for (slot = 0; slot < 6; slot++) block[slot] = 0xa5;
        pa1q_video_boot_args(&video, block);
        CHECK(block[0] == 0 && block[1] == 0 && block[2] == 0 &&
              block[3] == 0 && block[4] == 0 && block[5] == 0,
              "the whole block is zeroed for an odd base");
        request.address = 3;
        CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
              "address 3 with panel defaults is accepted");
        for (slot = 0; slot < 6; slot++) block[slot] = 0xa5;
        pa1q_video_boot_args(&video, block);
        CHECK(block[0] == 0 && block[1] == 0 && block[2] == 0 &&
              block[3] == 0 && block[4] == 0 && block[5] == 0,
              "the whole block is zeroed for base 3");
    }

    // A valid frame's block[0] is the plain base: bit 0 stays clear
    // (BootProgress refuses a low-bit base), word 1 stays 0 (text mode).
    {
        uint64_t block[6];
        base_request(&request);
        request.depth = 32;
        CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
              "the panel frame is accepted");
        pa1q_video_boot_args(&video, block);
        CHECK(block[0] == 0xf0000000 && !(block[0] & 1),
              "block[0] is the plain base with the marker bit clear");
        CHECK(block[1] == 0 && block[2] == PA1Q_PANEL_WIDTH * 4 &&
              block[3] == PA1Q_PANEL_WIDTH && block[4] == PA1Q_PANEL_HEIGHT &&
              block[5] == PA1Q_PANEL_DEPTH,
              "the rest of the video block carries the panel geometry");
    }

    // boot_args with a base-less handmade frame writes nothing past the
    // zeroed block, even when the other fields are set.
    {
        struct pa1q_video handmade;
        uint64_t block[6];
        uint32_t i;
        memset(&handmade, 0, sizeof(handmade));
        handmade.bytes = 999;
        handmade.row_bytes = PA1Q_PANEL_WIDTH * 4;
        handmade.width = PA1Q_PANEL_WIDTH;
        handmade.height = PA1Q_PANEL_HEIGHT;
        handmade.depth = PA1Q_PANEL_DEPTH;
        for (i = 0; i < 6; i++) { block[i] = 0xa5; }
        pa1q_video_boot_args(&handmade, block);
        for (i = 0; i < 6; i++) {
            CHECK(block[i] == 0, "a base-less frame zeroes the whole video block");
        }
    }

    // BootProgress parity: base <= UINTPTR_MAX - row*height verbatim.
    // A base one page below 2^64 with panel geometry refuses (whole
    // block zeroed). The highest 4-aligned base under the ceiling
    // accepts (frame%4==0 makes the ceiling itself 3 mod 4, so the
    // aligned ceiling is 3 lower); one aligned step past refuses.
    {
        struct pa1q_video handmade;
        uint64_t block[6];
        uint32_t i;
        uint64_t frame = (uint64_t)PA1Q_PANEL_WIDTH * 4 *
                         PA1Q_PANEL_HEIGHT;
        memset(&handmade, 0, sizeof(handmade));
        handmade.bytes = frame;
        handmade.row_bytes = PA1Q_PANEL_WIDTH * 4;
        handmade.width = PA1Q_PANEL_WIDTH;
        handmade.height = PA1Q_PANEL_HEIGHT;
        handmade.depth = PA1Q_PANEL_DEPTH;
        handmade.base = ~(uint64_t)0 - 0x1000 + 1;
        for (i = 0; i < 6; i++) { block[i] = 0xa5; }
        pa1q_video_boot_args(&handmade, block);
        for (i = 0; i < 6; i++) {
            CHECK(block[i] == 0, "a wrapping base zeroes the whole video block");
        }
        handmade.base = ~(uint64_t)0 - frame - 3;
        pa1q_video_boot_args(&handmade, block);
        CHECK(block[0] == handmade.base,
              "the exact-ceiling base takes the block");
        handmade.base += 4;
        for (i = 0; i < 6; i++) { block[i] = 0xa5; }
        pa1q_video_boot_args(&handmade, block);
        for (i = 0; i < 6; i++) {
            CHECK(block[i] == 0, "one aligned step past the ceiling zeroes the block");
        }
    }

    // Overlap guards: each subclause alone decides its case.
    {
        struct pa1q_video handmade;
        memset(&handmade, 0, sizeof(handmade));
        CHECK(pa1q_video_overlaps(NULL, 0x1000, 0x10000, 0) == 0,
              "a missing frame overlaps nothing");
        handmade.base = 0;
        handmade.bytes = 0x20000;
        CHECK(pa1q_video_overlaps(&handmade, 0x1000, 0x10000, 0) == 0,
              "a base-less frame overlaps nothing");
        handmade.base = 0x5000;
        handmade.bytes = 0;
        CHECK(pa1q_video_overlaps(&handmade, 0x1000, 0x10000, 0) == 0,
              "a zero-byte frame overlaps nothing");
        // A reserve larger than the window base saturates low to 0,
        // so a frame ending below the window base still overlaps.
        handmade.base = 0x500;
        handmade.bytes = 0x400;
        CHECK(pa1q_video_overlaps(&handmade, 0x1000, 0x10000, 0x20000) == 1,
              "a saturated-low window still overlaps a frame below its base");
    }

    // Half-open high edge: a frame starting exactly at the window end
    // does not overlap; an empty window (no size, no reserve) overlaps
    // nothing even when the frame spans its base.
    {
        struct pa1q_video handmade;
        memset(&handmade, 0, sizeof(handmade));
        handmade.base = 0x380000000ull;
        handmade.bytes = 1000;
        CHECK(pa1q_video_overlaps(&handmade, 0x370000000ull, 0x10000000, 0) == 0,
              "a frame at the exact window end does not overlap");
        base_request(&request);
        request.depth = 32;
        CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
              "the panel frame is accepted for the empty-window case");
        CHECK(pa1q_video_overlaps(&video, 0xf0000000 + 5000, 0, 0) == 0,
              "an empty window overlaps nothing");
    }

    // Saturating ends: a reserve past the window base, a window end past
    // the top, and a frame end past the top must not wrap.
    {
        struct pa1q_video handmade;
        memset(&handmade, 0, sizeof(handmade));
        handmade.base = 0x1000;
        handmade.bytes = 0x1000;
        CHECK(pa1q_video_overlaps(&handmade, 0x1000, 0x10000, 0x20000) == 1,
              "a reserve larger than the window base still overlaps");
        handmade.base = ~(uint64_t)0 - 100;
        handmade.bytes = 1000;
        CHECK(pa1q_video_overlaps(&handmade, ~(uint64_t)0 - 1000, 2000, 0) == 1,
              "a window end past the top still overlaps");
        handmade.base = ~(uint64_t)0 - 500;
        CHECK(pa1q_video_overlaps(&handmade, ~(uint64_t)0 - 1000, 2000, 0) == 1,
              "a frame end past the top still overlaps");
    }

    // Round-6: the byte-ceiling divisor is the row itself, not row-1:
    // 268435456/16388 is 16380, so height 16381 refuses; dividing by
    // row-1 gives 16381 and would accept a 268451828-byte frame.
    base_request(&request);
    request.depth = 32;
    request.width = 4097;
    request.height = 16381;
    request.row_bytes = 16388;
    request.region_bytes = 0;
    memset(&video, 0xa5, sizeof(video));
    CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_BAD_GEOMETRY,
          "a height past the ceiling for its exact row is refused");
    CHECK(FRAME_EMPTY(video), "an over-ceiling exact-row frame is left fully empty");

    // Round-6: a zero-size window with a reserve is not empty: the
    // reserve band below the base is the handoff's memory and a frame
    // inside it overlaps.
    {
        struct pa1q_video handmade;
        memset(&handmade, 0, sizeof(handmade));
        handmade.base = 0x1000;
        handmade.bytes = 0x2000;
        CHECK(pa1q_video_overlaps(&handmade, 0x3000, 0, 0x2000) == 1,
              "a frame in the reserve band of a zero-size window overlaps");
        handmade.base = ~(uint64_t)0 - 50;
        handmade.bytes = 10;
        CHECK(pa1q_video_overlaps(&handmade, ~(uint64_t)0, 1, 100) == 1,
              "a frame under a window ending one past the top overlaps");
        handmade.base = ~(uint64_t)0 - 1;
        handmade.bytes = 1;
        CHECK(pa1q_video_overlaps(&handmade, ~(uint64_t)0 - 1000, 2000, 0) == 1,
              "a frame ending at the top overlaps a saturated window");
        handmade.base = 0x1ffff;
        handmade.bytes = 1;
        CHECK(pa1q_video_overlaps(&handmade, 0x10000, 0x10000, 0) == 1,
              "a frame ending at the window end overlaps");
        handmade.base = ~(uint64_t)0 - 500;
        handmade.bytes = 1000;
        CHECK(pa1q_video_overlaps(&handmade, ~(uint64_t)0 - 1, 1, 0) == 1,
              "a saturated frame end overlaps a window at the top");
    }

    // Round-7: a padded stride (the real panel pitch is 4352, not
    // width*4=4320) carries bytes by rows and reaches XNU's Video[2]
    // as the stride itself. Every accepted frame above has
    // row_bytes == width*4, so substituting width*4 in either place
    // used to pass: bytes would shrink and the block would lie about
    // the pitch XNU scans out.
    {
        uint64_t block[6];
        base_request(&request);
        request.depth = 32;
        request.row_bytes = 4352;
        CHECK(pa1q_video_setup(&request, &video) == PA1Q_VIDEO_OK,
              "a padded-stride frame is accepted");
        CHECK(video.row_bytes == 4352 &&
              video.bytes == 4352ull * PA1Q_PANEL_HEIGHT,
              "a padded-stride frame carries row_bytes*height bytes");
        pa1q_video_boot_args(&video, block);
        CHECK(block[2] == 4352 && block[3] == PA1Q_PANEL_WIDTH,
              "Video[2] is the padded row stride, not width*4");
    }

    if (failures) {
        printf("video-depth: %d failure(s)\n", failures);
        return 1;
    }
    printf("video-depth: pass\n");
    return 0;
}
