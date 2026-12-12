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
#include <string.h>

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
    unsigned long fb_depth; /* 0 when the panel is not named */
    /* Boot-args for XNU. Spaces are allowed: the token is quoted, and the
     * kernel's parameter parser (lib/cmdline.c next_arg) strips the quotes and
     * keeps the value whole. */
    const char *cmdline;
    unsigned long go;
    unsigned long bar;   /* paint the bar and return, without jumping */
    /* 1: after each frame the screen renderer wrote, flush the DPU pipes so
     * the command-mode panel re-fetches it. 0: write memory only (invisible). */
    unsigned long kick;
    /* 1: call the Gunyah watchdog SMC before the branch, as the phone's own
     * driver does. 0: skip it. A platform without Gunyah (the QEMU harness)
     * traps the SMC as an undefined instruction, so it must be selectable. */
    unsigned long wdt;
    /* Runtime addresses of the four unexported symbols the module needs. Read
     * from /proc/kallsyms by pa1qgo so the module does not have to patch kernel
     * text with a kprobe; all zero means "resolve them yourself". */
    unsigned long kln_idmap;
    unsigned long kln_clean;
    unsigned long kln_font;
    /* get_random_bytes, so the tree's seed is fresh instead of the fixture. */
    unsigned long kln_random;
};

/* Names and order the loader emits. handoff.c declares these plus peek and
 * peek_bytes, which only the direct-insmod path sets: the loader never emits
 * them, so they take their 0 defaults on this path. The host test carries its
 * own copy of this list so a rename here cannot move the oracle with it. */
#define PA1Q_PARAM_NAMES                                                       \
    "image", "image_len", "adt", "adt_len", "trust", "trust_len", "ramdisk",   \
        "ramdisk_len", "window", "ram_end", "fb", "fb_pid", "fb_va",            \
        "fb_row", "fb_width", "fb_height", "fb_depth", "cmdline", "go", "bar",  \
        "kick", "wdt", "kln_idmap", "kln_clean", "kln_font",      \
        "kln_random"

/* The boot-args token. Spaces would split the parameter string, so a value
 * with any is quoted; the kernel strips the pair. A quote inside cannot be
 * escaped through the parser, so it is refused. */
#define PA1Q_CMDLINE_BYTES 1023

static int handoff_cmdline_token(char *out, size_t size, const char *cmdline)
{
    size_t length;

    /* NULL would crash in strlen; empty would emit "cmdline= " and the
     * kernel would take it as the whole boot-args (no -v), silently. */
    if (cmdline == NULL) {
        return -1;
    }
    length = strlen(cmdline);
    if (length == 0 || length > PA1Q_CMDLINE_BYTES ||
        strchr(cmdline, '"') != NULL) {
        return -1;
    }
    /* next_arg splits on any isspace, not just blank/tab: a newline that
     * went unquoted would end the token early and leak the rest of the
     * boot-args as further module parameters. */
    if (strpbrk(cmdline, " \t\n\v\f\r") != NULL) {
        int n = snprintf(out, size, "\"%s\"", cmdline);

        return (n < 0 || (size_t)n >= size) ? -1 : 0;
    }
    if (length + 1 > size) {
        return -1;
    }
    memcpy(out, cmdline, length + 1);
    return 0;
}

/* Writes "name=value" tokens separated by single spaces. Returns the length, or
 * -1 when the string does not fit (a cut parameter string is never loaded). */
static int handoff_params_format(char *out, size_t size, const struct handoff_params *p)
{
    char cmdline[PA1Q_CMDLINE_BYTES + 3];
    int n;

    if (out == NULL || p == NULL || handoff_cmdline_token(cmdline, sizeof cmdline, p->cmdline) != 0) {
        return -1;
    }
    /* wdt/go/bar/kick are kernel `uint` flags; the loader documents wdt as
     * 0/1 only. A value past UINT_MAX fails the kernel parse outright and
     * 2..UINT_MAX would silently read as 1, so refuse past 1 here. */
    if (p->wdt > 1 || p->go > 1 || p->bar > 1 || p->kick > 1) {
        return -1;
    }

    n = snprintf(out, size,
                     "image=0x%lx image_len=%lu adt=0x%lx adt_len=%lu "
                     "trust=0x%lx trust_len=%lu ramdisk=0x%lx ramdisk_len=%lu "
                     "window=0x%lx ram_end=0x%lx fb=0x%lx fb_pid=%lu "
                     "fb_va=0x%lx fb_row=%lu fb_width=%lu fb_height=%lu "
                     "fb_depth=%lu cmdline=%s go=%lu bar=%lu kick=%lu wdt=%lu "
                     "kln_idmap=0x%lx kln_clean=0x%lx "
                     "kln_font=0x%lx kln_random=0x%lx",
                     p->image, p->image_len, p->adt, p->adt_len, p->trust,
                     p->trust_len, p->ramdisk, p->ramdisk_len, p->window,
                     p->ram_end, p->fb, p->fb_pid, p->fb_va, p->fb_row,
                     p->fb_width, p->fb_height, p->fb_depth, cmdline, p->go,
                     p->bar, p->kick, p->wdt, p->kln_idmap,
                     p->kln_clean, p->kln_font, p->kln_random);

    if (n < 0 || (size_t)n >= size) {
        return -1;
    }
    return n;
}

#endif
