// Host tool: write a pa1q Apple device tree to a file.
//
//   adtgen --output pa1q.adt [--memory 0x10000000] [--cpus 8] [--trust]
//          [--ramdisk] [--seed HEX128] [--random] [--soc qemu]
//          [--model NAME] [--product NAME]
//          [--panic-log ADDR [--panic-log-size SIZE]]
//
// The seed is 64 bytes. Without --seed or --random it is read from /dev/urandom,
// which is what the injector does with get_random_bytes() on the phone.
// --panic-log without --panic-log-size defaults the size to 0x40000; a lone
// --panic-log-size is refused.
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#include "pa1q_adt.h"

static int read_random(uint8_t *seed) {
    FILE *file = fopen("/dev/urandom", "rb");

    if (file == NULL) { return -1; }
    if (fread(seed, 1, PA1Q_SEED_BYTES, file) != PA1Q_SEED_BYTES) {
        fclose(file);
        return -1;
    }
    fclose(file);
    return 0;
}

static int hex_nibble(char digit) {
    if (digit >= '0' && digit <= '9') { return digit - '0'; }
    if (digit >= 'a' && digit <= 'f') { return digit - 'a' + 10; }
    if (digit >= 'A' && digit <= 'F') { return digit - 'A' + 10; }
    return -1;
}

static int parse_seed(const char *text, uint8_t *seed) {
    if (strlen(text) != PA1Q_SEED_BYTES * 2) { return -1; }
    for (uint32_t index = 0; index < PA1Q_SEED_BYTES; index++) {
        int high = hex_nibble(text[index * 2]);
        int low = hex_nibble(text[index * 2 + 1]);

        if (high < 0 || low < 0) { return -1; }
        seed[index] = (uint8_t)((high << 4) | low);
    }
    return 0;
}

static int parse_size(const char *text, uint64_t *value) {
    char *end = NULL;

    // strtoull skips leading space and negates a leading '-': " 8" and "-1"
    // would parse as 8 and 2^64-1 instead of failing. Refuse both here, at
    // the parser, like pa1qgo's number() does.
    if (isspace((unsigned char)text[0]) || text[0] == '-' || text[0] == '+') {
        return -1;
    }
    // Base 0 reads a leading zero as octal: "010" would be 8, not ten.
    // Every caller passes decimal or 0x-hex, so refuse the trap form.
    if (text[0] == '0' && text[1] != '\0' && text[1] != 'x' && text[1] != 'X') {
        return -1;
    }
    // No errno reset: a successful parse leaves errno alone and this
    // process starts at 0, and every failing parse exits at once.
    *value = strtoull(text, &end, 0);
    return errno == 0 && end != text && *end == 0 ? 0 : -1;
}

// The same tree shape on a machine that has models for these addresses. The
// numbers live with the builder (pa1q_adt_qemu_soc) so the QEMU harness and this
// tool cannot drift apart.
static void usage(void) {
    fprintf(stderr, "usage: adtgen --output FILE [--memory SIZE] [--cpus COUNT] "
                    "[--trust] [--ramdisk] [--seed HEX128] [--random] "
                    "[--soc pa1q|qemu] [--model NAME] [--product NAME] "
                    "[--panic-log ADDR [--panic-log-size SIZE]]\n");
}

int main(int argc, char **argv) {
    const char *output = NULL;
    const char *seed_text = NULL;
    const char *model = NULL;
    const char *product = NULL;
    int panic_log_given = 0;
    int panic_log_size_given = 0;
    uint8_t seed[PA1Q_SEED_BYTES];
    struct pa1q_adt_params params;
    uint8_t *buffer;
    uint64_t size = 0;
    FILE *file;

    memset(&params, 0, sizeof(params));
    params.memory_size = 0x10000000;

    for (int index = 1; index < argc; index++) {
        if (strcmp(argv[index], "--output") == 0 && index + 1 < argc) {
            output = argv[++index];
        } else if (strcmp(argv[index], "--memory") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &params.memory_size) != 0) {
                fprintf(stderr, "adtgen: bad --memory\n");
                return 2;
            }
        } else if (strcmp(argv[index], "--cpus") == 0 && index + 1 < argc) {
            uint64_t count;

            if (parse_size(argv[++index], &count) != 0 || count == 0 || count > 64) {
                fprintf(stderr, "adtgen: bad --cpus\n");
                return 2;
            }
            params.cpu_count = (uint32_t)count;
        } else if (strcmp(argv[index], "--soc") == 0 && index + 1 < argc) {
            const char *name = argv[++index];

            if (strcmp(name, "qemu") == 0) {
                params.soc = pa1q_adt_qemu_soc();
            } else if (strcmp(name, "pa1q") == 0) {
                params.soc = 0;
            } else {
                fprintf(stderr, "adtgen: bad --soc\n");
                return 2;
            }
        } else if (strcmp(argv[index], "--seed") == 0 && index + 1 < argc) {
            seed_text = argv[++index];
        } else if (strcmp(argv[index], "--model") == 0 && index + 1 < argc) {
            model = argv[++index];
        } else if (strcmp(argv[index], "--product") == 0 && index + 1 < argc) {
            product = argv[++index];
        } else if (strcmp(argv[index], "--panic-log") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &params.panic_log) != 0) {
                fprintf(stderr, "adtgen: bad --panic-log\n");
                return 2;
            }
            panic_log_given = 1;
        } else if (strcmp(argv[index], "--panic-log-size") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &params.panic_log_size) != 0) {
                fprintf(stderr, "adtgen: bad --panic-log-size\n");
                return 2;
            }
            panic_log_size_given = 1;
        } else if (strcmp(argv[index], "--trust") == 0) {
            params.trust_cache = 1;
        } else if (strcmp(argv[index], "--ramdisk") == 0) {
            params.ramdisk = 1;
        } else if (strcmp(argv[index], "--random") == 0) {
            seed_text = NULL;
        } else {
            usage();
            return 2;
        }
    }
    if (output == NULL) { usage(); return 2; }
    // The builder refuses a size without an address (and vice versa), but
    // generically. A lone size names half a region, and an explicit zero is
    // not "unset": refuse both here, naming what is missing.
    if (panic_log_given && !params.panic_log) {
        fprintf(stderr, "adtgen: --panic-log 0 is not a panic region\n");
        return 2;
    }
    if (panic_log_size_given && !params.panic_log) {
        fprintf(stderr, "adtgen: --panic-log-size needs --panic-log\n");
        return 2;
    }
    if (params.panic_log && params.panic_log_size == 0) {
        if (panic_log_size_given) {
            fprintf(stderr, "adtgen: --panic-log-size 0 is not a panic region\n");
            return 2;
        }
        params.panic_log_size = 0x40000;
    }

    if (seed_text != NULL) {
        if (parse_seed(seed_text, seed) != 0) {
            fprintf(stderr, "adtgen: --seed needs 128 hex digits\n");
            return 2;
        }
    } else if (read_random(seed) != 0) {
        perror("adtgen: /dev/urandom");
        return 1;
    }
    params.random_seed = seed;
    params.model = model;
    params.product = product;

    buffer = malloc(65536);
    if (buffer == NULL) { perror("adtgen: malloc"); return 1; }
    if (pa1q_adt_build(buffer, 65536, &params, &size) != 0) {
        fprintf(stderr, "adtgen: the tree was rejected\n");
        free(buffer);
        return 1;
    }

    file = fopen(output, "wb");
    if (file == NULL) {
        perror(output);
        free(buffer);
        return 1;
    }
    // Always close, even after a short write: || would skip fclose and
    // perror would then report whatever errno the short write left.
    {
        int written = fwrite(buffer, 1, (size_t)size, file) == (size_t)size;
        int closed = fclose(file) == 0;

        if (!written || !closed) {
            fprintf(stderr, "adtgen: cannot write %s\n", output);
            free(buffer);
            return 1;
        }
    }

    {
        uint32_t count = params.cpu_count == 0 ? 1 : params.cpu_count;

        printf("adtgen: %llu bytes, %llu MiB window, %u cpu%s, seed %02x%02x%02x%02x..., "
               "%s, %s\n",
               (unsigned long long)size,
               (unsigned long long)(params.memory_size >> 20),
               count, count == 1 ? "" : "s",
               seed[0], seed[1],
               seed[2], seed[3], params.trust_cache ? "trust cache" : "no trust cache",
               params.ramdisk ? "ramdisk"
                              : "no ramdisk");
    }
    free(buffer);
    return 0;
}
