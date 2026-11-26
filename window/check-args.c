// Check the boot_args a real kernel and ADT produce, field by field, against
// the structure XNU's pexpert/pexpert/arm64/boot.h declares.
//
//   check-args KERNEL ADT [WINDOW_BASE] [FB_PA FB_BYTES]
//
// The layout code writes boot_args by byte offset (window/pa1q_window.c), so a
// wrong offset, a field XNU reads that was never written, or a physical base
// the bootstrap block map cannot express is invisible until the kernel faults
// with no console. This harness re-declares the structure with the compiler's
// own padding, asserts every offset against the header, lays the window out
// exactly as the injector does, and then reads the result back through the
// struct.
//
// It also pins the one place the late load deliberately differs from
// DarwinBoot: memSize ends at the end of the claimed window
// (physBase + memSize == window end) instead of running one kernel offset past
// it. Both fit XNU; ours never describes memory the injector did not take.
#include "pa1q_video.h"
#include "pa1q_window.h"

#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// pexpert/pexpert/arm64/boot.h, field for field.
struct boot_video {
    unsigned long v_baseAddr;
    unsigned long v_display;
    unsigned long v_rowBytes;
    unsigned long v_width;
    unsigned long v_height;
    unsigned long v_depth;
};

struct boot_args {
    uint16_t Revision;
    uint16_t Version;
    uint64_t virtBase;
    uint64_t physBase;
    uint64_t memSize;
    uint64_t topOfKernelData;
    struct boot_video Video;
    uint32_t machineType;
    void *deviceTreeP;
    uint32_t deviceTreeLength;
    char CommandLine[1024];
    uint64_t bootFlags;
    uint64_t memSizeActual;
};

_Static_assert(offsetof(struct boot_args, virtBase) == 0x08, "virtBase");
_Static_assert(offsetof(struct boot_args, physBase) == 0x10, "physBase");
_Static_assert(offsetof(struct boot_args, memSize) == 0x18, "memSize");
_Static_assert(offsetof(struct boot_args, topOfKernelData) == 0x20, "topOfKernelData");
_Static_assert(offsetof(struct boot_args, Video) == 0x28, "Video");
_Static_assert(offsetof(struct boot_args, machineType) == 0x58, "machineType");
_Static_assert(offsetof(struct boot_args, deviceTreeP) == 0x60, "deviceTreeP");
_Static_assert(offsetof(struct boot_args, deviceTreeLength) == 0x68, "deviceTreeLength");
_Static_assert(offsetof(struct boot_args, CommandLine) == 0x6c, "CommandLine");
_Static_assert(offsetof(struct boot_args, bootFlags) == 0x470, "bootFlags");
_Static_assert(offsetof(struct boot_args, memSizeActual) == 0x478, "memSizeActual");
_Static_assert(sizeof(struct boot_args) == PA1Q_BOOT_ARGS_SIZE, "boot_args size");

static int failures;
static int probing; // the negative probe expects complaints; keep them quiet

#define CHECK(condition, ...)                                                  \
    do {                                                                       \
        if (!(condition)) {                                                    \
            if (!probing) {                                                    \
                fprintf(stderr, "args: FAIL: ");                               \
                fprintf(stderr, __VA_ARGS__);                                  \
                fprintf(stderr, " (%s:%d)\n", __FILE__, __LINE__);             \
            }                                                                  \
            failures++;                                                        \
        }                                                                      \
    } while (0)

struct expected {
    const struct boot_args *args;
    const uint8_t *tree;      // the staged tree, placeholders filled in
    const uint8_t *adt;       // the tree as it came from adtgen
    const struct pa1q_adt *declarations;
    const struct pa1q_kernel *kernel;
    const struct pa1q_window *layout;
    const struct pa1q_video *video;
    uint64_t window_base;
    uint64_t window_size;
    uint64_t adt_size;
    uint64_t fb_pa;
    uint64_t fb_bytes;
};

static uint8_t *slurp(const char *path, uint64_t *size)
{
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

static uint64_t rd64(const uint8_t *at)
{
    uint64_t value = 0;
    for (int index = 7; index >= 0; index--) {
        value = (value << 8) | at[index];
    }
    return value;
}

static void check_tree(const struct expected *e)
{
    uint8_t *want = malloc((size_t)e->adt_size);

    if (want == 0) {
        CHECK(0, "no memory for the tree comparison");
        return;
    }
    memcpy(want, e->adt, (size_t)e->adt_size);
    // The layout writes the DRAM pair into its copy; the comparison is against
    // the ADT with the same placeholders filled in.
    for (int index = 0; index < 8; index++) {
        if (e->declarations->has_dram_base) {
            want[e->declarations->dram_base_offset + index] =
                (uint8_t)(e->window_base >> (index * 8));
        }
        if (e->declarations->has_dram_size) {
            want[e->declarations->dram_size_offset + index] =
                (uint8_t)(e->window_size >> (index * 8));
        }
    }
    CHECK(memcmp(e->tree, want, (size_t)e->adt_size) == 0,
          "the staged tree is not the ADT with the window's DRAM pair");
    free(want);
}

// arm_vm_init()'s arithmetic, with the worst-case physmap slide. The values
// are the ones the pa1q build compiles in: !ARM_LARGE_MEMORY, PTOV_TABLE_SIZE
// 8, a 2 MiB twig, and the 3-level kernel VA window. A window that trips any
// of these panics before the console exists.
//
// arm_init() picks the advertised page size from args->memSize: more than
// 1 GiB gets 16 KiB, otherwise the hardware page (this build has no
// __ARM_16K_PG__, so ARM_PGSHIFT is 12). arm_vm_init()'s round_page(), its
// memSize rounding and the physmap slide all use that value, so the model has
// to as well. A 256 MiB container is a 4 KiB kernel, not the 16 KiB one the
// phone runs with its own boot_args.
static void check_arm_vm_init(const struct expected *e)
{
    const struct boot_args *args = e->args;
    const uint64_t twig = PA1Q_BLOCK;                  // ARM_TT_L2_SIZE, 4K
    const uint64_t ptov = 8;                           // PTOV_TABLE_SIZE
    const uint64_t min_kernel = 0xffffffe000000000ull; // VM_MIN_KERNEL_ADDRESS
    const uint64_t max_kernel = 0xfffffffbffffffffull; // VM_MAX_KERNEL_ADDRESS
    const uint64_t page = args->memSize > (1ull << 30) ? 16384 : 4096;
    const uint64_t page_mask = page - 1;
    const uint64_t arm_pg = 4096;                      // ARM_PGBYTES, alloc_ptpage()
    const uint64_t slide = 0x40000000ull - page;       // < 1 GiB, page aligned
    uint64_t mem_size;
    uint64_t physmap_base;
    uint64_t static_memory_end;
    uint64_t physmap_end;
    uint64_t avail_end;
    uint64_t l1_entries;
    uint64_t pages_used;

    // gPhysSize = mem_size = ((gPhysBase + args->memSize) & ~PAGE_MASK) - gPhysBase
    mem_size = ((args->physBase + args->memSize) & ~page_mask) - args->physBase;
    CHECK(mem_size == args->memSize, "arm_vm_init rounds memSize to %llx",
          (unsigned long long)mem_size);
    avail_end = args->physBase + mem_size;
    CHECK((avail_end & page_mask) == 0, "avail_end is not PAGE_SIZE aligned");
    CHECK(mem_size < (max_kernel - min_kernel) / 2, "memSize trips the VA sanity panic");

    // The non-XNU_MONITOR, !ARM_LARGE_MEMORY branch, with the largest slide.
    physmap_base = args->virtBase + (args->topOfKernelData - args->physBase) + slide;
    static_memory_end = physmap_base + mem_size + ptov * twig;
    physmap_end = physmap_base + args->memSize + ptov * twig;
    CHECK(static_memory_end <= max_kernel, "dynamic_memory_begin is past the kernel VA");
    CHECK(physmap_end <= max_kernel, "physmap_end is past the kernel VA");

    // The DEBUG bootstrap sanity check in arm_vm_init.
    l1_entries = 1 + ((static_memory_end - args->virtBase + (1ull << 30) - 1) >> 30);
    pages_used = 2 * (l1_entries + 1);
    CHECK(pages_used <= 34, "BOOTSTRAP_TABLE_SIZE too small: %llu pages",
          (unsigned long long)pages_used);
    if (!probing) {
        printf("args: arm_vm_init mem_size %llx, physmap %llx, dynamic %llx, "
               "%llu of 34 bootstrap pages\n",
               (unsigned long long)mem_size, (unsigned long long)physmap_base,
               (unsigned long long)static_memory_end, (unsigned long long)pages_used);
    }

    // The dynamic L3 tables are sized from Video as well:
    //   mem_segments = (mem_size + 0x0FFFFFFF) >> 28
    //   va_l1_end = dynamic + ((2 + mem_segments * 10) << 20)
    //             + round_page(height * rowBytes)     (initialize_screen)
    //             + round_page(height * rowBytes)     (XNU_EARLY_BOOT_PROGRESS)
    // The loop takes one hardware page per 2 MiB from avail_start, i.e. from
    // the free tail of the window. The current image is built with
    // XNU_EARLY_BOOT_PROGRESS=1, so the frame is counted twice. A frame that
    // is larger than the panel, or a window whose tables would run past
    // avail_end, faults with the MMU on and no console.
    {
        const uint64_t block = PA1Q_BLOCK;
        const uint64_t frame = (uint64_t)e->video->row_bytes * e->video->height;
        const uint64_t frame_pages = (frame + page_mask) & ~page_mask;
        const uint64_t mem_segments = (mem_size + 0x0FFFFFFFull) >> 28;
        const uint64_t va_span = ((2 + mem_segments * 10) << 20) + 2 * frame_pages;
        const uint64_t va_l1_end = (static_memory_end + va_span + block - 1) & ~(block - 1);
        const uint64_t l3_pages = (va_l1_end - static_memory_end + block - 1) / block;

        CHECK(va_l1_end <= max_kernel, "the dynamic L3 map ends past the kernel VA");
        CHECK(l3_pages * arm_pg <= avail_end - args->topOfKernelData,
              "the dynamic L3 tables do not fit above topOfKernelData");
        if (!probing) {
            printf("args: dynamic L3 map %llx..%llx, %llu tables, frame %llu bytes\n",
                   (unsigned long long)static_memory_end,
                   (unsigned long long)va_l1_end, (unsigned long long)l3_pages,
                   (unsigned long long)frame);
        }
    }

    // first_avail_phys is what pmap_bootstrap hands out first.
    CHECK(args->topOfKernelData >= args->physBase + (e->kernel->end - e->kernel->base),
          "first_avail_phys is below the end of the kernel image");
    CHECK(args->topOfKernelData < avail_end, "first_avail_phys is at or past avail_end");
}

static void check_window(const struct expected *e)
{
    const struct boot_args *args = e->args;
    const struct pa1q_kernel *kernel = e->kernel;
    const struct pa1q_window *layout = e->layout;
    const struct pa1q_video *video = e->video;
    const struct pa1q_adt *declarations = e->declarations;
    uint64_t offset = kernel->base & (PA1Q_BLOCK - 1);

    // 1. The header fields XNU reads before it can print anything.
    CHECK(args->Revision == 2 && args->Version == 2,
          "Revision/Version are %u/%u", args->Revision, args->Version);
    CHECK(args->virtBase == kernel->base, "virtBase %llx, kernel base %llx",
          (unsigned long long)args->virtBase, (unsigned long long)kernel->base);
    CHECK(args->physBase == layout->phys_base, "physBase %llx, layout %llx",
          (unsigned long long)args->physBase, (unsigned long long)layout->phys_base);
    CHECK(args->physBase == e->window_base + offset,
          "physBase is not the window plus the link offset");
    CHECK((args->physBase & (PA1Q_BLOCK - 1)) == (args->virtBase & (PA1Q_BLOCK - 1)),
          "physBase and virtBase disagree below the 2 MiB block size");
    CHECK(args->memSize == e->window_size - offset, "memSize %llx, expected %llx",
          (unsigned long long)args->memSize,
          (unsigned long long)(e->window_size - offset));
    CHECK(args->physBase + args->memSize == e->window_base + e->window_size,
          "memSize does not end at the window end");
    CHECK((args->memSize & 0x3fffull) == 0, "memSize is not 16 KiB aligned");
    CHECK(args->topOfKernelData == e->window_base + layout->used,
          "topOfKernelData %llx, layout used ends at %llx",
          (unsigned long long)args->topOfKernelData,
          (unsigned long long)(e->window_base + layout->used));
    CHECK((args->topOfKernelData & 0x3fffull) == 0, "topOfKernelData is not 16 KiB aligned");
    CHECK(args->topOfKernelData >= layout->args + PA1Q_BOOT_ARGS_SIZE,
          "topOfKernelData is below the end of boot_args");
    CHECK(args->topOfKernelData >= layout->tree + e->adt_size,
          "topOfKernelData is below the end of the device tree");
    CHECK(args->topOfKernelData <= args->physBase + args->memSize,
          "topOfKernelData is past the memory the kernel owns");

    // 2. boot_args sits after the kernel image, inside the window, one page
    //    below the tree, and the tree is byte-identical to the ADT.
    CHECK(layout->args >= layout->phys_base + (kernel->end - kernel->base),
          "boot_args overlaps the kernel image");
    CHECK(layout->tree == layout->args + PA1Q_PAGE, "the tree is not one page after boot_args");
    CHECK(layout->tree + e->adt_size <= e->window_base + e->window_size,
          "the tree runs past the window");
    CHECK(args->deviceTreeP == (void *)(uintptr_t)layout->device_tree,
          "deviceTreeP %p, layout %llx", args->deviceTreeP,
          (unsigned long long)layout->device_tree);
    CHECK(layout->device_tree == kernel->base + (layout->tree - layout->phys_base),
          "the tree virtual address is not virtBase + its window offset");
    CHECK(layout->device_tree >= args->virtBase &&
          layout->device_tree + e->adt_size <= args->virtBase + args->memSize,
          "the tree virtual address is outside the kernel's mapped memory");
    CHECK(args->deviceTreeLength == e->adt_size, "deviceTreeLength %u, ADT %llu",
          args->deviceTreeLength, (unsigned long long)e->adt_size);

    // 3. Video is the frame the module painted and the map extended to.
    CHECK((args->Video.v_baseAddr & ~1ul) == e->fb_pa,
          "Video.v_baseAddr %lx, framebuffer %llx",
          args->Video.v_baseAddr, (unsigned long long)e->fb_pa);
    CHECK((args->Video.v_baseAddr & 1) != 0,
          "Video.v_baseAddr is not marked physical");
    CHECK(args->Video.v_display == 0, "Video.v_display %lu", args->Video.v_display);
    CHECK(args->Video.v_rowBytes == video->row_bytes, "Video.v_rowBytes %lu, expected %llu",
          args->Video.v_rowBytes, (unsigned long long)video->row_bytes);
    CHECK(args->Video.v_width == video->width, "Video.v_width %lu", args->Video.v_width);
    CHECK(args->Video.v_height == video->height, "Video.v_height %lu", args->Video.v_height);
    CHECK(args->Video.v_depth == video->depth, "Video.v_depth %lu", args->Video.v_depth);
    CHECK((args->Video.v_baseAddr & ~1ul) +
          args->Video.v_rowBytes * args->Video.v_height <=
          e->fb_pa + e->fb_bytes, "one frame runs past the splash region");
    CHECK(args->machineType == 0, "machineType %u", args->machineType);
    CHECK(args->bootFlags == 0, "bootFlags %llx", (unsigned long long)args->bootFlags);

    // 4. CommandLine is a NUL-terminated string inside its field.
    CHECK(memchr(args->CommandLine, 0, sizeof(args->CommandLine)) != NULL,
          "CommandLine is not terminated");
    CHECK(strcmp(args->CommandLine, "debug=0x14e") == 0,
          "CommandLine is %s", args->CommandLine);

    // 5. The window deliberately describes itself, and the ADT placeholders
    //    agree with it. memSizeActual stays the container size like DarwinBoot,
    //    so the booter's own 16 KiB is visible to ml_get_booter_memory_size().
    CHECK(args->memSizeActual == e->window_size, "memSizeActual %llx, window %llu",
          (unsigned long long)args->memSizeActual, (unsigned long long)e->window_size);
    CHECK(args->memSizeActual >= args->memSize, "memSizeActual is below memSize");
    if (declarations->has_dram_base) {
        CHECK(rd64(e->tree + declarations->dram_base_offset) == e->window_base,
              "ADT dram-base is not the window base");
    }
    if (declarations->has_dram_size) {
        CHECK(rd64(e->tree + declarations->dram_size_offset) == e->window_size,
              "ADT dram-size is not the window size");
    }

    // 6. The physical entry the stub jumps to is the image's entry point moved
    //    by the same delta, and the block maps can express it.
    CHECK(layout->entry == layout->phys_base + (kernel->entry - kernel->base),
          "physical entry is not the image entry plus the delta");
    CHECK((layout->entry & (PA1Q_BLOCK - 1)) == (kernel->entry & (PA1Q_BLOCK - 1)),
          "the entry's low block bits do not survive the move");
}

// early_boot_progress_init() paints the only screen that can report a fault
// before the console exists. Pagani's geometry() rejects the boot_args Video
// silently (it returns without painting), so a frame the module accepted but
// that function does not would look exactly like a dead jump: a phone that
// reboots with nothing on the panel. The numbers are BootProgress.c's:
// SCALE 3, CELL 6*SCALE, LINE 14*SCALE, LOG_TOP 6, and a 64 MiB frame cap.
static void check_video_geometry(const struct expected *e)
{
    const struct boot_args *args = e->args;
    const struct pa1q_video *video = e->video;
    const uint64_t cell = 18;   // 6 * SCALE
    const uint64_t line = 42;   // 14 * SCALE
    const uint64_t top = 6;     // LOG_TOP
    const uint64_t bytes = (uint64_t)video->row_bytes * video->height;

    if (!video->base) {
        CHECK(args->Video.v_baseAddr == 0,
              "no frame, but Video.v_baseAddr is %lx", args->Video.v_baseAddr);
        return;
    }
    CHECK((video->base & 3) == 0, "the frame is not 4-byte aligned");
    CHECK((video->depth & 255) == 32, "the frame is not 32-bit deep");
    CHECK(video->width >= cell && video->width <= 8192,
          "width %llu is outside geometry()'s range",
          (unsigned long long)video->width);
    CHECK(video->height >= (top + 1) * line && video->height <= 8192,
          "height %llu is outside geometry()'s range",
          (unsigned long long)video->height);
    CHECK(video->row_bytes >= video->width * 4 && video->row_bytes <= 32768 &&
          (video->row_bytes & 3) == 0,
          "rowBytes %llu is outside geometry()'s range",
          (unsigned long long)video->row_bytes);
    CHECK(bytes <= 64ull * 1024 * 1024, "the frame is larger than the 64 MiB cap");
    CHECK(video->base <= UINTPTR_MAX - bytes, "the frame wraps the address space");
}

int main(int argc, char **argv)
{
    uint8_t *image;
    uint8_t *adt;
    uint8_t *window;
    uint64_t image_size = 0;
    uint64_t adt_size = 0;
    uint64_t window_base = 0;
    uint64_t window_size;
    uint64_t fb_pa = 0xfc800000ull;
    uint64_t fb_bytes = 45088768ull;
    uint64_t video_block[6];
    struct pa1q_adt declarations;
    struct pa1q_kernel kernel;
    struct pa1q_video video;
    struct pa1q_window layout;
    struct expected expected;
    struct boot_args *args;
    uint8_t *tree;

    if (argc < 3 || argc > 6) {
        fprintf(stderr, "usage: %s KERNEL ADT [WINDOW_BASE] [FB_PA FB_BYTES]\n", argv[0]);
        return 2;
    }
    if (argc >= 4) {
        window_base = strtoull(argv[3], 0, 0);
    }
    if (argc == 6) {
        fb_pa = strtoull(argv[4], 0, 0);
        fb_bytes = strtoull(argv[5], 0, 0);
    }
    image = slurp(argv[1], &image_size);
    adt = slurp(argv[2], &adt_size);
    if (image == 0 || adt == 0) {
        fprintf(stderr, "args: cannot read %s\n", image == 0 ? argv[1] : argv[2]);
        return 1;
    }
    if (pa1q_parse_kernel(image, image_size, &kernel) != PA1Q_OK) {
        fprintf(stderr, "args: kernel parse error\n");
        return 1;
    }
    if (pa1q_scan_adt(adt, adt_size, &declarations) != PA1Q_OK) {
        fprintf(stderr, "args: ADT scan error\n");
        return 1;
    }
    window_size = declarations.has_window_size ? declarations.window_size
                                               : PA1Q_DEFAULT_WINDOW;
    if (window_base == 0) {
        struct pa1q_exclude excludes[2] = {
            {fb_pa, fb_pa + fb_bytes},
            {0x80000000ull, 0x81200000ull},
        };
        if (pa1q_choose_window(0x80000000ull, 0xb00000000ull, window_size, excludes, 2,
                               &window_base) != PA1Q_OK) {
            fprintf(stderr, "args: no window\n");
            return 1;
        }
    }

    // The Video block the module builds for the screen it found.
    {
        struct pa1q_video_request request;
        memset(&request, 0, sizeof(request));
        request.address = fb_pa;
        request.region_bytes = fb_bytes;
        if (pa1q_video_setup(&request, &video) != PA1Q_VIDEO_OK) {
            fprintf(stderr, "args: video setup failed\n");
            return 1;
        }
        pa1q_video_boot_args(&video, video_block);
    }

    window = calloc(1, (size_t)window_size);
    if (window == 0) {
        fprintf(stderr, "args: no memory\n");
        return 1;
    }
    if (pa1q_layout(image, image_size, adt, adt_size, 0, 0, 0, 0, window_base,
                    window_size, video_block, "debug=0x14e", window,
                    &layout) != PA1Q_OK) {
        fprintf(stderr, "args: layout error\n");
        return 1;
    }

    args = (struct boot_args *)(void *)(window + (layout.args - window_base));
    tree = window + (layout.tree - window_base);

    printf("args: window %llx size %llu, phys %llx, args %llx, tree %llx, used %llu\n",
           (unsigned long long)window_base, (unsigned long long)window_size,
           (unsigned long long)layout.phys_base, (unsigned long long)layout.args,
           (unsigned long long)layout.tree, (unsigned long long)layout.used);

    expected.args = args;
    expected.tree = tree;
    expected.adt = adt;
    expected.declarations = &declarations;
    expected.kernel = &kernel;
    expected.layout = &layout;
    expected.video = &video;
    expected.window_base = window_base;
    expected.window_size = window_size;
    expected.adt_size = adt_size;
    expected.fb_pa = fb_pa;
    expected.fb_bytes = fb_bytes;

    failures = 0;
    check_tree(&expected);
    check_window(&expected);
    check_video_geometry(&expected);
    check_arm_vm_init(&expected);
    if (failures != 0) {
        fprintf(stderr, "args: %d check(s) failed\n", failures);
        return 1;
    }

    // 7. The checks above must be able to fail. Corrupt one field of a copy of
    //    the same boot_args and require a complaint, so a checker that silently
    //    skipped its work cannot pass.
    {
        uint8_t copy[PA1Q_BOOT_ARGS_SIZE];

        memcpy(copy, args, sizeof(copy));
        ((struct boot_args *)(void *)copy)->memSize += PA1Q_BLOCK;
        expected.args = (const struct boot_args *)(const void *)copy;
        failures = 0;
        probing = 1;
        check_tree(&expected);
        check_window(&expected);
        check_arm_vm_init(&expected);
        probing = 0;
        if (failures == 0) {
            fprintf(stderr, "args: probe: a wrong memSize was not caught\n");
            return 1;
        }
        printf("args: probe: a wrong memSize is caught\n");
    }

    free(window);
    free(image);
    free(adt);
    printf("args: pass\n");
    return 0;
}
