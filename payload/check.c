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
    if (fseek(file, 0, SEEK_END) != 0 || (size = ftell(file)) <= 0) {
        fclose(file);
        return -1;
    }
    rewind(file);
    *bytes = malloc((size_t)size);
    if (*bytes == NULL || fread(*bytes, 1, (size_t)size, file) != (size_t)size) {
        fclose(file);
        free(*bytes);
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
            return 1;                                                                 \
        }                                                                             \
    } while (0)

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
    uint64_t video[6] = {0};
    uint8_t *window;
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
    CHECK(kernel.end - kernel.base >= code_size, "the segment holds the payload");
    CHECK((kernel.segments[0].protection & 4) != 0, "the segment is executable");

    memset(&params, 0, sizeof(params));
    params.memory_size = PA1Q_DEFAULT_WINDOW;
    params.random_seed = seed;
    CHECK(pa1q_adt_build(adt, sizeof(adt), &params, &adt_size) == 0, "the ADT builds");

    window = malloc(PA1Q_DEFAULT_WINDOW);
    CHECK(window != NULL, "a window");
    status = pa1q_layout(image, image_size, adt, adt_size, NULL, 0, NULL, 0,
                         window_base, PA1Q_DEFAULT_WINDOW, video, "-v", window, &layout);
    CHECK(status == PA1Q_OK, "the payload lays out");
    CHECK(layout.entry == window_base, "the physical entry is the window base");
    CHECK(layout.args >= window_base + code_size, "the args follow the payload");
    CHECK(memcmp(window + (layout.entry - window_base), code, code_size) == 0,
          "the code is at the entry");

    printf("payload: pass (%zu bytes, args at +%llu)\n", code_size,
           (unsigned long long)(layout.args - window_base));
    free(window);
    free(code);
    free(image);
    return 0;
}
