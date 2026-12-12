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
#include <limits.h>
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

/* The header's own list, expanded: pinned below against the independent
 * names[] above, so a rename in the macro cannot drift silently (it has
 * no other consumer today; if one appears it must not trust a stale list). */
static const char *const macro_names[] = {PA1Q_PARAM_NAMES};

static int failures;

static void check(int ok, const char *what, const char *detail)
{
    if (!ok) {
        fprintf(stderr, "FAIL: %s%s%s\n", what, detail ? ": " : "",
                detail ? detail : "");
        failures++;
    }
}

/* Kernel lib/cmdline.c next_arg (v6.6 logic, _ctype isspace): the
 * parser the parameter string actually meets on the phone. Round-trip
 * oracle: format, walk the tokens with next_arg, and require the
 * cmdline token's value to come back byte-identical -- quoting is
 * correctness-critical, because a value that splits or loses its
 * quote pair leaks the rest of the boot-args as module parameters. */
static int kernel_isspace(char c)
{
    return c == ' ' || (c >= '\t' && c <= '\r');
}

static char *kernel_next_arg(char *args, char **param, char **val)
{
    unsigned int i, equals = 0;
    int in_quote = 0, quoted = 0;

    if (*args == '"') {
        args++;
        in_quote = 1;
        quoted = 1;
    }
    for (i = 0; args[i]; i++) {
        if (kernel_isspace(args[i]) && !in_quote) break;
        if (equals == 0 && args[i] == '=') equals = i;
        if (args[i] == '"') in_quote = !in_quote;
    }
    *param = args;
    if (!equals) {
        *val = NULL;
    } else {
        args[equals] = '\0';
        *val = args + equals + 1;
        if (**val == '"') {
            (*val)++;
            if (args[i - 1] == '"') args[i - 1] = '\0';
        }
    }
    if (quoted && i > 0 && args[i - 1] == '"') args[i - 1] = '\0';
    if (args[i]) {
        args[i] = '\0';
        args += i + 1;
    } else {
        args += i;
    }
    while (*args && kernel_isspace(*args)) args++;
    return args;
}

static void check_kernel_roundtrip(const char *cmdline)
{
    struct handoff_params kp = {0};
    char params[PA1Q_CMDLINE_BYTES + 1024];
    char buf[sizeof params];
    char *rest, *param = NULL, *val = NULL, *found = NULL;
    size_t ntok = 0;
    int n;

    kp.cmdline = cmdline;
    n = handoff_params_format(params, sizeof params, &kp);
    check(n >= 0, "kernel-model cmdline must be accepted", cmdline);
    if (n < 0) return;
    strcpy(buf, params);
    rest = buf;
    while (rest && *rest) {
        rest = kernel_next_arg(rest, &param, &val);
        ntok++;
        if (strcmp(param, "cmdline") == 0) found = val;
    }
    check(ntok == NAME_COUNT, "kernel model token count moved", params);
    check(found && strcmp(found, cmdline) == 0,
          "cmdline does not round-trip through kernel next_arg", cmdline);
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

    /* The macro list must match the independent oracle name for name. */
    check(sizeof macro_names / sizeof macro_names[0] == NAME_COUNT,
          "PA1Q_PARAM_NAMES count differs from the emitted names", NULL);
    {
        size_t mi;

        for (mi = 0; mi < NAME_COUNT &&
             mi < sizeof macro_names / sizeof macro_names[0]; mi++) {
            check(strcmp(macro_names[mi], names[mi]) == 0,
                  "PA1Q_PARAM_NAMES differs from the emitted names",
                  macro_names[mi]);
        }
    }
    /* The advertised cmdline limit is a literal contract, not whatever the
     * macro currently says: pin the absolute value. */
    check(PA1Q_CMDLINE_BYTES == 1023, "PA1Q_CMDLINE_BYTES is not 1023", NULL);

    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0, "formatting", NULL);
    if (n <= 0) {
        return 1;   /* params holds nothing parseable; stop before reading it */
    }
    check(n == (int)strlen(params),
          "the returned length is not the string length", NULL);
    /* Exact full string for the primary fixture: pins every field's numeric
     * representation (hex vs decimal, width, case, padding) at once, which
     * the base-0 numeric oracle below cannot tell apart. */
    {
        static const char want[] =
            "image=0x1234 image_len=18960768 adt=0x5678 adt_len=10144 "
            "trust=0x1111 trust_len=2222 ramdisk=0x3333 ramdisk_len=4444 "
            "window=0x370000000 ram_end=0x380000000 fb=0x47000000 "
            "fb_pid=4242 fb_va=0x7f0000000000 fb_row=4320 fb_width=1080 "
            "fb_height=2340 fb_depth=32 cmdline=-v go=1 bar=0 kick=0 wdt=1 "
            "kln_idmap=0xffff800080001000 kln_clean=0xffff800080003000 "
            "kln_font=0xffff800080004000 kln_random=0xffff800080005000";

        check(strcmp(params, want) == 0,
              "the primary fixture is not emitted verbatim", params);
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
    check(n == (int)strlen(params),
          "the spaced-cmdline length is not the string length", NULL);
    check(strstr(params, " cmdline=\"-v pagani-ramoops=1\" ") != NULL,
          "a spaced cmdline is not quoted", params);
    p.cmdline = "-v\nserial=0";
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0, "formatting with a newline cmdline", NULL);
    check(n == (int)strlen(params),
          "the newline-cmdline length is not the string length", NULL);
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
    /* A whitespace-only cmdline is quoted whole like any other spaced
     * value: only the truly empty string refuses (next block). */
    p.cmdline = "   ";
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " cmdline=\"   \" ") != NULL,
          "a whitespace-only cmdline is not quoted whole", params);
    /* Whitespace at index 0 only: the quote/whitespace scan must start
     * at the first character, or a leading space slips through whole
     * unquoted and the kernel splits it away. */
    p.cmdline = " x";
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " cmdline=\" x\" ") != NULL,
          "a leading-space cmdline is not quoted whole", params);
    p.cmdline = " ";
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " cmdline=\" \" ") != NULL,
          "a single-space cmdline is not quoted whole", params);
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
    /* A quote at index 0 refuses too: the scan covers the first
     * character, not only the tail. */
    p.cmdline = "\"-v";
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "a leading quote in the cmdline is accepted", NULL);
    /* A quote must refuse even when whitespace would take the quoted path:
     * the quote check is not conditional on the string being unquoted. */
    p.cmdline = "-v a\"b";
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "a quote in a spaced cmdline is accepted", NULL);
    p.cmdline = "-v\n\"";
    check(handoff_params_format(params, sizeof params, &p) < 0,
          "a quote in a newline cmdline is accepted", NULL);
    p.cmdline = "-v";

    /* The token helper's own buffer checks, exercised directly: the format
     * path always passes a full-size buffer, so only direct calls pin the
     * quoted/unquoted size refusals (exact fit accepted, one short refused). */
    {
        char tok[8];

        check(handoff_cmdline_token(tok, 0, "-v") < 0,
              "an unquoted token fits a zero buffer", NULL);
        check(handoff_cmdline_token(tok, 2, "-v") < 0,
              "an unquoted token fits a one-short buffer", NULL);
        check(handoff_cmdline_token(tok, 3, "-v") == 0 &&
              strcmp(tok, "-v") == 0,
              "an unquoted token does not exactly fit", NULL);
        check(handoff_cmdline_token(tok, 0, "-v x") < 0,
              "a quoted token fits a zero buffer", NULL);
        check(handoff_cmdline_token(tok, 6, "-v x") < 0,
              "a quoted token fits a one-short buffer", NULL);
        check(handoff_cmdline_token(tok, 7, "-v x") == 0 &&
              strcmp(tok, "\"-v x\"") == 0,
              "a quoted token does not exactly fit", NULL);
    }
    /* A one-byte cmdline is valid (only empty is refused): the token
     * helper and the full format both accept it. */
    {
        char one[4];

        check(handoff_cmdline_token(one, sizeof one, "x") == 0 && strcmp(one, "x") == 0,
              "a one-byte cmdline token is refused", NULL);
    }
    /* The quoted write is bounded by the caller's size, not only by
     * its return check: bytes past size stay untouched on refusal. */
    {
        char guard[32];

        memset(guard, 'A', sizeof guard);
        check(handoff_cmdline_token(guard, 8, "-v x y z") < 0 &&
              guard[7] == '\0' && guard[8] == 'A' && guard[31] == 'A',
              "a quoted token overflowing its buffer is not refused cleanly", NULL);
    }
    /* An exact-fit unquoted token copies length+1 bytes (token plus
     * NUL) and not one byte more: a length+2 copy zeroes guard[3]. */
    {
        char exact[4];

        memset(exact, 'A', sizeof exact);
        check(handoff_cmdline_token(exact, 3, "-v") == 0 &&
              strcmp(exact, "-v") == 0 && exact[3] == 'A',
              "an exact-fit unquoted token writes past its size", NULL);
    }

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
        /* The quoted token is whole at the limit: its closing quote
         * survives (a %.1023s outer precision would cut the last
         * character and the closing quote off). */
        check(strstr(big, "a\" go=") != NULL,
              "a maximum spaced cmdline loses its closing quote", big);
        p.cmdline = "-v";
    }

    /* The same boundary with literal lengths, independent of the macro:
     * 1023 chars accepted, 1024 refused, whatever the macro becomes. */
    {
        char lit[1025];
        char big[sizeof params];

        memset(lit, 'a', 1023);
        lit[1023] = '\0';
        p.cmdline = lit;
        check(handoff_params_format(big, sizeof big, &p) > 0,
              "a literal 1023-char cmdline is refused", NULL);
        lit[1023] = 'a';
        lit[1024] = '\0';
        check(handoff_params_format(big, sizeof big, &p) < 0,
              "a literal 1024-char cmdline is accepted", NULL);
        p.cmdline = "-v";
    }

    check(handoff_params_format(small, sizeof small, &p) < 0,
          "a buffer too small is accepted", NULL);

    /* Exact-fit boundary of the outer buffer: strlen+1 fits (and returns
     * strlen), strlen truncates by one and must refuse, 0 refuses. */
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && n == (int)strlen(params),
          "reformat for the exact-fit cases failed", NULL);
    if (n > 0) {
        memcpy(copy, params, (size_t)n + 1);
        check(handoff_params_format(params, (size_t)n + 1, &p) == n &&
              strcmp(params, copy) == 0,
              "a buffer of exactly strlen+1 truncates the string", params);
        check(handoff_params_format(params, (size_t)n, &p) < 0,
              "a buffer of strlen (one short) is accepted", NULL);
        check(handoff_params_format(params, 0, &p) < 0,
              "a zero-size buffer is accepted", NULL);
    }

    /* The refusal path writes nothing at or past the caller's size:
     * a guard byte just past an exactly-sized buffer survives a
     * refusal (an outer size+1 would NUL it). */
    {
        char exact[9];

        memset(exact, 'x', sizeof exact);
        check(handoff_params_format(exact, 8, &p) < 0 && exact[8] == 'x',
              "a refusal writes past the caller's buffer size", NULL);
    }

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

    /* Every flag refuses the whole tail past 1, not only the value 2:
     * 3, UINT_MAX, UINT_MAX+1 (a 32-bit cast would wrap go to 0) and
     * ULONG_MAX, per flag. */
    {
        static const unsigned long bad[] = {
            3UL, (unsigned long)UINT_MAX, (unsigned long)UINT_MAX + 1UL,
            ~0UL,
        };
        unsigned long *flags[] = {&p.go, &p.bar, &p.kick, &p.wdt};
        static const char *const flag_names[] = {"go", "bar", "kick", "wdt"};
        size_t fi, bi;

        for (fi = 0; fi < sizeof flags / sizeof flags[0]; fi++) {
            unsigned long save = *flags[fi];

            for (bi = 0; bi < sizeof bad / sizeof bad[0]; bi++) {
                char what[64];

                *flags[fi] = bad[bi];
                snprintf(what, sizeof what, "%s past 1 is accepted",
                         flag_names[fi]);
                check(handoff_params_format(params, sizeof params, &p) < 0,
                      what, NULL);
            }
            *flags[fi] = save;
        }
    }

    /* The legitimate flag values the primary fixture does not use:
     * kick=1 (the loader's --kick) and wdt=0 (the QEMU harness). */
    p.kick = 1;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " bar=0 kick=1 wdt=1 ") != NULL,
          "kick=1 is not emitted", params);
    p.kick = 0;
    p.wdt = 0;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " kick=0 wdt=0 ") != NULL,
          "wdt=0 is not emitted", params);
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

    /* Wide fixture: every address/length/geometry field past UINT_MAX.
     * A %x/%u conversion would silently truncate these to 32 bits while
     * the small primary fixture passes unchanged. */
    {
        const unsigned long wide = (unsigned long)UINT_MAX + 0x12345UL;

        p.image = wide;
        p.adt = wide + 1;
        p.trust = wide + 2;
        p.ramdisk = wide + 3;
        p.fb = wide + 4;
        p.image_len = wide + 10;
        p.adt_len = wide + 11;
        p.trust_len = wide + 12;
        p.ramdisk_len = wide + 13;
        p.fb_row = wide + 20;
        p.fb_width = wide + 21;
        p.fb_height = wide + 22;
        p.fb_pid = wide + 30;
        n = handoff_params_format(params, sizeof params, &p);
        check(n > 0 && n == (int)strlen(params),
              "the wide fixture does not format", params);
        if (n > 0) {
            char want[64];

            snprintf(want, sizeof want, "image=0x%lx ", wide);
            check(strstr(params, want) != NULL,
                  "image past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, " fb=0x%lx ", wide + 4);
            check(strstr(params, want) != NULL,
                  "fb past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "image_len=%lu ", wide + 10);
            check(strstr(params, want) != NULL,
                  "image_len past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "fb_width=%lu ", wide + 21);
            check(strstr(params, want) != NULL,
                  "fb_width past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "fb_pid=%lu ", wide + 30);
            check(strstr(params, want) != NULL,
                  "fb_pid past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "adt=0x%lx ", wide + 1);
            check(strstr(params, want) != NULL,
                  "adt past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "adt_len=%lu ", wide + 11);
            check(strstr(params, want) != NULL,
                  "adt_len past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "trust=0x%lx ", wide + 2);
            check(strstr(params, want) != NULL,
                  "trust past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "trust_len=%lu ", wide + 12);
            check(strstr(params, want) != NULL,
                  "trust_len past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "ramdisk=0x%lx ", wide + 3);
            check(strstr(params, want) != NULL,
                  "ramdisk past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "ramdisk_len=%lu ", wide + 13);
            check(strstr(params, want) != NULL,
                  "ramdisk_len past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "fb_row=%lu ", wide + 20);
            check(strstr(params, want) != NULL,
                  "fb_row past UINT_MAX is truncated", params);
            snprintf(want, sizeof want, "fb_height=%lu ", wide + 22);
            check(strstr(params, want) != NULL,
                  "fb_height past UINT_MAX is truncated", params);
        }
    }
    p.kln_random = 0xffff800080005000UL;
    p.image = 0x1234;
    p.adt = 0x5678;
    p.trust = 0x1111;
    p.ramdisk = 0x3333;
    p.fb = 0x47000000;
    p.image_len = 18960768;
    p.adt_len = 10144;
    p.trust_len = 2222;
    p.ramdisk_len = 4444;
    p.fb_row = 4320;
    p.fb_width = 1080;
    p.fb_height = 2340;
    p.fb_pid = 4242;

    // A full-width address round-trips as unsigned hex: printed %lx and read
    // back base-0 it must come back ULONG_MAX, not a wrapped negative.
    p.kln_random = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, "kln_random=0xffffffffffffffff") != NULL,
          "ULONG_MAX is not emitted as unsigned hex", params);

    /* The decimal geometry fields are unsigned too: %ld would print
     * -1 for ULONG_MAX where the wide fixture (past UINT_MAX only)
     * cannot tell %lu from %ld apart. */
    p.fb_width = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_width=18446744073709551615 ") != NULL,
          "fb_width=ULONG_MAX is not emitted as unsigned decimal", params);
    p.fb_width = 1080;
    p.fb_height = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_height=18446744073709551615 ") != NULL,
          "fb_height=ULONG_MAX is not emitted as unsigned decimal", params);
    p.fb_height = 2340;
    p.fb_pid = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_pid=18446744073709551615 ") != NULL,
          "fb_pid=ULONG_MAX is not emitted as unsigned decimal", params);
    p.fb_pid = 4242;

    /* The other unsigned decimal fields print the same way: a %ld
     * spelling renders ULONG_MAX as -1 (fb_row reaches here from
     * go.c's number_dec at full width; image_len/fb_depth are
     * loader-bounded but share the format). */
    p.fb_row = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_row=18446744073709551615 ") != NULL,
          "fb_row=ULONG_MAX is not emitted as unsigned decimal", params);
    p.fb_row = 4320;
    p.image_len = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " image_len=18446744073709551615 ") != NULL,
          "image_len=ULONG_MAX is not emitted as unsigned decimal", params);
    p.image_len = 4096;
    p.fb_depth = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_depth=18446744073709551615 ") != NULL,
          "fb_depth=ULONG_MAX is not emitted as unsigned decimal", params);
    p.fb_depth = 0;

    /* fb_depth=0 prints as 0, not a zero-pad width: %02lu would still
     * print 0 for values the loader forms (32 and ULONG_MAX both have
     * two digits), so only the literal 0 case separates them. */
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_depth=0 cmdline=") != NULL,
          "fb_depth=0 is not emitted as 0", params);

    /* Letter-bearing hex fields print lowercase: %lX would uppercase
     * the a-f digits the digit-only fixtures cannot see. */
    p.image = 0xabcdef1UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, "image=0xabcdef1 ") != NULL,
          "image hex digits are not lowercase", params);
    p.image = 0x5UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, "image=0x5 image_len=") != NULL,
          "a one-digit image is not emitted unpadded", params);
    p.image = 0x1234;
    p.window = 0xabcdef2UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, "window=0xabcdef2 ") != NULL,
          "window hex digits are not lowercase", params);
    p.window = 0x370000000UL;
    p.fb = 0xabcdef3UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, "fb=0xabcdef3 ") != NULL,
          "fb hex digits are not lowercase", params);
    p.fb = 0x47000000;

    /* Round-6: the remaining hex fields print lowercase, the
     * remaining length fields print unsigned decimal, and no hex
     * or decimal field zero-pads a one-digit value. */
    p.adt = 0xabcdef1UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " adt=0xabcdef1 ") != NULL,
          "adt hex digits are not lowercase", params);
    p.adt = 0x5678;
    p.trust = 0xabcdef1UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " trust=0xabcdef1 ") != NULL,
          "trust hex digits are not lowercase", params);
    p.trust = 0x1111;
    p.ramdisk = 0xabcdef1UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " ramdisk=0xabcdef1 ") != NULL,
          "ramdisk hex digits are not lowercase", params);
    p.ramdisk = 0x3333;
    p.ram_end = 0xabcdef1UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " ram_end=0xabcdef1 ") != NULL,
          "ram_end hex digits are not lowercase", params);
    p.ram_end = 0x380000000UL;

    p.adt_len = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " adt_len=18446744073709551615 ") != NULL,
          "adt_len=ULONG_MAX is not emitted as unsigned decimal", params);
    p.adt_len = 10144;
    p.trust_len = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " trust_len=18446744073709551615 ") != NULL,
          "trust_len=ULONG_MAX is not emitted as unsigned decimal", params);
    p.trust_len = 2222;
    p.ramdisk_len = ~0UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " ramdisk_len=18446744073709551615 ") != NULL,
          "ramdisk_len=ULONG_MAX is not emitted as unsigned decimal", params);
    p.ramdisk_len = 4444;

    p.adt = 0x5UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " adt=0x5 ") != NULL,
          "a one-digit adt is not emitted unpadded", params);
    p.adt = 0x5678;
    p.trust = 0x5UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " trust=0x5 ") != NULL,
          "a one-digit trust is not emitted unpadded", params);
    p.trust = 0x1111;
    p.ramdisk = 0x5UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " ramdisk=0x5 ") != NULL,
          "a one-digit ramdisk is not emitted unpadded", params);
    p.ramdisk = 0x3333;
    p.window = 0x5UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " window=0x5 ") != NULL,
          "a one-digit window is not emitted unpadded", params);
    p.window = 0x370000000UL;
    p.fb = 0x5UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb=0x5 ") != NULL,
          "a one-digit fb is not emitted unpadded", params);
    p.fb = 0x47000000;
    p.fb_va = 0x5UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_va=0x5 ") != NULL,
          "a one-digit fb_va is not emitted unpadded", params);
    p.fb_va = 0x7f0000000000UL;

    p.image_len = 5;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " image_len=5 ") != NULL,
          "a one-digit image_len is not emitted unpadded", params);
    p.image_len = 4096;
    p.fb_pid = 5;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_pid=5 ") != NULL,
          "a one-digit fb_pid is not emitted unpadded", params);
    p.fb_pid = 4242;
    p.fb_width = 5;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_width=5 ") != NULL,
          "a one-digit fb_width is not emitted unpadded", params);
    p.fb_width = 1080;
    p.fb_height = 5;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " fb_height=5 ") != NULL,
          "a one-digit fb_height is not emitted unpadded", params);
    p.fb_height = 2340;
    p.adt_len = 5;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " adt_len=5 ") != NULL,
          "a one-digit adt_len is not emitted unpadded", params);
    p.adt_len = 10144;
    p.trust_len = 5;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " trust_len=5 ") != NULL,
          "a one-digit trust_len is not emitted unpadded", params);
    p.trust_len = 2222;
    p.ram_end = 0x5UL;
    n = handoff_params_format(params, sizeof params, &p);
    check(n > 0 && strstr(params, " ram_end=0x5 ") != NULL,
          "a one-digit ram_end is not emitted unpadded", params);
    p.ram_end = 0x380000000UL;
    check(handoff_params_format(params, sizeof params, NULL) < 0,
          "a NULL params struct must refuse, not crash", params);

    /* Round-6: every accepted cmdline class must survive the kernel's
     * own next_arg byte-identical (scratch model, 20k random cases,
     * was clean; these pin the classes: backslash, '=', leading dash
     * or space, every isspace byte, other controls, DEL, high bytes). */
    {
        static const char *const accepted[] = {
            "-v", "debug=0x14e", "-v serial=0 cpus=8", "a=b:c", "=v", "k=",
            "k==", "-", "--", "a\\b", "a \\", "\\", "a\\ b", " x", "x ",
            " ", "   ", "-v\tserial=0", "-v\nserial=0", "-v\vserial",
            "-v\fserial", "-v\rserial", "a'b", "a$b;c|d`e`", "\x01\x02v",
            "\x7f", "caf\xc3\xa9", "\xff\xfe junk", "sp ace ",
            "a  double  space", "trailing\\ ", "k=0x10 other=1",
            "\xc2\x85", "\xc2\xa0x", "x\x1c y", "x\x1f y",
        };
        size_t i;

        for (i = 0; i < sizeof accepted / sizeof accepted[0]; i++) {
            check_kernel_roundtrip(accepted[i]);
        }
    }

    if (failures) {
        return 1;
    }
    printf("params: pass (%zu tokens, single spaces, loader-emitted names)\n",
           index);
    return 0;
}
