/* SPDX-License-Identifier: MIT */
/*
 * Host test of the module parameter string (params.h): it must be the tokens
 * the kernel's parser expects, separated by single spaces, with every name
 * handoff.c declares. The phone found the comma form on 2026-11-25:
 *
 *   pa1q_handoff: `0x7c77ff0000,image_len=18960768,...' invalid for parameter `image'
 *
 * so the first dry run never reached init. This runs on the host, no phone.
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "params.h"

/* Independent copy of the emitted names, in order. Using PA1Q_PARAM_NAMES
 * here would move the oracle with the code: a rename in params.h would pass
 * against itself. peek/peek_bytes are module parameters too, but only the
 * direct-insmod path sets them; the loader never emits them. */
static const char *const names[] = {
    "image", "image_len", "adt", "adt_len", "trust", "trust_len", "ramdisk",
    "ramdisk_len", "window", "ram_end", "fb", "fb_pid", "fb_va", "fb_row",
    "fb_width", "fb_height", "fb_depth", "cmdline", "go", "bar", "kick",
    "wdt", "kln_idmap", "kln_clean", "kln_font", "kln_random",
};
#define NAME_COUNT (sizeof names / sizeof names[0])

static int failures;

static void check(int ok, const char *what, const char *detail)
{
    if (!ok) {
        fprintf(stderr, "FAIL: %s%s%s\n", what, detail ? ": " : "",
                detail ? detail : "");
        failures++;
    }
}

int main(void)
{
    struct handoff_params p = {
        .image = 0x1234,
        .image_len = 18960768,
        .adt = 0x5678,
        .adt_len = 10144,
        .trust = 0x1111,
        .trust_len = 2222,
        .ramdisk = 0x3333,
        .ramdisk_len = 4444,
        .window = 0x370000000UL,
        .ram_end = 0x380000000UL,
        .fb = 0x47000000,
        .fb_pid = 4242,
        .fb_va = 0x7f0000000000UL,
        .fb_row = 4320,
        .fb_width = 1080,
        .fb_height = 2340,
        .fb_depth = 32,
        .cmdline = "-v",
        .go = 1,
        .bar = 0,
        .kick = 0,
        .wdt = 1,
        .kln_idmap = 0xffff800080001000UL,
        .kln_clean = 0xffff800080003000UL,
        .kln_font = 0xffff800080004000UL,
        .kln_random = 0xffff800080005000UL,
    };
    const unsigned long values[] = {
        p.image, p.image_len, p.adt, p.adt_len, p.trust, p.trust_len,
        p.ramdisk, p.ramdisk_len, p.window, p.ram_end, p.fb, p.fb_pid,
        p.fb_va, p.fb_row, p.fb_width, p.fb_height, 0, 0, p.go, p.bar,
        p.kick, p.wdt, p.kln_idmap, p.kln_clean, p.kln_font,
        p.kln_random,
        /* cmdline is text; every other value must parse as a number */
    };
    char params[PA1Q_CMDLINE_BYTES + 1024];
    char small[8];
    char copy[PA1Q_CMDLINE_BYTES + 1024];
    char *token;
    size_t index = 0;
    int n;

    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0, "formatting", NULL);
    if (n <= 0) {
        return 1;   /* params holds nothing parseable; stop before reading it */
    }
    check(strchr(params, ',') == NULL, "no comma in the string", params);
    /* strtok below collapses separator runs, so doubled/leading/trailing
     * spaces must be refused here, before it can hide them. */
    check(params[0] != ' ' && params[n - 1] != ' ' && strstr(params, "  ") == NULL,
          "tokens are not separated by single spaces", params);

    strcpy(copy, params);
    for (token = strtok(copy, " "); token; token = strtok(NULL, " "), index++) {
        char *eq = strchr(token, '=');
        check(eq != NULL, "a token has no '='", token);
        if (!eq) {
            continue;
        }
        *eq = '\0';
        check(index < NAME_COUNT && strcmp(token, names[index]) == 0,
              "the name is not the declared one", token);
        if (*(eq + 1) == '\0') {
            check(0, "a token has no value", token);
            continue;
        }
        if (strcmp(token, "fb_depth") == 0) {
            check(strcmp(eq + 1, "32") == 0, "fb_depth value", eq + 1);
        } else if (strcmp(token, "cmdline") == 0) {
            check(strcmp(eq + 1, "-v") == 0, "cmdline value", eq + 1);
        } else if (index < NAME_COUNT) {
            char *end = NULL;
            unsigned long got;

            errno = 0;
            got = strtoul(eq + 1, &end, 0);
            check(end && end != eq + 1 && *end == '\0' && errno != ERANGE,
                  "a value is not one number", eq + 1);
            check(got == values[index], "a value changed", eq + 1);
        }
    }
    check(index == NAME_COUNT, "the number of tokens is not the number of parameters",
          params);

    // Boot-args with spaces travel as one quoted token: the kernel's parameter
    // parser (lib/cmdline.c next_arg) strips the pair and keeps the value whole.
    p.cmdline = "-v pagani-ramoops=1";
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0, "formatting with a spaced cmdline", NULL);
    check(strstr(params, " cmdline=\"-v pagani-ramoops=1\" ") != NULL,
          "a spaced cmdline is not quoted", params);
    p.cmdline = "-v\nserial=0";
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0, "formatting with a newline cmdline", NULL);
    check(strstr(params, " cmdline=\"-v\nserial=0\" ") != NULL,
          "a newline cmdline is not quoted", params);
    /* Every isspace the kernel splits on must quote, not only blank/newline. */
    {
        static const char spaces[] = " \t\n\v\f\r";
        char wl[16];
        char want[32];
        size_t wi;

        for (wi = 0; spaces[wi] != '\0'; wi++) {
            snprintf(wl, sizeof wl, "-v%cserial", spaces[wi]);
            snprintf(want, sizeof want, " cmdline=\"%s\" ", wl);
            p.cmdline = wl;
            n = handoff_params_format(params, sizeof params, &p);
            check(n > 0 && strstr(params, want) != NULL,
                  "a whitespace cmdline is not quoted whole", params);
        }
    }
    /* NULL must refuse, not crash in strlen; empty would emit "cmdline= "
     * and the kernel would take it as the whole boot-args. */
    p.cmdline = NULL;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "a NULL cmdline is accepted", NULL);
    p.cmdline = "";
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "an empty cmdline is accepted", NULL);
    p.cmdline = "a\"b";
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "a quote in the cmdline is accepted", NULL);
    p.cmdline = "-v";

    // The advertised command-line limit has to fit the whole token string.
    {
        char long_line[PA1Q_CMDLINE_BYTES + 1];
        char big[sizeof params];

        memset(long_line, 'a', PA1Q_CMDLINE_BYTES);
        long_line[PA1Q_CMDLINE_BYTES] = '\0';
        p.cmdline = long_line;
        check(handoff_params_format(big, sizeof big, &p) > 0,
              "a maximum cmdline does not fit", NULL);
        // One past the limit is refused, not truncated into a valid token.
        long_line[PA1Q_CMDLINE_BYTES - 1] = 'a';
        {
            char over[PA1Q_CMDLINE_BYTES + 2];

            memset(over, 'a', PA1Q_CMDLINE_BYTES + 1);
            over[PA1Q_CMDLINE_BYTES + 1] = '\0';
            p.cmdline = over;
            check(handoff_params_format(big, sizeof big, &p) < 0,
                  "a cmdline past the limit is accepted", NULL);
        }
        // At the limit with a space: the quoted form is two bytes longer and
        // must still fit the token buffer.
        long_line[10] = ' ';
        p.cmdline = long_line;
        check(handoff_params_format(big, sizeof big, &p) > 0,
              "a maximum spaced cmdline does not fit", NULL);
        p.cmdline = "-v";
    }

    check(handoff_params_format(small, sizeof small, &p) < 0,
          "a buffer too small is accepted", NULL);

    // wdt/go/bar/kick are flags: a value past 1 used to reach the kernel's
    // uint parse (ERANGE past UINT_MAX, silently 1 below it). Every flag is
    // refused past 1, not only wdt.
    p.go = 2;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "go=2 is accepted", NULL);
    p.go = ~0UL;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "go=ULONG_MAX is accepted", NULL);
    p.go = 1;
    p.bar = 2;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "bar=2 is accepted", NULL);
    p.bar = 0;
    p.kick = 2;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "kick=2 is accepted", NULL);
    p.kick = 0;
    p.wdt = 2;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "wdt=2 is accepted", NULL);
    p.wdt = ~0UL;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "wdt=ULONG_MAX is accepted", NULL);
    p.wdt = 1;

    // The second flag assignment: bar armed, go/kick not. The primary fixture
    // (go=1, bar=kick=0) cannot tell a bar/kick swap apart; this one can.
    p.go = 0;
    p.bar = 1;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " go=0 bar=1 kick=0 wdt=1 ") != NULL,
          "the bar-only flag assignment is not emitted as such", params);
    p.go = 1;
    p.bar = 0;

    // A full-width address round-trips as unsigned hex: printed %lx and read
    // back base-0 it must come back ULONG_MAX, not a wrapped negative.
    p.kln_random = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, "kln_random=0xffffffffffffffff") != NULL,
          "ULONG_MAX is not emitted as unsigned hex", params);

    if (failures) {
        return 1;
    }
    printf("params: pass (%zu tokens, single spaces, loader-emitted names)\n",
           index);
    return 0;
}
