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

static int frame_untouched(const struct frame *f)
{
    size_t index;

    for (index = 0; index < f->frame_bytes; index++) {
        if (f->base[index] != FRAME_BYTE) {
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
    // Exact: 24 lines, each with 32 solid 'A' glyphs (the only inked glyph),
    // each glyph 8x16 bits at 2x2 pixels per bit.
    check(ink_count == (unsigned long)PA1Q_SCREEN_LINES * 32 * font.width *
                           font.height * PA1Q_SCREEN_SCALE * PA1Q_SCREEN_SCALE,
          "the panel redraw ink count is not exactly 24 lines x 32 A glyphs");
    check(bar_count > ink_count, "the panel redraw is mostly text");

    // A bright stage must switch the ink to black, or the log is invisible.
    s.bar = PA1Q_STAGE_STOP; // yellow
    pa1q_screen_redraw(&s);
    check_pixels(&f, PA1Q_STAGE_STOP, 0xff000000u, &bar_count, &ink_count);
    check(ink_count == (unsigned long)PA1Q_SCREEN_LINES * 32 * font.width *
                           font.height * PA1Q_SCREEN_SCALE * PA1Q_SCREEN_SCALE,
          "the bright stage ink count changed");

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
    check(strcmp(s.lines[PA1Q_SCREEN_LINES - 2], "line 29") == 0,
          "the log shift dropped the wrong line");

    // The shift copies whole rows: a 95-column line keeps its NUL at
    // column 95, so a byte poked there does not extend the string.
    {
        char full[PA1Q_SCREEN_COLS];
        int inner;

        memset(&s, 0, sizeof s);
        memset(full, 'A', PA1Q_SCREEN_COLS - 1);
        full[PA1Q_SCREEN_COLS - 1] = 0;
        add(&s, "short");
        add(&s, "%s", full);
        for (inner = 0; inner < PA1Q_SCREEN_LINES - 2; inner++) {
            add(&s, "x");
        }
        s.lines[0][PA1Q_SCREEN_COLS - 1] = 'X';
        add(&s, "new");
        check(strlen(s.lines[0]) == PA1Q_SCREEN_COLS - 1 &&
              s.lines[0][PA1Q_SCREEN_COLS - 1] == 0 &&
              strcmp(s.lines[0], full) == 0,
              "the log shift did not copy the whole line row");
    }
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
    // Poison the font first: begin(NULL) must clear stale fields, not keep
    // a previous font that would draw text where colour alone is expected.
    make_font(&s.font);
    pa1q_screen_begin(&s, f.base, 4352, 2340, 1, NULL);
    check(!s.font.present && !s.font.width && !s.font.height && !s.font.data,
          "a missing font was not cleared");
    add(&s, "no font here");
    s.bar = PA1Q_STAGE_CLEAN;
    pa1q_screen_redraw(&s);
    check(canary_intact(&f), "the fontless redraw ran past the frame");
    {
        unsigned long bar_count = 0, ink_count = 0;

        check_pixels(&f, PA1Q_STAGE_CLEAN, 0xff000000u, &bar_count, &ink_count);
        check(ink_count == 0, "a missing font drew text from stale state");
    }
    // A font struct that is present as a pointer but marked absent is
    // still copied whole; only a NULL pointer clears the fields.
    {
        struct pa1q_font absent;

        memset(&s, 0, sizeof s);
        make_font(&absent);
        absent.present = 0;
        pa1q_screen_begin(&s, f.base, 4352, 2340, 1, &absent);
        check(s.font.present == 0 && s.font.width == 8 &&
              s.font.height == 16 && s.font.data == glyphs,
              "begin did not copy a not-present font whole");
    }
    // A present font with NULL data is copied whole too: only a NULL
    // pointer clears the fields (pixels stay colour-only either way, so
    // the field copy is the only observable).
    {
        struct pa1q_font nodata;

        memset(&s, 0, sizeof s);
        make_font(&nodata);
        nodata.data = 0;
        pa1q_screen_begin(&s, f.base, 4352, 2340, 1, &nodata);
        check(s.font.present == 1 && s.font.width == 8 &&
              s.font.height == 16 && s.font.data == 0,
              "begin did not copy a data-less font whole");
    }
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

    s.count = -1;
    add(&s, "after minus one");
    check(s.count == 1 && strcmp(s.lines[0], "after minus one") == 0,
          "a count of -1 was not clamped on add");

    s.count = PA1Q_SCREEN_LINES + 99;
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check(s.count == PA1Q_SCREEN_LINES, "an over-cap count was not clamped on redraw");

    s.count = -1;
    pa1q_screen_redraw(&s);
    check(s.count == 0, "a negative count was not clamped on redraw");

    // An over-cap count on add (not only == cap) must shift, not write
    // lines[count] past the end of the log.
    s.count = PA1Q_SCREEN_LINES + 99;
    add(&s, "over-cap add");
    check(s.count == PA1Q_SCREEN_LINES, "an over-cap add was not clamped");
    check(strcmp(s.lines[PA1Q_SCREEN_LINES - 1], "over-cap add") == 0,
          "the over-cap add did not land on the last line");
    check(canary_intact(&f), "the count-clamp redraw ran past the frame");
    free(f.base);
}

// Pixel-exact glyph placement: 'B' has only its top-left bit in row 0 and
// its bottom-right bit in row 1, so a bit-reversed or row-reversed read
// lands ink in the checked-empty pixels. The second line is byte 0xc3,
// which is negative as a signed char: it must still select glyph 0xc3.
static void test_glyph_position(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;
    unsigned int row;
    const uint32_t *px;

    memset(&s, 0, sizeof s);
    make_font(&font);
    glyphs['B' * 16 + 0] = 0x80;
    glyphs['B' * 16 + 1] = 0x01;
    for (row = 0; row < 16; row++) {
        glyphs[0xc3 * 16 + row] = 0xf0;
    }
    check(frame_init(&f, 256, 128) == 0, "allocate the glyph-position frame");
    pa1q_screen_begin(&s, f.base, 256, 128, 1, &font);
    add(&s, "B");
    add(&s, "%c", 0xc3);
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    px = (const uint32_t *)f.base;
#define PX(x, y) px[(y) * (256 / 4) + (x)]
    check(PX(8, 8) == 0xffffffffu && PX(9, 9) == 0xffffffffu,
          "glyph row 0 bit 0 did not land at the top-left");
    check(PX(10, 8) == PA1Q_STAGE_FB, "glyph row 0 ink spread past bit 0");
    check(PX(22, 8) == PA1Q_STAGE_FB, "glyph row 0 has bit-reversed ink");
    check(PX(22, 10) == 0xffffffffu && PX(23, 11) == 0xffffffffu,
          "glyph row 1 bit 7 did not land at the right");
    check(PX(8, 10) == PA1Q_STAGE_FB, "glyph row 1 is row-reversed");
    // Second text line starts at y = 8 + 16*2 + 4 = 44. Byte 0xc3 as a
    // signed char must select glyph 195 (bits 0..3 set), not a negative row.
    check(PX(8, 44) == 0xffffffffu && PX(15, 44) == 0xffffffffu,
          "the 0xc3 glyph did not draw at line 2");
    check(PX(16, 44) == PA1Q_STAGE_FB, "the 0xc3 glyph drew bit 4");
    check(PX(8, 43) == PA1Q_STAGE_FB, "line 2 started one row early (y=43)");
#undef PX
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    // B: 2 bits x 4 px. 0xc3: 4 bits x 16 rows x 4 px.
    check(ink_count == 8 + 256, "the glyph-position ink count is not exact");
    check(canary_intact(&f), "the glyph-position redraw ran past the frame");
    free(f.base);
}

// A font that is not 8x16: glyph offset and advance follow its own height
// and width, not constants.
static void test_small_font(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;
    unsigned int row;
    const uint32_t *px;

    memset(&s, 0, sizeof s);
    memset(glyphs, 0, sizeof glyphs);
    for (row = 0; row < 8; row++) {
        glyphs['A' * 8 + row] = 0xff;
    }
    // The byte just past the glyph is solid too: the row loop must stop
    // at the font height (8), not run into the next glyph's first row.
    glyphs['A' * 8 + 8] = 0xff;
    font.present = 1;
    font.width = 4;
    font.height = 8;
    font.data = glyphs;
    check(frame_init(&f, 256, 64) == 0, "allocate the small-font frame");
    pa1q_screen_begin(&s, f.base, 256, 64, 1, &font);
    add(&s, "AA");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    px = (const uint32_t *)f.base;
    check(px[8 * 64 + 15] == 0xffffffffu, "the 4-wide glyph ended early");
    check(px[8 * 64 + 16] == 0xffffffffu, "the second 4-wide glyph is misplaced");
    check(px[23 * 64 + 8] == 0xffffffffu, "the 8-high glyph ran past row 7");
    check(px[24 * 64 + 8] == PA1Q_STAGE_FB, "the 8-high glyph drew a 9th row");
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(ink_count == 2 * 4 * 8 * 4, "the small-font ink count is not exact");
    check(canary_intact(&f), "the small-font redraw ran past the frame");
    // The second line advances by the font height, not a fixed 16:
    // line 1 starts at y=28 (8 + 8*2 + 4), so its top row lands there
    // and not at y=44.
    add(&s, "A");
    pa1q_screen_redraw(&s);
    check(px[28 * 64 + 8] == 0xffffffffu, "the second small-font line is misplaced");
    check(px[44 * 64 + 8] == PA1Q_STAGE_FB, "the second small-font line ran to y=44");
    check(canary_intact(&f), "the small-font second line ran past the frame");
    free(f.base);
}

// A 4-wide glyph ending flush at the row end draws: the pitch clip uses
// the font width (4*SCALE=8 px), not a fixed 8*SCALE, so the fourth
// glyph at x=32 ends exactly at word 40 of a 160-byte pitch.
static void test_small_font_flush_fit(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;
    unsigned int row;
    const uint32_t *px;

    memset(&s, 0, sizeof s);
    memset(glyphs, 0, sizeof glyphs);
    for (row = 0; row < 8; row++) {
        glyphs['A' * 8 + row] = 0xff;
    }
    font.present = 1;
    font.width = 4;
    font.height = 8;
    font.data = glyphs;
    check(frame_init(&f, 160, 64) == 0, "allocate the flush-fit frame");
    pa1q_screen_begin(&s, f.base, 160, 64, 1, &font);
    add(&s, "AAAA");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    px = (const uint32_t *)f.base;
    check(px[8 * 40 + 32] == 0xffffffffu, "the flush-fit fourth glyph was clipped");
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(ink_count == 4 * 4 * 8 * 4, "the flush-fit ink count is not exact");
    check(canary_intact(&f), "the flush-fit redraw ran past the frame");
    free(f.base);
}

// The column cap is the pitch clip, not PA1Q_SCREEN_COLS-2: on a wide
// pitch the 95th column (x=1512 of 1536 words) still draws.
static void test_wide_pitch_last_column(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;
    const uint32_t *px;
    char line[96];

    memset(&s, 0, sizeof s);
    make_font(&font);
    memset(line, 'A', 95);
    line[95] = 0;
    check(frame_init(&f, 6144, 64) == 0, "allocate the wide-pitch frame");
    pa1q_screen_begin(&s, f.base, 6144, 64, 1, &font);
    add(&s, "%s", line);
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    px = (const uint32_t *)f.base;
    check(px[8 * 1536 + 1512] == 0xffffffffu, "the 95th column was not drawn");
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(ink_count == 95UL * 8 * 16 * 4, "the wide-pitch ink count is not exact");
    check(canary_intact(&f), "the wide-pitch redraw ran past the frame");
    free(f.base);
}

// Every font guard (not only width 32) draws colour only.
static void test_font_guards(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;
    int variant;

    for (variant = 0; variant < 5; variant++) {
        memset(&s, 0, sizeof s);
        make_font(&font);
        switch (variant) {
        case 0: font.width = 9; break;
        case 1: font.width = 31; break;
        case 2: font.width = 0; break;
        case 3: font.height = 0; break;
        default: font.data = 0; break;   // present = 1, no data
        }
        check(frame_init(&f, 256, 64) == 0, "allocate a font-guard frame");
        pa1q_screen_begin(&s, f.base, 256, 64, 1, &font);
        add(&s, "AAAA");
        s.bar = PA1Q_STAGE_FB;
        pa1q_screen_redraw(&s);
        check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
        check(ink_count == 0, "a refused font guard drew text");
        check(canary_intact(&f), "a font-guard redraw ran past the frame");
        free(f.base);
    }
}

// A font taller than 64, and dimensions whose row_bytes*height fill
// count would wrap, refuse the whole redraw: the frame stays untouched.
static void test_tall_font_and_overflow(void)
{
    static unsigned char tall_glyphs[256 * 65];
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;

    // Height 65: every glyph byte is solid, so without the ceiling the
    // 'A' glyph (offset 65*65, 65 rows) would paint ink.
    memset(&s, 0, sizeof s);
    memset(tall_glyphs, 0xff, sizeof tall_glyphs);
    memset(&font, 0, sizeof font);
    font.present = 1;
    font.width = 8;
    font.height = 65;
    font.data = tall_glyphs;
    check(frame_init(&f, 256, 256) == 0, "allocate the tall-font frame");
    pa1q_screen_begin(&s, f.base, 256, 256, 1, &font);
    add(&s, "AAAA");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check(frame_untouched(&f), "a taller-than-64 font painted anything");
    check(canary_intact(&f), "the tall-font redraw ran past the frame");
    free(f.base);

    // Height ~0UL: row_bytes*height wraps, so the fill must be refused
    // before it starts. The real frame stays small; only the dims lie.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 256, 64) == 0, "allocate the huge-height frame");
    pa1q_screen_begin(&s, f.base, 256, ~0UL, 1, &font);
    add(&s, "A");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check(frame_untouched(&f), "a ~0UL height painted anything");
    check(canary_intact(&f), "the huge-height redraw ran past the frame");
    free(f.base);

    // Pitch ~0UL/2+1 (a multiple of 4) at height 2: the product wraps
    // to zero, so neither dimension is huge alone, yet the fill count
    // would wrap.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 256, 64) == 0, "allocate the overflow-pitch frame");
    pa1q_screen_begin(&s, f.base, ~0UL / 2 + 1, 2, 1, &font);
    add(&s, "A");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check(frame_untouched(&f), "an overflowing pitch painted anything");
    check(canary_intact(&f), "the overflow-pitch redraw ran past the frame");
    free(f.base);
}

// Clip edges: a glyph that ends exactly at the row width draws, and a
// glyph cut by the frame bottom keeps the rows that fit.
static void test_clip_edges(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;

    memset(&s, 0, sizeof s);
    make_font(&font);
    // Two glyphs: x = 8 and 24, each 16 px wide; a 160-byte pitch is
    // exactly 40 words, so the second glyph ends flush with the row.
    check(frame_init(&f, 160, 64) == 0, "allocate the exact-fit frame");
    pa1q_screen_begin(&s, f.base, 160, 64, 1, &font);
    add(&s, "AA");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(ink_count == 2 * 8 * 16 * 4, "an exact-fit glyph was dropped");
    check(canary_intact(&f), "the exact-fit redraw ran past the frame");
    free(f.base);

    // Height 20: the first line starts at y = 8 and each glyph row is 2 px,
    // so 6 of 16 glyph rows fit. Dropping the whole line gives 0, not 192.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 256, 20) == 0, "allocate the partial-line frame");
    pa1q_screen_begin(&s, f.base, 256, 20, 1, &font);
    add(&s, "A");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(ink_count == 6 * 8 * 4, "a bottom-clipped glyph lost its fitting rows");
    check(canary_intact(&f), "the partial-line redraw ran past the frame");
    free(f.base);

    // Height 9: the first line at y = 8 still fits its first glyph row,
    // so exactly one row of ink lands.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 256, 9) == 0, "allocate the last-row frame");
    pa1q_screen_begin(&s, f.base, 256, 9, 1, &font);
    add(&s, "A");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(ink_count == 16, "a glyph row ending at the frame bottom was dropped");
    check(((const uint32_t *)f.base)[8 * 64 + 8] == 0xffffffffu,
          "the last-row glyph did not land");
    check(canary_intact(&f), "the last-row redraw ran past the frame");
    free(f.base);
}

// A line longer than the column buffer truncates at COLS-1 with a NUL.
static void test_long_line(void)
{
    struct pa1q_screen s;
    char big[201];

    memset(&s, 0, sizeof s);
    memset(big, 'A', sizeof big - 1);
    big[sizeof big - 1] = 0;
    add(&s, "%s", big);
    check(s.count == 1, "a long line was not stored as one line");
    check(strlen(s.lines[0]) == PA1Q_SCREEN_COLS - 1,
          "a long line was not truncated to the column count");
    check(s.lines[0][PA1Q_SCREEN_COLS - 1] == 0,
          "a long line is not NUL-terminated inside its buffer");
}

// A pitch that is not a multiple of 4 cannot be drawn as uint32 rows:
// the redraw is a no-op, the frame bytes untouched.
static void test_unaligned_pitch(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    size_t index;
    int untouched = 1;

    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 4351, 64) == 0, "allocate the unaligned-pitch frame");
    pa1q_screen_begin(&s, f.base, 4351, 64, 1, &font);
    add(&s, "must not draw");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    for (index = 0; index < f.frame_bytes; index++) {
        if (f.base[index] != FRAME_BYTE) {
            untouched = 0;
        }
    }
    check(untouched, "an unaligned pitch was drawn into");
    check(canary_intact(&f), "the unaligned-pitch redraw ran past the frame");
    free(f.base);
}

// Round-6: ink choice per channel weight, boundary pitches, guard
// early-returns, and the lines past the end of the log.
static void test_round6(void)
{
    // Ink colour: each bar sits where exactly one wrong channel or
    // weight flips the threshold. LAYOUT (orange) and STUB (green)
    // are the module's real stage colours (handoff.c), not inventions.
    static const struct { uint32_t bar; uint32_t ink; const char *what; } inks[] = {
        { 0xffff5000u, 0xffffffffu, "the blue channel is the low byte (white ink)" },
        { 0xff0096ffu, 0xffffffffu, "the blue weight is 114 (white ink)" },
        { 0xff878787u, 0xff000000u, "a luminance of 135 takes black ink" },
        /* Threshold-adjacent values: each channel/weight sits one
         * step from flipping the >128 decision. */
        { 0x818181u, 0xff000000u, "a luminance of 129 takes black ink" },
        { 0xffff5903u, 0xffffffffu, "a luminance of 128 takes white ink (red weight low edge)" },
        { 0xffff5904u, 0xffffffffu, "a luminance of 128 takes white ink (green weight low edge)" },
        { 0xff00aaffu, 0xffffffffu, "a luminance of 128 takes white ink (blue weight low edge)" },
        { PA1Q_STAGE_LAYOUT, 0xff000000u, "orange takes black ink" },
        { PA1Q_STAGE_STUB, 0xff000000u, "green takes black ink" },
    };
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;
    const uint32_t *px;
    size_t index;
    int untouched;

    for (index = 0; index < sizeof inks / sizeof inks[0]; index++) {
        memset(&s, 0, sizeof s);
        make_font(&font);
        check(frame_init(&f, 256, 64) == 0, "allocate an ink-choice frame");
        pa1q_screen_begin(&s, f.base, 256, 64, 1, &font);
        add(&s, "A");
        s.bar = inks[index].bar;
        pa1q_screen_redraw(&s);
        px = (const uint32_t *)f.base;
        check(px[8 * 64 + 8] == inks[index].ink, inks[index].what);
        check_pixels(&f, inks[index].bar, inks[index].ink, &bar_count, &ink_count);
        check(ink_count == 8 * 16 * 4, "an ink-choice glyph did not draw solid");
        free(f.base);
    }

    // A zero row or height, and a zero-width or zero-height font, refuse
    // before the count clamp: the count comes back exactly as set.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 256, 64) == 0, "allocate a guard frame");
    pa1q_screen_begin(&s, f.base, 0, 64, 1, &font);
    s.count = -7;
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check(s.count == -7, "a zero row_bytes redraw clamped the count");
    pa1q_screen_begin(&s, f.base, 256, 0, 1, &font);
    s.count = PA1Q_SCREEN_LINES + 99;
    pa1q_screen_redraw(&s);
    check(s.count == PA1Q_SCREEN_LINES + 99, "a zero height redraw clamped the count");
    font.width = 0;
    pa1q_screen_begin(&s, f.base, 256, 64, 1, &font);
    s.count = -5;
    pa1q_screen_redraw(&s);
    check(s.count == -5, "a zero-width font redraw clamped the count");
    make_font(&font);
    font.height = 0;
    pa1q_screen_begin(&s, f.base, 256, 64, 1, &font);
    s.count = -5;
    pa1q_screen_redraw(&s);
    check(s.count == -5, "a zero-height font redraw clamped the count");
    free(f.base);

    // A pitch of 4350 is a multiple of 2 but not of 4: still untouched.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 4350, 64) == 0, "allocate the 4350-pitch frame");
    pa1q_screen_begin(&s, f.base, 4350, 64, 1, &font);
    add(&s, "A");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    untouched = 1;
    for (index = 0; index < f.frame_bytes; index++) {
        if (f.base[index] != FRAME_BYTE) {
            untouched = 0;
        }
    }
    check(untouched, "a pitch of 4350 (not a multiple of 4) was drawn into");
    free(f.base);

    // A pitch of 4353 (4k+1) is not a multiple of 4 either: the guard
    // mask is &3, so residue 1 stays untouched (a &2 mask would draw).
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 4353, 64) == 0, "allocate the 4353-pitch frame");
    pa1q_screen_begin(&s, f.base, 4353, 64, 1, &font);
    add(&s, "A");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    untouched = 1;
    for (index = 0; index < f.frame_bytes; index++) {
        if (f.base[index] != FRAME_BYTE) {
            untouched = 0;
        }
    }
    check(untouched, "a pitch of 4353 (not a multiple of 4) was drawn into");
    free(f.base);

    // The fill is row_bytes*height/4 words: at height 65 the last row
    // is filled too, not dropped by height/4 rounding.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 256, 65) == 0, "allocate the 65-row frame");
    pa1q_screen_begin(&s, f.base, 256, 65, 1, &font);
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    check(bar_count == 256 * 65 / 4 && ink_count == 0,
          "the 65th row was not filled with the stage colour");
    free(f.base);

    // The line loop stops at count: index 24 would read the count field
    // itself as text (byte 24, glyph 0x18) at y = 872 on the panel.
    {
        unsigned int row;
        int line;

        memset(&s, 0, sizeof s);
        make_font(&font);
        for (row = 0; row < 16; row++) {
            glyphs[0x18 * 16 + row] = 0xff;
        }
        check(frame_init(&f, 4352, 2340) == 0, "allocate the panel loop frame");
        pa1q_screen_begin(&s, f.base, 4352, 2340, 1, &font);
        add(&s, "A");
        for (line = 1; line < PA1Q_SCREEN_LINES; line++) {
            add(&s, "x");
        }
        s.bar = PA1Q_STAGE_FB;
        pa1q_screen_redraw(&s);
        px = (const uint32_t *)f.base;
        check(px[8 * 1088 + 8] == 0xffffffffu, "the panel loop frame first line missing");
        check(px[872 * 1088 + 8] == PA1Q_STAGE_FB,
              "a phantom 25th line drew below the log");
        free(f.base);
    }

    // Round-7: the redraw clamp is count>LINES, not >LINES+1: a count
    // of 25 clamps to 24, so the line aliasing the count field (glyph
    // 0x19 at y=872) never draws.
    {
        unsigned int row;
        int line;

        memset(&s, 0, sizeof s);
        make_font(&font);
        for (row = 0; row < 16; row++) {
            glyphs[0x19 * 16 + row] = 0xff;
        }
        check(frame_init(&f, 4352, 2340) == 0, "allocate the panel clamp frame");
        pa1q_screen_begin(&s, f.base, 4352, 2340, 1, &font);
        for (line = 0; line < PA1Q_SCREEN_LINES; line++) {
            add(&s, "x");
        }
        s.count = PA1Q_SCREEN_LINES + 1;
        s.bar = PA1Q_STAGE_FB;
        pa1q_screen_redraw(&s);
        px = (const uint32_t *)f.base;
        check(s.count == PA1Q_SCREEN_LINES,
              "a count of 25 was not clamped to the line count");
        check(px[872 * 1088 + 8] == PA1Q_STAGE_FB,
              "the count-aliased glyph drew at y=872");
        free(f.base);
    }

    // The pitch clip is exact: at row 156 (39 words) the second glyph
    // starting at word 24 needs words 24..39, so it is absent.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 156, 64) == 0, "allocate the 156-pitch frame");
    pa1q_screen_begin(&s, f.base, 156, 64, 1, &font);
    add(&s, "AA");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    px = (const uint32_t *)f.base;
    check(px[8 * 39 + 8] == 0xffffffffu, "the 156-pitch first glyph is missing");
    check(px[8 * 39 + 24] == PA1Q_STAGE_FB,
          "a glyph past a 156-byte pitch drew into the next row");
    free(f.base);

    // Clipping one line stops that line only: the next line still draws.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 160, 64) == 0, "allocate the clip-next frame");
    pa1q_screen_begin(&s, f.base, 160, 64, 1, &font);
    add(&s, "AAAA");
    add(&s, "A");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    px = (const uint32_t *)f.base;
    check(px[8 * 40 + 8] == 0xffffffffu, "the clipped line first glyph is missing");
    check(px[44 * 40 + 8] == 0xffffffffu,
          "the line after a clipped line did not draw");
    free(f.base);

    // begin keeps the buffered log and stores the ram flag whole.
    memset(&s, 0, sizeof s);
    make_font(&font);
    check(frame_init(&f, 256, 64) == 0, "allocate the begin frame");
    add(&s, "early line");
    pa1q_screen_begin(&s, f.base, 256, 64, 1, &font);
    check(s.ram == 1, "begin dropped a ram flag of 1");
    check(s.count == 1 && strcmp(s.lines[0], "early line") == 0,
          "begin dropped the log buffered before the map");
    pa1q_screen_begin(&s, f.base, 256, 64, 0, &font);
    check(s.ram == 0, "begin kept a stale ram flag");
    check(s.count == 1, "a second begin dropped the buffered log");
    free(f.base);

    // Glyph rows stop at the font height: row 16 of 'A' is 'B' row 0 in
    // the 8x16 stride, and must not ghost below the 'A'.
    memset(&s, 0, sizeof s);
    make_font(&font);
    glyphs['B' * 16 + 0] = 0x80;
    check(frame_init(&f, 256, 64) == 0, "allocate the ghost-row frame");
    pa1q_screen_begin(&s, f.base, 256, 64, 1, &font);
    add(&s, "A");
    s.bar = PA1Q_STAGE_FB;
    pa1q_screen_redraw(&s);
    px = (const uint32_t *)f.base;
    check(px[8 * 64 + 8] == 0xffffffffu, "the ghost-row glyph is missing");
    check(px[40 * 64 + 8] == PA1Q_STAGE_FB && px[41 * 64 + 8] == PA1Q_STAGE_FB,
          "glyph row 16 ghosted below the text");
    free(f.base);
}

// A reused slot: vsnprintf writes "B" and its NUL over the first two
// bytes of a 95-column 'A' row, leaving stale 'A' bytes behind the NUL.
// Redraw must stop at the NUL, not draw the stale row behind it.
static void test_reused_slot(void)
{
    struct frame f;
    struct pa1q_screen s;
    struct pa1q_font font;
    unsigned long bar_count = 0, ink_count = 0;
    const uint32_t *px;
    char full[PA1Q_SCREEN_COLS];
    int line;

    memset(&s, 0, sizeof s);
    make_font(&font);
    glyphs['B' * 16 + 0] = 0x80;   // one inked bit in 'B' row 0
    check(frame_init(&f, 4352, 2340) == 0, "allocate the reused-slot frame");
    pa1q_screen_begin(&s, f.base, 4352, 2340, 1, &font);
    memset(full, 'A', PA1Q_SCREEN_COLS - 1);
    full[PA1Q_SCREEN_COLS - 1] = 0;
    for (line = 0; line < PA1Q_SCREEN_LINES - 1; line++) {
        add(&s, "x");
    }
    add(&s, "%s", full);
    add(&s, "B");
    s.bar = PA1Q_STAGE_FB;   // red, so the ink is white
    pa1q_screen_redraw(&s);
    check_pixels(&f, PA1Q_STAGE_FB, 0xffffffffu, &bar_count, &ink_count);
    px = (const uint32_t *)f.base;
    // The last line sits at y = 8 + 23 * 36 = 836, 1088 words per row.
    // 'B' inks (8, 836); x = 40 is past its NUL and stays stage colour.
    check(px[836 * 1088 + 8] == 0xffffffffu,
          "the reused-slot B glyph did not land");
    check(px[836 * 1088 + 40] == PA1Q_STAGE_FB,
          "text ran past the NUL in a reused slot");
    // The full 'A' line above pitch-clips to 67 glyphs; 'B' adds 4 px.
    check(ink_count == 67 * 8 * 16 * 4 + 4,
          "the reused slot drew the stale line behind its NUL");
    check(canary_intact(&f), "the reused-slot redraw ran past the frame");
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
    test_glyph_position();
    test_small_font();
    test_small_font_flush_fit();
    test_wide_pitch_last_column();
    test_font_guards();
    test_tall_font_and_overflow();
    test_clip_edges();
    test_long_line();
    test_unaligned_pitch();
    test_round6();
    test_reused_slot();

    if (failures) {
        fprintf(stderr, "screen: %d failure(s)\n", failures);
        return 1;
    }
    printf("screen: pass (panel exact ink, short frames, log cap, no map, wide font, count clamp, glyph pos, small font, guards, clip, long line, unaligned pitch)\n");
    return 0;
}
