// The stage renderer: a full-frame colour with the log drawn over it.
//
// The injector paints the panel at each step of the jump, so a phone that hangs
// leaves the last step reached on the screen. The colour fill and the font
// drawing are pure buffer writes, so the module and the host test compile the
// same file; the only kernel part is the cache clean, which stays in the
// module and is not part of this file.
#ifndef PA1Q_SCREEN_H
#define PA1Q_SCREEN_H

#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/stdarg.h>
#else
#include <stdint.h>
#include <stdarg.h>
#endif

// Progress breadcrumbs, in jump order. Red is the framebuffer mapped, orange
// the window laid out, yellow the other CPUs parked, green the stub copied,
// cyan the caches clean, blue the watchdog off and the branch next. A panel
// stuck on one of these is stuck at that step; text means XNU's console ran.
#define PA1Q_STAGE_FB     0xffff0000u
#define PA1Q_STAGE_LAYOUT 0xffff8000u
#define PA1Q_STAGE_STOP   0xffffff00u
#define PA1Q_STAGE_STUB   0xff00ff00u
#define PA1Q_STAGE_CLEAN  0xff00ffffu
#define PA1Q_STAGE_JUMP   0xff0000ffu

// The log is small on purpose: 24 lines of 96 columns is 2.3 KiB, and the go
// path must not allocate or take a lock after the other CPUs are parked.
#define PA1Q_SCREEN_LINES 24
#define PA1Q_SCREEN_COLS  96
#define PA1Q_SCREEN_SCALE 2

// The kernel's font_desc, reduced to what the renderer needs. The module fills
// this from font_vga_8x16; a missing font leaves present = 0 and only the
// colour is painted.
struct pa1q_font {
    int present;
    unsigned int width;
    unsigned int height;
    const unsigned char *data;
};

struct pa1q_screen {
    uint8_t *fb;            // NULL until the framebuffer is mapped
    unsigned long row_bytes;
    unsigned long height;
    int ram;                // writes need a clean to the point of coherency
    uint32_t bar;           // the stage colour
    struct pa1q_font font;
    char lines[PA1Q_SCREEN_LINES][PA1Q_SCREEN_COLS];
    int count;
};

// Point the renderer at a mapped frame. The buffered lines are kept, so the log
// gathered before the mapping is drawn by the first redraw.
void pa1q_screen_begin(struct pa1q_screen *s, uint8_t *fb,
                       unsigned long row_bytes, unsigned long height, int ram,
                       const struct pa1q_font *font);

// Append one line (wrapping at PA1Q_SCREEN_LINES) and repaint. The caller does
// the cache clean; this file never touches anything but the frame.
void pa1q_screen_add(struct pa1q_screen *s, const char *fmt, va_list ap);
void pa1q_screen_redraw(struct pa1q_screen *s);

#endif
