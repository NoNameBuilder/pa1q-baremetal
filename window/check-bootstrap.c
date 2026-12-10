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

    if (limit > VA_LIMIT) {
        if (!quiet) {
            fprintf(stderr, "  fb: %llx is past the %u-bit TTBR0 range\n",
                    (unsigned long long)limit, 64 - T0SZ_BOOT);
        }
        return -1;
    }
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

int main(int argc, char **argv) {
    static uint64_t video[6];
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
    window_size = declarations.has_window_size ? declarations.window_size
                                               : PA1Q_DEFAULT_WINDOW;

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
    window = calloc(1, (size_t)window_size);
    if (window == 0) {
        fprintf(stderr, "no memory for the window\n");
        return 1;
    }
    if (pa1q_layout(image, image_size, adt, adt_size, 0, 0, 0, 0, chosen, window_size,
                    video, "-v", window, &layout) != PA1Q_OK) {
        fprintf(stderr, "window: layout error\n");
        return 1;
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
    //    screen's blocks: 0xf0000000 shares L1 slot 3 with the splash at
    //    0xfc800000 and maps past L2 index 484. If this builds, the collision
    //    check above is dead code. Only when a frame was actually named and
    //    its blocks overlap the probe window's: with FB_PA=0 (no frame) or a
    //    frame elsewhere the build rightly succeeds, and expecting a
    //    collision there failed a correct harness.
    if (fb_pa != 0 && fb_bytes > 0) {
        uint64_t probe = 0xf0000000ull;
        uint64_t probe_first = probe & ~(BLOCK_BYTES - 1);
        uint64_t probe_limit = (probe + window_size + BLOCK_BYTES - 1) &
                                 ~(BLOCK_BYTES - 1);
        uint64_t fb_first = fb_pa & ~(BLOCK_BYTES - 1);
        uint64_t fb_limit = (fb_pa + fb_bytes + BLOCK_BYTES - 1) &
                              ~(BLOCK_BYTES - 1);

        if (fb_first < probe_limit && probe_first < fb_limit &&
            build_tables(&build, &kernel, probe, window_size, fb_pa, fb_bytes,
                         1) == 0) {
            fprintf(stderr, "probe: a window over the screen did not collide\n");
            return 1;
        }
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
    printf("sweep: %d clear windows, %d failures\n", checked, failures);
    free(image);
    free(adt);
    if (failures != 0) {
        return 1;
    }
    return 0;
}
