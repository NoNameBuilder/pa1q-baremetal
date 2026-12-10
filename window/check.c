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
#define TEXT_FILEOFF 0x1000ull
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

    for (uint64_t index = 0; index < TEXT_FILESIZE; index++) {
        image[TEXT_FILEOFF + index] = (uint8_t)(0xa0 + (index & 0x1f));
    }
    for (uint64_t index = 0; index < DATA_FILESIZE; index++) {
        image[DATA_FILEOFF + index] = (uint8_t)(0xb0 + (index & 0x0f));
    }
}

struct adt_builder {
    uint8_t bytes[8192];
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

static uint64_t build_adt(struct adt_builder *b) {
    uint64_t zero = 0;
    uint64_t window = PA1Q_DEFAULT_WINDOW;
    uint64_t pair[2] = {0, 0};

    memset(b, 0, sizeof(*b));

    adt_node(b, "device-tree", 1, 1);

    adt_node(b, "chosen", 4, 1);
    b->window_offset = b->used + 32 + 4;
    adt_prop(b, "darwinboot-memory-size", &window, 8);
    b->dram_base_offset = b->used + 32 + 4;
    adt_prop(b, "dram-base", &zero, 8);
    b->dram_size_offset = b->used + 32 + 4;
    adt_prop(b, "dram-size", &zero, 8);

    adt_node(b, "memory-map", 3, 0);
    b->ramdisk_offset = b->used + 32 + 4;
    adt_prop(b, "RAMDisk", &pair, 16);
    b->trust_offset = b->used + 32 + 4;
    adt_prop(b, "TrustCache", &pair, 16);

    return b->used;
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

    // An exclusion that covers the top 512 MiB pushes the window below it.
    exclude[0].start = 0x360000000ull;
    exclude[0].end = 0x380000000ull;
    CHECK(pa1q_choose_window(ram_start, ram_end, size, exclude, 1, &base) == PA1Q_OK,
          "a window below an exclusion");
    CHECK(base == 0x350000000ull, "the window clears the top exclusion");

    // Two exclusions: the second one, further down, is found after stepping.
    exclude[1].start = 0x349000000ull;
    exclude[1].end = 0x34A000000ull;
    base = 0;
    CHECK(pa1q_choose_window(ram_start, ram_end, size, exclude, 2, &base) == PA1Q_OK,
          "a window below two exclusions");
    CHECK(base + size <= exclude[1].start || base >= exclude[1].end,
          "the window misses the lower exclusion");
    CHECK(base + size <= exclude[0].start || base >= exclude[0].end,
          "the window misses the upper exclusion");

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
    CHECK(pa1q_choose_window(ram_start, ram_end - 4096, size, 0, 0, &base) == PA1Q_OK,
          "an unaligned top still yields a window");
    CHECK((base & (PA1Q_BLOCK - 1)) == 0, "the chosen window is 2 MiB aligned");
    CHECK(base >= ram_start && base + size <= ram_end, "the chosen window is in RAM");
}

// The late load does not ask for "a 256 MiB window"; it splits each live bank
// around the reserved-memory children and takes the largest hole. These are the
// shapes that rule has to get right, including the phone's own 192 MiB bank.
static void check_gaps(void) {
    struct pa1q_exclude exclude[PA1Q_MAX_EXCLUDE + 1];
    struct pa1q_gap gaps[8];
    uint32_t count;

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
        CHECK(pa1q_gaps(0x40000000ull, high, exclude, PA1Q_MAX_EXCLUDE + 1, gaps, 8) == 0,
              "more exclusions than the table holds are refused");
    }
}

int main(void) {
    static uint8_t image[IMAGE_SIZE];
    struct adt_builder adt;
    uint8_t *window;
    uint64_t adt_size;
    uint32_t ramdisk[1024]; // 4 KiB, not a multiple of the page for the test
    uint32_t trust[512];    // 2 KiB
    uint64_t video[6] = {0x47000000, 1, 4320, 1080, 2340, 32};
    const char *command_line = "-v serial=0 debug=0x14e";
    const uint64_t window_base = 0x48000000;
    struct pa1q_window layout;
    struct pa1q_kernel kernel;
    int status;

    memset(ramdisk, 0x5a, sizeof(ramdisk));
    memset(trust, 0x3c, sizeof(trust));

    // A good image, parsed.
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    status = pa1q_parse_kernel(image, IMAGE_SIZE, &kernel);
    CHECK(status == PA1Q_OK, "a good Mach-O parses");
    CHECK(kernel.count == 3, "three segments");
    CHECK(kernel.base == TEXT_VMADDR, "base is __TEXT");
    CHECK(kernel.end == LINK_VMADDR + LINK_VMSIZE, "end is the last segment");
    CHECK(kernel.entry == ENTRY_VMADDR, "entry is LC_UNIXTHREAD's pc");

    // The layout.
    adt_size = build_adt(&adt);
    window = malloc(PA1Q_DEFAULT_WINDOW);
    if (window == 0) { printf("FAIL: no window\n"); return 1; }
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk, sizeof(ramdisk),
                         (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                         video, command_line, window, &layout);
    CHECK(status == PA1Q_OK, "the window lays out");
    if (status != PA1Q_OK) {
        printf("FAIL: layout status %d\n", status);
        free(window);
        return 1;
    }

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
        CHECK(pa1q_window_need(~(uint64_t)0 - PA1Q_PAGE - (PA1Q_BLOCK - 1)) != 0,
              "the largest representable claim is accepted");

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
    CHECK(layout.used == expect_used, "used is 16 KiB aligned");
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

    // boot_args.
    const uint8_t *args = window + (layout.args - window_base);
    CHECK(get32(args + 0x00) == 0x00020002 && get32(args + 0x04) == 0, "revision and version 2");
    CHECK(get64(args + 0x08) == TEXT_VMADDR, "VirtualBase");
    CHECK(get64(args + 0x10) == phys_base, "PhysicalBase");
    CHECK(get64(args + 0x18) == PA1Q_DEFAULT_WINDOW - (TEXT_VMADDR & (PA1Q_BLOCK - 1)),
          "MemorySize starts at the kernel, not the padding");
    CHECK(get64(args + 0x20) == window_base + expect_used, "TopOfKernelData");
    CHECK(get64(args + 0x28) == video[0] && get64(args + 0x48) == video[4], "Video copied");
    CHECK(get64(args + 0x60) == layout.device_tree, "DeviceTree");
    CHECK(get32(args + 0x68) == adt_size, "DeviceTreeLength");
    CHECK(strcmp((const char *)args + 0x6c, command_line) == 0, "CommandLine");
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

    build_macho(image, ENTRY_VMADDR + 1, DATA_VMADDR); // entry not 4-byte aligned
    CHECK(pa1q_parse_kernel(image, IMAGE_SIZE, &kernel) == PA1Q_ERR_ENTRY, "unaligned entry rejected");

    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, 0, 0,
                         (uint8_t *)trust, sizeof(trust), window_base, PA1Q_DEFAULT_WINDOW,
                         video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_ADT, "a trust cache the ADT does not name is rejected");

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

    // boot_args' commandLine holds 1023 chars plus NUL. A longer string must
    // be refused, not truncated mid-token into a boot XNU was never asked for.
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

    // A window below the valid minimum (16 MiB, block-aligned) is refused
    // before the used-bytes check subtracts a block from its size.
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk,
                         sizeof(ramdisk), (uint8_t *)trust, sizeof(trust),
                         window_base, 0x20000, video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_WINDOW, "a sub-minimum window is rejected");

    // The copy adds the segment span to phys_base, so per-segment bounds are
    // not enough: a segment far above __TEXT would make that sum land outside
    // the window. The span itself is refused. (A single segment whose own end
    // wraps is already rejected by the parser.)
    build_macho(image, ENTRY_VMADDR, TEXT_VMADDR + PA1Q_DEFAULT_WINDOW + 0x100000);
    status = pa1q_layout(image, IMAGE_SIZE, adt.bytes, adt_size, (uint8_t *)ramdisk,
                         sizeof(ramdisk), (uint8_t *)trust, sizeof(trust), window_base,
                         PA1Q_DEFAULT_WINDOW, video, command_line, window, &layout);
    CHECK(status == PA1Q_ERR_SPACE, "a segment span wider than the window is rejected");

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
                0x1000, 0x1000, 5);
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
    build_macho(image, ENTRY_VMADDR, DATA_VMADDR);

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
