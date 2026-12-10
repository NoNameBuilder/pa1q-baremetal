// Lay out a real kernel image and a real ADT with the same code the injector runs.
//
//   check-real KERNEL ADT [RAM_START RAM_END]
//
// KERNEL is the Mach-O the kernel build produced, ADT the tree adtgen emitted,
// RAM_START/RAM_END the physical DRAM the module sees at run time (defaults are
// the Sun map from the firmware: 0x80000000 to 14 GiB). The only thing simulated
// is the trust-cache payload (the ADT's TrustCache entry needs bytes, and the
// layout only cares about their size); the window is chosen exactly as the
// module chooses it, against the firmware's reserved regions.
//
// Prints the numbers the EL1 module will use and fails if the window cannot hold
// the image. Nothing here touches a phone.
#include "pa1q_window.h"

#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The reserved-memory nodes of the Sun SoC tree (dtb_9 of the vendor_boot
// DTBs): gunyah, the modem, the DSP, ramdump, TZ, the trust-UI VM and the LLCC.
// The chosen window must miss all of them.
static const struct pa1q_exclude reserved[] = {
    {0x80000000ull, 0x81200000ull},                    // gunyah_hyp
    {0x8ba00000ull, 0x8ba00000ull + 0x0f600000ull},    // mpss
    {0x9ee00000ull, 0x9ee00000ull + 0x03a80000ull},    // adspslpi
    {0xb8000000ull, 0xb8000000ull + 0x001c0000ull},    // xbl_ramdump
    {0xd8000000ull, 0xd8000000ull + 0x00600000ull},    // tz_merged
    {0xf3800000ull, 0xf3800000ull + 0x04400000ull},    // trust_ui_vm
    {0xff800000ull, 0xff800000ull + 0x00800000ull},    // llcc_lpi
};

static uint8_t *slurp(const char *path, uint64_t *size) {
    FILE *file = fopen(path, "rb");
    uint8_t *bytes;
    long length;

    if (file == 0) { return 0; }
    if (fseek(file, 0, SEEK_END) != 0 || (length = ftell(file)) <= 0 ||
        fseek(file, 0, SEEK_SET) != 0) {
        fclose(file);
        return 0;
    }
    bytes = malloc((size_t)length);
    if (bytes == 0 || fread(bytes, 1, (size_t)length, file) != (size_t)length) {
        free(bytes);
        fclose(file);
        return 0;
    }
    fclose(file);
    *size = (uint64_t)length;
    return bytes;
}

// RAM_START/RAM_END are operator hex: refuse the strtoull silent accepts
// (leading space, minus negation, trailing junk, overflow, and a leading
// zero that base 0 would read as octal) instead of laying the window out
// in a nonsense range and blaming the kernel. Same refusal as adtgen's
// parse_size twins; write the address with its 0x.
static uint64_t parse_ram(const char *text, const char *name) {
    char *end = 0;
    uint64_t value;

    errno = 0;
    value = strtoull(text, &end, 0);
    if (text[0] == '\0' || text[0] == '-' || isspace((unsigned char)text[0]) ||
        (text[0] == '0' && text[1] != '\0' && text[1] != 'x' && text[1] != 'X') ||
        end == text || *end != '\0' || errno != 0) {
        fprintf(stderr, "check-real: %s is not a number: %s\n", name, text);
        exit(2);
    }
    return value;
}

static uint32_t load32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// Feed the parser every header prefix of the real image, plus each segment's
// file-end boundary. The parser reads only the header and its load commands
// (pa1q_parse_kernel: rd32(image+20) bounds the walk before any command byte
// is touched), and the only other size-dependent outcomes are its per-segment
// file-range checks, which flip exactly at a segment's file end. So sweeping
// every length below the commands' end, and +/-1 around each segment end,
// covers every prefix whose result can differ; the tail samples below cover
// the rest. A prefix at or past a segment's command end must not parse, and
// the boundary-minus-one lengths assert that directly. ASan/UBSan catch
// reads past the allocation (the full image) here, not past the prefix
// length n: bytes in image[n..size) are inside the one allocation, so a
// parser that ignored its size bound yet stayed inside the file would pass
// the sweep -- the non-OK and boundary assertions are what catch it.
static int truncation_pass(const char *path) {
    uint8_t *image;
    uint64_t size = 0;
    uint64_t index;
    uint64_t length;
    struct pa1q_kernel kernel;
    int status;

    image = slurp(path, &size);
    if (image == 0) {
        fprintf(stderr, "cannot read %s\n", path);
        return 1;
    }
    {
        uint64_t commands_end = size >= 36 ? 32ull + load32(image + 20) : 32;
        uint64_t sweep = commands_end < size ? commands_end : size;

        // Capped at 1 MiB so a crafted sizeofcmds cannot make the sweep
        // quadratic; the target kernel's commands end at 5808 bytes, and
        // the per-segment boundary asserts below cover ends past any cap.
        if (sweep > 1048576) { sweep = 1048576; }
        for (uint64_t n = 0; n < sweep; n++) {
            status = pa1q_parse_kernel(image, n, &kernel);
            if (status == PA1Q_OK) {
                fprintf(stderr, "truncate: %llu bytes parsed as a Mach-O\n",
                        (unsigned long long)n);
                free(image);
                return 1;
            }
        }
        // The full image must parse: without this gate a garbage file (or
        // an always-error parser) passed the sweep and the tail below.
        status = pa1q_parse_kernel(image, size, &kernel);
        if (status != PA1Q_OK) {
            fprintf(stderr, "truncate: the full %llu-byte image does not parse (%d)\n",
                    (unsigned long long)size, status);
            free(image);
            return 1;
        }
        {
            uint64_t file_ends[PA1Q_MAX_SEGMENTS];
            uint64_t file_sizes[PA1Q_MAX_SEGMENTS];
            uint32_t segments = kernel.count;

            // Copy the ends out first: each boundary parse overwrites kernel.
            uint64_t max_end = 0;

            for (uint32_t segment = 0; segment < segments; segment++) {
                file_ends[segment] = kernel.segments[segment].file_offset +
                                     kernel.segments[segment].file_size;
                file_sizes[segment] = kernel.segments[segment].file_size;
                if (file_sizes[segment] > 0 && file_ends[segment] > max_end) {
                    max_end = file_ends[segment];
                }
            }
            for (uint32_t segment = 0; segment < segments; segment++) {
                uint64_t file_end = file_ends[segment];

                for (int step = -1; step <= 1; step++) {
                    uint64_t n;

                    if (step < 0 && file_end < (uint64_t)-step) { continue; }
                    n = step < 0 ? file_end - (uint64_t)-step
                                 : file_end + (uint64_t)step;
                    if (n > size) { continue; }
                    status = pa1q_parse_kernel(image, n, &kernel);
                    // One byte short of a non-empty segment's file end, the
                    // file-range check must refuse. Discarding this result
                    // (as before) let a parser that dropped the range check
                    // pass every boundary.
                    if (step < 0 && file_sizes[segment] > 0 &&
                        status == PA1Q_OK) {
                        fprintf(stderr,
                                "truncate: %llu bytes (segment %u file end - 1) parsed\n",
                                (unsigned long long)n, segment);
                        free(image);
                        return 1;
                    }
                }
            }
            // At the furthest segment end every file range fits exactly:
            // a parser with an off-by-one (>=) at the end must not pass.
            if (max_end > 0 && max_end <= size && max_end >= commands_end) {
                status = pa1q_parse_kernel(image, max_end, &kernel);
                if (status != PA1Q_OK) {
                    fprintf(stderr, "truncate: %llu bytes (furthest segment end) "
                                    "does not parse (%d)\n",
                            (unsigned long long)max_end, status);
                    free(image);
                    return 1;
                }
            }
        }
    }
    /* The tail: one byte short, half, and a page short. */
    length = size > 4096 ? size - 4096 : 0;
    for (index = 0; index < 3; index++) {
        uint64_t n = index == 0 ? size - 1 : index == 1 ? size / 2 : length;

        if (n == 0 || n >= size) { continue; }
        (void)pa1q_parse_kernel(image, n, &kernel);
    }
    printf("kernel: truncation pass clean (%llu bytes)\n",
           (unsigned long long)size);
    free(image);
    return 0;
}

int main(int argc, char **argv) {
    static uint64_t video[6];
    uint8_t *image;
    uint8_t *adt;
    uint8_t *trust;
    uint8_t *window;
    uint64_t image_size = 0;
    uint64_t adt_size = 0;
    uint64_t window_size;
    uint64_t ram_start = 0x80000000ull;
    uint64_t ram_end = 0x380000000ull; // 14 GiB, where the Sun map ends
    uint64_t window_base = 0;
    struct pa1q_adt declarations;
    struct pa1q_window layout;
    struct pa1q_kernel kernel;
    int status;

    if (argc >= 2 && strcmp(argv[1], "--truncate") == 0) {
        if (argc != 3) {
            fprintf(stderr, "usage: %s --truncate KERNEL\n", argv[0]);
            return 2;
        }
        return truncation_pass(argv[2]);
    }
    if (argc != 3 && argc != 5) {
        fprintf(stderr, "usage: %s KERNEL ADT [RAM_START RAM_END]\n", argv[0]);
        return 2;
    }
    if (argc == 5) {
        ram_start = parse_ram(argv[3], "RAM_START");
        ram_end = parse_ram(argv[4], "RAM_END");
    }
    image = slurp(argv[1], &image_size);
    adt = slurp(argv[2], &adt_size);
    if (image == 0 || adt == 0) {
        fprintf(stderr, "cannot read %s\n", image == 0 ? argv[1] : argv[2]);
        return 1;
    }
    status = pa1q_parse_kernel(image, image_size, &kernel);
    if (status != PA1Q_OK) {
        fprintf(stderr, "kernel: parse error %d\n", status);
        return 1;
    }
    if (pa1q_scan_adt(adt, adt_size, &declarations) != PA1Q_OK) {
        fprintf(stderr, "adt: scan error\n");
        return 1;
    }
    window_size = declarations.has_window_size ? declarations.window_size : PA1Q_DEFAULT_WINDOW;
    status = pa1q_choose_window(ram_start, ram_end, window_size, reserved,
                                sizeof(reserved) / sizeof(reserved[0]), &window_base);
    if (status != PA1Q_OK) {
        fprintf(stderr, "window: no clear %llu-byte window in [%llx, %llx)\n",
                (unsigned long long)window_size, (unsigned long long)ram_start,
                (unsigned long long)ram_end);
        return 1;
    }
    window = malloc((size_t)window_size);
    // The trust-cache payload only has to exist when the tree names it: the
    // layout refuses one without the other both ways. The staged tree has none
    // (there is no real cache for a native-only build), so the usual run passes
    // 0/0, exactly as pa1qgo does without --trust.
    trust = 0;
    if (declarations.has_trust) {
        trust = malloc(4096);
        if (trust == 0) {
            fprintf(stderr, "no memory for the trust cache\n");
            return 1;
        }
        memset(trust, 0x5a, 4096);
    }
    if (window == 0) {
        fprintf(stderr, "no memory for the window\n");
        return 1;
    }
    status = pa1q_layout(image, image_size, adt, adt_size, 0, 0,
                         trust, trust ? 4096 : 0, window_base, window_size, video,
                         "-v", window, &layout);
    if (status != PA1Q_OK) {
        fprintf(stderr, "window: layout error %d (image %llu bytes, window %llu)\n",
                status, (unsigned long long)image_size, (unsigned long long)window_size);
        return 1;
    }
    if (window_size < PA1Q_BLOCK || layout.used > window_size - PA1Q_BLOCK) {
        fprintf(stderr, "window: used %llu does not leave 2 MiB\n",
                (unsigned long long)layout.used);
        return 1;
    }
    if (layout.entry != layout.phys_base + (kernel.entry - kernel.base)) {
        fprintf(stderr, "window: entry %llx, want phys %llx + entry-base %llx\n",
                (unsigned long long)layout.entry,
                (unsigned long long)layout.phys_base,
                (unsigned long long)(kernel.entry - kernel.base));
        return 1;
    }
    printf("kernel: %llu bytes, %u segments, base %llx, entry vmaddr %llx\n",
           (unsigned long long)image_size, kernel.count,
           (unsigned long long)kernel.base, (unsigned long long)kernel.entry);
    printf("window: base %llx phys %llx size %llu used %llu, args %llx, tree %llx (%llu bytes)\n",
           (unsigned long long)layout.physical_base, (unsigned long long)layout.phys_base,
           (unsigned long long)layout.window_size, (unsigned long long)layout.used,
           (unsigned long long)layout.args, (unsigned long long)layout.tree,
           (unsigned long long)layout.tree_size);
    printf("handoff: entry %llx, device tree %llx, trust %llx+%llu\n",
           (unsigned long long)layout.entry, (unsigned long long)layout.device_tree,
           (unsigned long long)layout.trust, (unsigned long long)layout.trust_size);
    if (!declarations.has_trust) {
        printf("trust: the tree names none; pass no --trust (the injector has no cache yet)\n");
    }
    free(window);
    free(trust);
    free(image);
    free(adt);
    return 0;
}
