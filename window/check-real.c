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

static uint64_t load64(const uint8_t *p) {
    return (uint64_t)load32(p) | ((uint64_t)load32(p + 4) << 32);
}

// The outcome a prefix of length n must produce, derived from the full
// parse: below the header TRUNCATED, below the commands' end the
// sizeofcmds bound, otherwise the first segment whose file range runs
// past n refuses SEGMENT, and a prefix fitting every range parses. The
// sweep asserts these exact codes: asserting only non-OK let deleting
// the size<32 or sizeofcmds clauses pass, because the next clause in
// line refuses the same prefixes with a different code.
static int expected_prefix(uint64_t n, uint64_t commands_end,
                           const struct pa1q_kernel *kernel) {
    if (n < 32) { return PA1Q_ERR_TRUNCATED; }
    if (n < commands_end) { return PA1Q_ERR_COMMANDS; }
    for (uint32_t segment = 0; segment < kernel->count; segment++) {
        const struct pa1q_segment *seg = &kernel->segments[segment];

        if (seg->file_offset > n || seg->file_size > n - seg->file_offset) {
            return PA1Q_ERR_SEGMENT;
        }
    }
    return PA1Q_OK;
}

// Parse one exact-size copy of the first n bytes: ASan then catches reads
// past n itself, not only past the whole allocation.
static int parse_prefix(const uint8_t *image, uint64_t n,
                        struct pa1q_kernel *kernel) {
    uint8_t *copy = malloc(n != 0 ? (size_t)n : 1);
    int status;

    if (copy == 0) { return -1; }
    memcpy(copy, image, (size_t)n);
    status = pa1q_parse_kernel(copy, n, kernel);
    free(copy);
    return status;
}

// Feed the parser every header prefix of the real image, plus each
// segment's file-end boundary. The parser reads only the header and its
// load commands (pa1q_parse_kernel: rd32(image+20) bounds the walk before
// any command byte is touched), and the only other size-dependent
// outcomes are its per-segment file-range checks, which flip exactly at
// a segment's file end. So sweeping every length below the commands'
// end, and +/-1 around each segment end, covers every prefix whose
// result can differ; the tail samples below cover the rest. Every
// length asserts its exact expected code (expected_prefix), so each
// clause is pinned by the fixture that reaches it and no other.
static int truncation_pass(const char *path) {
    uint8_t *image;
    uint64_t size = 0;
    struct pa1q_kernel kernel;
    struct pa1q_kernel full;
    int status;

    image = slurp(path, &size);
    if (image == 0) {
        fprintf(stderr, "cannot read %s\n", path);
        return 1;
    }
    {
        uint64_t commands_end = size >= 36 ? 32ull + load32(image + 20) : 32;
        uint64_t sweep = commands_end < size ? commands_end : size;

        // Precondition, asserted instead of silently capping: the sweep
        // is linear in the commands' end, so a crafted multi-gigabyte
        // sizeofcmds would make it quadratic in wall time. The target
        // kernel's commands end at 5808 bytes; a bigger claim is a
        // different image than this pass is written for -- fail by name.
        if (commands_end > 1048576) {
            fprintf(stderr, "truncate: commands end at %llu bytes, past the "
                            "1 MiB sweep precondition\n",
                    (unsigned long long)commands_end);
            free(image);
            return 1;
        }
        for (uint64_t n = 0; n < sweep; n++) {
            int want;
            status = parse_prefix(image, n, &kernel);
            // The expectation for n < commands_end needs no segments:
            // TRUNCATED below 32, COMMANDS up to the commands' end.
            want = n < 32 ? PA1Q_ERR_TRUNCATED : PA1Q_ERR_COMMANDS;
            if (status != want) {
                fprintf(stderr, "truncate: %llu bytes gave %d, want %d\n",
                        (unsigned long long)n, status, want);
                free(image);
                return 1;
            }
        }
        // The full image must parse: without this gate a garbage file (or
        // an always-error parser) passed the sweep and the tail below.
        status = pa1q_parse_kernel(image, size, &full);
        if (status != PA1Q_OK) {
            fprintf(stderr, "truncate: the full %llu-byte image does not parse (%d)\n",
                    (unsigned long long)size, status);
            free(image);
            return 1;
        }
        {
            uint64_t file_ends[PA1Q_MAX_SEGMENTS];
            uint64_t max_end = 0;

            for (uint32_t segment = 0; segment < full.count; segment++) {
                file_ends[segment] = full.segments[segment].file_offset +
                                     full.segments[segment].file_size;
                if (full.segments[segment].file_size > 0 &&
                    file_ends[segment] > max_end) {
                    max_end = file_ends[segment];
                }
            }
            // Precondition for the exact-fit assert below, failed loudly
            // instead of skipped: the furthest segment end must lie
            // inside the file and past the commands.
            if (!(max_end > 0 && max_end <= size && max_end >= commands_end)) {
                fprintf(stderr, "truncate: furthest segment end %llu breaks "
                                "the exact-fit precondition (size %llu)\n",
                        (unsigned long long)max_end,
                        (unsigned long long)size);
                free(image);
                return 1;
            }
            {
                // Executed-probe count, asserted below: inverting the
                // skip guards skipped every boundary probe and still
                // printed clean, so the count is the only witness.
                uint64_t seg_executed = 0;
                uint64_t seg_want = 0;

                for (uint32_t segment = 0; segment < full.count; segment++) {
                    uint64_t file_end = file_ends[segment];

                    for (int step = -1; step <= 1; step++) {
                        uint64_t n;
                        int want;

                        n = step < 0 ? file_end - (uint64_t)-step
                                     : file_end + (uint64_t)step;
                        if (!(step < 0 && file_end < (uint64_t)-step) &&
                            !(n > size)) {
                            seg_want++;
                        }
                        if (step < 0 && file_end < (uint64_t)-step) { continue; }
                        if (n > size) { continue; }
                        seg_executed++;
                    want = expected_prefix(n, commands_end, &full);
                    status = parse_prefix(image, n, &kernel);
                    if (status != want) {
                        fprintf(stderr,
                                "truncate: %llu bytes (segment %u file end %+d) "
                                "gave %d, want %d\n",
                                (unsigned long long)n, segment, step,
                                status, want);
                        free(image);
                        return 1;
                    }
                }
            }
                if (seg_executed != seg_want || seg_executed == 0) {
                    fprintf(stderr, "truncate: segment boundary probes "
                                    "executed %llu, want %llu\n",
                            (unsigned long long)seg_executed,
                            (unsigned long long)seg_want);
                    free(image);
                    return 1;
                }
            }
            // At the furthest segment end every file range fits exactly:
            // a parser with an off-by-one (>=) at the end must not pass.
            status = parse_prefix(image, max_end, &kernel);
            if (status != PA1Q_OK) {
                fprintf(stderr, "truncate: %llu bytes (furthest segment end) "
                                "does not parse (%d)\n",
                        (unsigned long long)max_end, status);
                free(image);
                return 1;
            }
        }
        /* The tail: one byte short, half, and a page short -- each with
         * its exact expected code instead of a discarded result. */
        {
            uint64_t tail[3];
            uint64_t count = 0;

            tail[count++] = size - 1;
            tail[count++] = size / 2;
            if (size > 4096) { tail[count++] = size - 4096; }
            {
                uint64_t tail_executed = 0;
                uint64_t tail_want = 0;

                for (uint64_t index = 0; index < count; index++) {
                    if (tail[index] != 0 && tail[index] < size) {
                        tail_want++;
                    }
                }
                for (uint64_t index = 0; index < count; index++) {
                    uint64_t n = tail[index];
                    int want;

                    if (n == 0 || n >= size) { continue; }
                    tail_executed++;
                want = expected_prefix(n, commands_end, &full);
                status = parse_prefix(image, n, &kernel);
                if (status != want) {
                    fprintf(stderr, "truncate: tail prefix %llu gave %d, want %d\n",
                            (unsigned long long)n, status, want);
                    free(image);
                    return 1;
                    }
                }
                if (tail_executed != tail_want || tail_executed == 0) {
                    fprintf(stderr, "truncate: tail probes executed %llu, "
                                    "want %llu\n",
                            (unsigned long long)tail_executed,
                            (unsigned long long)tail_want);
                    free(image);
                    return 1;
                }
            }
        }
    }
    printf("kernel: truncation pass clean (%llu bytes)\n",
           (unsigned long long)size);
    free(image);
    return 0;
}

int main(int argc, char **argv) {
    // Distinctive nonzero words in pa1q_video_boot_args order: an all-zero
    // array cannot tell a deleted Video copy loop from a correct one.
    static uint64_t video[6] = {0x7f800000ull, 0, 4320, 1080, 2400, 32};
    uint8_t *image;
    uint8_t *adt;
    uint8_t *trust;
    uint8_t *ramdisk;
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
            free(window);
            return 1;
        }
        memset(trust, 0x5a, 4096);
    }
    ramdisk = 0;
    if (declarations.has_ramdisk) {
        ramdisk = malloc(4096);
        if (ramdisk == 0) {
            fprintf(stderr, "no memory for the ramdisk\n");
            free(window);
            free(trust);
            return 1;
        }
        memset(ramdisk, 0xa5, 4096);
    }
    if (window == 0) {
        fprintf(stderr, "no memory for the window\n");
        return 1;
    }
    status = pa1q_layout(image, image_size, adt, adt_size,
                         ramdisk, ramdisk ? 4096 : 0,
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
    // phys_base is the window base plus the link base's low block bits, by
    // formula -- not merely self-consistent with the entry check above.
    if (layout.phys_base != window_base + (kernel.base & (PA1Q_BLOCK - 1))) {
        fprintf(stderr, "window: phys_base %llx, want base %llx + low bits %llx\n",
                (unsigned long long)layout.phys_base,
                (unsigned long long)window_base,
                (unsigned long long)(kernel.base & (PA1Q_BLOCK - 1)));
        return 1;
    }
    // The chosen window, exactly: top-down from RAM end, block-aligned. The
    // top candidate is clear of every reserved region on the default map,
    // so the choice must be it; a chooser that skipped the overlap loop,
    // the step or the alignment mask would still land somewhere clear.
    {
        uint64_t top = (ram_end - window_size) & ~(PA1Q_BLOCK - 1);
        int clear = 1;

        for (uint32_t index = 0;
             index < sizeof(reserved) / sizeof(reserved[0]); index++) {
            if (reserved[index].end > reserved[index].start &&
                top < reserved[index].end &&
                reserved[index].start < top + window_size) {
                clear = 0;
            }
        }
        if (clear && window_base != top) {
            fprintf(stderr, "window: chose %llx, want the clear top %llx\n",
                    (unsigned long long)window_base,
                    (unsigned long long)top);
            return 1;
        }
        if (top <= ram_start) {
            fprintf(stderr, "window: top candidate breaks the step-down precondition\n");
            return 1;
        }
        {
            struct pa1q_exclude stepped_exclude[1] = {
                {top + window_size - PA1Q_BLOCK, top + window_size}};
            uint64_t stepped = 0;
            uint64_t want_end = ram_end + 0x100000ull;
            uint64_t want_top = (want_end - window_size) & ~(PA1Q_BLOCK - 1);
            uint64_t masked = 0;

            status = pa1q_choose_window(ram_start, ram_end, window_size,
                                        stepped_exclude, 1, &stepped);
            if (status != PA1Q_OK || stepped != top - PA1Q_BLOCK) {
                fprintf(stderr, "window: step-down chose %llx (%d), want %llx\n",
                        (unsigned long long)stepped, status,
                        (unsigned long long)(top - PA1Q_BLOCK));
                return 1;
            }
            status = pa1q_choose_window(ram_start, want_end, window_size,
                                        0, 0, &masked);
            if (status != PA1Q_OK || masked != want_top) {
                fprintf(stderr, "window: unaligned end chose %llx (%d), want %llx\n",
                        (unsigned long long)masked, status,
                        (unsigned long long)want_top);
                return 1;
            }
        }
    }
    // Caller/tree agreement, both directions the staged tree allows: the
    // main layout above passes sizes derived from the same declarations it
    // rescans, so the agreement clauses can never fire there. Opposite
    // sizes through pa1q_layout_check must refuse.
    if (!declarations.has_window_size) {
        fprintf(stderr, "window: precondition: the ADT names no "
                        "darwinboot-memory-size to agree against\n");
        return 1;
    }
    {
        uint64_t used_check = 0;
        uint64_t phys_check = 0;
        uint64_t trust_right = declarations.has_trust ? 4096 : 0;
        uint64_t trust_wrong = declarations.has_trust ? 0 : 4096;
        uint64_t ramdisk_right = declarations.has_ramdisk ? 4096 : 0;
        uint64_t ramdisk_wrong = declarations.has_ramdisk ? 0 : 4096;

        status = pa1q_layout_check(image, image_size, adt, adt_size,
                                   ramdisk_right, trust_right, window_size,
                                   window_base, &used_check, &phys_check);
        if (status != PA1Q_OK) {
            fprintf(stderr, "window: agreeing sizes refused (%d)\n", status);
            return 1;
        }
        status = pa1q_layout_check(image, image_size, adt, adt_size,
                                   ramdisk_right, trust_wrong, window_size,
                                   window_base, &used_check, &phys_check);
        if (status != PA1Q_ERR_ADT) {
            fprintf(stderr, "window: disagreeing trust size gave %d, want ERR_ADT\n",
                    status);
            return 1;
        }
        status = pa1q_layout_check(image, image_size, adt, adt_size,
                                   ramdisk_wrong, trust_right, window_size,
                                   window_base, &used_check, &phys_check);
        if (status != PA1Q_ERR_ADT) {
            fprintf(stderr, "window: disagreeing ramdisk size gave %d, want ERR_ADT\n",
                    status);
            return 1;
        }
        status = pa1q_layout_check(image, image_size, adt, adt_size,
                                   ramdisk_right, trust_right,
                                   window_size + PA1Q_BLOCK, window_base,
                                   &used_check, &phys_check);
        if (status != PA1Q_ERR_WINDOW) {
            fprintf(stderr, "window: oversized window gave %d, want ERR_WINDOW\n",
                    status);
            return 1;
        }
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
    if (declarations.has_ramdisk) {
        printf("ramdisk %llx+%llu\n",
               (unsigned long long)layout.ramdisk,
               (unsigned long long)layout.ramdisk_size);
    }
    // Read the window back before freeing it: every segment byte, the trust
    // fill, boot_args (Video words included) and the patched tree fields.
    // Printing layout numbers alone let a deleted segment copy or a
    // permuted boot_args write pass while every address still looked right.
    for (uint32_t segment = 0; segment < kernel.count; segment++) {
        const struct pa1q_segment *seg = &kernel.segments[segment];
        const uint8_t *at = window + (layout.phys_base - window_base) +
                            (seg->address - kernel.base);

        if (memcmp(at, image + seg->file_offset, (size_t)seg->file_size) != 0) {
            fprintf(stderr, "window: segment %u bytes differ at phys %llx\n",
                    segment,
                    (unsigned long long)(layout.phys_base +
                                         (seg->address - kernel.base)));
            return 1;
        }
    }
    if (ramdisk != 0) {
        const uint8_t *at = window + (layout.ramdisk - window_base);

        if (layout.ramdisk_size != 4096) {
            fprintf(stderr, "window: ramdisk size %llu, want 4096\n",
                    (unsigned long long)layout.ramdisk_size);
            return 1;
        }
        for (uint64_t index = 0; index < layout.ramdisk_size; index++) {
            if (at[index] != 0xa5) {
                fprintf(stderr, "window: ramdisk byte %llu is %02x, want a5\n",
                        (unsigned long long)index, at[index]);
                return 1;
            }
        }
    }
    if (trust != 0) {
        const uint8_t *at = window + (layout.trust - window_base);

        if (layout.trust_size != 4096) {
            fprintf(stderr, "window: trust size %llu, want 4096\n",
                    (unsigned long long)layout.trust_size);
            return 1;
        }
        for (uint64_t index = 0; index < layout.trust_size; index++) {
            if (at[index] != 0x5a) {
                fprintf(stderr, "window: trust byte %llu is %02x, want 5a\n",
                        (unsigned long long)index, at[index]);
                return 1;
            }
        }
    }
    {
        const uint8_t *args = window + (layout.args - window_base);
        const uint8_t *tree_at = window + (layout.tree - window_base);

        if (load64(args + 0x08) != kernel.base ||
            load64(args + 0x10) != layout.phys_base) {
            fprintf(stderr, "window: boot_args virt/physBase mismatch\n");
            return 1;
        }
        for (uint32_t index = 0; index < 6; index++) {
            if (load64(args + 0x28 + index * 8) != video[index]) {
                fprintf(stderr, "window: boot_args Video[%u] mismatch\n", index);
                return 1;
            }
        }
        if (load64(args + 0x60) != layout.device_tree ||
            load32(args + 0x68) != adt_size ||
            memcmp(args + 0x6c, "-v", 3) != 0) {
            fprintf(stderr, "window: boot_args tree/commandLine mismatch\n");
            return 1;
        }
        if (load64(tree_at + declarations.window_offset) != window_size) {
            fprintf(stderr, "window: tree window size was not patched\n");
            return 1;
        }
        if (layout.physical_base != window_base ||
            layout.link_base != kernel.base ||
            layout.window_size != window_size ||
            layout.tree_size != adt_size ||
            layout.device_tree != kernel.base + (layout.tree - layout.phys_base)) {
            fprintf(stderr, "window: out-field formula mismatch\n");
            return 1;
        }
    }
    free(window);
    free(trust);
    free(ramdisk);
    free(image);
    free(adt);
    return 0;
}
