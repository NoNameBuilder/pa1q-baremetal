// SPDX-License-Identifier: BSD-2-Clause-Patent
//
// Host check for the first-jump payload: the Mach-O the layout reads, the
// window it would produce, and the code at the entry.
//
//   check MACHO PAYLOAD.BIN
//
// Uses the same pa1q_layout() the injector calls, with the ADT the injector
// stages (built here, so the check does not depend on adt/out).

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../adt/pa1q_adt.h"
#include "../window/pa1q_window.h"

static int read_all(const char *path, uint8_t **bytes, size_t *length)
{
    FILE *file = fopen(path, "rb");
    long size;

    if (file == NULL) {
        return -1;
    }
    if (fseek(file, 0, SEEK_END) != 0 || (size = ftell(file)) <= 0 ||
        (unsigned long)size > PA1Q_MAX_WINDOW) {
        fclose(file);
        return -1;
    }
    rewind(file);
    *bytes = malloc((size_t)size);
    if (*bytes == NULL || fread(*bytes, 1, (size_t)size, file) != (size_t)size) {
        fclose(file);
        free(*bytes);
        *bytes = NULL;
        return -1;
    }
    fclose(file);
    *length = (size_t)size;
    return 0;
}

#define CHECK(condition, what)                                                        \
    do {                                                                              \
        if (!(condition)) {                                                           \
            printf("FAIL: %s\n", what);                                               \
            goto fail;                                                                \
        }                                                                             \
    } while (0)

static uint64_t align_up64(uint64_t value, uint64_t alignment)
{
    return (value + alignment - 1) & ~(alignment - 1);
}

static void put32(uint8_t *at, uint32_t value)
{
    at[0] = (uint8_t)value;
    at[1] = (uint8_t)(value >> 8);
    at[2] = (uint8_t)(value >> 16);
    at[3] = (uint8_t)(value >> 24);
}

static void put64(uint8_t *at, uint64_t value)
{
    put32(at, (uint32_t)value);
    put32(at + 4, (uint32_t)(value >> 32));
}

static uint16_t rd16(const uint8_t *at)
{
    return (uint16_t)(at[0] | ((uint16_t)at[1] << 8));
}

static uint32_t rd32(const uint8_t *at)
{
    return (uint32_t)at[0] | ((uint32_t)at[1] << 8) |
           ((uint32_t)at[2] << 16) | ((uint32_t)at[3] << 24);
}

static uint64_t rd64(const uint8_t *at)
{
    return rd32(at) | ((uint64_t)rd32(at + 4) << 32);
}

int main(int argc, char **argv)
{
    static const uint8_t seed[64] = {0};
    static const uint64_t window_base = 0x40000000ull;
    struct pa1q_adt_params params;
    uint8_t adt[16384];
    uint64_t adt_size = 0;
    uint8_t *image = NULL;
    uint8_t *code = NULL;
    size_t image_size = 0;
    size_t code_size = 0;
    struct pa1q_kernel kernel;
    struct pa1q_window layout;
    /* Distinct nonzero words in pa1q_video_boot_args order (base, display,
     * row bytes, width, height, depth; display 0 = text mode) plus the
     * offset checks below: an all-zero array matched a deleted copy loop
     * in pa1q_layout, which zeroes boot_args before copying. */
    uint64_t video[6] = {0x50000000ull, 0, 4320, 1080, 2400, 32};
    uint8_t *window = NULL;
    uint8_t *copy = NULL;
    int status;

    if (argc != 3) {
        fprintf(stderr, "usage: %s MACHO PAYLOAD.BIN\n", argv[0]);
        return 2;
    }
    CHECK(read_all(argv[1], &image, &image_size) == 0, "the Mach-O reads");
    CHECK(read_all(argv[2], &code, &code_size) == 0, "the payload reads");

    status = pa1q_parse_kernel(image, image_size, &kernel);
    CHECK(status == PA1Q_OK, "the Mach-O parses");
    CHECK(kernel.count == 1, "one segment");
    CHECK(kernel.base == 0x100000000ull, "the segment is linked at 0x100000000");
    CHECK(kernel.entry == kernel.base, "the entry is the segment's first byte");
    /* Exact, not at-least: mkpayload rounds vmsize up to the page, and a
     * parser that dropped the rounding would shift every later placement. */
    CHECK(kernel.end - kernel.base == align_up64(code_size, PA1Q_PAGE),
          "the segment span is exactly the page-rounded payload");
    CHECK(kernel.segments[0].address == 0x100000000ull &&
          kernel.segments[0].file_offset == 0x4000 &&
          kernel.segments[0].file_size == code_size &&
          kernel.segments[0].size == align_up64(code_size, PA1Q_PAGE),
          "the segment fields are read from the right offsets");
    /* Exactly read+execute (5): initprot is the field the parser reads, and
     * an executable-only or read/write-execute segment must not pass. */
    CHECK(kernel.segments[0].protection == 5, "the segment is read+execute exactly");
    /* The Mach-O words the layout parser ignores are mkpayload's contract
     * with every other reader: header flags, segment name (zero padded),
     * maxprot mirroring initprot, segment flags, and zero padding from the
     * end of the load commands to the file offset. */
    CHECK(rd32(image + 0x18) == 0, "the header flags word is zero");
    CHECK(rd32(image + 0x1c) == 0, "the header reserved word is zero");
    /* The LC_UNIXTHREAD register block is zero except pc: x0..x28 and
     * fp/lr sit at file offsets 120..375, pc at 376..383 (checked above
     * against the elf entry), CPSR at 384..391. Only the memset writes
     * those bytes, so a stray store there passes every parser. */
    {
        size_t i;
        int regs_zero = 1;

        for (i = 120; i < 376 && i < image_size; i++) {
            if (image[i] != 0) { regs_zero = 0; break; }
        }
        for (i = 384; i < 392 && i < image_size; i++) {
            if (image[i] != 0) { regs_zero = 0; break; }
        }
        CHECK(regs_zero, "the thread registers and CPSR are zero except pc");
    }
    CHECK(memcmp(image + 32 + 8, "__TEXT\0\0\0\0\0\0\0\0\0\0", 16) == 0,
          "the segment name is __TEXT zero padded");
    CHECK(rd32(image + 32 + 56) == 5, "the segment maxprot is read+execute");
    CHECK(rd32(image + 32 + 68) == 0, "the segment flags word is zero");
    {
        size_t i;
        int padding_zero = 1;

        for (i = 392; i < 0x4000 && i < image_size; i++) {
            if (image[i] != 0) { padding_zero = 0; break; }
        }
        CHECK(padding_zero, "the header padding to the file offset is zero");
    }

    memset(&params, 0, sizeof(params));
    params.memory_size = PA1Q_DEFAULT_WINDOW;
    params.random_seed = seed;
    CHECK(pa1q_adt_build(adt, sizeof(adt), &params, &adt_size) == 0, "the ADT builds");

    window = malloc(PA1Q_DEFAULT_WINDOW);
    CHECK(window != NULL, "a window");
    status = pa1q_layout(image, image_size, adt, adt_size, NULL, 0, NULL, 0,
                         window_base, PA1Q_DEFAULT_WINDOW, video, "-v", window, &layout);
    CHECK(status == PA1Q_OK, "the payload lays out");
    /* physBase carries kernel.base's low 21 bits into the window; this
     * fixture's base has none, so physBase is the window base itself. */
    CHECK(layout.phys_base == window_base, "the physical base is the window base");
    CHECK(layout.entry == layout.phys_base, "the physical entry follows physBase");
    CHECK(layout.args == align_up64(layout.phys_base + (kernel.end - kernel.base), 16384),
          "the args sit exactly 16 KiB-aligned after the segment");
    CHECK(layout.tree == layout.args + PA1Q_PAGE && layout.tree_size == adt_size,
          "the tree sits one page after the args with the ADT length");
    CHECK(memcmp(window + (layout.entry - window_base), code, code_size) == 0,
          "the code is at the entry");

    /* The boot_args bytes themselves: phone.S reads Video at fixed offsets
     * and halts on any nonzero word or a depth other than 32, so the words
     * the layout writes are checked here, not only where they sit. */
    {
        const uint8_t *args = window + (layout.args - window_base);
        uint32_t video_index;

        CHECK(rd16(args + 0x00) == 2 && rd16(args + 0x02) == 2,
              "boot_args revision/version are 2");
        CHECK(rd64(args + 0x08) == kernel.base, "boot_args virtBase is the link base");
        CHECK(rd64(args + 0x10) == layout.phys_base, "boot_args physBase is phys_base");
        CHECK(rd64(args + 0x18) ==
              PA1Q_DEFAULT_WINDOW - (layout.phys_base - window_base),
              "boot_args MemorySize is the window minus the base offset");
        for (video_index = 0; video_index < 6; video_index++) {
            CHECK(rd64(args + 0x28 + video_index * 8) == video[video_index],
                  "boot_args Video words match the caller's six words");
        }
        CHECK(rd64(args + 0x60) == kernel.base + (layout.tree - layout.phys_base),
              "boot_args DeviceTree is the tree rebased to the link base");
        CHECK(rd32(args + 0x68) == adt_size, "boot_args DeviceTreeLength is the ADT length");
        CHECK(memcmp(args + 0x6c, "-v", 3) == 0, "boot_args commandLine is \"-v\"");
        CHECK(rd64(args + 0x470) == 0, "boot_args flags are zero");
        CHECK(rd64(args + 0x478) == PA1Q_DEFAULT_WINDOW,
              "boot_args MemorySizeActual is the window size");
    }

    /* Mutated copies pin the refusals the happy fixture cannot reach: each
     * edit below is one deleted check in pa1q_parse_kernel/layout. Offsets
     * are mkpayload's: header counts at 16/20, LC_SEGMENT_64 at 32 (cmdlen
     * +4, vmaddr +24, vmsize +32, initprot +60, nsects +64), LC_UNIXTHREAD
     * at 104 (pc at +272). */
    {
        struct pa1q_kernel mutated;
        struct pa1q_window mutated_layout;
        /* Slack past the image: the sizeofcmds-past-file case below puts a
         * third command in it, so deleting that one bound still parses
         * cleanly instead of tripping a later clause with the same code. */
        copy = malloc(image_size + 4096);

        CHECK(copy != NULL, "a mutation copy");
        memset(copy + image_size, 0, 4096);

        /* Truncated below the 32-byte Mach-O header. */
        CHECK(pa1q_parse_kernel(image, 20, &mutated) == PA1Q_ERR_TRUNCATED,
              "a truncated header is refused");

        /* sizeofcmds running past the file. The span ends in a third,
         * well-formed unknown command inside the slack above, so with
         * the past-file bound deleted this parses instead of refusing. */
        memcpy(copy, image, image_size);
        {
            uint32_t past = (uint32_t)(image_size - 32) + 512;

            past += (8 - (past & 7)) & 7;
            put32(copy + 16, 3);
            put32(copy + 20, past);
            memset(copy + 392, 0, 72);
            put32(copy + 392 + 0, 0x99);
            put32(copy + 392 + 4, 32 + past - 392);
        }
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_COMMANDS,
              "commands past the file are refused");

        /* A third command starting in a 4-byte fragment past sizeofcmds:
         * the bounds guard refuses it before the length is even read. */
        memcpy(copy, image, image_size);
        put32(copy + 16, 3);
        put32(copy + 20, 72 + 288 + 4);
        memset(copy + 392, 0, 72);
        put32(copy + 392 + 0, 0x99);
        put32(copy + 392 + 4, 8);
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_COMMANDS,
              "a trailing command past sizeofcmds is refused");

        /* A misaligned length on the last command: deleting the alignment
         * clause would land exactly on the span end and parse. */
        memcpy(copy, image, image_size);
        put32(copy + 16, 3);
        put32(copy + 20, 72 + 288 + 73);
        memset(copy + 392, 0, 72);
        put32(copy + 392 + 0, 0x99);
        put32(copy + 392 + 4, 73);
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_COMMANDS,
              "a misaligned command length is refused");

        /* nsects lying past the command it sits in. */
        memcpy(copy, image, image_size);
        put32(copy + 32 + 64, 1);
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_SEGMENT,
              "sections past the segment command are refused");

        /* Entry two bytes in: unaligned. */
        memcpy(copy, image, image_size);
        put64(copy + 104 + 272, kernel.base + 2);
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_ENTRY,
              "an unaligned entry is refused");

        /* Entry at the first byte past the file-backed code: BSS, not code. */
        memcpy(copy, image, image_size);
        put64(copy + 104 + 272, kernel.base + code_size);
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_ENTRY,
              "an entry past the file-backed bytes is refused");

        /* Entry in a read-only segment: present, but not executable. */
        memcpy(copy, image, image_size);
        put32(copy + 32 + 60, 1);
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_ENTRY,
              "an entry in a non-executable segment is refused");

        /* A second segment over the first: the overlap must refuse. */
        memcpy(copy, image, image_size);
        put32(copy + 16, 3);
        put32(copy + 20, 72 + 288 + 72);
        memset(copy + 392, 0, 72);
        put32(copy + 392 + 0, 0x19);
        put32(copy + 392 + 4, 72);
        put64(copy + 392 + 24, 0x100000000ull);
        put64(copy + 392 + 32, 0x1000);
        put64(copy + 392 + 40, 0x4000);
        put32(copy + 392 + 56, 5);
        put32(copy + 392 + 60, 5);
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_ERR_OVERLAP,
              "overlapping segments are refused");

        /* Entry offset inside the segment propagates to the physical entry:
         * the rebasing is physBase + (entry - base), not physBase alone.
         * Skipped for code_size <= 8: an entry at base+8 is then outside
         * the segment file bytes and the parser rightly refuses it. */
        if (code_size > 8) {
        memcpy(copy, image, image_size);
        put64(copy + 104 + 272, kernel.base + 8);
        CHECK(pa1q_parse_kernel(copy, image_size, &mutated) == PA1Q_OK,
              "an entry eight bytes in parses");
        CHECK(mutated.entry == kernel.base + 8, "the entry offset is preserved");
        status = pa1q_layout(copy, image_size, adt, adt_size, NULL, 0, NULL, 0,
                             window_base, PA1Q_DEFAULT_WINDOW, video, "-v",
                             window, &mutated_layout);
        CHECK(status == PA1Q_OK, "the offset-entry payload lays out");
        CHECK(mutated_layout.entry == mutated_layout.phys_base + 8,
              "the physical entry carries the entry offset");
        CHECK(memcmp(window + (mutated_layout.entry - window_base),
                     code + 8, code_size - 8) == 0,
              "the code follows the offset entry");
        }

        free(copy);
        copy = NULL;
    }

    printf("payload: pass (%zu bytes, args at +%llu)\n", code_size,
           (unsigned long long)(layout.args - window_base));
    free(window);
    free(code);
    free(image);
    return 0;

fail:
    free(copy);
    free(window);
    free(code);
    free(image);
    return 1;
}
