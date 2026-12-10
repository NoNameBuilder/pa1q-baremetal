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
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "params.h"

static const char *const names[] = {PA1Q_PARAM_NAMES};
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
        .trust = 0,
        .trust_len = 0,
        .ramdisk = 0,
        .ramdisk_len = 0,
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
        .go = 0,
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
    check(strchr(params, ',') == NULL, "no comma in the string", params);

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
            unsigned long got = strtoul(eq + 1, &end, 0);
            check(end && *end == '\0', "a value is not one number", eq + 1);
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
    // uint parse (ERANGE past UINT_MAX, silently 1 below it).
    p.wdt = 2;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "wdt=2 is accepted", NULL);
    p.wdt = ~0UL;
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "wdt=ULONG_MAX is accepted", NULL);
    p.wdt = 1;

    if (failures) {
        return 1;
    }
    printf("params: pass (%zu tokens, spaces only, all names of handoff.c)\n",
           index);
    return 0;
}
