/* SPDX-License-Identifier: MIT */
/*
 * The module parameter string pa1qgo hands the kernel with finit_module/init_module.
 *
 * The kernel's parameter parser splits it on whitespace only; a comma is part of
 * the value, not a separator. On 2026-11-25 the loader wrote commas
 * ("image=0x...,image_len=...") and the phone's kernel answered
 * "`0x...,image_len=...' invalid for parameter `image'": the first dry run never
 * reached init. Every name here is a module_param_named() of handoff.c.
 *
 * Kept apart from go.c so the host test (test-params.c) builds the same string
 * without Android or a kernel.
 */
#ifndef PA1Q_PARAMS_H
#define PA1Q_PARAMS_H

#include <stddef.h>
#include <stdio.h>

struct handoff_params {
    unsigned long image;
    unsigned long image_len;
    unsigned long adt;
    unsigned long adt_len;
    unsigned long trust;
    unsigned long trust_len;
    unsigned long ramdisk;
    unsigned long ramdisk_len;
    unsigned long window;
    unsigned long ram_end;
    unsigned long fb;
    unsigned long fb_pid; /* the process whose mm holds fb_va, 0: none */
    unsigned long fb_va;  /* the live mapping of the scanout buffer */
    unsigned long fb_row;
    unsigned long fb_width;
    unsigned long fb_height;
    const char *fb_depth; /* a number as text: 0 when the panel is not named */
    const char *cmdline;  /* one word: the parser splits on spaces */
    unsigned long go;
    unsigned long bar;   /* paint the bar and return, without jumping */
};

/* Names and order the module declares; the test checks the string against them. */
#define PA1Q_PARAM_NAMES                                                       \
    "image", "image_len", "adt", "adt_len", "trust", "trust_len", "ramdisk",   \
        "ramdisk_len", "window", "ram_end", "fb", "fb_pid", "fb_va",            \
        "fb_row", "fb_width", "fb_height", "fb_depth", "cmdline", "go", "bar"

/* Writes "name=value" tokens separated by single spaces. Returns the length, or
 * -1 when the string does not fit (a cut parameter string is never loaded). */
static int handoff_params_format(char *out, size_t size, const struct handoff_params *p)
{
    int n = snprintf(out, size,
                     "image=0x%lx image_len=%lu adt=0x%lx adt_len=%lu "
                     "trust=0x%lx trust_len=%lu ramdisk=0x%lx ramdisk_len=%lu "
                     "window=0x%lx ram_end=0x%lx fb=0x%lx fb_pid=%lu "
                     "fb_va=0x%lx fb_row=%lu fb_width=%lu fb_height=%lu "
                     "fb_depth=%s cmdline=%s go=%lu bar=%lu",
                     p->image, p->image_len, p->adt, p->adt_len, p->trust,
                     p->trust_len, p->ramdisk, p->ramdisk_len, p->window,
                     p->ram_end, p->fb, p->fb_pid, p->fb_va, p->fb_row,
                     p->fb_width, p->fb_height, p->fb_depth, p->cmdline, p->go,
                     p->bar);

    if (n < 0 || (size_t)n >= size) {
        return -1;
    }
    return n;
}

#endif
