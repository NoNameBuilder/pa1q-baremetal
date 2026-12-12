// pa1q stage renderer: fill the frame, then draw the log over it.
//
// Freestanding except for vsnprintf and memcpy, which both the kernel and libc
// provide. The module and the host test compile this file unchanged.
#include "pa1q_screen.h"

#ifdef __KERNEL__
#include <linux/kernel.h>
#include <linux/string.h>
#else
#include <stdio.h>
#include <string.h>
#endif

// Black text on the bright stages (yellow, cyan, green), white on the dark
// ones (red, blue). The weights are the usual perceived-luminance ones.
static uint32_t text_color(uint32_t bar)
{
    unsigned int r = (bar >> 16) & 0xff;
    unsigned int g = (bar >> 8) & 0xff;
    unsigned int b = bar & 0xff;

    return (r * 299 + g * 587 + b * 114) / 1000 > 128 ?
           0xff000000u : 0xffffffffu;
}

void pa1q_screen_begin(struct pa1q_screen *s, uint8_t *fb,
                       unsigned long row_bytes, unsigned long height, int ram,
                       const struct pa1q_font *font)
{
    s->fb = fb;
    s->row_bytes = row_bytes;
    s->height = height;
    s->ram = ram;
    if (font) {
        s->font = *font;
    } else {
        s->font.present = 0;
        s->font.width = 0;
        s->font.height = 0;
        s->font.data = 0;
    }
}

void pa1q_screen_add(struct pa1q_screen *s, const char *fmt, va_list ap)
{
    int line;

    // count is only ever advanced here from a zeroed struct, but clamp a
    // negative value anyway: lines[count] below would index before the log
    // buffer in kernel context if it ever went negative.
    if (s->count < 0) {
        s->count = 0;
    }
    if (s->count >= PA1Q_SCREEN_LINES) {
        for (line = 0; line < PA1Q_SCREEN_LINES - 1; line++) {
            memcpy(s->lines[line], s->lines[line + 1], PA1Q_SCREEN_COLS);
        }
        s->count = PA1Q_SCREEN_LINES - 1;
    }
    vsnprintf(s->lines[s->count], PA1Q_SCREEN_COLS, fmt, ap);
    s->count++;
}

void pa1q_screen_redraw(struct pa1q_screen *s)
{
    unsigned long y;
    unsigned long index;
    uint32_t *pixels;
    uint32_t ink;

    // Rows are cast to uint32_t *: a pitch that is not a whole number of
    // words would misalign every row after the first (UB here, a fault on
    // ARM), so an unaligned pitch draws nothing at all.
    if (!s->fb || ((unsigned long)s->fb & 3ul) != 0 ||
        !s->row_bytes || !s->height || (s->row_bytes & 3ul) != 0) {
        return;
    }
    // A font height past 64 would index the glyph table out of bounds
    // below, and the fill count row_bytes * height would wrap on huge
    // dimensions: refuse the whole redraw, like an unaligned pitch.
    // The in-tree font is 8x16, so 64 is a generous ceiling. row_bytes is
    // nonzero here (checked above), so the division is safe.
    if (s->font.height > 64 || s->height > ~0UL / s->row_bytes) {
        return;
    }
    // Fill the whole frame, not just a strip: a full-screen colour change is
    // unmistakable on a phone held at arm's length, and it still says which
    // step was reached when the font is missing. The count is the pitch times
    // the height, so the fill never leaves the mapping.
    pixels = (uint32_t *)s->fb;
    for (index = 0; index < s->row_bytes * s->height / 4; index++) {
        pixels[index] = s->bar;
    }
    // One byte per glyph row carries eight columns: a wider font would be
    // read at the wrong stride (and shifted past the byte), so it draws
    // colour only, exactly like a missing font.
    if (!s->font.present || !s->font.data || !s->font.width ||
        s->font.width > 8 || !s->font.height || s->font.height > 64) {
        return;
    }
    ink = text_color(s->bar);
    // The loop below casts count to unsigned long: a negative count would
    // become a huge bound and walk lines[] past its end. Clamp to the log.
    if (s->count < 0) {
        s->count = 0;
    } else if (s->count > PA1Q_SCREEN_LINES) {
        s->count = PA1Q_SCREEN_LINES;
    }
    // y is a row index, not a byte offset. A few pixels of margin, then one
    // text line per row of the log. Every write is bounded by the frame: a
    // short frame (a harness display, not the phone's 2340-row panel) must
    // truncate the log, not run off the end of the mapping.
    y = 8;
    for (index = 0; index < (unsigned long)s->count; index++) {
        const char *text = s->lines[index];
        unsigned long x = 8;
        unsigned long column;

        if (y >= s->height) {
            break;
        }
        for (column = 0; column < PA1Q_SCREEN_COLS && text[column]; column++) {
            const unsigned char *glyph;
            unsigned int row;

            if (x + s->font.width * PA1Q_SCREEN_SCALE > s->row_bytes / 4) {
                break;
            }
            glyph = s->font.data + (unsigned char)text[column] * s->font.height;
            for (row = 0; row < s->font.height; row++) {
                unsigned int bit;

                for (bit = 0; bit < s->font.width; bit++) {
                    uint32_t color = (glyph[row] & (0x80 >> bit)) ?
                                     ink : s->bar;
                    unsigned int dy, dx;

                    for (dy = 0; dy < PA1Q_SCREEN_SCALE; dy++) {
                        unsigned long py = y + row * PA1Q_SCREEN_SCALE + dy;

                        if (py >= s->height) {
                            continue;
                        }
                        for (dx = 0; dx < PA1Q_SCREEN_SCALE; dx++) {
                            unsigned long px = x + bit * PA1Q_SCREEN_SCALE + dx;

                            ((uint32_t *)(s->fb + py * s->row_bytes))[px] =
                                color;
                        }
                    }
                }
            }
            x += s->font.width * PA1Q_SCREEN_SCALE;
        }
        y += s->font.height * PA1Q_SCREEN_SCALE + 4;
    }
}
