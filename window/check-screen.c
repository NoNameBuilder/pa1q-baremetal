// Host test of the stage renderer (window/pa1q_screen.c).
//
// The renderer runs in the kernel module on the way to the jump, where an
// out-of-bounds write is not a test failure but a fault on the phone. The
// module's frame is 1080x2340 with a 4352-byte pitch; the harness frames are
// shorter, so the log must truncate at the bottom of the frame instead of
// running past it. Both cases are checked here, with a canary after the frame
// and with ASan when the compiler has it.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "pa1q_screen.h"

static int failures;

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "FAIL: %s\n", what);
        failures++;
    }
}

#define CANARY_BYTE  0x5a
#define FRAME_BYTE   0x33
#define CANARY_BYTES (4u << 20)

struct frame {
    uint8_t *base;
    size_t frame_bytes;
    size_t total;
};

static int frame_init(struct frame *f, unsigned long row_bytes,
                      unsigned long height)
{
    f->frame_bytes = (size_t)row_bytes * height;
    f->total = f->frame_bytes + CANARY_BYTES;
    f->base = malloc(f->total);
    if (!f->base) {
        // Callers record the failure and keep going; give them an empty
        // frame instead of sizes that would make canary/check_pixels walk
        // a NULL base.
        f->frame_bytes = 0;
        f->total = 0;
        return -1;
    }
    memset(f->base, FRAME_BYTE, f->frame_bytes);
    memset(f->base + f->frame_bytes, CANARY_BYTE, CANARY_BYTES);
    return 0;
}

static int canary_intact(const struct frame *f)
{
    size_t index;

    for (index = f->frame_bytes; index < f->total; index++) {
        if (f->base[index] != CANARY_BYTE) {
            return 0;
        }
    }
    return 1;
}

static void add(struct pa1q_screen *s, const char *fmt, ...)
{
    va_list ap;

    va_start(ap, fmt);
    pa1q_screen_add(s, fmt, ap);
    va_end(ap);
}

// A font whose glyph 'A' is solid and everything else is blank, so the test
// knows exactly which pixels must be ink.
static unsigned char glyphs[256 * 16];

static void make_font(struct pa1q_font *font)
{
    unsigned int row;

    memset(glyphs, 0, sizeof glyphs);
    for (row = 0; row < 16; row++) {
        glyphs['A' * 16 + row] = 0xff;
    }
    font->present = 1;
    font->width = 8;
    font->height = 16;
    font->data = glyphs;
}

// Every pixel inside the frame must be the stage colour or the ink; the fill
// covers the pitch, so even the padding past the active width is the colour.
static void check_pixels(const struct frame *f, uint32_t bar, uint32_t ink,
                         unsigned long *bar_count, unsigned long *ink_count)
{
    const uint32_t *pixels = (const uint32_t *)f->base;
    size_t words = f->frame_bytes / 4;
    size_t index;

    *bar_count = 0;
    *ink_count = 0;
    for (index = 0; index < words; index++) {
        if (pixels[index] == bar) {
            (*bar_count)++;
        } else if (pixels[index] == ink) {
            (*ink_count)++;
        }
    }
    check(*bar_count + *ink_count == words,
          "a pixel is neither the stage colour nor the ink");
}

static void test_panel(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;
    unsigned long row_bytes = 4352;   // the phone's pitch for 1080x2340
    unsigned long height = 2340;
    int line;

    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, row_bytes, height) == 0, "allocate the panel frame");

    pa1q_screen_begin(&s, f.base, row_bytes, height, 1, &font);
    for (line = 0; line < PA1Q_SCREEN_LINES; line++) {
        add(&s, "line %d: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", line + 1);
    }
    s.bar = PA1Q_STAGE_FB;   // red, so the ink is white
    pa1q_screen_redraw(&s);

    check(canary_intact(&f), "the panel redraw ran past the frame");
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(ink_count > 0, "the panel redraw drew no text");
    check(bar_count > ink_count, "the panel redraw is mostly text");

    // A bright stage must switch the ink to black, or the log is invisible.
    s.bar = PA1Q_STAGE_STOP; // yellow
    pa1q_screen_redraw(&s);
    check_pixels(&f, PA1Q_STAGE_STOP, 0xff000000u, &bar_count, &ink_count);
    check(ink_count > 0, "the bright stage drew no black text");

    // No font: the colour only, no text, still inside the frame.
    font.present = 0;
    pa1q_screen_begin(&s, f.base, row_bytes, height, 1, &font);
    pa1q_screen_redraw(&s);
    check(canary_intact(&f), "the colour-only redraw ran past the frame");
    check_pixels(&f, PA1Q_STAGE_STOP, 0xff000000u, &bar_count, &ink_count);
    check(ink_count == 0, "the colour-only redraw drew text");

    free(f.base);
}

static void test_short_frame(unsigned long row_bytes, unsigned long height)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    int line;

    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, row_bytes, height) == 0, "allocate the short frame");

    pa1q_screen_begin(&s, f.base, row_bytes, height, 1, &font);
    for (line = 0; line < PA1Q_SCREEN_LINES; line++) {
        add(&s, "line %d: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", line + 1);
    }
    s.bar = PA1Q_STAGE_LAYOUT;
    pa1q_screen_redraw(&s);

    check(canary_intact(&f), "a full log ran past a short frame");
    free(f.base);
}

static void test_log_cap(void)
{
    struct pa1q_screen s;
    int line;

    memset(&s, 0, sizeof s);
    for (line = 1; line <= PA1Q_SCREEN_LINES + 6; line++) {
        add(&s, "line %d", line);
    }
    check(s.count == PA1Q_SCREEN_LINES, "the log grew past its line count");
    check(strcmp(s.lines[0], "line 7") == 0,
          "the log did not drop the oldest lines first");
    check(strcmp(s.lines[PA1Q_SCREEN_LINES - 1], "line 30") == 0,
          "the log lost the newest line");
}

static void test_unmapped(void)
{
    struct pa1q_screen s;
    struct pa1q_font font;

    memset(&s, 0, sizeof s);
    make_font(&font);
    pa1q_screen_begin(&s, NULL, 4352, 2340, 1, &font);
    add(&s, "before the map");
    pa1q_screen_redraw(&s);   // must be a no-op, not a crash
    check(s.count == 1, "the pre-map log line was lost");
}

static void test_no_font(void)
{
    struct frame f;
    struct pa1q_screen s;

    memset(&s, 0, sizeof s);
    check(frame_init(&f, 4352, 2340) == 0, "allocate the fontless frame");
    pa1q_screen_begin(&s, f.base, 4352, 2340, 1, NULL);
    check(!s.font.present && !s.font.width && !s.font.height && !s.font.data,
          "a missing font was not cleared");
    add(&s, "no font here");
    s.bar = PA1Q_STAGE_CLEAN;
    pa1q_screen_redraw(&s);
    check(canary_intact(&f), "the fontless redraw ran past the frame");
    free(f.base);
}

static void test_wide_font(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;

    memset(&s, 0, sizeof s);
    check(frame_init(&f, 4352, 2340) == 0, "allocate the wide-font frame");
    make_font(&font);
    font.width = 32;   // one byte per row carries eight columns, not 32
    pa1q_screen_begin(&s, f.base, 4352, 2340, 1, &font);
    add(&s, "AAAAAAAAAAAAAAAA");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check(canary_intact(&f), "the wide-font redraw ran past the frame");
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(ink_count == 0, "a wider-than-a-byte font drew text");
    free(f.base);
}

static void test_count_clamp(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;

    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 2560, 480) == 0, "allocate the count-clamp frame");
    pa1q_screen_begin(&s, f.base, 2560, 480, 1, &font);

    // A negative count must not index before lines[] or, cast to unsigned
    // long in redraw, walk it past the end.
    s.count = -3;
    add(&s, "after negative");
    check(s.count == 1, "a negative count was not clamped on add");
    check(strcmp(s.lines[0], "after negative") == 0,
          "the clamped add did not land on line 0");

    s.count = PA1Q_SCREEN_LINES + 99;
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check(s.count == PA1Q_SCREEN_LINES, "an over-cap count was not clamped on redraw");

    s.count = -1;
    pa1q_screen_redraw(&s);
    check(s.count == 0, "a negative count was not clamped on redraw");
    check(canary_intact(&f), "the count-clamp redraw ran past the frame");
    free(f.base);
}

int main(void)
{
    test_panel();
    test_short_frame(2560, 480);
    test_short_frame(256, 64);
    test_log_cap();
    test_unmapped();
    test_no_font();
    test_wide_font();
    test_count_clamp();

    if (failures) {
        fprintf(stderr, "screen: %d failure(s)\n", failures);
        return 1;
    }
    printf("screen: pass (panel 1080x2340, short frames, log cap, no map, wide font, count clamp)\n");
    return 0;
}
