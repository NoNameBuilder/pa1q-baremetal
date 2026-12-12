// Host test for the pa1q window layout.
//
// Builds a synthetic arm64 Mach-O (two segments, an entry point) and a synthetic
// Apple flat ADT (chosen > memory-map with RAMDisk and TrustCache placeholders,
// plus darwinboot-memory-size and the dram pair), runs the same pa1q_layout() the
// injector will call, and checks every byte it promises:
//
//   - the segment bytes land at window + (vmaddr - base)
//   - boot_args has the Darwin 23 layout and the right addresses
//   - the ADT placeholders become the physical ramdisk, trust cache and DRAM pair
//
// It also feeds the parser four bad images and requires the specific rejection, so
// a green run is not a run that checks nothing.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include "pa1q_window.h"

static int failures;

#define CHECK(condition, message)                                            \
    do {                                                                     \
        if (!(condition)) {                                                  \
            printf("FAIL: %s\n", message);                                   \
            failures++;                                                      \
        }                                                                    \
    } while (0)

static void put32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static void put64(uint8_t *p, uint64_t v) {
    put32(p, (uint32_t)v);
    put32(p + 4, (uint32_t)(v >> 32));
}

static uint32_t get32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t get64(const uint8_t *p) {
    return (uint64_t)get32(p) | ((uint64_t)get32(p + 4) << 32);
}

#define TEXT_VMADDR 0xfffffff007004000ull
#define TEXT_VMSIZE 0x10000ull
#define TEXT_FILEOFF 0ull // header must sit at the kernel base (start.s _mh_execute_header)
#define TEXT_FILESIZE 0x8000ull
#define DATA_VMADDR 0xfffffff007014000ull
#define DATA_VMSIZE 0x8000ull
#define DATA_FILEOFF 0x9000ull
#define DATA_FILESIZE 0x4000ull
#define LINK_VMADDR (DATA_VMADDR + DATA_VMSIZE)
#define LINK_VMSIZE 0x2000ull
#define ENTRY_VMADDR (TEXT_VMADDR + 0x800)
#define IMAGE_SIZE 0xD000u

static uint32_t segment(uint8_t *p, const char *name, uint64_t vmaddr, uint64_t vmsize,
                        uint64_t fileoff, uint64_t filesize, uint32_t protection) {
    memset(p, 0, 72);
    put32(p + 0x00, 0x19); // LC_SEGMENT_64
    put32(p + 0x04, 72);
    memcpy(p + 0x08, name, strlen(name) < 16 ? strlen(name) : 16);
    put64(p + 0x18, vmaddr);
    put64(p + 0x20, vmsize);
    put64(p + 0x28, fileoff);
    put64(p + 0x30, filesize);
    put32(p + 0x38, protection);
    put32(p + 0x3c, protection);
    put32(p + 0x40, 0);
    put32(p + 0x44, 0);
    return 72;
}

static void build_macho(uint8_t *image, uint64_t entry, uint64_t data_vmaddr) {
    uint8_t *command = image + 32;
    uint8_t *thread;

    memset(image, 0, IMAGE_SIZE);
    put32(image + 0x00, 0xfeedfacf);
    put32(image + 0x04, 0x0100000c);
    put32(image + 0x08, 0);
    put32(image + 0x0c, 2);
    put32(image + 0x10, 4);
    put32(image + 0x14, 72 + 72 + 72 + 288);

    command += segment(command, "__TEXT", TEXT_VMADDR, TEXT_VMSIZE, TEXT_FILEOFF, TEXT_FILESIZE, 5);
    command += segment(command, "__DATA", data_vmaddr, DATA_VMSIZE, DATA_FILEOFF, DATA_FILESIZE, 3);
    // A non-file-backed tail so the last segment ends 0x2000 into a 16 KiB block:
    // the args alignment must round up, not fall on the segment end.
    command += segment(command, "__LINKEDIT", LINK_VMADDR, LINK_VMSIZE, 0, 0, 1);

    thread = command;
    memset(thread, 0, 288);
    put32(thread + 0x00, 5); // LC_UNIXTHREAD
    put32(thread + 0x04, 288);
    put32(thread + 0x08, 6);  // ARM_THREAD_STATE64
    put32(thread + 0x0c, 68);
    put64(thread + 272, entry);

    // Pattern starts past the header+commands: file offset 0 carries them.
    for (uint64_t index = 0x1000; index < TEXT_FILESIZE; index++) {
        image[TEXT_FILEOFF + index] = (uint8_t)(0xa0 + (index & 0x1f));
    }
    for (uint64_t index = 0; index < DATA_FILESIZE; index++) {
        image[DATA_FILEOFF + index] = (uint8_t)(0xb0 + (index & 0x0f));
    }
}

struct adt_builder {
    uint8_t bytes[32768];
    uint64_t used;
    uint64_t window_offset;
    uint64_t ramdisk_offset;
    uint64_t trust_offset;
    uint64_t dram_base_offset;
    uint64_t dram_size_offset;
};

static void adt_u32(struct adt_builder *b, uint32_t v) {
    put32(b->bytes + b->used, v);
    b->used += 4;
}

static void adt_bytes(struct adt_builder *b, const void *p, uint32_t length) {
    memcpy(b->bytes + b->used, p, length);
    b->used += length;
}

static void adt_prop(struct adt_builder *b, const char *name, const void *value, uint32_t length) {
    uint8_t field[32];

    memset(field, 0, sizeof(field));
    memcpy(field, name, strlen(name));
    adt_bytes(b, field, 32);
    adt_u32(b, length);
    adt_bytes(b, value, length);
    while ((b->used & 3) != 0) { b->bytes[b->used++] = 0; }
}

static void adt_node(struct adt_builder *b, const char *name, uint32_t properties, uint32_t children) {
    adt_u32(b, properties);
    adt_u32(b, children);
    adt_prop(b, "name", name, (uint32_t)strlen(name) + 1);
}

static uint64_t build_adt_ex(struct adt_builder *b, int with_ramdisk, int with_trust,
                             int packed, int with_dram_size) {
    uint64_t zero = 0;
    uint64_t window = PA1Q_DEFAULT_WINDOW;
    uint64_t pair[2] = {0, 0};
    uint32_t chosen_props = with_dram_size ? 4 : 3;
    uint32_t map_props = 1 + (with_ramdisk ? 1 : 0) + (with_trust ? 1 : 0);

    memset(b, 0, sizeof(*b));

    adt_node(b, "device-tree", 1, 1);

    adt_node(b, "chosen", chosen_props, 1);
    b->window_offset = b->used + 32 + 4;
    adt_prop(b, "darwinboot-memory-size", &window, 8);
    b->dram_base_offset = b->used + 32 + 4;
    adt_prop(b, "dram-base", &zero, 8);
    if (with_dram_size) {
        b->dram_size_offset = b->used + 32 + 4;
        adt_prop(b, "dram-size", &zero, 8);
    }

    adt_node(b, "memory-map", map_props, 0);
    if (with_ramdisk) {
        b->ramdisk_offset = b->used + 32 + 4;
        adt_prop(b, packed ? "PackedRAMDisk" : "RAMDisk", &pair, 16);
    }
    if (with_trust) {
        b->trust_offset = b->used + 32 + 4;
        adt_prop(b, "TrustCache", &pair, 16);
    }

    return b->used;
}

static uint64_t build_adt(struct adt_builder *b) {
    return build_adt_ex(b, 1, 1, 0, 1);
}

// Manual ADT writer for fixtures the 32 KiB builder cannot hold and for
// trees build_adt_ex cannot shape (renamed chosen, no window size).
static uint64_t mprop(uint8_t *buf, uint64_t used, const char *name,
                      const uint8_t *val, uint32_t len) {
    uint8_t field[32];

    memset(field, 0, sizeof(field));
    memcpy(field, name, strlen(name) < 32 ? strlen(name) : 32);
    memcpy(buf + used, field, 32);
    put32(buf + used + 32, len);
    if (val != 0) { memcpy(buf + used + 36, val, len); }
    else { memset(buf + used + 36, 0, len); }
    used += 36 + len;
    while ((used & 3) != 0) { buf[used++] = 0; }
    return used;
}

static uint64_t mnode(uint8_t *buf, uint64_t used, const char *name,
                      uint32_t props, uint32_t children) {
    put32(buf + used, props);
    put32(buf + used + 4, children);
    return mprop(buf, used + 8, "name", (const uint8_t *)name, (uint32_t)strlen(name) + 1);
}

static uint64_t build_manual_adt(uint8_t *buf, const char *chosen_name,
                                 int with_window, int with_dram, uint32_t padlen,
                                 int endmark,
                                 uint64_t *dram_base_off, uint64_t *dram_size_off,
                                 uint64_t *ramdisk_off, uint64_t *trust_off) {
    uint64_t zero = 0;
    uint64_t window = PA1Q_DEFAULT_WINDOW;
    uint64_t pair[2] = {0, 0};
    uint8_t mark[4] = {1, 2, 3, 0xee};
    uint32_t chosen_props = 1 + (with_window ? 1 : 0) + (with_dram ? 2 : 0) + (padlen ? 1 : 0);
    uint64_t used = 0;

    if (dram_base_off != 0) { *dram_base_off = 0; }
    if (dram_size_off != 0) { *dram_size_off = 0; }
    if (ramdisk_off != 0) { *ramdisk_off = 0; }
    if (trust_off != 0) { *trust_off = 0; }
    used = mnode(buf, used, "device-tree", 1, 1);
    used = mnode(buf, used, chosen_name, chosen_props, 1);
    if (with_window) {
        used = mprop(buf, used, "darwinboot-memory-size", (const uint8_t *)&window, 8);
    }
    if (with_dram) {
        if (dram_base_off != 0) { *dram_base_off = used + 36; }
        used = mprop(buf, used, "dram-base", (const uint8_t *)&zero, 8);
        if (dram_size_off != 0) { *dram_size_off = used + 36; }
        used = mprop(buf, used, "dram-size", (const uint8_t *)&zero, 8);
    }
    if (padlen != 0) {
        used = mprop(buf, used, "pad", 0, padlen);
    }
    used = mnode(buf, used, "memory-map", endmark ? 4 : 3, 0);
    if (ramdisk_off != 0) { *ramdisk_off = used + 36; }
    used = mprop(buf, used, "RAMDisk", (const uint8_t *)pair, 16);
    if (trust_off != 0) { *trust_off = used + 36; }
    used = mprop(buf, used, "TrustCache", (const uint8_t *)pair, 16);
    if (endmark) {
        used = mprop(buf, used, "endmark", mark, 4);
    }
    return used;
}

static uint64_t align_up(uint64_t v, uint64_t a) { return (v + a - 1) & ~(a - 1); }

static void check_window_choice(void) {
    const uint64_t ram_start = 0x80000000ull;
    const uint64_t ram_end = 0x380000000ull; // 12 GiB of RAM
    const uint64_t size = PA1Q_DEFAULT_WINDOW;
    struct pa1q_exclude exclude[4];
    uint64_t base = 0;

    CHECK(pa1q_choose_window(ram_start, ram_end, size, 0, 0, &base) == PA1Q_OK,
          "a window is chosen");
    CHECK(base == 0x370000000ull, "the top of RAM is chosen first");

    // A bank exactly the window size: the window fills it and starts at its
    // base. This is the phone's 256 MiB bank; the late scan used to reject it
    // because it also demanded a pageblock and the stub's stack below it.
    CHECK(pa1q_choose_window(0xa8000000ull, 0xb8000000ull, size, 0, 0, &base) == PA1Q_OK,
          "a bank exactly the window size holds a window");
    CHECK(base == 0xa8000000ull, "the window starts at the bank's base");
    CHECK(pa1q_choose_window(0, 0x40000000ull, PA1Q_MIN_WINDOW + 1, 0, 0, &base) == PA1Q_ERR_WINDOW,
          "a size one byte past a block multiple is refused");

    // An exclusion that covers the top 512 MiB pushes the window below it.
    exclude[0].start = 0x360000000ull;
    exclude[0].end = 0x380000000ull;
    CHECK(pa1q_choose_window(ram_start, ram_end, size, exclude, 1, &base) == PA1Q_OK,
          "a window below an exclusion");
    CHECK(base == 0x350000000ull, "the window clears the top exclusion");

    // Two exclusions: the second overlaps the first candidate clear of
    // the upper one (0x350...), so the window must step below it too.
    // Exact, not just disjoint: the winner ends right at the lower
    // exclusion's start, and a mutant that never consults it (or stops
    // at the bank base) must fail here.
    exclude[1].start = 0x34A000000ull;
    exclude[1].end = 0x360000000ull;
    base = 0;
    CHECK(pa1q_choose_window(ram_start, ram_end, size, exclude, 2, &base) == PA1Q_OK,
          "a window below two exclusions");
    CHECK(base == 0x33A000000ull, "the window is the first candidate clear of both exclusions");
    CHECK(base + size <= exclude[1].start || base >= exclude[1].end,
          "the window misses the lower exclusion");
    CHECK(base + size <= exclude[0].start || base >= exclude[0].end,
          "the window misses the upper exclusion");

    // An empty or inverted exclusion excludes nothing, even inside the
    // candidate: the guard at pa1q_window.c's range test must skip it.
    exclude[0].start = 0x375000000ull;
    exclude[0].end = 0x375000000ull; // empty, inside the top candidate
    exclude[1].start = 0x379000000ull;
    exclude[1].end = 0x378000000ull; // inverted
    CHECK(pa1q_choose_window(ram_start, ram_end, size, exclude, 2, &base) == PA1Q_OK,
          "empty and inverted exclusions do not block the top candidate");
    CHECK(base == 0x370000000ull, "the top candidate is still chosen");
    CHECK(pa1q_choose_window(ram_start, ram_end, size, 0, 1, &base) == PA1Q_ERR_WINDOW,
          "a null exclusion list with a nonzero count is refused");
    CHECK(pa1q_choose_window(ram_end, ram_start, size, 0, 0, &base) == PA1Q_ERR_WINDOW,
          "an inverted RAM range is refused");
    CHECK(pa1q_choose_window(ram_start, ram_start, size, 0, 0, &base) == PA1Q_ERR_WINDOW,
          "an empty RAM range is refused");

    // Every 2 MiB aligned candidate excluded: nothing fits.
    exclude[0].start = ram_start;
    exclude[0].end = ram_end;
    CHECK(pa1q_choose_window(ram_start, ram_end, size, exclude, 1, &base) == PA1Q_ERR_WINDOW,
          "a fully excluded map has no window");

    // Too little RAM, a misaligned size and no output pointer are all refused.
    CHECK(pa1q_choose_window(ram_start, ram_start + size - PA1Q_BLOCK, size, 0, 0, &base) ==
              PA1Q_ERR_WINDOW,
          "too little RAM is refused");
    CHECK(pa1q_choose_window(ram_start, ram_end, size + 4096, 0, 0, &base) == PA1Q_ERR_WINDOW,
          "a misaligned window size is refused");
    CHECK(pa1q_choose_window(ram_start, ram_end, size, 0, 0, 0) == PA1Q_ERR_WINDOW,
          "a null output pointer is refused");

    // A window that starts unaligned still steps down in 2 MiB units and stays in RAM.
    // Exact down-step: (ram_end - 4096 - size) rounded down to the block grid.
    CHECK(pa1q_choose_window(ram_start, ram_end - 4096, size, 0, 0, &base) == PA1Q_OK,
          "an unaligned top still yields a window");
    CHECK(base == 0x36FE00000ull, "the unaligned top steps down exactly one block grid step");
    CHECK((base & (PA1Q_BLOCK - 1)) == 0, "the chosen window is 2 MiB aligned");
    CHECK(base >= ram_start && base + size <= ram_end, "the chosen window is in RAM");

    // Size validity boundaries are exact: the maximum size chooses, one
    // block past it refuses.
    CHECK(pa1q_choose_window(0x1000000000ull, 0x1000000000ull + PA1Q_MAX_WINDOW,
                             PA1Q_MAX_WINDOW, 0, 0, &base) == PA1Q_OK &&
          base == 0x1000000000ull,
          "a window of exactly the maximum size is chosen at the span base");
    CHECK(pa1q_choose_window(0x1000000000ull,
                             0x1000000000ull + PA1Q_MAX_WINDOW + 2 * PA1Q_BLOCK,
                             PA1Q_MAX_WINDOW + PA1Q_BLOCK, 0, 0, &base) == PA1Q_ERR_WINDOW,
          "a window one block past the maximum size is refused");

    // A RAM range smaller than the window at address zero refuses instead
    // of wrapping the first candidate to the top of the address space.
    CHECK(pa1q_choose_window(0, 0x1000, PA1Q_MIN_WINDOW, 0, 0, &base) == PA1Q_ERR_WINDOW,
          "a RAM range smaller than the window at address zero is refused");

    // One block below the minimum window size is refused even though it
    // fits the span: the size floor is PA1Q_MIN_WINDOW exactly.
    CHECK(pa1q_choose_window(0, PA1Q_MIN_WINDOW, PA1Q_MIN_WINDOW - PA1Q_BLOCK,
                             0, 0, &base) == PA1Q_ERR_WINDOW,
          "a window one block below the minimum size is refused");

    // An inverted range whose end is smaller than the window still
    // refuses: the start<end clause, not the wrapped span, rejects it.
    CHECK(pa1q_choose_window(0x100000000ull, 0x1000, PA1Q_MIN_WINDOW, 0, 0, &base) ==
              PA1Q_ERR_WINDOW,
          "an inverted range smaller than the window is refused");

    // A window starting exactly at an exclusion's end is clear of it:
    // adjacency is not overlap. With the top MIN excluded below and the
    // second MIN excluded above, the middle MIN is the exact choice.
    exclude[0].start = 3 * PA1Q_MIN_WINDOW;
    exclude[0].end = 4 * PA1Q_MIN_WINDOW;
    exclude[1].start = PA1Q_MIN_WINDOW;
    exclude[1].end = 2 * PA1Q_MIN_WINDOW;
    base = 999;
    CHECK(pa1q_choose_window(0, 4 * PA1Q_MIN_WINDOW, PA1Q_MIN_WINDOW, exclude, 2, &base) ==
              PA1Q_OK &&
          base == 2 * PA1Q_MIN_WINDOW,
          "a window starts exactly at an exclusion end without overlapping it");

    // Stepping below block zero stops: with only block zero left and it
    // excluded by overlap, the search refuses instead of wrapping.
    exclude[0].start = PA1Q_BLOCK;
    exclude[0].end = PA1Q_BLOCK + PA1Q_MIN_WINDOW;
    CHECK(pa1q_choose_window(0, PA1Q_BLOCK + PA1Q_MIN_WINDOW, PA1Q_MIN_WINDOW,
                             exclude, 1, &base) == PA1Q_ERR_WINDOW,
          "stepping below block zero stops instead of wrapping");

    // The candidate at block one steps down to base zero: stopping at
    // candidate==BLOCK (instead of below it) would refuse a window
    // that starts at the bottom of RAM. (Size is the 16 MiB minimum,
    // eight blocks; RAM is three window sizes.)
    exclude[0].start = PA1Q_MIN_WINDOW;
    exclude[0].end = 3 * PA1Q_MIN_WINDOW;
    base = 999;
    CHECK(pa1q_choose_window(0, 3 * PA1Q_MIN_WINDOW, PA1Q_MIN_WINDOW, exclude, 1, &base) ==
              PA1Q_OK &&
          base == 0,
          "the search steps down to a window at base zero");

    // Steps are whole blocks: with the top window holding a one-page
    // exclusion at its end, the first step down (one whole block, not
    // a page) already clears it, so the chosen base is top-BLOCK; a
    // page step would clear one page below the top instead.
    exclude[0].start = 4 * PA1Q_MIN_WINDOW - PA1Q_PAGE;
    exclude[0].end = 4 * PA1Q_MIN_WINDOW;
    exclude[1].start = 2 * PA1Q_MIN_WINDOW;
    exclude[1].end = 2 * PA1Q_MIN_WINDOW + PA1Q_PAGE;
    base = 0;
    CHECK(pa1q_choose_window(0, 4 * PA1Q_MIN_WINDOW, PA1Q_MIN_WINDOW, exclude, 2, &base) ==
              PA1Q_OK &&
          base == 3 * PA1Q_MIN_WINDOW - PA1Q_BLOCK,
          "the search steps down in whole blocks to the first clear candidate");
}

// The late load does not ask for "a 256 MiB window"; it splits each live bank
// around the reserved-memory children and takes the largest hole. These are the
// shapes that rule has to get right, including the phone's own 192 MiB bank.
static void check_gaps(void) {
    struct pa1q_exclude exclude[PA1Q_MAX_EXCLUDE + 1];
    struct pa1q_gap gaps[PA1Q_MAX_EXCLUDE + 1];
    uint32_t count;

    // A count without the array is a caller bug, refused as zero gaps
    // instead of dereferencing exclude[0].
    CHECK(pa1q_gaps(0x80000000ull, 0x380000000ull, 0, 1, gaps, 8) == 0,
          "a null exclude array with a nonzero count yields no gaps");

    // No exclusions: the whole bank is one hole, aligned inward.
    count = pa1q_gaps(0x80000000ull, 0x380000000ull, 0, 0, gaps, 8);
    CHECK(count == 1, "a bank with no exclusions is one gap");
    CHECK(gaps[0].start == 0x80000000ull && gaps[0].end == 0x380000000ull,
          "the whole bank is the gap");

    // The phone's 192 MiB bank: trust_ui_vm at its base, the splash carveout in
    // the middle, llcc_lpi past the top. The 76 MiB run between the VM and the
    // splash is the one the 256 MiB rule could never see.
    exclude[0].start = 0xf3800000ull; // trust_ui_vm
    exclude[0].end = 0xf7c00000ull;
    exclude[1].start = 0xfc800000ull; // cont_splash_region
    exclude[1].end = 0xff300000ull;
    exclude[2].start = 0xff800000ull; // llcc_lpi, outside the bank
    exclude[2].end = 0x100000000ull;
    count = pa1q_gaps(0xf3800000ull, 0xff800000ull, exclude, 3, gaps, 8);
    CHECK(count == 2, "the phone's bank leaves two holes");
    CHECK(gaps[0].start == 0xf7c00000ull && gaps[0].end == 0xfc800000ull,
          "the 76 MiB hole sits between the VM and the splash");
    CHECK(gaps[0].end - gaps[0].start == 0x4c00000ull, "the hole is 76 MiB");
    CHECK(gaps[1].start == 0xff400000ull && gaps[1].end == 0xff800000ull,
          "the 4 MiB tail after the splash is a hole too");
    CHECK(gaps[0].start >= exclude[0].end && gaps[0].end <= exclude[1].start,
          "the large hole clears both neighbours");

    // Overlapping and unsorted exclusions are merged, not double-counted.
    exclude[0].start = 0x6000000ull;
    exclude[0].end = 0xa000000ull;
    exclude[1].start = 0x4000000ull;
    exclude[1].end = 0x8000000ull;
    count = pa1q_gaps(0, 0x10000000ull, exclude, 2, gaps, 8);
    CHECK(count == 2, "overlapping exclusions leave two gaps");
    CHECK(gaps[0].start == 0 && gaps[0].end == 0x4000000ull, "the first gap");
    CHECK(gaps[1].start == 0xa000000ull && gaps[1].end == 0x10000000ull, "the second gap");

    // Three exclusions inserted in descending order: the insertion sort must
    // shift by more than one (an `if` instead of the `while` would leave the
    // first two swapped and invent a gap inside the middle exclusion).
    exclude[0].start = 0x8000000ull;
    exclude[0].end = 0x9000000ull;
    exclude[1].start = 0x4000000ull;
    exclude[1].end = 0x5000000ull;
    exclude[2].start = 0x2000000ull;
    exclude[2].end = 0x3000000ull;
    count = pa1q_gaps(0, 0x10000000ull, exclude, 3, gaps, 8);
    CHECK(count == 4, "descending exclusions leave four gaps");
    CHECK(gaps[0].start == 0 && gaps[0].end == 0x2000000ull, "descending: first gap");
    CHECK(gaps[1].start == 0x3000000ull && gaps[1].end == 0x4000000ull, "descending: second gap");
    CHECK(gaps[2].start == 0x5000000ull && gaps[2].end == 0x8000000ull, "descending: third gap");
    CHECK(gaps[3].start == 0x9000000ull && gaps[3].end == 0x10000000ull, "descending: fourth gap");

    // A contained exclusion must not move the cursor backwards: the outer
    // exclusion's end wins, and no gap is emitted inside it. (Unconditional
    // cursor = sorted.end would re-open the outer range's tail as a gap.)
    exclude[0].start = 0x2000000ull;
    exclude[0].end = 0x8000000ull;
    exclude[1].start = 0x4000000ull;
    exclude[1].end = 0x5000000ull;
    count = pa1q_gaps(0, 0x10000000ull, exclude, 2, gaps, 8);
    CHECK(count == 2, "a contained exclusion leaves two gaps");
    CHECK(gaps[0].start == 0 && gaps[0].end == 0x2000000ull, "contained: first gap");
    CHECK(gaps[1].start == 0x8000000ull && gaps[1].end == 0x10000000ull, "contained: second gap");

    // Round-20: equal-start exclusions keep the larger first, so the
    // one gap starts at the larger exclusion's end, not inside it.
    exclude[0].start = 0;
    exclude[0].end = 0x800000ull;
    exclude[1].start = 0;
    exclude[1].end = 0x200000ull;
    count = pa1q_gaps(0, 0x1000000ull, exclude, 2, gaps, 8);
    CHECK(count == 1 && gaps[0].start == 0x800000ull &&
          gaps[0].end == 0x1000000ull,
          "equal-start exclusions leave the gap past the larger one");

    // Empty and inverted exclusions are skipped, not sorted into the walk.
    exclude[0].start = 0x4000000ull;
    exclude[0].end = 0x4000000ull;
    exclude[1].start = 0x6000000ull;
    exclude[1].end = 0x5000000ull;
    count = pa1q_gaps(0, 0x10000000ull, exclude, 2, gaps, 8);
    CHECK(count == 1 && gaps[0].start == 0 && gaps[0].end == 0x10000000ull,
          "empty and inverted exclusions leave the whole bank");

    // Exclusions outside [low, high) are clipped away, and an unaligned bank
    // is trimmed inward to whole 2 MiB blocks.
    exclude[0].start = 0;
    exclude[0].end = 0x1000ull;
    exclude[1].start = 0x20000000ull;
    exclude[1].end = 0x30000000ull;
    count = pa1q_gaps(0x1000ull, 0x1fffffffull, exclude, 2, gaps, 8);
    CHECK(count == 1, "clipped exclusions leave one gap");
    CHECK(gaps[0].start == 0x200000ull && gaps[0].end == 0x1fe00000ull,
          "the gap is aligned inward");

    // An exclusion ending one byte into a block: the next gap starts at
    // the following block boundary, never back inside the exclusion tail.
    exclude[0].start = 0;
    exclude[0].end = PA1Q_BLOCK + 1;
    count = pa1q_gaps(0, 0x10000000ull, exclude, 1, gaps, 8);
    CHECK(count == 1 && gaps[0].start == 2 * PA1Q_BLOCK &&
          gaps[0].end == 0x10000000ull,
          "a gap after a sub-page exclusion tail starts at the next block");

    // A hole smaller than one block is not a gap.
    CHECK(pa1q_gaps(0x1000ull, 0x1fffffull, 0, 0, gaps, 8) == 0,
          "a sub-block bank is not a gap");
    CHECK(pa1q_gaps(0x200000ull, 0x200000ull, 0, 0, gaps, 8) == 0,
          "an empty bank is not a gap");
    // At the top of the address space the aligned-up cursor used to wrap
    // to 0 and emit a gap from the bottom; a bank starting inside the
    // last block has no aligned window, one ending there keeps its last
    // full block.
    CHECK(pa1q_gaps(0xfffffffffffff000ull, ~(uint64_t)0, 0, 0, gaps, 8) == 0,
          "a bank inside the last block is not a gap");
    count = pa1q_gaps(0xffffffffffc00000ull, ~(uint64_t)0, 0, 0, gaps, 8);
    CHECK(count == 1 && gaps[0].start == 0xffffffffffc00000ull &&
          gaps[0].end == (~(uint64_t)0 & ~(PA1Q_BLOCK - 1)),
          "the last full block at the top of memory is a gap");
    // The saturation boundary itself: a cursor one past the threshold
    // must not wrap to a bottom-of-space gap, with or without an
    // exclusion ending at the very top driving the cursor there.
    CHECK(pa1q_gaps(~(uint64_t)0 - (PA1Q_BLOCK - 1) + 1, ~(uint64_t)0, 0, 0,
                    gaps, 8) == 0,
          "a bank starting one past the saturation threshold is not a gap");
    exclude[0].start = 0;
    exclude[0].end = ~(uint64_t)0 - (PA1Q_BLOCK - 1) + 1;
    CHECK(pa1q_gaps(0, ~(uint64_t)0, exclude, 1, gaps, 8) == 0,
          "an exclusion ending at the top leaves no wrapped gap");

    // Output is capped and bad input is refused.
    count = pa1q_gaps(0, 0x10000000ull, 0, 0, gaps, 0);
    CHECK(count == 0, "a zero-capacity output writes nothing");
    CHECK(pa1q_gaps(0, 0x10000000ull, 0, 0, 0, 8) == 0, "a null output is refused");
    CHECK(pa1q_gaps(0, 0x10000000ull, 0, PA1Q_MAX_EXCLUDE + 1, gaps, 8) == 0,
          "too many exclusions are refused");

    // The largest hole in the phone's bank holds the measured claim.
    {
        uint64_t need = pa1q_window_need(19988480);
        uint64_t largest = 0;
        uint32_t index;

        exclude[0].start = 0xf3800000ull;
        exclude[0].end = 0xf7c00000ull;
        exclude[1].start = 0xfc800000ull;
        exclude[1].end = 0xff300000ull;
        exclude[2].start = 0xff800000ull;
        exclude[2].end = 0x100000000ull;
        count = pa1q_gaps(0xf3800000ull, 0xff800000ull, exclude, 3, gaps, 8);
        for (index = 0; index < count; index++) {
            uint64_t bytes = gaps[index].end - gaps[index].start;

            if (bytes > largest) { largest = bytes; }
        }
        CHECK(largest >= need, "the phone's bank holds the measured claim");
    }

    // The live Sun tree has dozens of children. The sort buffer must hold the
    // whole tracked set, and one more must be refused rather than dropped: a
    // dropped exclusion is a window placed over somebody else's memory.
    {
        uint32_t index;
        uint64_t high = 0x40000000ull + (uint64_t)PA1Q_MAX_EXCLUDE * PA1Q_BLOCK * 2;

        for (index = 0; index < PA1Q_MAX_EXCLUDE; index++) {
            exclude[index].start = 0x40000000ull + (uint64_t)index * PA1Q_BLOCK * 2;
            exclude[index].end = exclude[index].start + PA1Q_BLOCK;
        }
        CHECK(pa1q_gaps(0x40000000ull, high, exclude, PA1Q_MAX_EXCLUDE, gaps, 8) == 8,
              "a full exclusion table fills the output cap");
        CHECK(gaps[0].start == 0x40200000ull && gaps[0].end == 0x40400000ull,
              "a full exclusion table: first gap contents");
        CHECK(gaps[7].start == 0x41E00000ull && gaps[7].end == 0x42000000ull,
              "a full exclusion table: eighth gap contents");
        // Uncapped, every exclusion leaves its hole: dropping the tail
        // exclusions would pass the capped checks above unchanged.
        CHECK(pa1q_gaps(0x40000000ull, high, exclude, PA1Q_MAX_EXCLUDE,
                        gaps, PA1Q_MAX_EXCLUDE + 1) == PA1Q_MAX_EXCLUDE,
              "a full exclusion table yields one gap per exclusion");
        CHECK(gaps[PA1Q_MAX_EXCLUDE - 1].start ==
                  0x40000000ull + (uint64_t)(PA1Q_MAX_EXCLUDE - 1) * PA1Q_BLOCK * 2 + PA1Q_BLOCK &&
              gaps[PA1Q_MAX_EXCLUDE - 1].end == high,
              "a full exclusion table: last gap contents");
        CHECK(pa1q_gaps(0x40000000ull, high, exclude, PA1Q_MAX_EXCLUDE + 1, gaps, 8) == 0,
              "more exclusions than the table holds are refused");
    }
}

// One executable segment at `base`, entry at its start. layout_check
// reads only the header, so the segment bytes need no fill.
static void build_one_segment(uint8_t *image, uint64_t base) {
    uint8_t *threads;

    memset(image, 0, IMAGE_SIZE);
    put32(image + 0x00, 0xfeedfacf);
    put32(image + 0x04, 0x0100000c);
    put32(image + 0x0c, 2);
    put32(image + 0x10, 2);
    put32(image + 0x14, 72 + 288);
    segment(image + 32, "__TEXT", base, 0x1000, 0, 0x1000, 5);
    threads = image + 32 + 72;
    memset(threads, 0, 288);
    put32(threads + 0x00, 5);
    put32(threads + 0x04, 288);
    put32(threads + 0x08, 6);
    put32(threads + 0x0c, 68);
    put64(threads + 272, base);
}

int main(void) {
    static uint8_t image[IMAGE_SIZE];
    static uint8_t big_image[0x20000];
    struct adt_builder adt;
    uint8_t *window;
    uint64_t adt_size;
    uint32_t ramdisk[1024]; // 4 KiB, not a multiple of the page for the test
    uint32_t trust[512];    // 2 KiB
    uint64_t video[6] = {0x47000000, 1, 4320, 1080, 2340, 32};
    // Round-14: the expectation is a separate literal, so editing the
    // input array above cannot move the goalposts with it.
    static const uint64_t want_video[6] = {0x47000000, 1, 4320, 1080, 2340, 32};
    const char *command_line = "-v serial=0 debug=0x14e";
    const uint64_t window_base = 0x48000000;
    struct pa1q_window layout;
    struct pa1q_kernel kernel;
    int status;

    memset(ramdisk, 0x5a, sizeof(ramdisk));
    memset(trust, 0x3c, sizeof(trust));
    // Round-14: the two fixtures must differ, or a swap between them
    // is invisible to every memcmp below.
    CHECK(memcmp(ramdisk, trust, sizeof(trust)) != 0,
          "the ramdisk and trust fixtures differ");

    // A good image, parsed.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    status = pa1q_parse_kernel(image, IMAGE_SIZE, &kernel);
    CHECK(status == PA1Q_OK, "a good Mach-O parses");
    CHECK(kernel.count == 3, "three segments");
    CHECK(kernel.base == TEXT_VMADDR, "base is __TEXT");
    CHECK(kernel.end == LINK_VMADDR + LINK_VMSIZE, "end is the last segment");
    CHECK(kernel.entry == ENTRY_VMADDR, "entry is LC_UNIXTHREAD's pc");

    // Round-4: the base segment must carry the header from file offset 0;
    // XNU reads flags/load commands at the link address (start.s), so a
    // payload segment at the base would put non-header bytes there.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 32 + 0x28, 0x1000);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
          "a base segment not starting at file offset 0 is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);

    // The layout.
    adt_size = build_adt(&adt);
    window = malloc(PA1Q_DEFAULT_WINDOW);
    if (window == 0) { printf("FAIL: no window\n"); return 1; }
    // Poison the whole window: a fresh malloc is zero pages, which would let
    // a dropped zero() (or a copy of vmsize instead of filesize) pass. Every
    // byte the layout does not write must come back zero.
    memset(window, 0xa5, PA1Q_DEFAULT_WINDOW);
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                         (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                         video, command_line, window, &layout);
    CHECK(status == PA1Q_OK, "the window lays out");
    if (status != PA1Q_OK) {
        printf("FAIL: layout status %d\n", status);
        free(window);
        return 1;
    }

    // Round-17: only the used prefix is zeroed, not the whole
    // window: poison at and past the used end must survive.
    CHECK(window[layout.used] == 0xa5 &&
          window[layout.window_size - 1] == 0xa5,
          "only the used prefix of the window is zeroed");

    const uint64_t phys_base = window_base + (TEXT_VMADDR & (PA1Q_BLOCK - 1));
    uint64_t expect_args = align_up(phys_base + (kernel.end - kernel.base), 16384);
    uint64_t expect_tree = expect_args + PA1Q_PAGE;
    uint64_t expect_ramdisk = align_up(expect_tree + adt_size, PA1Q_PAGE);
    uint64_t expect_ramdisk_bytes = align_up(sizeof(ramdisk), PA1Q_PAGE);
    uint64_t expect_trust = expect_ramdisk + expect_ramdisk_bytes;
    uint64_t expect_used = align_up(expect_trust + sizeof(trust), 16384) - window_base;

    // The injector claims pa1q_window_need(used) bytes: whole pageblocks, with
    // one page above the layout for the stub. alloc_contig_range() isolates at
    // pageblock granularity, so a 16 KiB-rounded claim would leave the last
    // pageblock's tail unchecked.
    {
        uint64_t need = pa1q_window_need(expect_used);
        uint64_t used;

        CHECK(need != 0, "the claim size is representable");
        CHECK(need % PA1Q_BLOCK == 0, "the claim is pageblock aligned");
        CHECK(need >= expect_used + PA1Q_PAGE, "the claim holds the layout plus one page");
        CHECK(need - PA1Q_PAGE >= expect_used, "the stub page is above the layout");
        CHECK(need < expect_used + PA1Q_PAGE + PA1Q_BLOCK,
              "the claim is the smallest pageblock run that fits");
        CHECK(need <= PA1Q_DEFAULT_WINDOW, "the claim fits the window");

        for (used = 0; used < 4 * PA1Q_BLOCK; used += PA1Q_PAGE) {
            uint64_t value = pa1q_window_need(used);

            CHECK(value % PA1Q_BLOCK == 0, "every claim is pageblock aligned");
            CHECK(value >= used + PA1Q_PAGE, "every claim holds one page above the layout");
            CHECK(value - PA1Q_PAGE >= used, "every stub page is above the layout");
            CHECK(value < used + PA1Q_PAGE + PA1Q_BLOCK, "every claim is minimal");
        }
        CHECK(pa1q_window_need(~(uint64_t)0) == 0, "an unrepresentable claim is refused");
        CHECK(pa1q_window_need(~(uint64_t)0 - PA1Q_PAGE - (PA1Q_BLOCK - 1)) ==
                  (~(uint64_t)0 & ~(PA1Q_BLOCK - 1)),
              "the largest representable claim is accepted and exact");

        // The phone's rehearsal measured `used 19988480` (0x1310000): ten
        // pageblocks are needed, and the stub lands at 0x13ff000.
        CHECK(pa1q_window_need(19988480) == 20 * 1024 * 1024,
              "the real layout needs ten pageblocks");
        CHECK(pa1q_window_need(19988480) - PA1Q_PAGE == 0x13ff000ull,
              "the real stub page is the last page of the claim");

        // A layout that fills the window up to the reserved block still claims
        // at most the window: need == size is allowed, need > size is not.
        CHECK(pa1q_window_need(PA1Q_DEFAULT_WINDOW - PA1Q_BLOCK) == PA1Q_DEFAULT_WINDOW,
              "a full layout claims the whole window");
    }

    CHECK(layout.physical_base == window_base, "physical base");
    CHECK(layout.phys_base == phys_base, "the kernel sits at the link offset into the window");
    CHECK((layout.phys_base & (PA1Q_BLOCK - 1)) == (TEXT_VMADDR & (PA1Q_BLOCK - 1)),
          "physBase agrees with virtBase below 2 MiB");
    CHECK(layout.link_base == TEXT_VMADDR, "link base is __TEXT");
    CHECK(layout.window_size == PA1Q_DEFAULT_WINDOW, "window size from the ADT");
    CHECK(layout.args == expect_args, "args are 16 KiB aligned after the segments");
    CHECK(layout.args % 16384 == 0, "args really are on a 16 KiB boundary");
    CHECK(layout.tree == expect_tree, "the tree is one page after the args");
    CHECK(layout.ramdisk == expect_ramdisk, "the ramdisk is page aligned after the tree");
    CHECK(layout.ramdisk_size == expect_ramdisk_bytes, "the ramdisk is page padded");
    CHECK(layout.trust == expect_trust, "the trust cache follows the ramdisk");
    CHECK(layout.trust_size == sizeof(trust),
          "the trust size stays raw, not the ramdisk size");
    CHECK(layout.used == expect_used, "used is 16 KiB aligned");
    // A ramdisk-only tree (no trust cache declared, trust size 0) still
    // patches and copies the ramdisk: the ramdisk pair in the copied tree
    // names the placement and the window holds the ramdisk bytes.
    {
        struct adt_builder variant;
        struct pa1q_window rd_layout;
        uint64_t variant_size = build_adt_ex(&variant, 1, 0, 0, 1);
        uint8_t *window2 = malloc(PA1Q_DEFAULT_WINDOW);
        uint64_t pair_addr = 0;
        uint64_t pair_bytes = 0;

        CHECK(window2 != NULL, "allocate the ramdisk-only window");
        if (window2 != NULL) {
            memset(window2, 0xa5, PA1Q_DEFAULT_WINDOW);
            CHECK(pa1q_layout(image, IMAGE_SIZE, variant.bytes, variant_size,
                              (uint8_t *)ramdisk, sizeof(ramdisk),
                              NULL, 0, window_base,
                              PA1Q_DEFAULT_WINDOW, video, command_line,
                              window2, &rd_layout) == PA1Q_OK,
                  "a ramdisk-only layout lays out");
            CHECK(rd_layout.ramdisk != 0 && rd_layout.trust == 0,
                  "a ramdisk-only layout places no trust cache");
            memcpy(&pair_addr,
                   window2 + (rd_layout.tree - window_base) + variant.ramdisk_offset, 8);
            memcpy(&pair_bytes,
                   window2 + (rd_layout.tree - window_base) + variant.ramdisk_offset + 8, 8);
            CHECK(pair_addr == rd_layout.ramdisk &&
                  pair_bytes == rd_layout.ramdisk_size,
                  "the ramdisk-only tree pair names the placement");
            CHECK(memcmp(window2 + (rd_layout.ramdisk - window_base),
                         ramdisk, sizeof(ramdisk)) == 0,
                  "the ramdisk-only window holds the ramdisk bytes");
            free(window2);
        }
    }
    CHECK(layout.tree_size == adt_size, "the layout reports the tree size");
    {
        uint64_t check_used = 0;
        uint64_t check_phys = 0;

        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &check_used, &check_phys) == PA1Q_OK,
              "the layout check accepts the same inputs");
        CHECK(check_used == expect_used, "the layout check agrees on used");
        CHECK(check_phys == phys_base, "the layout check agrees on physBase");
        check_used = 0;
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &check_used, 0) == PA1Q_OK &&
              check_used == expect_used,
              "the layout check accepts a null physBase output");
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                0, &check_phys) == PA1Q_ERR_WINDOW,
              "the layout check refuses a null used output");
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                0, window_base,
                                &check_used, &check_phys) == PA1Q_OK &&
              check_used == expect_used && check_phys == phys_base,
              "a zero window size substitutes the declared window");
    }
    {
        // The injector calls pa1q_layout_check() with only the Mach-O header
        // in memory. Put that header at the end of a mapping with a PROT_NONE
        // page behind it, so a read of a segment byte is a fault rather than a
        // lucky read of adjacent memory.
        uint64_t header_len = 32 + get32(image + 20);
        size_t page = (size_t)sysconf(_SC_PAGESIZE);
        size_t span;
        uint8_t *guard;
        uint64_t used = 0;
        uint64_t phys = 0;

        if (page == 0) { page = 4096; }
        span = (size_t)((header_len + page - 1) / page) * page;
        guard = mmap(NULL, span + page, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        CHECK(guard != MAP_FAILED, "the header guard maps");
        if (guard != MAP_FAILED) {
            memcpy(guard + (span - header_len), image, (size_t)header_len);
            CHECK(mprotect(guard + span, page, PROT_NONE) == 0,
                  "the guard page is protected");
            CHECK(pa1q_layout_check(guard + (span - header_len), IMAGE_SIZE,
                                    adt.bytes, adt_size, sizeof(ramdisk),
                                    sizeof(trust), PA1Q_DEFAULT_WINDOW,
                                    window_base, &used, &phys) == PA1Q_OK,
                  "the check needs only the Mach-O header");
            CHECK(used == expect_used, "the header-only check agrees on used");
            CHECK(phys == phys_base, "the header-only check agrees on physBase");
            munmap(guard, span + page);
        }
    }
    CHECK(layout.entry == phys_base + 0x800, "the physical entry");
    CHECK(layout.device_tree == TEXT_VMADDR + (expect_tree - phys_base), "the virtual tree address");

    // Segment bytes: the kernel is copied `offset` bytes into the window.
    CHECK(memcmp(window + (phys_base - window_base), image + TEXT_FILEOFF, TEXT_FILESIZE) == 0,
          "__TEXT copied");
    CHECK(memcmp(window + (phys_base - window_base) + (DATA_VMADDR - TEXT_VMADDR),
                 image + DATA_FILEOFF, DATA_FILESIZE) == 0, "__DATA copied");
    // Round-44: the segment copy loop must reach the last stored
    // segment. Swap DATA and LINKEDIT so DATA is stored last; a
    // loop stopping one short leaves its file bytes zeroed.
    {
        uint8_t segswap[72];

        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
        memcpy(segswap, image + 104, 72);
        memcpy(image + 104, image + 176, 72);
        memcpy(image + 176, segswap, 72);
        memset(window, 0xa5, PA1Q_DEFAULT_WINDOW);
        status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), window_base,
                             PA1Q_DEFAULT_WINDOW, video, command_line,
                             window, &layout);
        CHECK(status == PA1Q_OK &&
              memcmp(window + (phys_base - window_base) + (DATA_VMADDR - TEXT_VMADDR),
                     image + DATA_FILEOFF, DATA_FILESIZE) == 0,
              "the last stored segment's file bytes are copied");
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    }
    // The poison pins the writes the memcmps above cannot see: the padding
    // below physBase, both segments' BSS tails (vmsize past filesize), the
    // fileless LINKEDIT span, and the gap between the last segment and args.
    {
        uint64_t bad = 0;
        uint64_t at;

        for (at = 0; at < phys_base - window_base; at++) {
            if (window[at] != 0) { bad++; }
        }
        CHECK(bad == 0, "the padding below physBase is zeroed");
        bad = 0;
        for (at = TEXT_FILESIZE; at < TEXT_VMSIZE; at++) {
            if (window[(phys_base - window_base) + at] != 0) { bad++; }
        }
        CHECK(bad == 0, "__TEXT BSS tail is zeroed, not copied");
        bad = 0;
        for (at = DATA_FILESIZE; at < DATA_VMSIZE; at++) {
            if (window[(phys_base - window_base) + (DATA_VMADDR - TEXT_VMADDR) + at] != 0) { bad++; }
        }
        CHECK(bad == 0, "__DATA BSS tail is zeroed, not copied");
        bad = 0;
        for (at = 0; at < LINK_VMSIZE; at++) {
            if (window[(phys_base - window_base) + (LINK_VMADDR - TEXT_VMADDR) + at] != 0) { bad++; }
        }
        CHECK(bad == 0, "the fileless LINKEDIT span is zeroed");
        bad = 0;
        for (at = phys_base + (LINK_VMADDR - TEXT_VMADDR) + LINK_VMSIZE;
             at < layout.args; at++) {
            if (window[at - window_base] != 0) { bad++; }
        }
        CHECK(bad == 0, "the gap between the last segment and boot_args is zeroed");
        bad = 0;
        for (at = layout.args + 0x480; at < layout.args + PA1Q_PAGE; at++) {
            if (window[at - window_base] != 0) { bad++; }
        }
        CHECK(bad == 0, "boot_args tail past the written words is zeroed");
        bad = 0;
        for (at = expect_trust + sizeof(trust); at < window_base + expect_used; at++) {
            if (window[at - window_base] != 0) { bad++; }
        }
        CHECK(bad == 0, "the last used page past the trust cache is zeroed");
    }

    // boot_args.
    const uint8_t *args = window + (layout.args - window_base);
    CHECK(get32(args + 0x00) == 0x00020002 && get32(args + 0x04) == 0, "revision and version 2");
    CHECK(get64(args + 0x08) == TEXT_VMADDR, "VirtualBase");
    CHECK(get64(args + 0x10) == phys_base, "PhysicalBase");
    CHECK(get64(args + 0x18) == PA1Q_DEFAULT_WINDOW - (TEXT_VMADDR & (PA1Q_BLOCK - 1)),
          "MemorySize starts at the kernel, not the padding");
    CHECK(get64(args + 0x20) == window_base + expect_used, "TopOfKernelData");
    {
        uint32_t video_index;

        for (video_index = 0; video_index < 6; video_index++) {
            CHECK(get64(args + 0x28 + video_index * 8) == video[video_index],
                  "every Video word is copied from its own index");
            CHECK(get64(args + 0x28 + video_index * 8) == want_video[video_index],
                  "every Video word matches the literal expectation");
        }
    }
    CHECK(get64(args + 0x60) == layout.device_tree, "DeviceTree");
    CHECK(get32(args + 0x68) == adt_size, "DeviceTreeLength");
    CHECK(strcmp((const char *)args + 0x6c, command_line) == 0, "CommandLine");
    // Round-14: the literal, so editing command_line cannot move both sides.
    CHECK(strcmp((const char *)args + 0x6c, "-v serial=0 debug=0x14e") == 0,
          "CommandLine is the literal");
    CHECK(get64(args + 0x470) == 0, "BootFlags");
    CHECK(get64(args + 0x478) == PA1Q_DEFAULT_WINDOW, "MemorySizeActual");

    // The ADT placeholders.
    const uint8_t *tree = window + (layout.tree - window_base);
    CHECK(get64(tree + adt.ramdisk_offset) == expect_ramdisk, "ADT RAMDisk address");
    CHECK(get64(tree + adt.ramdisk_offset + 8) == expect_ramdisk_bytes, "ADT RAMDisk length");
    CHECK(get64(tree + adt.trust_offset) == expect_trust, "ADT TrustCache address");
    CHECK(get64(tree + adt.trust_offset + 8) == sizeof(trust), "ADT TrustCache length");
    CHECK(get64(tree + adt.dram_base_offset) == window_base, "ADT dram-base");
    CHECK(get64(tree + adt.dram_size_offset) == PA1Q_DEFAULT_WINDOW, "ADT dram-size");
    CHECK(memcmp(window + (expect_ramdisk - window_base), ramdisk, sizeof(ramdisk)) == 0, "ramdisk bytes");
    CHECK(memcmp(window + (expect_trust - window_base), trust, sizeof(trust)) == 0, "trust bytes");

    // Negative controls: each bad image must be rejected by name.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x04, 0x0100000d); // cputype
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_NOT_MACHO, "wrong cputype rejected");

    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 32 + 0x18, TEXT_VMADDR + 0x1000); // __TEXT overlaps __DATA
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_OVERLAP, "overlap rejected");

    // Page-rounded overlap: __TEXT vmsize 0x1001 ends before __DATA at
    // +0x1800 exactly, but both rounded ranges cover the same 16 KiB page.
    build_macho(image, ENTRY_VMADDR, TEXT_VMADDR + 0x1800);
    put64(image + 32 + 0x20, 0x1001);
    put64(image + 32 + 0x30, 0x1000);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_OVERLAP,
          "a same-page overlap is rejected");

    build_macho(image, ENTRY_VMADDR + 1, DATA_VMADDR); // entry not 4-byte aligned
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY, "unaligned entry rejected");

    // Header fields: each wrong word refuses by its own name.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x00, 0xfeedface);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_NOT_MACHO, "wrong magic rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x08, 1);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_NOT_MACHO, "wrong subtype rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x0c, 1);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_NOT_MACHO, "wrong filetype rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x18, 0x80000000u); // MH_DYLIB_IN_CACHE
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_NOT_MACHO,
          "a dyld-cache header flag is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    CHECK(pa1q_parse_kernel(image, 20, &kernel) == PA1Q_ERR_TRUNCATED, "a truncated header is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x14, IMAGE_SIZE);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS,
          "sizeofcmds past the file is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x10, 5);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS,
          "a trailing command past sizeofcmds is rejected");

    // Command lengths: below the 8-byte header, unaligned, and past the end.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 32 + 4, 4);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS, "a short command is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 32 + 4, 73);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS, "an odd command length is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 32 + 4, 72 + 72 + 72 + 288 + 8);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS, "a command past the end is rejected");

    // LC_UNIXTHREAD: wrong flavor/count, and a second well-formed one
    // appended after the real thread.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 248 + 8, 7);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY, "a wrong thread flavor is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 248 + 12, 67);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY, "a wrong thread count is rejected");
    // A second, well-formed thread command after the real one (at 248,
    // length 288): flavor/count are right, so only the duplicate clause
    // can reject it. (Rewriting the __LINKEDIT command as a thread lands
    // before the real one and pins the flavor clause instead.)
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x10, 5);
    put32(image + 0x14, 72 + 72 + 72 + 288 + 288);
    memset(image + 536, 0, 288);
    put32(image + 536 + 0, 5);
    put32(image + 536 + 4, 288);
    put32(image + 536 + 8, 6);
    put32(image + 536 + 12, 68);
    put64(image + 536 + 272, ENTRY_VMADDR);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY, "a duplicate thread command is rejected");

    // Entry placement: segment start accepts; +2, the first BSS byte, a
    // non-executable segment and the fileless tail all refuse.
    build_macho(image, TEXT_VMADDR, DATA_VMADDR);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK && kernel.entry == TEXT_VMADDR,
          "an entry at the segment start parses");
    build_macho(image, TEXT_VMADDR + 2, DATA_VMADDR);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY, "an entry two bytes in is rejected");
    build_macho(image, TEXT_VMADDR + TEXT_FILESIZE, DATA_VMADDR);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY,
          "an entry at the first BSS byte is rejected");
    build_macho(image, DATA_VMADDR + 0x100, DATA_VMADDR);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY,
          "an entry in a non-executable segment is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 32 + 0x3c, 4); // initprot execute only, no read
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY,
          "an entry in an execute-only segment is rejected");
    build_macho(image, LINK_VMADDR, DATA_VMADDR);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY,
          "an entry in the fileless tail is rejected");
    // An unaligned base refuses even with the entry aligned inside one
    // segment: shrink __TEXT by the shift so nothing overlaps.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 32 + 0x18, TEXT_VMADDR + 0x100);
    put64(image + 32 + 0x20, TEXT_VMSIZE - 0x1000);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY, "an unaligned base is rejected");

    // Null parse arguments refuse as truncated, not dereferenced.
    CHECK(pa1q_parse_kernel(0, IMAGE_SIZE, &kernel) == PA1Q_ERR_TRUNCATED,
          "a null image is rejected");
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, 0) == PA1Q_ERR_TRUNCATED,
          "a null kernel output is rejected");

    // sizeofcmds exactly filling the file accepts (the guard is `>`, not
    // `>=`): a one-segment image whose commands end at the last byte.
    // One byte less of file refuses.
    {
        uint8_t *threads;

        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 2);
        put32(image + 0x14, 72 + 288);
        segment(image + 32, "__TEXT", TEXT_VMADDR, 0x1000, 0, 360, 5);
        threads = image + 32 + 72;
        memset(threads, 0, 288);
        put32(threads + 0x00, 5);
        put32(threads + 0x04, 288);
        put32(threads + 0x08, 6);
        put32(threads + 0x0c, 68);
        put64(threads + 272, TEXT_VMADDR);
        CHECK(pa1q_parse_kernel(image, 32 + 72 + 288, &kernel) == PA1Q_OK,
              "sizeofcmds filling the file exactly accepts");
        CHECK(pa1q_parse_kernel(image, 31 + 72 + 288, &kernel) == PA1Q_ERR_COMMANDS,
              "sizeofcmds one byte past the file is rejected");
        CHECK(pa1q_parse_kernel(image, 31, &kernel) == PA1Q_ERR_TRUNCATED,
              "a 31-byte kernel image is truncated");
    }

    // A zero command length refuses as COMMANDS (the length<8 clause, not
    // the segment clause a zero-length segment would fall into).
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 32 + 4, 0);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS,
          "a zero-length command is rejected");

    // An unknown command with an unaligned length after the real commands
    // refuses: the alignment clause alone can reject it (skipping it would
    // still land exactly on the end and parse).
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x10, 5);
    put32(image + 0x14, 72 + 72 + 72 + 288 + 9);
    memset(image + 536, 0, 16);
    put32(image + 536 + 0, 0x99);
    put32(image + 536 + 4, 9);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS,
          "an unaligned unknown command length is rejected");

    // A segment command claiming bytes past sizeofcmds refuses before it
    // is stored: the count stays at the three real segments.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x10, 5);
    put32(image + 0x14, 72 + 72 + 72 + 288 + 8);
    segment(image + 536, "__DATA", TEXT_VMADDR + 0x20000, 0x1000, 0, 0, 1);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS &&
          kernel.count == 3,
          "a segment command overshooting sizeofcmds is rejected before it is stored");

    // Fewer than 8 bytes of commands left refuses without reading the
    // would-be header past the image: the image ends at a PROT_NONE page.
    {
        size_t page = (size_t)sysconf(_SC_PAGESIZE);
        const uint64_t img_size = 32 + 72 + 72 + 72 + 288 + 4;
        uint8_t *map;
        uint8_t *g;

        if (page == 0) { page = 4096; }
        map = mmap(NULL, page * 2, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        CHECK(map != MAP_FAILED, "the short-commands guard maps");
        if (map != MAP_FAILED) {
            g = map + (page - img_size);
            memset(g, 0, (size_t)img_size);
            put32(g + 0x00, 0xfeedfacf);
            put32(g + 0x04, 0x0100000c);
            put32(g + 0x0c, 2);
            put32(g + 0x10, 5);
            put32(g + 0x14, 72 + 72 + 72 + 288 + 4);
            segment(g + 32, "__TEXT", TEXT_VMADDR, 0x8000, 0, 0x100, 5);
            segment(g + 104, "__DATA", TEXT_VMADDR + 0x10000, 0x8000, 0x100, 0x100, 3);
            segment(g + 176, "__LINKEDIT", TEXT_VMADDR + 0x18000, 0x8000, 0x100, 0x100, 1);
            memset(g + 248, 0, 288);
            put32(g + 248 + 0, 5);
            put32(g + 248 + 4, 288);
            put32(g + 248 + 8, 6);
            put32(g + 248 + 12, 68);
            put64(g + 248 + 272, TEXT_VMADDR + 0x10);
            CHECK(mprotect(map + page, page, PROT_NONE) == 0,
                  "the short-commands guard page is protected");
            CHECK(pa1q_parse_kernel(g, img_size, &kernel) == PA1Q_ERR_COMMANDS,
                  "fewer than 8 bytes of commands left is rejected without reading past");
            munmap(map, page * 2);
        }
    }

    // A segment command shorter than LC_SEGMENT_64 refuses as SEGMENT,
    // and a section count that does not fit the command refuses too.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 32 + 4, 64);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
          "a segment command shorter than 72 bytes is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 32 + 64, 1);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
          "a section past a 72-byte segment command is rejected");

    // Exactly one section fits a 152-byte segment command and parses.
    {
        uint8_t *threads;

        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 2);
        put32(image + 0x14, 152 + 288);
        segment(image + 32, "__TEXT", TEXT_VMADDR, TEXT_VMSIZE, TEXT_FILEOFF, TEXT_FILESIZE, 5);
        put32(image + 32 + 4, 152);
        put32(image + 32 + 64, 1);
        threads = image + 32 + 152;
        memset(threads, 0, 288);
        put32(threads + 0x00, 5);
        put32(threads + 0x04, 288);
        put32(threads + 0x08, 6);
        put32(threads + 0x0c, 68);
        put64(threads + 272, ENTRY_VMADDR);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK,
              "a segment with exactly one section fits its command length");
    }

    // A thread command of the wrong length refuses as ENTRY (not the
    // COMMANDS a misaligned walk would produce without the length clause).
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 248 + 4, 280);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY,
          "a thread command of the wrong length is rejected");

    // Round-48: an oversized thread command refuses the same way;
    // the exact 288 clause, not a floor, guards the entry word.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x14, 72 + 72 + 72 + 288 + 8);
    put32(image + 248 + 4, 296);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY,
          "an oversized LC_UNIXTHREAD is rejected");

    // sizeofcmds extending past the last consumed command refuses: only
    // the offset==end clause can reject it (every command parsed clean).
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 0x14, 72 + 72 + 72 + 288 + 8);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS,
          "sizeofcmds trailing past the last command is rejected");

    // No thread command at all, and a thread with no segments, both
    // refuse as COMMANDS (the entry/count clauses, ahead of ENTRY).
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put32(image + 248, 0x99);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS,
          "an image with no entry command is rejected");
    {
        uint8_t *threads;

        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 1);
        put32(image + 0x14, 288);
        threads = image + 32;
        memset(threads, 0, 288);
        put32(threads + 0x00, 5);
        put32(threads + 0x04, 288);
        put32(threads + 0x08, 6);
        put32(threads + 0x0c, 68);
        put64(threads + 272, TEXT_VMADDR);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS,
              "an image with an entry but no segments is rejected");
    }
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);

    // Segment guards: size past the window cap, address+size wrap, file
    // bytes past vmsize, file offset past the image.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 32 + 0x20, PA1Q_MAX_WINDOW + PA1Q_BLOCK);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT, "an oversize segment is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 32 + 0x18, ~(uint64_t)0 - 0x8000ull);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT, "a wrapping segment end is rejected");
    // Past vmsize but inside a larger image: inside IMAGE_SIZE the same
    // mutation also runs past end-of-file, and the EOF clause alone would
    // reject it with the vmsize clause deleted.
    build_macho(big_image, ENTRY_VMADDR, DATA_VMADDR);
    put64(big_image + 32 + 0x30, TEXT_VMSIZE + 0x1000);
    CHECK(pa1q_parse_kernel(big_image, sizeof(big_image), &kernel) == PA1Q_ERR_SEGMENT, "file bytes past vmsize are rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 104 + 0x28, IMAGE_SIZE + 0x1000ull);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT, "file bytes past the image are rejected");
    // Round-31: file_size alone past EOF (offset inside, size within
    // vmsize) — only the EOF clause separates this from acceptance.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 32 + 0x28, IMAGE_SIZE - 16);
    put64(image + 32 + 0x30, 32);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT, "segment file bytes past the image end are rejected");

    // __PAGEZERO (no address, no bytes) is skipped, not counted: with
    // __TEXT zeroed and __DATA made executable, the base is __DATA and
    // the count is two.
    build_macho(image, DATA_VMADDR + 0x100, DATA_VMADDR);
    put64(image + 104 + 0x28, 0); // new base segment carries the header
    put64(image + 32 + 0x18, 0);
    put64(image + 32 + 0x20, 0);
    put64(image + 32 + 0x30, 0);
    put32(image + 32 + 0x3c, 0);
    put32(image + 104 + 0x3c, 5);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK &&
          kernel.count == 2 && kernel.base == DATA_VMADDR,
          "__PAGEZERO is skipped and the base is the lowest real segment");

    // A stored segment at address zero is not __PAGEZERO: it would put
    // virtBase at 0. The entry sits inside it, so only this refusal stops it.
    build_macho(image, 0x800, DATA_VMADDR);
    put64(image + 32 + 0x18, 0);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
          "a segment at address zero is rejected");

    // A small __PAGEZERO (nonzero vmsize, no file bytes, no protection)
    // is skipped like the large one, not stored as a cheap base.
    build_macho(image, DATA_VMADDR + 0x100, DATA_VMADDR);
    put64(image + 104 + 0x28, 0); // new base segment carries the header
    put64(image + 32 + 0x18, 0);
    put64(image + 32 + 0x20, 0x1000);
    put64(image + 32 + 0x30, 0);
    put32(image + 32 + 0x3c, 0);
    put32(image + 104 + 0x3c, 5);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK &&
          kernel.count == 2 && kernel.base == DATA_VMADDR,
          "a small __PAGEZERO is skipped, not stored");

    // A zero vmsize carrying file bytes is malformed (filesize past
    // vmsize), not a PAGEZERO: skipping it would zero-fill promised bytes.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 32 + 0x20, 0);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
          "a zero-vmsize segment with file bytes is rejected");

    // Segments out of order: base is the minimum address, not segments[0].
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    {
        uint8_t swap[72];

        memcpy(swap, image + 32, 72);
        memcpy(image + 32, image + 104, 72);
        memcpy(image + 104, swap, 72);
    }
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK &&
          kernel.base == TEXT_VMADDR && kernel.end == LINK_VMADDR + LINK_VMSIZE,
          "unsorted segments still give the true base and end");

    // A zero-size segment inside __TEXT overlaps nothing.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 176 + 0x18, TEXT_VMADDR + 0x1000);
    put64(image + 176 + 0x20, 0);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK, "a zero-size segment overlaps nothing");

    // Round-23: a zero-filesize segment whose file offset sits past
    // the image end refuses (the size-minus-offset clause alone
    // would wrap and pass it); offset exactly at the end is fine.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 176 + 0x28, IMAGE_SIZE + 0x1000);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
          "a zero-filesize segment past the image end is rejected");
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 176 + 0x28, IMAGE_SIZE);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK,
          "a zero-filesize segment at the image end is accepted");

    // Non-adjacent overlap: __LINKEDIT contained inside __TEXT (segments 0
    // and 2). A neighbour-only comparison would accept it.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    put64(image + 176 + 0x18, TEXT_VMADDR + 0x2000);
    put64(image + 176 + 0x20, 0x1000);
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_OVERLAP,
          "a segment contained in a non-neighbour is rejected");

    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, 0, 0,
                         (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                         video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_ADT, "a ramdisk the ADT names but the caller lacks is rejected");
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                         0, 0, window_base, PA1Q_DEFAULT_WINDOW,
                         video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_ADT, "a trust cache the ADT names but the caller lacks is rejected");

    // The other direction: caller presents what the ADT does not name, a
    // packed ramdisk, and half a DRAM pair.
    {
        struct adt_builder variant;
        uint64_t variant_size;

        variant_size = build_adt_ex(&variant, 0, 1, 0, 1);
        CHECK(pa1q_layout(image, IMAGE_SIZE, variant.bytes, variant_size,
                          (uint8_t *)ramdisk, sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                          window_base, PA1Q_DEFAULT_WINDOW, video, command_line,
                          window, &layout) == PA1Q_ERR_ADT,
              "a ramdisk the ADT does not name is rejected");
        variant_size = build_adt_ex(&variant, 1, 0, 0, 1);
        CHECK(pa1q_layout(image, IMAGE_SIZE, variant.bytes, variant_size,
                          (uint8_t *)ramdisk, sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                          window_base, PA1Q_DEFAULT_WINDOW, video, command_line,
                          window, &layout) == PA1Q_ERR_ADT,
              "a trust cache the ADT does not name is rejected");
        variant_size = build_adt_ex(&variant, 1, 1, 1, 1);
        CHECK(pa1q_layout(image, IMAGE_SIZE, variant.bytes, variant_size,
                          (uint8_t *)ramdisk, sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                          window_base, PA1Q_DEFAULT_WINDOW, video, command_line,
                          window, &layout) == PA1Q_ERR_ADT,
              "a packed ramdisk is rejected");
        variant_size = build_adt_ex(&variant, 1, 1, 0, 0);
        CHECK(pa1q_layout(image, IMAGE_SIZE, variant.bytes, variant_size,
                          (uint8_t *)ramdisk, sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                          window_base, PA1Q_DEFAULT_WINDOW, video, command_line,
                          window, &layout) == PA1Q_ERR_ADT,
              "half a DRAM pair is rejected");
    }
    {
        struct adt_builder b;
        uint64_t win = PA1Q_DEFAULT_WINDOW;
        uint64_t zero = 0;
        uint64_t du = 0;
        uint64_t dp = 0;

        memset(&b, 0, sizeof(b));
        adt_node(&b, "device-tree", 1, 1);
        adt_node(&b, "chosen", 3, 1);
        adt_prop(&b, "darwinboot-memory-size", &win, 8);
        adt_prop(&b, "dram-size", &zero, 8);
        adt_node(&b, "memory-map", 1, 0);
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, b.bytes, b.used, 0, 0, 0,
                                window_base, &du, &dp) == PA1Q_ERR_ADT,
              "a dram-size without dram-base is rejected");
    }

    // Round-4: an ADT with no dram pair is refused like half a pair:
    // XNU panics "Unable to find 'dram-base'/'dram-size'" (arm_init.c).
    // With the pair present but no ramdisk/trust, the layout succeeds
    // with zero ramdisk/trust outputs and a zero window size takes the
    // default. Each absent-field patch guard would otherwise write at
    // offset zero of the tree.
    {
        struct adt_builder minimal;
        uint64_t minimal_size;
        uint64_t zero = 0;

        memset(&minimal, 0, sizeof(minimal));
        adt_node(&minimal, "device-tree", 1, 1);
        adt_node(&minimal, "chosen", 1, 1);
        adt_node(&minimal, "memory-map", 1, 0);
        minimal_size = minimal.used;
        status = pa1q_layout(image, IMAGE_SIZE, minimal.bytes, minimal_size, 0, 0, 0, 0,
                             window_base, PA1Q_DEFAULT_WINDOW, video, command_line,
                             window, &layout);
        CHECK(status == PA1Q_ERR_ADT, "an ADT with no dram pair is rejected");

        memset(&minimal, 0, sizeof(minimal));
        adt_node(&minimal, "device-tree", 1, 1);
        adt_node(&minimal, "chosen", 3, 1);
        adt_prop(&minimal, "dram-base", &zero, 8);
        adt_prop(&minimal, "dram-size", &zero, 8);
        adt_node(&minimal, "memory-map", 1, 0);
        minimal_size = minimal.used;
        status = pa1q_layout(image, IMAGE_SIZE, minimal.bytes, minimal_size, 0, 0, 0, 0,
                             window_base, PA1Q_DEFAULT_WINDOW, video, command_line,
                             window, &layout);
        CHECK(status == PA1Q_OK, "an ADT with a dram pair but no ramdisk/trust lays out");
        if (status == PA1Q_OK) {
            uint64_t u = 0;
            uint64_t p = 0;

            CHECK(layout.ramdisk == 0 && layout.ramdisk_size == 0 &&
                  layout.trust == 0 && layout.trust_size == 0,
                  "absent ramdisk and trust cache report zero");
            CHECK(pa1q_layout_check(image, IMAGE_SIZE, minimal.bytes, minimal_size,
                                    0, 0, 0, window_base, &u, &p) == PA1Q_OK &&
                  u == layout.used,
                  "a zero window size with no ADT size takes the default");
        }
    }


    // Pointer/size agreement and null outputs: each mismatch refuses by name
    // before any byte is copied.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, 0, sizeof(ramdisk),
                      (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                      video, command_line, window, &layout) == PA1Q_ERR_ADT,
          "a ramdisk size without a pointer is rejected");
    CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, 0,
                      (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                      video, command_line, window, &layout) == PA1Q_ERR_ADT,
          "a ramdisk pointer without a size is rejected");
    CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                      0, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                      video, command_line, window, &layout) == PA1Q_ERR_ADT,
          "a trust size without a pointer is rejected");
    // Round-22: the other direction too, against an ADT naming no
    // TrustCache: a trust pointer with size 0 refuses at the
    // agreement check itself (no later mismatch would catch it).
    {
        struct adt_builder variant;
        uint64_t variant_size = build_adt_ex(&variant, 1, 0, 0, 1);

        CHECK(pa1q_layout(image, IMAGE_SIZE, variant.bytes, variant_size,
                          (uint8_t *)ramdisk, sizeof(ramdisk),
                          (uint8_t *)trust, 0, window_base, PA1Q_DEFAULT_WINDOW,
                          video, command_line, window, &layout) == PA1Q_ERR_ADT,
              "a trust pointer without a size is rejected");
    }
    CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                      (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                      video, command_line, 0, &layout) == PA1Q_ERR_WINDOW,
          "a null window is rejected");
    CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                      (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                      NULL, command_line, window, &layout) == PA1Q_ERR_WINDOW,
          "a null video block is refused, not dereferenced after partial writes");
    CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                      (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                      video, command_line, window, 0) == PA1Q_ERR_WINDOW,
          "a null layout output is rejected");
    // A null command line is legal and writes an empty string.
    CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                      (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                      video, 0, window, &layout) == PA1Q_OK &&
          window[(layout.args - window_base) + 0x6c] == 0,
          "a null command line lays out empty");

    // A forced window off the 2 MiB grid: the stub page, the stack reservation
    // and the framebuffer exclusion are all block-sized.
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                         (uint8_t *)trust, sizeof(trust), window_base + 4096, PA1Q_DEFAULT_WINDOW,
                         video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_WINDOW, "a window that is not 2 MiB aligned is rejected");

    // A length that would wrap align_up(): without the cap the `used` check
    // passes and the copy runs past the window.
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk,
                         ~(uint64_t)0 - 4095, (uint8_t *)trust, sizeof(trust),
                         window_base, PA1Q_DEFAULT_WINDOW, video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_SPACE, "a wrapping ramdisk length is rejected");

    // boot_args deviceTreeLength is uint32_t: a tree past 4 GiB must be
    // refused, not written into the window with a truncated length.
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, 0x100000000ull, (uint8_t *)ramdisk,
                         sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                         window_base, PA1Q_DEFAULT_WINDOW, video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_SPACE, "an ADT past the 32-bit DeviceTreeLength is rejected");

    // More segments than the table holds refuses, not overflows.
    {
        uint32_t index;

        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, PA1Q_MAX_SEGMENTS + 2);
        put32(image + 0x14, (PA1Q_MAX_SEGMENTS + 1) * 72 + 288);
        for (index = 0; index < PA1Q_MAX_SEGMENTS + 1; index++) {
            segment(image + 32 + index * 72, "__TEXT", TEXT_VMADDR + index * 0x1000ull,
                    0x1000, 0, 0, 5);
        }
        memset(image + 32 + (PA1Q_MAX_SEGMENTS + 1) * 72, 0, 288);
        put32(image + 32 + (PA1Q_MAX_SEGMENTS + 1) * 72 + 0, 5);
        put32(image + 32 + (PA1Q_MAX_SEGMENTS + 1) * 72 + 4, 288);
        put32(image + 32 + (PA1Q_MAX_SEGMENTS + 1) * 72 + 8, 6);
        put32(image + 32 + (PA1Q_MAX_SEGMENTS + 1) * 72 + 12, 68);
        put64(image + 32 + (PA1Q_MAX_SEGMENTS + 1) * 72 + 272, TEXT_VMADDR);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
              "more segments than the table holds are rejected");
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    }

    // The used-bytes boundary is exact: a layout whose used bytes end one
    // block below the window size accepts, one block less of window refuses.
    // expect_used is in scope from the good layout above; pad the trust
    // cache (a real buffer: layout copies it) to a block boundary.
    {
        uint64_t block_used = align_up(expect_used + PA1Q_MIN_WINDOW, PA1Q_BLOCK);
        uint64_t trust_bytes = sizeof(trust) + (block_used - expect_used);
        uint8_t *big_trust = malloc((size_t)trust_bytes);

        CHECK(big_trust != NULL, "a boundary trust buffer");
        if (big_trust != NULL) {
            memset(big_trust, 0x3c, (size_t)trust_bytes);
            CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size,
                              (uint8_t *)ramdisk, sizeof(ramdisk), big_trust, trust_bytes,
                              window_base, block_used + PA1Q_BLOCK, video, command_line,
                              window, &layout) == PA1Q_OK &&
                  layout.used == block_used,
                  "used ending one block below the window size accepts");
            CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size,
                              (uint8_t *)ramdisk, sizeof(ramdisk), big_trust, trust_bytes,
                              window_base, block_used, video, command_line,
                              window, &layout) == PA1Q_ERR_SPACE,
                  "used ending at the window size is rejected");
            free(big_trust);
        }
    }

    // A wrapping trust length refuses by the same guard as the ramdisk.
    CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk,
                      sizeof(ramdisk), (uint8_t *)trust, ~(uint64_t)0 - 4095,
                      window_base, PA1Q_DEFAULT_WINDOW, video, command_line, window,
                      &layout) == PA1Q_ERR_SPACE,
          "a wrapping trust length is rejected");

    // boot_args' commandLine holds 1023 chars plus NUL. A longer string must
    // be refused, not truncated mid-token into a boot XNU was never asked for.
    {
        static char max_line[1024];

        memset(max_line, 'a', sizeof(max_line) - 1);
        max_line[sizeof(max_line) - 1] = '\0';
        CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk,
                          sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                          window_base, PA1Q_DEFAULT_WINDOW, video, max_line,
                          window, &layout) == PA1Q_OK &&
              strcmp((const char *)window + (layout.args - window_base) + 0x6c, max_line) == 0,
              "a command line of exactly 1023 chars is accepted whole");
    }
    {
        static char long_line[1025];

        memset(long_line, 'a', sizeof(long_line) - 1);
        long_line[sizeof(long_line) - 1] = '\0';
        CHECK(pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk,
                          sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                          window_base, PA1Q_DEFAULT_WINDOW, video, long_line,
                          window, &layout) == PA1Q_ERR_TRUNCATED,
              "a command line past the boot_args field is rejected, not truncated");
    }

    // A window below the valid minimum (16 MiB) is refused before the
    // used-bytes check subtracts a block from its size. The size is
    // block-aligned (2 MiB): an unaligned size would be refused by the
    // alignment clause alone and never pin the minimum.
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk,
                         sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                         window_base, 0x200000, video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_WINDOW, "a sub-minimum window is rejected");

    // A zero window size substitutes the ADT's declared size; a window
    // base whose top wraps past 2^64, and ramdisk/trust sizes larger than
    // the window, refuse by name. layout_check reads sizes only, so the
    // oversize buffers are never dereferenced.
    {
        uint64_t u = 0;
        uint64_t p = 0;

        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust), 0, window_base,
                                &u, &p) == PA1Q_OK &&
              u == expect_used && p == phys_base,
              "a zero window size takes the ADT's declared size");
        // A zero window size still takes the declared size when that is
        // smaller than the default: patching the declaration to 128 MiB
        // must substitute 128 MiB, not the 256 MiB default.
        {
            uint8_t saved[8];
            uint64_t declared = 128u << 20;

            memcpy(saved, adt.bytes + adt.window_offset, 8);
            put64(adt.bytes + adt.window_offset, declared);
            CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                    sizeof(ramdisk), sizeof(trust), 0, window_base,
                                    &u, &p) == PA1Q_OK &&
                  u == expect_used && p == phys_base,
                  "a zero window size takes a smaller declared size");
            memcpy(adt.bytes + adt.window_offset, saved, 8);
        }
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, 0xfffffffff0000000ull,
                                &u, &p) == PA1Q_ERR_WINDOW,
              "a window base wrapping past 2^64 is rejected");
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                PA1Q_DEFAULT_WINDOW + PA1Q_PAGE, sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &u, &p) == PA1Q_ERR_SPACE,
              "a ramdisk larger than the window is rejected");
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), PA1Q_DEFAULT_WINDOW + PA1Q_PAGE,
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &u, &p) == PA1Q_ERR_SPACE,
              "a trust cache larger than the window is rejected");
        // The cap is on the raw size, before align_up: a ~0 ramdisk
        // would wrap its padded size to 0 and slip the used check.
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                ~(uint64_t)0, sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &u, &p) == PA1Q_ERR_SPACE,
              "a ramdisk size that wraps its padding is rejected");
        // An unaligned ramdisk size still pads to a page: the trust
        // cache follows the padded size, not the raw one (the 4 KiB
        // fixture ramdisk cannot distinguish the two).
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                4097, sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &u, &p) == PA1Q_OK &&
              u == align_up(expect_ramdisk + 8192 + sizeof(trust), 16384) - window_base,
              "an unaligned ramdisk size pads to a page before the trust cache");
        // used rounds to 16 KiB, not a page: a trust cache ending one
        // byte past a 16 KiB boundary must round to the next 16 KiB
        // (the 2 KiB fixture trust lands on a residue both agree on).
        {
            uint64_t odd_trust = (1 - (expect_trust & 16383)) & 16383;

            if (odd_trust == 0) { odd_trust = 16384; }
            CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                    sizeof(ramdisk), odd_trust,
                                    PA1Q_DEFAULT_WINDOW, window_base,
                                    &u, &p) == PA1Q_OK &&
                  u == align_up(expect_trust + odd_trust, 16384) - window_base,
                  "used rounds the trust end up to 16 KiB");
        }
    }

    // The copy adds the segment span to phys_base, so per-segment bounds are
    // not enough: a segment far above __TEXT would make that sum land outside
    // the window. The span itself is refused. (A single segment whose own end
    // wraps is already rejected by the parser.)
    build_macho(image, ENTRY_VMADDR, TEXT_VMADDR + PA1Q_DEFAULT_WINDOW + 0x100000);
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk,
                         sizeof(ramdisk), (uint8_t *)trust, sizeof(trust), window_base,
                         PA1Q_DEFAULT_WINDOW, video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_SPACE, "a segment span wider than the window is rejected");

    // The span guard's own clause: segments at 0x4000 and near 2^64 make
    // end-base wrap to a small span, so only the wrapped-span refusal
    // (each segment alone fits) rejects it. Deleting the guard lets
    // the placement chain wrap back to a small used and pass. (Not
    // address 0: a stored segment there now refuses as SEGMENT.)
    {
        uint64_t u = 0;
        uint64_t p = 0;

        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
        put64(image + 32 + 0x18, 0x4000);
        put64(image + 32 + 0x20, 0x1000);
        put64(image + 32 + 0x30, 0x1000);
        put64(image + 104 + 0x18, 0xfffffffffffff000ull);
        put64(image + 104 + 0x20, 0xfff);
        put64(image + 104 + 0x30, 0xfff);
        put64(image + 176 + 0x20, 0);
        put64(image + 520, 0x4800);
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &u, &p) == PA1Q_ERR_SPACE,
              "a segment span wrapping past 2^64 is rejected");
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    }

    // One executable segment whose base sits within one placement delta of
    // 2^64: every physical address fits the window, but the DeviceTree VA
    // (base + tree-phys_base) wraps to a small value. Refuse it.
    {
        uint8_t *threads;

        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 2);
        put32(image + 0x14, 72 + 288);
        segment(image + 32, "__TEXT", 0xffffffffffffe000ull, 0x1000,
                0, 0x1000, 5);
        threads = image + 32 + 72;
        memset(threads, 0, 288);
        put32(threads + 0x00, 5);
        put32(threads + 0x04, 288);
        put32(threads + 0x08, 6);
        put32(threads + 0x0c, 68);
        put64(threads + 272, 0xffffffffffffe000ull);
        status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), 0x80000000ull,
                             0x1000000, video, command_line, window, &layout);
        CHECK(status == PA1Q_ERR_SPACE,
              "a DeviceTree VA wrapping past 2^64 is rejected");
    }

    // Same shape, end only: base 2^64-0x5000 puts the segment offset at
    // 0x1fb000 in its 2 MiB block; offset+span (0x1000) aligns to 0x1fc000,
    // so the tree delta is 0x2000 and the DeviceTree VA starts at
    // 2^64-0x3000 -- the VA start fits -- with 0x2fff of headroom to the
    // last byte. A tree of exactly 0x3000 bytes ends one past it. The tiny
    // fixture tree is too short for that, so this copy carries a pad
    // property tuned to exactly the 0x3000 size. (The virtBase+memSize
    // guard in layout_prepare now refuses this whole class first; the
    // DeviceTree end term below it is subsumed for trees inside the
    // window, since the tree end is inside memSize by construction.)
    {
        static const uint8_t pad[0x3100];
        struct adt_builder big;
        uint8_t *threads;
        uint64_t pair[2] = {0, 0};
        uint64_t zero = 0;
        uint64_t memwin = PA1Q_DEFAULT_WINDOW;
        uint64_t big_size;
        uint64_t pad_len = sizeof(pad);
        uint64_t top_base = 0xffffffffffffb000ull;
        uint32_t pass;

        for (pass = 0; pass < 2; pass++) {
            memset(&big, 0, sizeof(big));
            adt_node(&big, "device-tree", 1, 1);
            adt_node(&big, "chosen", 5, 1);
            adt_prop(&big, "darwinboot-memory-size", &memwin, 8);
            adt_prop(&big, "dram-base", &zero, 8);
            adt_prop(&big, "dram-size", &zero, 8);
            adt_prop(&big, "pad", pad, (uint32_t)pad_len);
            adt_node(&big, "memory-map", 3, 0);
            adt_prop(&big, "RAMDisk", pair, 16);
            adt_prop(&big, "TrustCache", pair, 16);
            if (big.used <= 0x3000) { break; }
            pad_len -= big.used - 0x3000;
        }
        big_size = big.used;
        CHECK(big_size == 0x3000, "the padded fixture tree is exactly the 0x3000 headroom");

        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 2);
        put32(image + 0x14, 72 + 288);
        segment(image + 32, "__TEXT", top_base, 0x1000,
                0, 0x1000, 5);
        threads = image + 32 + 72;
        memset(threads, 0, 288);
        put32(threads + 0x00, 5);
        put32(threads + 0x04, 288);
        put32(threads + 0x08, 6);
        put32(threads + 0x0c, 68);
        put64(threads + 272, top_base);
        status = pa1q_layout(image, IMAGE_SIZE, big.bytes, big_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), 0x80000000ull,
                             0x1000000, video, command_line, window, &layout);
        CHECK(status == PA1Q_ERR_SPACE,
              "a DeviceTree VA whose end wraps past 2^64 is rejected");
    }

    // The nearest reachable DeviceTree fit: base 2^64-0x5000 puts the tree
    // delta at 0x2000 (as above), so with an adt_size of 0x2ffc the tree
    // ends 4 bytes below 2^64 and the DeviceTree VA guard alone accepts.
    // Exact equality at that guard is unreachable: base and the delta are
    // page multiples and a scanned adt_size is a multiple of 4
    // (pa1q_scan_adt requires offset==size), so the end can never land on
    // ~0 exactly. The layout still refuses: memSize here is the 16 MiB
    // window less the 0x1fb000 offset (~14 MiB), far past the 0x5000 of
    // headroom above the base, so virtBase+memSize wraps even though the
    // DeviceTree VA fits. That is the D2 guard's whole point: XNU's
    // memory ends come from virtBase+memSize, not from the tree pointer.
    {
        static const uint8_t pad2[0x3100];
        struct adt_builder edge;
        uint8_t *threads;
        uint64_t pair[2] = {0, 0};
        uint64_t zero = 0;
        uint64_t memwin = PA1Q_DEFAULT_WINDOW;
        uint64_t edge_size;
        uint64_t pad_len = sizeof(pad2);
        uint64_t edge_base = 0xffffffffffffb000ull;
        uint64_t u = 0;
        uint64_t p = 0;
        uint32_t pass;

        for (pass = 0; pass < 2; pass++) {
            memset(&edge, 0, sizeof(edge));
            adt_node(&edge, "device-tree", 1, 1);
            adt_node(&edge, "chosen", 5, 1);
            adt_prop(&edge, "darwinboot-memory-size", &memwin, 8);
            adt_prop(&edge, "dram-base", &zero, 8);
            adt_prop(&edge, "dram-size", &zero, 8);
            adt_prop(&edge, "pad", pad2, (uint32_t)pad_len);
            adt_node(&edge, "memory-map", 3, 0);
            adt_prop(&edge, "RAMDisk", pair, 16);
            adt_prop(&edge, "TrustCache", pair, 16);
            if (edge.used <= 0x2ffc) { break; }
            pad_len -= edge.used - 0x2ffc;
        }
        edge_size = edge.used;
        CHECK(edge_size == 0x2ffc, "the edge fixture tree is exactly 0x2ffc bytes");

        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 2);
        put32(image + 0x14, 72 + 288);
        segment(image + 32, "__TEXT", edge_base, 0x1000,
                0, 0x1000, 5);
        threads = image + 32 + 72;
        memset(threads, 0, 288);
        put32(threads + 0x00, 5);
        put32(threads + 0x04, 288);
        put32(threads + 0x08, 6);
        put32(threads + 0x0c, 68);
        put64(threads + 272, edge_base);
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, edge.bytes, edge_size,
                                sizeof(ramdisk), sizeof(trust),
                                0x1000000, 0x80000000ull,
                                &u, &p) == PA1Q_ERR_SPACE,
              "virtBase+memSize wrapping refuses even when the DeviceTree VA fits");
    }
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);

    // D1/D2 layout gates: the parser still accepts a 4 KiB-aligned base and
    // a base near 2^64, so layout_prepare must refuse the shapes whose
    // boot_args memSize XNU would truncate (past 1 GiB, 16 KiB pages) or
    // whose virtBase+memSize wraps. layout_check only reads sizes, so the
    // multi-GiB windows need no matching buffer.
    {
        uint64_t u = 0;
        uint64_t p = 0;
        uint8_t saved[8];
        // 0xfffffff007001000: 4 KiB aligned, offset 0x1000 in its block.
        const uint64_t base_4k = TEXT_VMADDR - 0x3000;

        memcpy(saved, adt.bytes + adt.window_offset, 8);

        // A 16 KiB-aligned base (TEXT_VMADDR's offset is 0x4000) takes a
        // 2 GiB window: the refusals below pin the offset clause, not size.
        put64(adt.bytes + adt.window_offset, 2ull << 30);
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                2ull << 30, window_base, &u, &p) == PA1Q_OK,
              "a 16 KiB-aligned base with memSize past 1 GiB lays out");

        build_one_segment(image, base_4k);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK &&
              kernel.base == base_4k,
              "a 4 KiB-aligned base still parses (the gate is in layout)");

        // Declared size already 2 GiB above: memSize = 2 GiB - 0x1000.
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                2ull << 30, window_base, &u, &p) == PA1Q_ERR_SPACE,
              "a 4 KiB-only base whose memSize passes 1 GiB is refused");

        // The smallest block window past the switch: memSize is
        // 1 GiB + 2 MiB - 0x1000, still past 1 GiB.
        put64(adt.bytes + adt.window_offset, (1ull << 30) + PA1Q_BLOCK);
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                (1ull << 30) + PA1Q_BLOCK, window_base,
                                &u, &p) == PA1Q_ERR_SPACE,
              "a 4 KiB-only base one block past 1 GiB is refused");

        // At or below the switch the 4 KiB offset is fine: XNU keeps
        // 4 KiB pages and rounds memSize to a multiple of the offset.
        put64(adt.bytes + adt.window_offset, 512ull << 20);
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                512ull << 20, window_base, &u, &p) == PA1Q_OK,
              "a 4 KiB-only base with memSize below 1 GiB lays out");

        // D2: 8 MiB below 2^64 with a 16 MiB window. The tree VA alone
        // fits (a 0x1000 segment), so only the virtBase+memSize wrap
        // can refuse this.
        memcpy(adt.bytes + adt.window_offset, saved, 8);
        build_one_segment(image, 0xffffffffff800000ull);
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_MIN_WINDOW, window_base,
                                &u, &p) == PA1Q_ERR_SPACE,
              "virtBase+memSize wrapping past 2^64 is refused");

        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    }

    // The late load may shrink the window to a hole in the live memory map. The
    // layout accepts anything from the image's floor up to the tree's size, and
    // its copy of the tree follows the actual window.
    {
        struct adt_builder small;
        struct pa1q_window shrunk;
        uint64_t small_size = build_adt(&small);
        uint64_t shrunk_size = 76ull * 1024 * 1024;
        uint64_t tree_at;

        status = pa1q_layout(image, IMAGE_SIZE, small.bytes, small_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), window_base,
                             shrunk_size, video, command_line, window, &shrunk);
        CHECK(status == PA1Q_OK, "a hole-sized window lays out");
        if (status == PA1Q_OK) {
            tree_at = shrunk.tree - shrunk.physical_base;
            CHECK(shrunk.window_size == shrunk_size, "the layout keeps the smaller window");
            CHECK(get64(window + tree_at + small.dram_size_offset) == shrunk_size,
                  "dram-size follows the actual window");
            CHECK(get64(window + tree_at + small.dram_base_offset) == window_base,
                  "dram-base is the window base");
            CHECK(get64(window + tree_at + small.window_offset) == shrunk_size,
                  "the tree's window size follows the actual window");
            CHECK(shrunk.used <= shrunk_size - PA1Q_BLOCK,
                  "the smaller window leaves a block above the layout");
        }
        // Growing past the tree's promise is refused: a tree that promised less
        // than the kernel gets is as wrong as one that promised more.
        CHECK(pa1q_layout(image, IMAGE_SIZE, small.bytes, small_size,
                          (uint8_t *)ramdisk, sizeof(ramdisk),
                          (uint8_t *)trust, sizeof(trust), window_base,
                          PA1Q_DEFAULT_WINDOW + PA1Q_BLOCK, video, command_line,
                          window, &shrunk) == PA1Q_ERR_WINDOW,
              "a window larger than the tree promised is refused");
        // Below the image's floor: with this small synthetic image a 16 MiB
        // window is still enough, so the floor itself is exercised by the
        // injector's real 19 MB image. Here, at least, the minimum is accepted.
        CHECK(pa1q_layout(image, IMAGE_SIZE, small.bytes, small_size,
                          (uint8_t *)ramdisk, sizeof(ramdisk),
                          (uint8_t *)trust, sizeof(trust), window_base,
                          16ull * 1024 * 1024, video, command_line,
                          window, &shrunk) == PA1Q_OK,
              "the smallest allowed window still lays out");
    }

    // Round-4 boundary pins: each fixture isolates one clause of the
    // parsers and the placement guards (a dropped or loosened clause
    // flips exactly this verdict).
    {
        struct pa1q_adt decl;
        uint8_t *threads;
        uint64_t u = 0;
        uint64_t p = 0;

        // A08: an exact-size 7-byte ADT refuses by the node-start guard
        // without reading the second header word past the buffer (the
        // sanitizer build traps a read past the exact allocation).
        {
            uint8_t *tiny = malloc(7);

            CHECK(tiny != NULL, "a 7-byte ADT buffer");
            if (tiny != NULL) {
                memset(tiny, 0, 7);
                CHECK(pa1q_scan_adt(tiny, 7, &decl) == PA1Q_ERR_ADT,
                      "a 7-byte ADT is refused cleanly");
                free(tiny);
            }

            // Exactly 35 bytes left for the second property record: the
            // 36-byte record header does not fit, so the scan refuses
            // without reading the length word past the allocation.
            uint8_t *scan83 = malloc(83);

            CHECK(scan83 != NULL, "an 83-byte ADT buffer");
            if (scan83 != NULL) {
                memset(scan83, 0, 83);
                put32(scan83, 2);      // root properties
                put32(scan83 + 4, 0);  // root children
                memcpy(scan83 + 8, "name", 4);
                put32(scan83 + 8 + 32, 4); // first property: 4 value bytes
                CHECK(pa1q_scan_adt(scan83, 83, &decl) == PA1Q_ERR_ADT,
                      "a property record cut at 35 bytes is refused cleanly");
                free(scan83);
            }
        }

        // W01: a 32-byte image with no commands is COMMANDS (no entry),
        // not TRUNCATED (the header fits exactly).
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
        put32(image + 0x10, 0);
        put32(image + 0x14, 0);
        CHECK(pa1q_parse_kernel(image, 32, &kernel) == PA1Q_ERR_COMMANDS,
              "a 32-byte image with no commands is rejected as COMMANDS");

        // W03/W04: an unknown command is skipped at its length; a
        // length of exactly 8 is the smallest legal skip, and 12 (not
        // a multiple of 8) refuses.
        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 3);
        put32(image + 0x14, 8 + 72 + 288);
        put32(image + 32 + 0, 0x99);
        put32(image + 32 + 4, 8);
        segment(image + 40, "__TEXT", TEXT_VMADDR, 0x1000, 0, 0x100, 5);
        threads = image + 112;
        memset(threads, 0, 288);
        put32(threads + 0, 5);
        put32(threads + 4, 288);
        put32(threads + 8, 6);
        put32(threads + 12, 68);
        put64(threads + 272, TEXT_VMADDR);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK,
              "an 8-byte unknown command is skipped");

        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 3);
        put32(image + 0x14, 12 + 72 + 288);
        put32(image + 32 + 0, 0x99);
        put32(image + 32 + 4, 12);
        segment(image + 44, "__TEXT", TEXT_VMADDR, 0x1000, 0, 0x100, 5);
        threads = image + 116;
        memset(threads, 0, 288);
        put32(threads + 0, 5);
        put32(threads + 4, 288);
        put32(threads + 8, 6);
        put32(threads + 12, 68);
        put64(threads + 272, TEXT_VMADDR);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_COMMANDS,
              "a 12-byte unknown command length is rejected");

        // W02: an 8-byte unknown command exactly at the end of the
        // command span is inside it (the guard is < 8, not < 9).
        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 3);
        put32(image + 0x14, 72 + 288 + 8);
        segment(image + 32, "__TEXT", TEXT_VMADDR, 0x1000, 0, 8, 5);
        threads = image + 104;
        memset(threads, 0, 288);
        put32(threads + 0, 5);
        put32(threads + 4, 288);
        put32(threads + 8, 6);
        put32(threads + 12, 68);
        put64(threads + 272, TEXT_VMADDR);
        put32(image + 392, 0x99);
        put32(image + 396, 8);
        CHECK(pa1q_parse_kernel(image, 400, &kernel) == PA1Q_OK,
              "a trailing 8-byte command at the span end parses");

        // W05: one section needs 152 bytes (72 + 80); a 144-byte
        // segment command claiming one section refuses as SEGMENT.
        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 2);
        put32(image + 0x14, 144 + 288);
        segment(image + 32, "__TEXT", TEXT_VMADDR, 0x1000, 0, 0x100, 5);
        put32(image + 32 + 4, 144);
        put32(image + 32 + 64, 1);
        threads = image + 176;
        memset(threads, 0, 288);
        put32(threads + 0, 5);
        put32(threads + 4, 288);
        put32(threads + 8, 6);
        put32(threads + 12, 68);
        put64(threads + 272, TEXT_VMADDR);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
              "a section in a 144-byte segment command is rejected");

        // W06: zero vmsize with a single file byte refuses as SEGMENT.
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
        put64(image + 32 + 0x20, 0);
        put64(image + 32 + 0x30, 1);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_SEGMENT,
              "a zero-vmsize segment with one file byte is rejected");

        // W08: a segment of exactly PA1Q_MAX_WINDOW with no file bytes
        // beside a disjoint executable segment parses.
        memset(image, 0, IMAGE_SIZE);
        put32(image + 0x00, 0xfeedfacf);
        put32(image + 0x04, 0x0100000c);
        put32(image + 0x0c, 2);
        put32(image + 0x10, 3);
        put32(image + 0x14, 72 + 72 + 288);
        segment(image + 32, "__BIG", TEXT_VMADDR, PA1Q_MAX_WINDOW, 0, 0, 1);
        segment(image + 104, "__TEXT", TEXT_VMADDR + PA1Q_MAX_WINDOW, 0x1000, 0x1000, 0x100, 5);
        threads = image + 176;
        memset(threads, 0, 288);
        put32(threads + 0, 5);
        put32(threads + 4, 288);
        put32(threads + 8, 6);
        put32(threads + 12, 68);
        put64(threads + 272, TEXT_VMADDR + PA1Q_MAX_WINDOW);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK &&
              kernel.count == 2,
              "a maximum-size fileless segment beside the entry segment parses");

        // W11: a file offset exactly at end of image with no file
        // bytes is in bounds.
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
        put64(image + 104 + 0x28, IMAGE_SIZE);
        put64(image + 104 + 0x30, 0);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK,
              "a file offset at the image end with no bytes parses");

        // W12: protection 8 alone does not make a segment executable.
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
        put32(image + 32 + 0x38, 8);
        put32(image + 32 + 0x3c, 8);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY,
              "a write-only segment holding the entry is rejected");

        // W13: an entry four bytes into an executable segment parses.
        build_macho(image, TEXT_VMADDR + 4, DATA_VMADDR);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_OK &&
              kernel.entry == TEXT_VMADDR + 4,
              "an entry at segment+4 parses");

        // W14: a base congruent to 2048 (mod 4096) is not page aligned.
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
        put64(image + 32 + 0x18, TEXT_VMADDR + 2048);
        put64(image + 32 + 0x20, TEXT_VMSIZE - 0x800);
        CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY,
              "a base at 2048 mod 4096 is rejected");

        // A01: a chain reaching depth 64 scans; the limit is >64.
        {
            struct adt_builder chain;
            uint32_t depth;

            memset(&chain, 0, sizeof(chain));
            for (depth = 0; depth <= 64; depth++) {
                adt_node(&chain, "n", 1, depth < 64 ? 1 : 0);
            }
            CHECK(pa1q_scan_adt(chain.bytes, chain.used, &decl) == PA1Q_OK,
                  "an ADT chain to depth 64 scans");
        }
        {
            struct adt_builder chain;
            uint32_t depth;

            memset(&chain, 0, sizeof(chain));
            for (depth = 0; depth <= 65; depth++) {
                adt_node(&chain, "n", 1, depth < 65 ? 1 : 0);
            }
            CHECK(pa1q_scan_adt(chain.bytes, chain.used, &decl) == PA1Q_ERR_ADT,
                  "an ADT chain to depth 65 is rejected");
        }
        {
            struct adt_builder b;
            uint64_t pair[3] = {0, 0, 0};
            uint8_t buf12[12];

            memset(buf12, 0, sizeof(buf12));
            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 1);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "RAMDisk", pair, 20);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 20-byte RAMDisk property is rejected");

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 1);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "TrustCache", pair, 20);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 20-byte TrustCache property is rejected");

            // Round-20: short is rejected too (length != 16, not > 16).
            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 1);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "TrustCache", pair, 12);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 12-byte TrustCache property is rejected");

            // Round-26: RAMDisk carries the same exact length.
            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 1);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "RAMDisk", pair, 12);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 12-byte RAMDisk property is rejected");

            // Round-29: PackedRAMDisk carries the same exact length.
            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 1);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "PackedRAMDisk", pair, 12);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 12-byte PackedRAMDisk property is rejected");

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "darwinboot-memory-size", buf12, 12);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 12-byte memory size property is rejected");

            // Round-30: short is rejected too (length != 8, not > 8).
            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "darwinboot-memory-size", buf12, 4);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 4-byte memory size property is rejected");

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "dram-base", buf12, 12);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 12-byte dram-base property is rejected");

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "dram-size", buf12, 12);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a 12-byte dram-size property is rejected");
        }

        // A04: a memory-map under a non-chosen depth-1 parent is not
        // the memory map: its RAMDisk is not recorded.
        {
            struct adt_builder b;
            uint64_t pair[2] = {0, 0};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "other", 1, 1);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "RAMDisk", pair, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_OK &&
                  !decl.has_ramdisk,
                  "a RAMDisk under a non-chosen parent is not recorded");
        }

        // Round-27: the TrustCache analogue — not recorded under a
        // non-chosen parent either.
        {
            struct adt_builder b;
            uint64_t pair[2] = {0, 0};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "other", 1, 1);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "TrustCache", pair, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_OK &&
                  !decl.has_trust,
                  "a TrustCache under a non-chosen parent is not recorded");
        }

        // Round-12: two memory-map nodes under chosen, each with its
        // own RAMDisk, refuse as a cross-node duplicate (per-node
        // checks pass; only the scan-level has_ramdisk guard sees it).
        {
            struct adt_builder b;
            uint64_t pair1[2] = {0x1000, 16};
            uint64_t pair2[2] = {0x2000, 32};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 2);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "RAMDisk", pair1, 16);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "RAMDisk", pair2, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "RAMDisk properties on two memory-map nodes are rejected");
        }

        // Round-15: the sibling duplicate guards. Same-node dups are
        // caught by the per-node locals; cross-node dups only by the
        // scan-level state flags. Round-12 pinned RAMDisk cross-node;
        // these pin the rest.
        {
            struct adt_builder b;
            uint64_t pair1[2] = {0x1000, 16};
            uint64_t pair2[2] = {0x2000, 32};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 1);
            adt_node(&b, "memory-map", 3, 0);
            adt_prop(&b, "RAMDisk", pair1, 16);
            adt_prop(&b, "RAMDisk", pair2, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "two RAMDisk properties on one memory-map node are rejected");
        }
        {
            struct adt_builder b;
            uint64_t pair1[2] = {0x1000, 16};
            uint64_t pair2[2] = {0x2000, 32};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 2);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "TrustCache", pair1, 16);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "TrustCache", pair2, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "TrustCache properties on two memory-map nodes are rejected");
        }
        {
            struct adt_builder b;
            uint64_t pair1[2] = {0x1000, 16};
            uint64_t pair2[2] = {0x2000, 32};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 1);
            adt_node(&b, "memory-map", 3, 0);
            adt_prop(&b, "TrustCache", pair1, 16);
            adt_prop(&b, "TrustCache", pair2, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "two TrustCache properties on one memory-map node are rejected");
        }

        // Round-22: a second depth-1 chosen refuses even when only
        // the second carries the window size: XNU reads the first
        // chosen, so the recorded offset would patch a property
        // nothing reads. Same for a second memory-map carrying
        // the RAMDisk while the first carries nothing.
        {
            struct adt_builder b;
            uint64_t win = PA1Q_DEFAULT_WINDOW;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 2);
            adt_node(&b, "chosen", 1, 0);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "darwinboot-memory-size", &win, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a second chosen carrying the window size is rejected");
        }
        {
            struct adt_builder b;
            uint64_t pair[2] = {0x1000, 16};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 2);
            adt_node(&b, "memory-map", 1, 0);
            adt_node(&b, "memory-map", 2, 0);
            adt_prop(&b, "RAMDisk", pair, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a second memory-map carrying the RAMDisk is rejected");
        }

        // Round-23: the children precheck divides by the 8-byte
        // node header, not the 36-byte property header: a dense
        // zero-property tree of five leaves scans clean.
        {
            struct adt_builder b;

            memset(&b, 0, sizeof(b));
            adt_u32(&b, 0);
            adt_u32(&b, 1);
            adt_u32(&b, 0);
            adt_u32(&b, 5);
            for (int leaf = 0; leaf < 5; leaf++) {
                adt_u32(&b, 0);
                adt_u32(&b, 0);
            }
            CHECK(b.used == 56 &&
                  pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_OK,
                  "a dense zero-property tree scans clean");
        }

        // Round-24: the property precheck divides by the 36-byte
        // property header: a zero-length property ending exactly
        // at the buffer end scans clean.
        {
            uint8_t b[44];

            memset(b, 0, sizeof(b));
            put32(b, 1);
            CHECK(pa1q_scan_adt(b, sizeof(b), &decl) == PA1Q_OK,
                  "a zero-length property at the buffer end scans clean");
        }

        // Round-24: a node name with junk past the NUL never
        // matches: name_is demands the exact length.
        {
            struct adt_builder b;
            static const char chosen_junk[11] = {
                'c', 'h', 'o', 's', 'e', 'n', 0, 'j', 'u', 'n', 'k'
            };
            uint64_t zero = 0;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_u32(&b, 2);
            adt_u32(&b, 0);
            adt_prop(&b, "name", chosen_junk, 11);
            adt_prop(&b, "darwinboot-memory-size", &zero, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a chosen name with junk past the NUL is rejected");
        }
        {
            struct adt_builder b;
            uint64_t win = PA1Q_DEFAULT_WINDOW;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 3, 0);
            adt_prop(&b, "darwinboot-memory-size", &win, 8);
            adt_prop(&b, "darwinboot-memory-size", &win, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "two window-size properties on one chosen node are rejected");
        }
        {
            struct adt_builder b;
            uint64_t zero = 0;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 2);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "dram-base", &zero, 8);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "dram-base", &zero, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "dram-base properties on two chosen nodes are rejected");
        }
        {
            struct adt_builder b;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 1, 1);
            adt_node(&b, "memory-map", 1, 0);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_OK &&
                  !decl.has_window_size && decl.window_size == 0 &&
                  decl.window_offset == 0,
                  "an ADT with no window size reports zero");
        }
        {
            // Round-17: an exact-fit empty root (8 bytes, no props,
            // no children) scans: the precheck is strict greater.
            uint8_t tiny[8] = {0};

            CHECK(pa1q_scan_adt(tiny, sizeof(tiny), &decl) == PA1Q_OK &&
                  !decl.has_window_size && decl.window_size == 0 &&
                  decl.window_offset == 0 && !decl.has_ramdisk &&
                  !decl.has_trust && !decl.has_dram_base &&
                  !decl.has_dram_size && !decl.packed,
                  "an exact-fit empty root ADT scans");
        }

        {
            // Round-20: the first child's last property is 1 byte
            // ending exactly at the end of an exact-size allocation,
            // with no pad bytes and a second child declared. The
            // padded advance past the end refuses; reading on for
            // the second child would walk off the allocation.
            struct adt_builder b;
            uint8_t one = 0x41;
            uint8_t *exact = 0;
            uint64_t exact_size = 0;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 2);
            adt_node(&b, "first", 2, 0);
            adt_prop(&b, "x", &one, 1);
            exact_size = b.used - 3;
            exact = malloc(exact_size);
            CHECK(exact != NULL, "the exact-size ADT allocation succeeds");
            if (exact != NULL) {
                memcpy(exact, b.bytes, exact_size);
                CHECK(pa1q_scan_adt(exact, exact_size, &decl) == PA1Q_ERR_ADT,
                      "a property pad past the end is rejected");
                free(exact);
            }
        }

        // A05: darwinboot-memory-size on the root node refuses.
        {
            struct adt_builder b;
            uint64_t win = PA1Q_DEFAULT_WINDOW;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 2, 0);
            adt_prop(&b, "darwinboot-memory-size", &win, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a window size on the root node is rejected");
        }

        // Round-28: dram-base on the root node refuses too (the
        // A05 analogue for the dram pair).
        {
            struct adt_builder b;
            uint64_t zero = 0;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 2, 0);
            adt_prop(&b, "dram-base", &zero, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a dram-base on the root node is rejected");
        }

        // Round-29: dram-size on the root node refuses too.
        {
            struct adt_builder b;
            uint64_t zero = 0;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 2, 0);
            adt_prop(&b, "dram-size", &zero, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a dram-size on the root node is rejected");
        }

        // Round-29: a TrustCache directly on chosen is not the
        // memory-map property either.
        {
            struct adt_builder b;
            uint64_t pair[2] = {0, 0};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "TrustCache", pair, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_OK &&
                  !decl.has_trust,
                  "a TrustCache on chosen is not recorded");
        }

        // Round-30: a RAMDisk directly on chosen is not recorded,
        // and a second dram-size on one chosen node refuses.
        {
            struct adt_builder b;
            uint64_t pair[2] = {0, 0};
            uint64_t zero = 0;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "RAMDisk", pair, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_OK &&
                  !decl.has_ramdisk,
                  "a RAMDisk on chosen is not recorded");

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 3, 0);
            adt_prop(&b, "dram-size", &zero, 8);
            adt_prop(&b, "dram-size", &zero, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "two dram-size properties on one chosen node are rejected");
        }

        // Round-32: two dram-base properties on one chosen node
        // refuse the same way (the dram-size sibling above).
        {
            struct adt_builder b;
            uint64_t zero = 0;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "dram-base", &zero, 8);
            adt_prop(&b, "dram-base", &zero, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "two dram-base properties on one chosen node are rejected");
        }

        // Round-30: a null buffer refuses instead of dereferencing.
        CHECK(pa1q_scan_adt(0, 8, &decl) == PA1Q_ERR_ADT,
              "a null ADT buffer is refused");

        // A06: a second PackedRAMDisk anywhere refuses (the packed
        // flag is global, not per-node).
        {
            struct adt_builder b;
            uint64_t pair[2] = {0, 0};

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 2);
            adt_node(&b, "a", 2, 0);
            adt_prop(&b, "PackedRAMDisk", pair, 16);
            adt_node(&b, "b", 2, 0);
            adt_prop(&b, "PackedRAMDisk", pair, 16);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "two PackedRAMDisk properties are rejected");
        }

        // A07: a depth-1 node naming itself twice (other, then
        // chosen) refuses as a duplicate name, so the second name
        // cannot make it the chosen node.
        {
            struct adt_builder b;
            uint64_t win = PA1Q_DEFAULT_WINDOW;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_u32(&b, 3);
            adt_u32(&b, 0);
            adt_prop(&b, "name", "other", 6);
            adt_prop(&b, "name", "chosen", 7);
            adt_prop(&b, "darwinboot-memory-size", &win, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a duplicate name property is rejected");
        }

        // Round-25: a zero-length first name still counts as the
        // duplicate guard fires on the name pointer, so a second
        // name cannot rename the node chosen either.
        {
            struct adt_builder b;
            uint64_t win = PA1Q_DEFAULT_WINDOW;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_u32(&b, 3);
            adt_u32(&b, 0);
            adt_prop(&b, "name", "", 0);
            adt_prop(&b, "name", "chosen", 7);
            adt_prop(&b, "darwinboot-memory-size", &win, 8);
            CHECK(pa1q_scan_adt(b.bytes, b.used, &decl) == PA1Q_ERR_ADT,
                  "a duplicate name after a zero-length name is rejected");
        }

        // B01: a cpu node at depth 64 is counted; the walk limit is
        // depth > 64, so depth 64 itself must pass.
        {
            struct adt_builder b;
            uint32_t reg = 7;
            uint32_t depth;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            for (depth = 1; depth < 64; depth++) {
                adt_node(&b, "n", 1, 1);
            }
            adt_node(&b, "cpu0", 4, 0);
            adt_prop(&b, "device_type", "cpu", 4);
            adt_prop(&b, "reg", &reg, 4);
            adt_prop(&b, "state", "waiting", 8);
            CHECK(pa1q_adt_cpu_count(b.bytes, b.used) == 1,
                  "a cpu node at depth 64 is counted");
        }
        {
            struct adt_builder b;
            uint32_t reg = 7;
            uint32_t depth;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            for (depth = 1; depth < 65; depth++) {
                adt_node(&b, "n", 1, 1);
            }
            adt_node(&b, "cpu0", 4, 0);
            adt_prop(&b, "device_type", "cpu", 4);
            adt_prop(&b, "reg", &reg, 4);
            adt_prop(&b, "state", "waiting", 8);
            CHECK(pa1q_adt_cpu_count(b.bytes, b.used) == PA1Q_ERR_ADT,
                  "a cpu node at depth 65 is rejected");
        }

        // B02: pram at depth 1 beside an empty sibling chain reaching
        // depth 64 still reads back through the live-soc walk.
        {
            struct adt_builder b;
            uint64_t pair[2] = {0xa1b80000ull, 0x80000ull};
            uint64_t pa = 0;
            uint64_t bytes = 0;
            uint32_t depth;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 2);
            adt_node(&b, "pram", 2, 0);
            adt_prop(&b, "reg", pair, 16);
            adt_node(&b, "n", 1, 1);
            for (depth = 2; depth <= 64; depth++) {
                adt_node(&b, "n", 1, depth < 64 ? 1 : 0);
            }
            CHECK(pa1q_adt_pram(b.bytes, b.used, &pa, &bytes) == PA1Q_OK &&
                  pa == 0xa1b80000ull && bytes == 0x80000,
                  "pram beside a depth-64 chain reads back");
        }
        {
            struct adt_builder b;
            uint64_t pair[2] = {0xa1b80000ull, 0x80000ull};
            uint64_t pa = 0;
            uint64_t bytes = 0;
            uint32_t depth;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 2);
            adt_node(&b, "pram", 2, 0);
            adt_prop(&b, "reg", pair, 16);
            adt_node(&b, "n", 1, 1);
            for (depth = 2; depth <= 65; depth++) {
                adt_node(&b, "n", 1, depth < 65 ? 1 : 0);
            }
            CHECK(pa1q_adt_pram(b.bytes, b.used, &pa, &bytes) == PA1Q_ERR_ADT,
                  "pram beside a depth-65 chain is rejected");
        }

        // B04: a cpu node whose reg is 3 bytes (or whose state is not
        // the 8-byte shape) is not a cpu slot at all.
        {
            struct adt_builder b;
            uint32_t reg = 3;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "cpu0", 4, 0);
            adt_prop(&b, "device_type", "cpu", 4);
            adt_prop(&b, "reg", &reg, 3);
            adt_prop(&b, "state", "waiting", 8);
            CHECK(pa1q_adt_cpu_count(b.bytes, b.used) == 0,
                  "a cpu node with a 3-byte reg is not counted");

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "cpu0", 4, 0);
            adt_prop(&b, "device_type", "cpu", 4);
            adt_prop(&b, "reg", &reg, 4);
            adt_prop(&b, "state", "waiting", 7);
            CHECK(pa1q_adt_cpu_count(b.bytes, b.used) == 0,
                  "a cpu node with a 7-byte state is not counted");
        }

        // B06: exactly 64 cpu nodes fill the slot table exactly.
        {
            struct adt_builder b;
            uint32_t depth;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 64);
            for (depth = 0; depth < 64; depth++) {
                uint32_t reg = depth;

                adt_node(&b, "cpu0", 4, 0);
                adt_prop(&b, "device_type", "cpu", 4);
                adt_prop(&b, "reg", &reg, 4);
                adt_prop(&b, "state", "waiting", 8);
            }
            CHECK(pa1q_adt_cpu_count(b.bytes, b.used) == 64,
                  "exactly 64 cpu nodes are counted");
        }

        // B07: a node already naming 0x100000 runs for an mpidr of
        // 0x10100000 (bit 24 masked off) without its reg being
        // rewritten by the first-node fallback.
        {
            struct adt_builder b;
            uint32_t reg = 0x100000;
            uint64_t reg_offset;
            uint64_t state_offset;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "cpu0", 4, 0);
            adt_prop(&b, "device_type", "cpu", 4);
            reg_offset = b.used + 36;
            adt_prop(&b, "reg", &reg, 4);
            state_offset = b.used + 36;
            adt_prop(&b, "state", "waiting", 8);
            CHECK(pa1q_adt_set_boot_cpu(b.bytes, b.used, 0x10100000ull) == 0,
                  "the masked mpidr matches the node naming 0x100000");
            CHECK(get32(b.bytes + reg_offset) == 0x100000,
                  "a matched node's reg is not rewritten");
            CHECK(memcmp(b.bytes + state_offset, "running", 7) == 0,
                  "the matched node is marked running");
        }

        // B11: embedded-panic-log-size at 8 bytes is not the 4-byte
        // shape pe_init reads, so the reported size stays zero; the
        // 4-byte shape reports its value.
        {
            struct adt_builder b;
            uint64_t bytes = 99;
            uint32_t small = 42;
            uint64_t big = 42;

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "embedded-panic-log-size", &big, 8);
            // Round-3 (inverted): pe_init dereferences the first cell
            // whatever the length, so an 8-byte property reports its
            // low word (42 here), not zero.
            CHECK(pa1q_adt_panic_embedded(b.bytes, b.used, &bytes) == PA1Q_OK &&
                  bytes == 42,
                  "an 8-byte embedded panic size reports its first cell");

            memset(&b, 0, sizeof(b));
            adt_node(&b, "device-tree", 1, 1);
            adt_node(&b, "chosen", 2, 0);
            adt_prop(&b, "embedded-panic-log-size", &small, 4);
            CHECK(pa1q_adt_panic_embedded(b.bytes, b.used, &bytes) == PA1Q_OK &&
                  bytes == 42,
                  "a 4-byte embedded panic size reports its value");
        }

        // D01: an ADT size of exactly 2^32-1 with a bad-magic image
        // refuses as NOT_MACHO (parse runs before the size cap's
        // other side; the cap is >2^32-1, not >=).
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
        put32(image + 0x00, 0xdeadbeef);
        CHECK(pa1q_layout_check(image, IMAGE_SIZE, adt.bytes, 0xffffffffull,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base, &u, &p) ==
                  PA1Q_ERR_NOT_MACHO,
              "a bad magic precedes the ADT size cap");

        // D04/D05: a ramdisk/trust size equal to the window is not a
        // space refusal; the ADT-agreement refusal comes first when
        // the tree names neither.
        {
            struct adt_builder minimal;
            uint64_t minimal_size;

            memset(&minimal, 0, sizeof(minimal));
            adt_node(&minimal, "device-tree", 1, 1);
            adt_node(&minimal, "chosen", 1, 1);
            adt_node(&minimal, "memory-map", 1, 0);
            minimal_size = minimal.used;
            build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
            CHECK(pa1q_layout_check(image, IMAGE_SIZE, minimal.bytes, minimal_size,
                                    PA1Q_DEFAULT_WINDOW, 0,
                                    PA1Q_DEFAULT_WINDOW, window_base, &u, &p) ==
                      PA1Q_ERR_ADT,
                  "a window-sized ramdisk the ADT lacks is an ADT refusal");
            CHECK(pa1q_layout_check(image, IMAGE_SIZE, minimal.bytes, minimal_size,
                                    0, PA1Q_DEFAULT_WINDOW,
                                    PA1Q_DEFAULT_WINDOW, window_base, &u, &p) ==
                      PA1Q_ERR_ADT,
                  "a window-sized trust cache the ADT lacks is an ADT refusal");
        }

        // D07/D08/D09: a 2048-byte ramdisk reports the padded page
        // size but copies only its 2048 bytes (padding stays zero);
        // the trust size stays raw.
        {
            uint8_t *rd = malloc(2048);
            uint32_t index;
            int padding_zero = 1;

            CHECK(rd != NULL, "a 2048-byte ramdisk buffer");
            if (rd != NULL) {
                memset(rd, 0x5a, 2048);
                build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
                status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size,
                                     rd, 2048, (uint8_t *)trust, sizeof(trust),
                                     window_base, PA1Q_DEFAULT_WINDOW, video,
                                     command_line, window, &layout);
                CHECK(status == PA1Q_OK &&
                      layout.ramdisk_size == 4096 && layout.trust_size == 2048,
                      "the ramdisk size pads to a page, the trust size stays raw");
                if (status == PA1Q_OK) {
                    CHECK(memcmp(window + (layout.ramdisk - window_base), rd, 2048) == 0,
                          "a 2048-byte ramdisk copies exactly 2048 bytes");
                    for (index = 0; index < 2048; index++) {
                        if (window[(layout.ramdisk - window_base) + 2048 + index] != 0) {
                            padding_zero = 0;
                        }
                    }
                    CHECK(padding_zero, "ramdisk padding past the source stays zero");
                    CHECK(get64(window + (layout.tree - window_base) +
                                adt.ramdisk_offset + 8) == 4096,
                          "the tree RAMDisk length is the padded size, not the raw size");
                }
                free(rd);
            }
        }
        build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    }

    // Round-6 pins. A chosen node whose name is "chosenX" with no NUL
    // (length 7, last byte 'X') is not chosen: the name comparison
    // reaches the terminator byte, and the darwinboot-memory-size
    // under it is then outside the chosen path, so the scan refuses.
    {
        uint8_t manual[4096];
        uint64_t window_decl = PA1Q_DEFAULT_WINDOW;
        uint64_t pair[2] = {0, 0};
        uint64_t manual_size = mnode(manual, 0, "device-tree", 1, 1);
        uint64_t used = 0;
        uint64_t phys = 0;

        put32(manual + manual_size, 2);
        put32(manual + manual_size + 4, 1);
        manual_size += 8;
        manual_size = mprop(manual, manual_size, "name", (const uint8_t *)"chosenX", 7);
        manual_size = mprop(manual, manual_size, "darwinboot-memory-size",
                            (const uint8_t *)&window_decl, 8);
        manual_size = mnode(manual, manual_size, "memory-map", 3, 0);
        manual_size = mprop(manual, manual_size, "RAMDisk", (const uint8_t *)pair, 16);
        manual_size = mprop(manual, manual_size, "TrustCache", (const uint8_t *)pair, 16);

        CHECK(pa1q_layout_check(image, IMAGE_SIZE, manual, manual_size,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &used, &phys) == PA1Q_ERR_ADT,
              "a chosenX node is not the chosen node");
    }

    // A zero window size in the full layout substitutes the declared
    // size, in both the reported layout and the boot_args MemorySize.
    {
        uint64_t standalone_size = build_adt(&adt);

        memset(window, 0xa5, PA1Q_DEFAULT_WINDOW);
        status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, standalone_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), window_base, 0,
                             video, command_line, window, &layout);
        CHECK(status == PA1Q_OK, "a zero window size lays out at the declared size");
        if (status == PA1Q_OK) {
            CHECK(layout.window_size == PA1Q_DEFAULT_WINDOW,
                  "a zero window size reports the declared size");
            CHECK(get64(window + (layout.args - window_base) + 0x478) == PA1Q_DEFAULT_WINDOW,
                  "the boot_args memory size follows the declared size");
        }
    }

    // Sixty-four segments: the parser cap. The layout loop must stop at
    // the count, not read one segment past the array. The pads are one
    // 16 KiB page each: 4 KiB spacing would share a page and overlap.
    {
        uint8_t *command = big_image + 32;
        uint8_t *thread;

        memset(big_image, 0, IMAGE_SIZE);
        put32(big_image + 0x00, 0xfeedfacf);
        put32(big_image + 0x04, 0x0100000c);
        put32(big_image + 0x08, 0);
        put32(big_image + 0x0c, 2);
        put32(big_image + 0x10, 65);
        put32(big_image + 0x14, 64 * 72 + 288);
        command += segment(command, "__TEXT", TEXT_VMADDR, TEXT_VMSIZE,
                           TEXT_FILEOFF, TEXT_FILESIZE, 5);
        for (uint32_t index = 1; index < 62; index++) {
            command += segment(command, "__PAD", TEXT_VMADDR + TEXT_VMSIZE + (index - 1) * 0x4000,
                               0x4000, 0, 0, 1);
        }
        command += segment(command, "__DATA", TEXT_VMADDR + TEXT_VMSIZE + 61 * 0x4000,
                           DATA_VMSIZE, DATA_FILEOFF, DATA_FILESIZE, 3);
        command += segment(command, "__LINKEDIT", TEXT_VMADDR + TEXT_VMSIZE + 61 * 0x4000 + DATA_VMSIZE,
                           LINK_VMSIZE, 0, 0, 1);
        thread = command;
        memset(thread, 0, 288);
        put32(thread + 0x00, 5);
        put32(thread + 0x04, 288);
        put32(thread + 0x08, 6);
        put32(thread + 0x0c, 68);
        put64(thread + 272, ENTRY_VMADDR);
        status = pa1q_layout(big_image, IMAGE_SIZE, adt.bytes, adt_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), window_base,
                             PA1Q_DEFAULT_WINDOW, video, command_line, window, &layout);
        CHECK(status == PA1Q_OK, "a 64-segment image lays out");
    }

    // A tree past 64 KiB: boot_args carries its full length, not the
    // low 16 bits of it.
    {
        uint8_t *manual = malloc(80000);
        uint64_t base_size = build_manual_adt(manual, "chosen", 1, 1, 0, 0, 0, 0, 0, 0);
        uint32_t padlen = (uint32_t)(((70000 - base_size - 36) / 4) * 4);
        uint64_t manual_size = build_manual_adt(manual, "chosen", 1, 1, padlen, 0, 0, 0, 0, 0);

        CHECK(manual != 0 && manual_size > 65536, "the padded tree passes 64 KiB");
        status = pa1q_layout(image, IMAGE_SIZE, manual, manual_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), window_base,
                             PA1Q_DEFAULT_WINDOW, video, command_line, window, &layout);
        CHECK(status == PA1Q_OK, "a 64 KiB-plus tree lays out");
        if (status == PA1Q_OK) {
            CHECK(get32(window + (layout.args - window_base) + 0x68) == manual_size,
                  "the boot_args tree length is the full padded size");
        }
        free(manual);
    }

    // The tree copy reaches the last byte: a trailing property whose
    // final value byte is a sentinel (no patch touches it) lands at
    // the tree end in the window.
    {
        uint8_t manual[4096];
        uint64_t manual_size = build_manual_adt(manual, "chosen", 1, 1, 0, 1, 0, 0, 0, 0);

        memset(window, 0xa5, PA1Q_DEFAULT_WINDOW);
        status = pa1q_layout(image, IMAGE_SIZE, manual, manual_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), window_base,
                             PA1Q_DEFAULT_WINDOW, video, command_line, window, &layout);
        CHECK(status == PA1Q_OK, "a tree ending in a sentinel byte lays out");
        if (status == PA1Q_OK) {
            CHECK(window[(layout.tree - window_base) + manual_size - 1] == 0xee,
                  "the copied tree reaches its last byte");
        }
    }

    // A dram pair without darwinboot-memory-size: only the dram fields
    // are patched, every other tree byte is the input byte.
    {
        uint8_t manual[4096];
        uint8_t expected[4096];
        uint64_t dram_base_off = 0;
        uint64_t dram_size_off = 0;
        uint64_t ramdisk_off = 0;
        uint64_t trust_off = 0;
        uint64_t manual_size = build_manual_adt(manual, "chosen", 0, 1, 0, 0,
                                                &dram_base_off, &dram_size_off,
                                                &ramdisk_off, &trust_off);

        status = pa1q_layout(image, IMAGE_SIZE, manual, manual_size,
                             (uint8_t *)ramdisk, sizeof(ramdisk),
                             (uint8_t *)trust, sizeof(trust), window_base,
                             PA1Q_DEFAULT_WINDOW, video, command_line, window, &layout);
        CHECK(status == PA1Q_OK, "a dram-pair tree without a window size lays out");
        if (status == PA1Q_OK) {
            memcpy(expected, manual, manual_size);
            put64(expected + dram_base_off, window_base);
            put64(expected + dram_size_off, PA1Q_DEFAULT_WINDOW);
            put64(expected + ramdisk_off, layout.ramdisk);
            put64(expected + ramdisk_off + 8, layout.ramdisk_size);
            put64(expected + trust_off, layout.trust);
            put64(expected + trust_off + 8, layout.trust_size);
            CHECK(memcmp(window + (layout.tree - window_base), expected, manual_size) == 0,
                  "only the declared fields are patched without a window size");
        }
    }

    // The DeviceTree VA guard measured from physBase, not the window
    // base: a kernel base just under the physBase threshold (but past
    // the window-base threshold, which sits `offset` lower) passes that
    // guard. Exact equality with the physBase threshold cannot be
    // built: align16k + PAGE + adt_size is a multiple of 4 and the
    // threshold sum is 2^64-1, so the reachable fixture is the
    // largest base below it with a matching block offset. The layout
    // still refuses: memSize (the default window less the offset) is
    // far past the few KiB of headroom above this base, so
    // virtBase+memSize wraps. D2's guard, not the DeviceTree guard,
    // is what refuses it now (see the matching case above).
    {
        static uint8_t edge[IMAGE_SIZE];
        struct adt_builder edge_adt;
        uint64_t edge_adt_size = build_adt(&edge_adt);
        uint64_t edge_base = 0;
        uint64_t used = 0;
        uint64_t phys = 0;
        uint8_t *thread;

        for (uint64_t off = PA1Q_BLOCK - PA1Q_PAGE; off >= PA1Q_PAGE; off -= PA1Q_PAGE) {
            uint64_t delta = align_up(off + 0x1000, 16384) - off + PA1Q_PAGE;
            uint64_t top = ~(uint64_t)0 - delta - edge_adt_size;
            uint64_t eps = ((top & (PA1Q_BLOCK - 1)) - off) & (PA1Q_BLOCK - 1);

            if (eps != 0 && eps < off) { edge_base = top - eps; break; }
            if (off == PA1Q_PAGE) { break; }
        }
        CHECK(edge_base != 0, "a below-threshold VA fixture exists");
        memset(edge, 0, IMAGE_SIZE);
        put32(edge + 0x00, 0xfeedfacf);
        put32(edge + 0x04, 0x0100000c);
        put32(edge + 0x08, 0);
        put32(edge + 0x0c, 2);
        put32(edge + 0x10, 2);
        put32(edge + 0x14, 72 + 288);
        segment(edge + 32, "__TEXT", edge_base, 0x1000, 0, 0x1000, 5);
        thread = edge + 32 + 72;
        memset(thread, 0, 288);
        put32(thread + 0x00, 5);
        put32(thread + 0x04, 288);
        put32(thread + 0x08, 6);
        put32(thread + 0x0c, 68);
        put64(thread + 272, edge_base);
        CHECK(pa1q_layout_check(edge, IMAGE_SIZE, edge_adt.bytes, edge_adt_size,
                                sizeof(ramdisk), sizeof(trust),
                                PA1Q_DEFAULT_WINDOW, window_base,
                                &used, &phys) == PA1Q_ERR_SPACE,
              "a base just below the DeviceTree threshold still wraps virtBase+memSize");
    }

    free(window);

    check_window_choice();
    check_gaps();

    if (failures != 0) {
        printf("window: FAIL (%d)\n", failures);
        return 1;
    }
    printf("window: PASS (layout, boot_args, ADT placeholders, shrink, rejections, gaps, window choice)\n");
    return 0;
}
