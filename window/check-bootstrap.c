// Model the bootstrap page tables start.s builds for a real kernel and window.
//
//   check-bootstrap KERNEL ADT [RAM_START RAM_END] [FB_PA FB_BYTES]
//
// start.s maps the kernel twice before it turns the MMU on: a V=P map from the
// Mach-O header's physical address, and a KVA map from virtBase to physBase.
// Both are 2 MiB block maps carved out of the 34-page pool behind
// bootstrap_pagetables, and early_boot_progress_map() then borrows the same pool
// to identity-map the framebuffer. If the pool runs out (or the screen's block
// lands on a kernel block) the patched kernel resets the phone before any
// console exists. This harness reproduces those three walks instruction for
// instruction, translates every segment through the tables it built, and sweeps
// every 2 MiB window in the Sun map.
//
// The numbers it hardcodes are the ones the pa1q build selects: 4 KiB pages
// with __ARM64_PMAP_SUBPAGE_L1__ (8-bit L1 index, T0SZ_BOOT 26), a 2 MiB block
// and a 34-page pool. A build that changes them changes the assembly masks the
// harness checks below, so it should fail loudly instead of silently modelling
// the wrong kernel.
#include "pa1q_window.h"

#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define L1_INDEX(va)   (((va) >> 30) & 0xffu)   // 0x3fc0000000 >> 30
#define L2_INDEX(va)   (((va) >> 21) & 0x1ffu)  // 0x3fe00000 >> 21
#define BLOCK_BYTES    PA1Q_BLOCK
#define BLOCK_MASK     0x0000ffffffe00000ull    // ARM_TTE_BLOCK_L2_MASK
#define TABLE_MASK     0x0000fffffffff000ull
#define BLOCK_TTE      0x601ull                 // VALID | 0x600, the boot template
#define TABLE_TTE      0x3ull                   // VALID | TABLE
#define T0SZ_BOOT      26u
#define VA_LIMIT       (1ull << (64 - T0SZ_BOOT))
#define POOL_PAGES     34

struct page {
    uint64_t entry[512];
};

struct pool {
    struct page page[POOL_PAGES];
    int next; // the page the free pointer names, exactly like x2
    int used; // pages allocated, for the report
};

// create_bootstrap_mapping(): one L1 entry per 1 GiB touched, one L2 page per
// up to 512 blocks, refusing at the end of the pool before it writes.
static int map_blocks(struct pool *pool, int l1_page, uint64_t va, uint64_t pa,
                      uint64_t entries, const char *name) {
    uint64_t *l1 = pool->page[l1_page].entry;

    while (entries > 0) {
        uint64_t remaining;
        uint64_t take;
        struct page *l2;

        pool->next++;
        if (pool->next >= POOL_PAGES) {
            fprintf(stderr, "  %s: pool exhausted before %llx\n", name,
                    (unsigned long long)va);
            return -1;
        }
        pool->used++;
        l2 = &pool->page[pool->next];
        memset(l2, 0, sizeof(*l2));
        l1[L1_INDEX(va)] = ((uint64_t)pool->next * PA1Q_PAGE) | TABLE_TTE;

        remaining = 512 - L2_INDEX(va);
        take = entries < remaining ? entries : remaining;
        for (uint64_t index = 0; index < take; index++) {
            uint64_t block_pa = (pa + index * BLOCK_BYTES) & BLOCK_MASK;
            l2->entry[L2_INDEX(va) + index] = block_pa | BLOCK_TTE;
        }
        va += take << 21;
        pa += take << 21;
        entries -= take;
    }
    return 0;
}

// early_boot_progress_map(): the screen is mapped through the same L1, reusing
// an L1 slot the kernel already filled if the addresses share a GiB.
static int map_framebuffer(struct pool *pool, int l1_page, uint64_t fb_pa,
                           uint64_t fb_bytes, int quiet) {
    uint64_t *l1 = pool->page[l1_page].entry;
    uint64_t first = fb_pa & ~(BLOCK_BYTES - 1);
    uint64_t limit;

    // Refuse a frame past the TTBR0 range before computing limit: near the
    // top of the address space the rounded-up end wrapped to a small value,
    // sailed under the limit check below, and mapped zero blocks silently.
    if (fb_pa >= VA_LIMIT || fb_bytes > VA_LIMIT - fb_pa) {
        if (!quiet) {
            fprintf(stderr, "  fb: %llx is past the %u-bit TTBR0 range\n",
                    (unsigned long long)fb_pa, 64 - T0SZ_BOOT);
        }
        return -1;
    }
    limit = (fb_pa + fb_bytes + BLOCK_BYTES - 1) & ~(BLOCK_BYTES - 1);
    // No second limit check: VA_LIMIT is block aligned and the check above
    // bounds fb_pa+fb_bytes <= VA_LIMIT without overflow, so the rounded-up
    // limit cannot pass it. (A limit > VA_LIMIT clause here was dead.)
    for (uint64_t pa = first; pa < limit; pa += BLOCK_BYTES) {
        uint64_t slot = l1[L1_INDEX(pa)];
        struct page *l2;
        uint64_t index = L2_INDEX(pa);
        uint64_t mapping = pa | (1ull << 54) | (1ull << 53) | 0x605ull;

        if (slot == 0) {
            pool->next++;
            if (pool->next >= POOL_PAGES) {
                if (!quiet) {
                    fprintf(stderr, "  fb: pool exhausted at %llx\n",
                            (unsigned long long)pa);
                }
                return -1;
            }
            pool->used++;
            memset(&pool->page[pool->next], 0, sizeof(struct page));
            slot = ((uint64_t)pool->next * PA1Q_PAGE) | TABLE_TTE;
            l1[L1_INDEX(pa)] = slot;
        }
        if ((slot & 3) != 3) {
            if (!quiet) {
                fprintf(stderr, "  fb: L1 slot %llu for %llx is not a table\n",
                        (unsigned long long)L1_INDEX(pa), (unsigned long long)pa);
            }
            return -1;
        }
        l2 = &pool->page[(slot & TABLE_MASK) / PA1Q_PAGE];
        if (l2->entry[index] != 0 && l2->entry[index] != mapping) {
            if (!quiet) {
                fprintf(stderr, "  fb: %llx collides with the kernel at L2[%llu]\n",
                        (unsigned long long)pa, (unsigned long long)index);
            }
            return -1;
        }
        l2->entry[index] = mapping;
    }
    return 0;
}

static int translate(const struct pool *pool, int l1_page, uint64_t va,
                     uint64_t *pa) {
    uint64_t slot = pool->page[l1_page].entry[L1_INDEX(va)];
    const struct page *l2;
    uint64_t entry;

    if ((slot & 3) != 3) {
        return -1;
    }
    l2 = &pool->page[(slot & TABLE_MASK) / PA1Q_PAGE];
    entry = l2->entry[L2_INDEX(va)];
    if ((entry & 1) == 0 || (entry & 3) != 1) {
        return -1;
    }
    *pa = (entry & BLOCK_MASK) | (va & (BLOCK_BYTES - 1));
    return 0;
}

static uint8_t *slurp(const char *path, uint64_t *size) {
    FILE *file = fopen(path, "rb");
    uint8_t *bytes;
    long length;

    if (file == 0) {
        return 0;
    }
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

// The Sun tree's reserved-memory nodes plus the bootloader's splash carveout.
// The injector never names these: the page allocator refuses them, and the
// splash is the screen this harness maps. Keep the list here so a swept window
// that would overlap either is reported instead of pretending to be bootable.
static const struct pa1q_exclude reserved[] = {
    {0x80000000ull, 0x81200000ull},
    {0x8ba00000ull, 0x8ba00000ull + 0x0f600000ull},
    {0x9ee00000ull, 0x9ee00000ull + 0x03a80000ull},
    {0xb8000000ull, 0xb8000000ull + 0x001c0000ull},
    {0xd8000000ull, 0xd8000000ull + 0x00600000ull},
    {0xf3800000ull, 0xf3800000ull + 0x04400000ull},
    {0xff800000ull, 0xff800000ull + 0x00800000ull},
};

static int overlaps(uint64_t start, uint64_t end, const struct pa1q_exclude *list,
                    unsigned count) {
    for (unsigned index = 0; index < count; index++) {
        if (start < list[index].end && list[index].start < end) {
            return 1;
        }
    }
    return 0;
}

struct build {
    struct pool pool;
    uint64_t phys_base;
    uint64_t mem_size;
};

// Exactly the three walks start.s makes, in the order it makes them.
static int build_tables(struct build *build, const struct pa1q_kernel *kernel,
                        uint64_t window_base, uint64_t window_size,
                        uint64_t fb_pa, uint64_t fb_bytes, int quiet) {
    uint64_t offset = kernel->base & (BLOCK_BYTES - 1);
    uint64_t entries;

    memset(build, 0, sizeof(*build));
    build->phys_base = window_base + offset;
    build->mem_size = window_size - offset;
    // Guarded after the fact so a wrapping base (phys_base back under
    // window_base) or an offset past the window cannot model a small,
    // in-range map out of a nonsense one.
    if (build->phys_base < window_base || offset > window_size) {
        return -1;
    }
    entries = build->mem_size >> 21;
    build->pool.next = 1; // page 0 is the V=P L1, page 1 the KVA L1
    build->pool.used = 2;

    // Compare without the addition: phys_base + mem_size wraps back under
    // VA_LIMIT for a base near 2^64, and the wrapped sum would pass.
    if (build->phys_base > VA_LIMIT ||
        build->mem_size > VA_LIMIT - build->phys_base) {
        if (!quiet) {
            fprintf(stderr, "  V=P %llx is past the %u-bit TTBR0 range\n",
                    (unsigned long long)(build->phys_base + build->mem_size),
                    64 - T0SZ_BOOT);
        }
        return -1;
    }
    if (map_blocks(&build->pool, 0, build->phys_base, build->phys_base, entries,
                   "V=P") != 0) {
        return -1;
    }
    if (map_blocks(&build->pool, 1, kernel->base, build->phys_base, entries,
                   "KVA") != 0) {
        return -1;
    }
    if (fb_pa != 0 && map_framebuffer(&build->pool, 0, fb_pa, fb_bytes, quiet) != 0) {
        return -1;
    }
    return 0;
}

static int check_kernel(const struct build *build, const struct pa1q_kernel *kernel) {
    for (uint32_t index = 0; index < kernel->count; index++) {
        const struct pa1q_segment *segment = &kernel->segments[index];
        uint64_t within = segment->address - kernel->base;
        uint64_t physical = build->phys_base + within;
        uint64_t mapped = 0;

        // V=P: the physical address is also the virtual one.
        if (translate(&build->pool, 0, physical, &mapped) != 0 || mapped != physical) {
            fprintf(stderr, "  segment %u: V=P %llx -> %llx, expected %llx\n", index,
                    (unsigned long long)physical, (unsigned long long)mapped,
                    (unsigned long long)physical);
            return -1;
        }
        // KVA: virtBase + within must land on the bytes the layout copied.
        if (translate(&build->pool, 1, kernel->base + within, &mapped) != 0 ||
            mapped != physical) {
            fprintf(stderr, "  segment %u: KVA %llx -> %llx, expected %llx\n", index,
                    (unsigned long long)(kernel->base + within),
                    (unsigned long long)mapped, (unsigned long long)physical);
            return -1;
        }
    }
    // The entry point itself must translate V=P to its physical address:
    // a shifted entry inside a mapped segment would otherwise pass.
    {
        uint64_t entry_phys = build->phys_base + (kernel->entry - kernel->base);
        uint64_t mapped = 0;

        if (translate(&build->pool, 0, entry_phys, &mapped) != 0 ||
            mapped != entry_phys) {
            fprintf(stderr, "  entry %llx: V=P -> %llx, expected %llx\n",
                    (unsigned long long)kernel->entry,
                    (unsigned long long)mapped,
                    (unsigned long long)entry_phys);
            return -1;
        }
    }
    return 0;
}

// Operator addresses are hex: refuse the strtoull silent accepts (leading
// space, minus negation, trailing junk, overflow, and a leading zero that
// base 0 would read as octal) instead of modelling a nonsense map. Same
// parser as check-real; write the address with its 0x.
static uint64_t parse_addr(const char *text, const char *name) {
    char *end = 0;
    uint64_t value;

    errno = 0;
    value = strtoull(text, &end, 0);
    if (text[0] == '\0' || text[0] == '-' || isspace((unsigned char)text[0]) ||
        (text[0] == '0' && text[1] != '\0' && text[1] != 'x' && text[1] != 'X') ||
        end == text || *end != '\0' || errno != 0) {
        fprintf(stderr, "check-bootstrap: %s is not a number: %s\n", name, text);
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

static void store64(uint8_t *p, uint64_t value) {
    uint32_t low = (uint32_t)value;

    p[0] = (uint8_t)low;
    p[1] = (uint8_t)(low >> 8);
    p[2] = (uint8_t)(low >> 16);
    p[3] = (uint8_t)(low >> 24);
    p[4] = (uint8_t)(value >> 32);
    p[5] = (uint8_t)(value >> 40);
    p[6] = (uint8_t)(value >> 48);
    p[7] = (uint8_t)(value >> 56);
}

// Offset of the first property whose 32-byte name field is `name` and whose
// length cell is `length`, or size when there is none.
static uint64_t find_prop(const uint8_t *tree, uint64_t size, const char *name,
                          uint32_t length) {
    uint32_t name_length = 0;

    while (name[name_length] != 0) { name_length++; }
    for (uint64_t at = 0; at + 36 <= size; at++) {
        uint32_t index = 0;

        while (index < name_length && tree[at + index] == (uint8_t)name[index]) { index++; }
        if (index != name_length) { continue; }
        for (uint32_t pad = name_length; pad < 32; pad++) {
            if (tree[at + pad] != 0) { break; }
            if (pad == 31 && load32(tree + at + 32) == length) { return at; }
        }
    }
    return size;
}

struct raw_segment {
    uint64_t address;
    uint64_t file_offset;
    uint64_t file_size;
};

// Independent Mach-O decode over the raw bytes: the production parse feeds
// both the model and pa1q_layout, so a shifted entry or a first-segment
// base would model and lay out the same wrong kernel consistently.
static int decode_kernel(const uint8_t *image, uint64_t size, uint64_t *base,
                         uint64_t *entry, struct raw_segment *segments,
                         uint32_t capacity, uint32_t *count) {
    uint32_t ncmds;
    uint64_t end;
    uint64_t offset = 32;
    uint32_t stored = 0;
    int have_entry = 0;

    if (size < 32) { return -1; }
    ncmds = load32(image + 16);
    end = 32ull + load32(image + 20);
    if (end > size) { return -1; }
    *base = ~(uint64_t)0;
    for (uint32_t index = 0; index < ncmds; index++) {
        uint32_t command;
        uint32_t length;

        if (end - offset < 8) { return -1; }
        command = load32(image + offset);
        length = load32(image + offset + 4);
        if (length < 8 || length > end - offset) { return -1; }
        if (command == 0x19) { // LC_SEGMENT_64
            if (length < 72) { return -1; }
            if (load64(image + offset + 32) != 0) {
                if (stored >= capacity) { return -1; }
                segments[stored].address = load64(image + offset + 24);
                segments[stored].file_offset = load64(image + offset + 40);
                segments[stored].file_size = load64(image + offset + 48);
                if (segments[stored].address < *base) {
                    *base = segments[stored].address;
                }
                stored++;
            }
        } else if (command == 5) { // LC_UNIXTHREAD
            if (length != 288) { return -1; }
            *entry = load64(image + offset + 272);
            have_entry = 1;
        }
        offset += length;
    }
    if (offset != end || !have_entry || stored == 0) { return -1; }
    *count = stored;
    return 0;
}

int main(int argc, char **argv) {
    // Distinctive nonzero words in pa1q_video_boot_args order: an all-zero
    // array cannot tell a deleted Video copy loop from a correct one.
    static uint64_t video[6] = {0x7f800000ull, 0, 4320, 1080, 2400, 32};
    uint8_t *image;
    uint8_t *adt;
    uint8_t *window;
    uint64_t image_size = 0;
    uint64_t adt_size = 0;
    uint64_t window_size;
    uint64_t ram_start = 0x80000000ull;
    uint64_t ram_end = 0xb00000000ull;
    uint64_t fb_pa = 0xfc800000ull;
    uint64_t fb_bytes = 45088768ull;
    uint64_t chosen = 0;
    struct pa1q_adt declarations;
    struct pa1q_kernel kernel;
    struct pa1q_window layout;
    struct build build;
    struct pa1q_exclude excludes[sizeof(reserved) / sizeof(reserved[0]) + 1];
    unsigned exclude_count;
    int failures = 0;
    int checked = 0;

    if (argc != 3 && argc != 5 && argc != 7) {
        fprintf(stderr, "usage: %s KERNEL ADT [RAM_START RAM_END] [FB_PA FB_BYTES]\n",
                argv[0]);
        return 2;
    }
    // The modelling constants, pinned against independent literals: writers
    // and translate() share these macros, so a symmetric edit (index XOR,
    // wider TTE) modelled a wrong-but-self-consistent map and passed.
    if (BLOCK_TTE != 0x601ull || TABLE_TTE != 0x3ull ||
        BLOCK_MASK != 0x0000ffffffe00000ull ||
        TABLE_MASK != 0x0000fffffffff000ull ||
        VA_LIMIT != (1ull << 38) || POOL_PAGES != 34 ||
        L1_INDEX(1ull << 30) != 1 || L1_INDEX(0x3fc0000000ull) != 255 ||
        L2_INDEX(1ull << 21) != 1 || L2_INDEX(0x3fe00000ull) != 511) {
        fprintf(stderr, "bootstrap: page-table constants drifted from the "
                        "start.s values they model\n");
        return 1;
    }
    // The reserved table, pinned entry for entry: a dropped or grown entry
    // changed the sweep count but no individual probe noticed.
    {
        static const struct pa1q_exclude want_reserved[] = {
            {0x80000000ull, 0x81200000ull},
            {0x8ba00000ull, 0x8ba00000ull + 0x0f600000ull},
            {0x9ee00000ull, 0x9ee00000ull + 0x03a80000ull},
            {0xb8000000ull, 0xb8000000ull + 0x001c0000ull},
            {0xd8000000ull, 0xd8000000ull + 0x00600000ull},
            {0xf3800000ull, 0xf3800000ull + 0x04400000ull},
            {0xff800000ull, 0xff800000ull + 0x00800000ull},
        };

        if (sizeof(reserved) / sizeof(reserved[0]) !=
                sizeof(want_reserved) / sizeof(want_reserved[0]) ||
            memcmp(reserved, want_reserved, sizeof(reserved)) != 0) {
            fprintf(stderr, "bootstrap: the reserved table drifted\n");
            return 1;
        }
    }
    // Pool exhaustion, both walks: deleting either guard passed every real
    // run (the pool never fills), so the guards are probed directly with a
    // pool already at its last page.
    {
        struct pool dry;

        memset(&dry, 0, sizeof(dry));
        dry.next = POOL_PAGES - 1;
        if (map_blocks(&dry, 0, 0x80000000ull, 0x80000000ull, 1, "probe") == 0 ||
            map_framebuffer(&dry, 0, 0x1000000000ull, BLOCK_BYTES, 1) == 0) {
            fprintf(stderr, "bootstrap: a dry pool was not refused\n");
            return 1;
        }
    }
    // decode_kernel's own guards, on synthetic bytes: through main argv the
    // production parse refuses the same shapes first, so these clauses were
    // unreachable from the driver and deletable without a failure.
    {
        uint8_t tiny[16] = {0};
        uint8_t badlen[64] = {0};
        uint64_t base = 0, entry = 0;
        struct raw_segment segs[2];
        uint32_t count = 0;

        if (decode_kernel(tiny, sizeof(tiny), &base, &entry, segs, 2,
                          &count) == 0) {
            fprintf(stderr, "bootstrap: a 16-byte image decoded clean\n");
            return 1;
        }
        store64(badlen, 0xfeedfacf); // magic, unused by the decoder
        badlen[16] = 1;              // ncmds = 1
        badlen[20] = 8;              // sizeofcmds = 8: one 8-byte command
        badlen[32] = 0x19;           // LC_SEGMENT_64 with length 4 (< 72)
        badlen[36] = 4;
        if (decode_kernel(badlen, sizeof(badlen), &base, &entry, segs, 2,
                          &count) == 0) {
            fprintf(stderr, "bootstrap: a short segment command decoded clean\n");
            return 1;
        }
    }
    if (argc >= 5) {
        ram_start = parse_addr(argv[3], "RAM_START");
        ram_end = parse_addr(argv[4], "RAM_END");
    }
    if (argc == 7) {
        fb_pa = parse_addr(argv[5], "FB_PA");
        fb_bytes = parse_addr(argv[6], "FB_BYTES");
    }
    image = slurp(argv[1], &image_size);
    adt = slurp(argv[2], &adt_size);
    if (image == 0 || adt == 0) {
        fprintf(stderr, "cannot read %s\n", image == 0 ? argv[1] : argv[2]);
        return 1;
    }
    if (pa1q_parse_kernel(image, image_size, &kernel) != PA1Q_OK) {
        fprintf(stderr, "kernel: parse error\n");
        return 1;
    }
    if (pa1q_scan_adt(adt, adt_size, &declarations) != PA1Q_OK) {
        fprintf(stderr, "adt: scan error\n");
        return 1;
    }
    // Patterned payloads for whichever of trust/ramdisk the tree names
    // (4096 bytes each): the layout calls below used to pass 0/0 always, so
    // a tree naming either could never build here -- and a fixture naming
    // both now proves the payloads land (read back after the layout).
    uint8_t *trust_buf = 0;
    uint8_t *ramdisk_buf = 0;
    uint64_t trust_payload = declarations.has_trust ? 4096 : 0;
    uint64_t ramdisk_payload = declarations.has_ramdisk ? 4096 : 0;

    if (trust_payload != 0) {
        trust_buf = malloc(4096);
        if (trust_buf == 0) { fprintf(stderr, "no memory for the trust cache\n"); return 1; }
        memset(trust_buf, 0x5a, 4096);
    }
    if (ramdisk_payload != 0) {
        ramdisk_buf = malloc(4096);
        if (ramdisk_buf == 0) { fprintf(stderr, "no memory for the ramdisk\n"); return 1; }
        memset(ramdisk_buf, 0xa5, 4096);
    }
    window_size = declarations.has_window_size ? declarations.window_size
                                               : PA1Q_DEFAULT_WINDOW;
    // Independent derivations, compared against the production ones: entry,
    // base-as-minimum and every segment field from the raw Mach-O, and the
    // window size from the raw ADT property. The staged tree names
    // darwinboot-memory-size (adtgen always writes it); without it the
    // agreement pins below have nothing to agree against.
    {
        struct raw_segment raw[PA1Q_MAX_SEGMENTS];
        uint64_t raw_base = 0;
        uint64_t raw_entry = 0;
        uint32_t raw_count = 0;
        uint64_t prop_at;

        if (!declarations.has_window_size) {
            fprintf(stderr, "adt: precondition: no darwinboot-memory-size\n");
            return 1;
        }
        if (decode_kernel(image, image_size, &raw_base, &raw_entry, raw,
                          PA1Q_MAX_SEGMENTS, &raw_count) != 0 ||
            raw_base != kernel.base || raw_entry != kernel.entry ||
            raw_count != kernel.count) {
            fprintf(stderr, "kernel: independent decode disagrees with parse "
                            "(base %llx/%llx entry %llx/%llx count %u/%u)\n",
                    (unsigned long long)raw_base,
                    (unsigned long long)kernel.base,
                    (unsigned long long)raw_entry,
                    (unsigned long long)kernel.entry, raw_count, kernel.count);
            return 1;
        }
        for (uint32_t index = 0; index < raw_count; index++) {
            if (raw[index].address != kernel.segments[index].address ||
                raw[index].file_offset != kernel.segments[index].file_offset ||
                raw[index].file_size != kernel.segments[index].file_size) {
                fprintf(stderr, "kernel: segment %u field mismatch\n", index);
                return 1;
            }
        }
        prop_at = find_prop(adt, adt_size, "darwinboot-memory-size", 8);
        if (prop_at == adt_size ||
            load64(adt + prop_at + 36) != declarations.window_size ||
            declarations.window_offset != prop_at + 36) {
            fprintf(stderr, "adt: scanner window size disagrees with the bytes\n");
            return 1;
        }
        // A >4 GiB value in the same 8-byte cell pins the scanner's 64-bit
        // read: at the staged 256 MiB a 32-bit read returns the same word.
        {
            uint8_t *patched = malloc((size_t)adt_size);
            struct pa1q_adt patched_declarations;

            if (patched == 0) {
                fprintf(stderr, "no memory for the patched ADT\n");
                return 1;
            }
            memcpy(patched, adt, (size_t)adt_size);
            store64(patched + prop_at + 36, 0x100000000ull);
            if (pa1q_scan_adt(patched, adt_size, &patched_declarations) != PA1Q_OK ||
                patched_declarations.window_size != 0x100000000ull) {
                fprintf(stderr, "adt: scanner does not read a >4 GiB window size\n");
                free(patched);
                return 1;
            }
            free(patched);
        }
    }

    memcpy(excludes, reserved, sizeof(reserved));
    exclude_count = sizeof(reserved) / sizeof(reserved[0]);
    // Refuse a frame past the TTBR0 range unconditionally: the wrap check
    // used to sit inside if (fb_pa != 0), so FB_PA=0 with a huge FB_BYTES
    // skipped it, build_tables skipped the fb map for the same reason, and
    // the block count printed below wrapped to a small value. A frame of
    // zero bytes stays exempt (no frame named).
    if (fb_bytes > 0 && (fb_pa >= VA_LIMIT || fb_bytes > VA_LIMIT - fb_pa)) {
        fprintf(stderr, "check-bootstrap: FB_PA+FB_BYTES past the 38-bit TTBR0 range\n");
        return 2;
    }
    if (fb_pa != 0) {
        excludes[exclude_count].start = fb_pa;
        excludes[exclude_count].end = fb_pa + fb_bytes;
        exclude_count++;
    }

    if (pa1q_choose_window(ram_start, ram_end, window_size, excludes, exclude_count,
                           &chosen) != PA1Q_OK) {
        fprintf(stderr, "window: no clear %llu-byte window\n",
                (unsigned long long)window_size);
        return 1;
    }
    // The choice, exactly: top-down, block-aligned. When the top candidate
    // is clear of every exclusion the choice must be it (a chooser missing
    // its overlap loop, step or order still lands somewhere clear); a
    // synthetic exclusion over the top must step down by exactly one block.
    {
        uint64_t top = (ram_end - window_size) & ~(PA1Q_BLOCK - 1);
        uint64_t want_end = ram_end + 0x100000ull;
        uint64_t want_top = (want_end - window_size) & ~(PA1Q_BLOCK - 1);
        struct pa1q_exclude top_exclude[1] = {
            {top + window_size - PA1Q_BLOCK, top + window_size}};
        uint64_t stepped = 0;
        uint64_t masked = 0;

        // The synthetics need top+window_size and ram_end+1MiB to exist:
        // at a RAM top near 2^64 they wrap, which is exactly the shape the
        // runner's RAM-top case exercises through the main path instead.
        if (top + window_size >= top && !overlaps(top, top + window_size,
                                                  excludes, exclude_count) &&
            chosen != top) {
            fprintf(stderr, "window: chose %llx, want the clear top %llx\n",
                    (unsigned long long)chosen, (unsigned long long)top);
            return 1;
        }
        if (top + window_size >= top) {
            if (top <= ram_start) {
                fprintf(stderr, "window: top candidate breaks the step-down precondition\n");
                return 1;
            }
            if (pa1q_choose_window(ram_start, ram_end, window_size, top_exclude, 1,
                                   &stepped) != PA1Q_OK ||
                stepped != top - PA1Q_BLOCK) {
                fprintf(stderr, "window: step-down chose %llx, want %llx\n",
                        (unsigned long long)stepped,
                        (unsigned long long)(top - PA1Q_BLOCK));
                return 1;
            }
        }
        if (ram_end <= ~(uint64_t)0 - 0x100000ull &&
            (pa1q_choose_window(ram_start, want_end, window_size, 0, 0,
                                &masked) != PA1Q_OK ||
             masked != want_top)) {
            fprintf(stderr, "window: unaligned end chose %llx, want %llx\n",
                    (unsigned long long)masked, (unsigned long long)want_top);
            return 1;
        }
        // Grow past the tree's own promise: the layout must refuse, or the
        // shrink-only clause is dead (the main layout passes the scanned
        // size back into the same clause).
        {
            uint64_t used_check = 0;
            uint64_t phys_check = 0;

            if (pa1q_layout_check(image, image_size, adt, adt_size,
                                  ramdisk_payload, trust_payload,
                                  window_size + PA1Q_BLOCK, chosen,
                                  &used_check, &phys_check) != PA1Q_ERR_WINDOW) {
                fprintf(stderr, "window: oversized window not refused\n");
                return 1;
            }
        }
    }
    window = calloc(1, (size_t)window_size);
    if (window == 0) {
        fprintf(stderr, "no memory for the window\n");
        return 1;
    }
    if (pa1q_layout(image, image_size, adt, adt_size,
                    ramdisk_buf, ramdisk_payload, trust_buf, trust_payload,
                    chosen, window_size,
                    video, "-v", window, &layout) != PA1Q_OK) {
        fprintf(stderr, "window: layout error\n");
        return 1;
    }
    // Read the window back before freeing it: segment bytes, boot_args
    // (Video words included), the patched tree fields and the out-field
    // formulas. Addresses alone let a deleted copy pass.
    for (uint32_t index = 0; index < kernel.count; index++) {
        const struct pa1q_segment *seg = &kernel.segments[index];
        const uint8_t *at = window + (layout.phys_base - chosen) +
                            (seg->address - kernel.base);

        if (memcmp(at, image + seg->file_offset, (size_t)seg->file_size) != 0) {
            fprintf(stderr, "window: segment %u bytes differ\n", index);
            return 1;
        }
    }
    if (ramdisk_payload != 0) {
        const uint8_t *at = window + (layout.ramdisk - chosen);

        if (layout.ramdisk_size != ramdisk_payload) {
            fprintf(stderr, "window: ramdisk size %llu, want %llu\n",
                    (unsigned long long)layout.ramdisk_size,
                    (unsigned long long)ramdisk_payload);
            return 1;
        }
        for (uint64_t index = 0; index < ramdisk_payload; index++) {
            if (at[index] != 0xa5) {
                fprintf(stderr, "window: ramdisk byte %llu is %02x, want a5\n",
                        (unsigned long long)index, at[index]);
                return 1;
            }
        }
    }
    if (trust_payload != 0) {
        const uint8_t *at = window + (layout.trust - chosen);

        if (layout.trust_size != trust_payload) {
            fprintf(stderr, "window: trust size %llu, want %llu\n",
                    (unsigned long long)layout.trust_size,
                    (unsigned long long)trust_payload);
            return 1;
        }
        for (uint64_t index = 0; index < trust_payload; index++) {
            if (at[index] != 0x5a) {
                fprintf(stderr, "window: trust byte %llu is %02x, want 5a\n",
                        (unsigned long long)index, at[index]);
                return 1;
            }
        }
    }
    {
        const uint8_t *args = window + (layout.args - chosen);
        const uint8_t *tree_at = window + (layout.tree - chosen);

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
            fprintf(stderr, "window: tree window size not patched\n");
            return 1;
        }
        if (declarations.has_dram_base &&
            load64(tree_at + declarations.dram_base_offset) != chosen) {
            fprintf(stderr, "window: tree dram-base not patched\n");
            return 1;
        }
        if (declarations.has_dram_size &&
            load64(tree_at + declarations.dram_size_offset) != window_size) {
            fprintf(stderr, "window: tree dram-size not patched\n");
            return 1;
        }
        if (layout.physical_base != chosen ||
            layout.link_base != kernel.base ||
            layout.window_size != window_size ||
            layout.tree_size != adt_size ||
            layout.entry != layout.phys_base + (kernel.entry - kernel.base) ||
            layout.device_tree != kernel.base + (layout.tree - layout.phys_base)) {
            fprintf(stderr, "window: out-field formula mismatch\n");
            return 1;
        }
    }
    free(window);

    printf("kernel: base %llx, %u segments, entry %llx\n",
           (unsigned long long)kernel.base, kernel.count,
           (unsigned long long)kernel.entry);
    printf("chosen: window %llx, phys %llx, used %llu, args %llx, tree %llx\n",
           (unsigned long long)chosen, (unsigned long long)layout.phys_base,
           (unsigned long long)layout.used, (unsigned long long)layout.args,
           (unsigned long long)layout.tree);

    // 1. The window the injector would pick must build and translate.
    if (build_tables(&build, &kernel, chosen, window_size, fb_pa, fb_bytes, 0) != 0 ||
        check_kernel(&build, &kernel) != 0) {
        fprintf(stderr, "chosen: the bootstrap map does not describe the layout\n");
        return 1;
    }
    // The layout's own phys_base must match the bootstrap model's: both
    // derive it from the window base, and only this comparison proves the
    // two derivations agree (build_tables alone is self-consistent).
    if (layout.phys_base != build.phys_base) {
        fprintf(stderr, "chosen: layout phys %llx, bootstrap model %llx\n",
                (unsigned long long)layout.phys_base,
                (unsigned long long)build.phys_base);
        return 1;
    }
    // The fb block's own entry, verbatim: translate() masks the flag bits
    // away, so bits 54/53 and the 0x605 template were pinned by nothing.
    if (fb_pa != 0 && fb_bytes > 0) {
        uint64_t first = fb_pa & ~(BLOCK_BYTES - 1);
        uint64_t slot = build.pool.page[0].entry[L1_INDEX(first)];
        const struct page *l2 = &build.pool.page[(slot & TABLE_MASK) / PA1Q_PAGE];
        uint64_t want = first | (1ull << 54) | (1ull << 53) | 0x605ull;

        if ((slot & 3) != 3 || l2->entry[L2_INDEX(first)] != want) {
            fprintf(stderr, "chosen: fb entry %llx, want %llx\n",
                    (unsigned long long)l2->entry[L2_INDEX(first)],
                    (unsigned long long)want);
            return 1;
        }
    }
    printf("chosen: pool %d/%d pages, V=P %llu blocks, KVA %llu blocks, fb %llu blocks\n",
           build.pool.used, POOL_PAGES,
           (unsigned long long)(build.mem_size >> 21),
           (unsigned long long)(build.mem_size >> 21),
           (unsigned long long)((fb_bytes + BLOCK_BYTES - 1) / BLOCK_BYTES));

    // 2. The windows the injector has actually seen on this phone, including
    //    the one the dry run took (0xae0c00000). They are clear of the screen,
    //    so they must build and translate exactly like the chosen one.
    {
        static const uint64_t seen[] = {0xae0c00000ull, 0x370000000ull, 0x9d2800000ull};
        for (unsigned index = 0; index < sizeof(seen) / sizeof(seen[0]); index++) {
            uint64_t used_check = 0;
            uint64_t phys_check = 0;

            // The production layout must accept each seen base and refuse
            // the same base a page in: the model alone never reaches the
            // layout's base guards (alignment, wrap, offset-past-window).
            if (pa1q_layout_check(image, image_size, adt, adt_size,
                                  ramdisk_payload, trust_payload,
                                  window_size, seen[index], &used_check,
                                  &phys_check) != PA1Q_OK ||
                pa1q_layout_check(image, image_size, adt, adt_size,
                                  ramdisk_payload, trust_payload,
                                  window_size, seen[index] + PA1Q_PAGE,
                                  &used_check, &phys_check) != PA1Q_ERR_WINDOW) {
                fprintf(stderr, "seen %llx: layout_check disagrees\n",
                        (unsigned long long)seen[index]);
                return 1;
            }
            if (build_tables(&build, &kernel, seen[index], window_size, fb_pa,
                             fb_bytes, 0) != 0 ||
                check_kernel(&build, &kernel) != 0) {
                fprintf(stderr, "seen %llx: the bootstrap map fails\n",
                        (unsigned long long)seen[index]);
                return 1;
            }
            printf("seen: window %llx, phys %llx, pool %d/%d pages\n",
                   (unsigned long long)seen[index],
                   (unsigned long long)build.phys_base, build.pool.used, POOL_PAGES);
        }
    }

    // 3. The harness must reject a window whose 2 MiB blocks land on the
    //    screen's blocks. The probe is derived from the actual frame (the
    //    window starting at its first block), so it collides for any named
    //    frame, not only the default splash; the same probe with a zero-byte
    //    frame is the control -- it must build, proving the refusal above is
    //    the fb collision and not some other build failure. A fixed probe
    //    silently skipped whole runs (FB_PA=0, a frame elsewhere).
    if (fb_pa != 0 && fb_bytes > 0) {
        uint64_t probe = fb_pa & ~(BLOCK_BYTES - 1);

        if (probe > VA_LIMIT - window_size) {
            fprintf(stderr, "probe: precondition: probe window past the TTBR0 range\n");
            return 1;
        }
        if (build_tables(&build, &kernel, probe, window_size, fb_pa, fb_bytes,
                         1) == 0) {
            fprintf(stderr, "probe: a window over the screen did not collide\n");
            return 1;
        }
        if (build_tables(&build, &kernel, probe, window_size, 0, 0, 1) != 0) {
            fprintf(stderr, "probe: control (no frame bytes) failed to build\n");
            return 1;
        }
        printf("probe: window at %llx collides with the frame; control builds\n",
               (unsigned long long)probe);
    }

    // 4. Sweep every 2 MiB-aligned window in the Sun map (the only bases
    //    the layout accepts). A window that does not cover
    //    the screen must build: the V=P and KVA walks each fit one L2 page per
    //    1 GiB, and the screen's block must not land on a kernel block.
    // Compare against ram_end - window_size, never base + window_size: near
    // 2^64 the sum wraps to a small value that stays <= ram_end, and the
    // increment wraps past the top back to 0, sweeping forever.
    {
        uint64_t last_base = ram_end >= window_size ? ram_end - window_size : 0;
        uint64_t base = ram_start;
        // Align up first: stepping BLOCK from an unaligned ram_start would
        // sweep only unaligned bases the layout refuses, never a legal one.
        int aligned_ok = base <= ~(uint64_t)0 - (BLOCK_BYTES - 1);

        if (aligned_ok) {
            base = (base + BLOCK_BYTES - 1) & ~(BLOCK_BYTES - 1);
        }
        for (; aligned_ok && ram_end >= window_size && base <= last_base;) {
            if (overlaps(base, base + window_size, excludes, exclude_count)) {
                if (last_base - base < BLOCK_BYTES) {
                    break;
                }
                base += BLOCK_BYTES;
                continue;
            }
            checked++;
            if (build_tables(&build, &kernel, base, window_size, fb_pa, fb_bytes, 1) != 0 ||
                check_kernel(&build, &kernel) != 0) {
                if (failures < 8) {
                    fprintf(stderr, "window %llx: the bootstrap map fails\n",
                            (unsigned long long)base);
                    build_tables(&build, &kernel, base, window_size, fb_pa, fb_bytes, 0);
                }
                failures++;
            }
            if (last_base - base < BLOCK_BYTES) {
                break;
            }
            base += BLOCK_BYTES;
        }
    }
    if (checked == 0) {
        fprintf(stderr, "sweep: no window was checked (empty sweep)\n");
        return 1;
    }
    // The default invocation's exact count: a doubled step or a dropped
    // reserved entry changed how many windows were checked and nothing
    // noticed (only >0 was asserted). A custom map sweeps its own count.
    if (argc == 3 && checked != 20615) {
        fprintf(stderr, "sweep: %d clear windows checked, want 20615\n", checked);
        return 1;
    }
    printf("sweep: %d clear windows, %d failures\n", checked, failures);
    free(trust_buf);
    free(ramdisk_buf);
    free(image);
    free(adt);
    if (failures != 0) {
        return 1;
    }
    return 0;
}
