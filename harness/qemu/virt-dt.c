// Host tool: write the Apple-format device tree that QEMU virt needs.
//
// This is a compatibility wrapper over adt/pa1q_adt.c. The node shape lives
// there; the QEMU numbers are pa1q_adt_qemu_soc(). Everything else below is the
// CLI the harness call sites already use, unchanged:
//
//   RAM        0x40000000
//   GICv3 dist 0x08000000 + 0x10000
//   GICv3 rdp  0x080a0000 + 0xf60000
//   PL011      0x09000000
//   timebase   62.5 MHz
//
//   virt-dt --output virt.adt [--memory 0x10000000] [--dram-size 0x20000000]
//           [--cpus 1] [--seed HEX128] [--panic-log ADDR]
//           [--panic-log-size SIZE] [--nvram-size SIZE]
//
// The seed defaults to 00..3f so a failing run is reproducible. Without
// --panic-log the panic region defaults to the last 1 MiB of DRAM (or the
// --panic-log-size given); a lone --panic-log-size 0 is refused.
#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#include "pa1q_adt.h"

// harness/linux/run.sh still builds this tool from virt-dt.c and adt/adt.c only,
// so the shared builder is included rather than linked a second time.
#include "pa1q_adt.c"

#define QEMU_DRAM_BASE 0x40000000ull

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
    // '+' is refused too: strtoull skips it, so "+010" would slip past the
    // octal guard below and parse as 8.
    if (isspace((unsigned char)text[0]) || text[0] == '-' || text[0] == '+') {
        return -1;
    }
    // Base 0 reads a leading zero as octal: "010" would be 8, not ten.
    // Every caller passes decimal or 0x-hex, so refuse the trap form.
    if (text[0] == '0' && text[1] != '\0' && text[1] != 'x' && text[1] != 'X') {
        return -1;
    }
    errno = 0;
    *value = strtoull(text, &end, 0);
    return errno == 0 && end != text && *end == 0 ? 0 : -1;
}

static void usage(void) {
    fprintf(stderr, "usage: virt-dt --output FILE [--memory SIZE] "
                    "[--dram-size SIZE] [--cpus COUNT] [--seed HEX128] "
                    "[--panic-log ADDR] [--panic-log-size SIZE] "
                    "[--nvram-size SIZE]\n");
}

int main(int argc, char **argv) {
    const char *output = NULL;
    const char *seed_text = NULL;
    uint64_t memory_size = 0x10000000ull;
    uint64_t dram_size = 0x20000000ull;
    uint64_t panic_log = 0;
    uint64_t panic_log_size = 0;
    int panic_log_size_given = 0;
    int panic_log_given = 0;
    uint32_t cpu_count = 1;
    // Deliberate fault: a zero bank size makes IODTNVRAM::initImageFormat panic
    // after boot_progress_start. With a framebuffer the panic screen is painted
    // and boot_progress_panic halts; VIDEO_PA=0 leaves the embedded log as the
    // only channel. See the NVRAM_SIZE note in boot.sh.
    uint32_t nvram_size = PA1Q_NVRAM_BYTES;
    uint8_t seed[PA1Q_SEED_BYTES];
    struct pa1q_adt_params params;
    uint8_t *buffer;
    uint64_t size = 0;
    FILE *file;

    for (int index = 1; index < argc; index++) {
        if (strcmp(argv[index], "--output") == 0 && index + 1 < argc) {
            output = argv[++index];
            // A flag-like next token is a missing value, not a filename:
            // "--output --memory" wrote a tree to a file named --memory
            // and silently dropped the flag the caller meant to pass.
            if (strncmp(output, "--", 2) == 0) { usage(); return 2; }
        } else if (strcmp(argv[index], "--memory") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &memory_size) != 0) {
                fprintf(stderr, "virt-dt: bad --memory\n");
                return 2;
            }
        } else if (strcmp(argv[index], "--dram-size") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &dram_size) != 0) {
                fprintf(stderr, "virt-dt: bad --dram-size\n");
                return 2;
            }
        } else if (strcmp(argv[index], "--cpus") == 0 && index + 1 < argc) {
            uint64_t value;

            if (parse_size(argv[++index], &value) != 0 || value == 0 || value > 32) {
                fprintf(stderr, "virt-dt: bad --cpus\n");
                return 2;
            }
            cpu_count = (uint32_t)value;
        } else if (strcmp(argv[index], "--nvram-size") == 0 && index + 1 < argc) {
            uint64_t value;

            // Unparsed, "abc" became 0 here and 0 is the deliberate-panic
            // empty bank: a typo must not arm the fault the harness reserves
            // for NVRAM_SIZE=0.
            if (parse_size(argv[++index], &value) != 0 || value > 0xffffffffULL) {
                fprintf(stderr, "virt-dt: bad --nvram-size\n");
                return 2;
            }
            nvram_size = (uint32_t)value;
        } else if (strcmp(argv[index], "--seed") == 0 && index + 1 < argc) {
            seed_text = argv[++index];
        } else if (strcmp(argv[index], "--panic-log") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &panic_log) != 0) {
                fprintf(stderr, "virt-dt: bad --panic-log\n");
                return 2;
            }
            panic_log_given = 1;
        } else if (strcmp(argv[index], "--panic-log-size") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &panic_log_size) != 0) {
                fprintf(stderr, "virt-dt: bad --panic-log-size\n");
                return 2;
            }
            panic_log_size_given = 1;
        } else {
            usage();
            return 2;
        }
    }
    if (output == NULL) { usage(); return 2; }
    // Bounded first: the panic-region arithmetic below adds dram_size to the
    // DRAM base, which must not wrap before it is checked.
    if (dram_size == 0 || dram_size > 0x200000000ull) {
        fprintf(stderr, "virt-dt: --dram-size must be in 1..8 GiB\n");
        return 2;
    }
    // The Linux-side harness does not pass --panic-log, but the handoff refuses
    // a tree whose pram.reg XNU could not panic into. QEMU's DRAM top is free;
    // keep the last MiB for it.
    if (panic_log == 0) {
        // An explicit 0 named no region; relocating it would put pram at
        // the DRAM top while a caller reading address 0 (boot.sh with
        // PANIC_PA=0) checks the wrong bytes. Refuse it like adtgen.
        if (panic_log_given) {
            fprintf(stderr, "virt-dt: --panic-log 0 is not a panic region\n");
            return 2;
        }
        // Default the size only when the caller gave none: a lone
        // --panic-log-size used to be overwritten with 1 MiB, silently
        // placing the region somewhere the caller did not ask for. An
        // explicit zero is not "unset" either (adtgen refuses it the same
        // way): it named half a region and got the default in place of it.
        if (panic_log_size_given && panic_log_size == 0) {
            fprintf(stderr, "virt-dt: --panic-log-size 0 is not a panic region\n");
            return 2;
        }
        if (panic_log_size == 0) {
            panic_log_size = 0x100000;
        }
        if (dram_size < panic_log_size) {
            fprintf(stderr, "virt-dt: --dram-size is too small for the default panic region\n");
            return 2;
        }
        panic_log = QEMU_DRAM_BASE + dram_size - panic_log_size;
    }
    // The region's end is compared against the DRAM top, never subtracted
    // from it: with panic_log past the top, top - panic_log wraps to a huge
    // value and any size passes. dram_size is bounded above, so the top
    // itself cannot wrap. panic_log is never 0 here: an explicit 0 was
    // refused above and the unset case was just derived inside DRAM.
    if ((panic_log & 0xfffULL) || panic_log_size < 0x10000ULL ||
        (panic_log_size & 0xfffULL) ||
        panic_log < QEMU_DRAM_BASE ||
        panic_log > QEMU_DRAM_BASE + dram_size ||
        panic_log_size > QEMU_DRAM_BASE + dram_size - panic_log) {
        fprintf(stderr, "virt-dt: --panic-log needs a page-aligned region of at "
                        "least 64 KiB inside DRAM\n");
        return 2;
    }
    if (memory_size < 0x10000000ull || memory_size > 0x200000000ull ||
        (memory_size & 0x1fffffull) != 0) {
        fprintf(stderr, "virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps\n");
        return 2;
    }
    if (seed_text != NULL) {
        if (parse_seed(seed_text, seed) != 0) {
            fprintf(stderr, "virt-dt: --seed needs 128 hex digits\n");
            return 2;
        }
    } else {
        for (uint32_t index = 0; index < PA1Q_SEED_BYTES; index++) {
            seed[index] = (uint8_t)index;
        }
    }

    memset(&params, 0, sizeof(params));
    params.memory_size = memory_size;
    params.random_seed = seed;
    params.cpu_count = cpu_count;
    params.model = "qemu-entry-fixture";
    params.compatible = "linux,dummy-virt";
    params.product = "QEMU virt";
    params.product_model = "linux,dummy-virt";
    params.dram_base = QEMU_DRAM_BASE;
    params.dram_size = dram_size;
    // --nvram-size 0 is the harness's deliberate IONVRAM panic, not "use the
    // default"; the empty bank has to reach the tree as a zero size.
    params.nvram_empty = nvram_size == 0;
    params.nvram_size = nvram_size;
    params.vmm_present = 1;
    params.panic_log = panic_log;
    params.panic_log_size = panic_log_size;
    params.soc = pa1q_adt_qemu_soc();

    buffer = malloc(65536);
    if (buffer == NULL) { perror("virt-dt: malloc"); return 1; }
    if (pa1q_adt_build(buffer, 65536, &params, &size) != 0) {
        fprintf(stderr, "virt-dt: the tree was rejected\n");
        free(buffer);
        return 1;
    }

    // Publish via temp+rename: fopen(output, "wb") truncates first, so a
    // short write left a partial tree (and destroyed a prior good one).
    // The temp path is allocated from the output length, never truncated.
    {
        size_t output_len = strlen(output);
        char *tmp_path = malloc(output_len + 5);

        if (tmp_path == NULL) { perror("virt-dt: malloc"); free(buffer); return 1; }
        memcpy(tmp_path, output, output_len);
        memcpy(tmp_path + output_len, ".tmp", 5);
        file = fopen(tmp_path, "wb");
        if (file == NULL) {
            perror(output);
            free(tmp_path);
            free(buffer);
            return 1;
        }
        // Always close, even after a short write: || would skip fclose and
        // perror would then report whatever errno the short write left.
        {
            int written = fwrite(buffer, 1, (size_t)size, file) == (size_t)size;
            int closed = fclose(file) == 0;

            if (!written || !closed) {
                fprintf(stderr, "virt-dt: cannot write %s\n", output);
                remove(tmp_path);
                free(tmp_path);
                free(buffer);
                return 1;
            }
        }
        if (rename(tmp_path, output) != 0) {
            fprintf(stderr, "virt-dt: cannot rename %s to %s\n", tmp_path, output);
            remove(tmp_path);
            free(tmp_path);
            free(buffer);
            return 1;
        }
        free(tmp_path);
    }
    printf("virt-dt: %llu bytes, %llu MiB ceiling, %u cpu%s, GIC %llx, timebase %u\n",
           (unsigned long long)size, (unsigned long long)(memory_size >> 20),
           cpu_count, cpu_count == 1 ? "" : "s",
           (unsigned long long)params.soc->gic_base, params.soc->timebase);
    free(buffer);
    return 0;
}
