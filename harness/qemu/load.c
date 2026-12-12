// Host tool: lay the real kernel into a window the way the injector does.
//
//   load KERNEL ADT OUTDIR WINDOW_BASE WINDOW_SIZE [CMDLINE]
//
// It calls the same window/pa1q_window.c the module calls, writes the bytes it
// produced to OUTDIR/window.bin (loaded at WINDOW_BASE by QEMU), and writes
// OUTDIR/layout.env with the addresses the EL1 entry fixture needs. No phone,
// no kernel headers: this is the injector's own arithmetic on the host.
#define _POSIX_C_SOURCE 200809L
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/stat.h>
#include <unistd.h>

#include "pa1q_video.h"
#include "pa1q_window.h"

static uint8_t *read_file(const char *path, uint64_t *size) {
    // open(O_NONBLOCK) + fstat before any blocking read: a plain fopen
    // of a FIFO blocks until a writer appears, and fseek/ftell on a
    // directory reported ENOMEM from a failed huge malloc instead of
    // naming the path. Refuse every non-regular input by name; the size
    // comes from fstat, and a size re-check after the read refuses a
    // file that grew or shrank mid-read instead of silently using a
    // torn prefix (grow) or reporting a bare Success (shrink).
    int fd = open(path, O_RDONLY | O_NONBLOCK);
    struct stat st;
    uint8_t *data;
    FILE *file;
    uint64_t length;

    if (fd < 0) {
        perror(path);
        return NULL;
    }
    if (fstat(fd, &st) != 0) {
        perror(path);
        close(fd);
        return NULL;
    }
    if (!S_ISREG(st.st_mode)) {
        fprintf(stderr, "load: %s is not a regular file\n", path);
        close(fd);
        return NULL;
    }
    length = (uint64_t)st.st_size;
    file = fdopen(fd, "rb");
    if (file == NULL) {
        perror(path);
        close(fd);
        return NULL;
    }
    data = malloc((size_t)length ? (size_t)length : 1);
    if (data == NULL) {
        perror("malloc");
        fclose(file);
        return NULL;
    }
    if (length != 0 && fread(data, 1, (size_t)length, file) != (size_t)length) {
        if (feof(file))
            fprintf(stderr, "load: %s changed size while reading\n", path);
        else
            perror(path);
        free(data);
        fclose(file);
        return NULL;
    }
    if (fstat(fileno(file), &st) != 0) {
        perror(path);
        free(data);
        fclose(file);
        return NULL;
    }
    if ((uint64_t)st.st_size != length) {
        fprintf(stderr, "load: %s changed size while reading\n", path);
        free(data);
        fclose(file);
        return NULL;
    }
    fclose(file);
    *size = length;
    return data;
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

static uint32_t load_u32(const uint8_t *at) {
    return (uint32_t)at[0] | ((uint32_t)at[1] << 8) |
           ((uint32_t)at[2] << 16) | ((uint32_t)at[3] << 24);
}

static uint64_t load_u64(const uint8_t *at) {
    return (uint64_t)load_u32(at) | ((uint64_t)load_u32(at + 4) << 32);
}

// The kernel is not stripped, so the harness can name the vector table the
// kernel installs. That turns "the fault is somewhere in the image" into "the
// kernel got far enough to install its own exception vectors".
static uint64_t find_symbol(const uint8_t *image, uint64_t size, const char *name) {
    uint64_t name_length = strlen(name);
    uint32_t count;
    uint64_t offset;
    uint32_t symoff;
    uint32_t nsyms;
    uint32_t stroff;
    uint32_t strsize;

    if (size < 32 || load_u32(image) != 0xfeedfacfu) { return 0; }
    count = load_u32(image + 16);
    offset = 32;
    for (uint32_t index = 0; index < count; index++) {
        uint32_t command;
        uint32_t length;

        if (offset + 8 > size) { return 0; }
        command = load_u32(image + offset);
        length = load_u32(image + offset + 4);
        if (length < 8 || offset + length > size) { return 0; }
        if (command == 0x2 && length >= 24) { // LC_SYMTAB
            symoff = load_u32(image + offset + 8);
            nsyms = load_u32(image + offset + 12);
            stroff = load_u32(image + offset + 16);
            strsize = load_u32(image + offset + 20);
            if ((uint64_t)symoff + (uint64_t)nsyms * 16 > size ||
                (uint64_t)stroff + strsize > size) {
                return 0;
            }
            for (uint32_t symbol = 0; symbol < nsyms; symbol++) {
                const uint8_t *entry = image + symoff + (uint64_t)symbol * 16;
                uint32_t string = load_u32(entry);

                if (string >= strsize) { continue; }
                if (strsize - string < name_length + 1) { continue; }
                if (memcmp(image + stroff + string, name, name_length) == 0 &&
                    image[(uint64_t)stroff + string + name_length] == 0) {
                    return load_u64(entry + 8);
                }
            }
            return 0;
        }
        offset += length;
    }
    return 0;
}

int main(int argc, char **argv) {
    const char *kernel_path;
    const char *adt_path;
    const char *output_dir;
    uint64_t window_base;
    uint64_t window_size;
    uint8_t *image;
    uint8_t *adt;
    uint8_t *window;
    uint64_t image_size;
    uint64_t adt_size;
    uint64_t used = 0;
    uint64_t phys_base = 0;
    uint64_t need;
    uint64_t video[6] = { 0, 0, 0, 0, 0, 0 };
    uint64_t fb_bytes = 0;
    const char *video_env = getenv("PA1Q_VIDEO");
    const char *command_line = "-v serial=0 debug=0x14e";
    struct pa1q_window layout;
    struct pa1q_kernel parsed;
    uint64_t image_bytes;
    uint64_t vector_symbol;
    char path[4096];
    char tmp_path[4096];
    FILE *file;
    int status;

    if (argc != 6 && argc != 7) {
        fprintf(stderr, "usage: %s KERNEL ADT OUTDIR WINDOW_BASE WINDOW_SIZE [CMDLINE]\n", argv[0]);
        return 2;
    }
    kernel_path = argv[1];
    adt_path = argv[2];
    output_dir = argv[3];
    if (argc == 7) {
        command_line = argv[6];
    }
    if (parse_size(argv[4], &window_base) != 0 ||
        parse_size(argv[5], &window_size) != 0) {
        fprintf(stderr, "load: bad window base or size\n");
        return 2;
    }

    // WIDTH/HEIGHT are parsed unconditionally, like BOOT_MPIDR below:
    // parsed only inside the video block, a bad spelling with PA1Q_VIDEO
    // unset/empty was silently ignored (rc 0, headless) instead of
    // refusing by name. Empty/unset keeps the panel defaults (0 here;
    // pa1q_video_setup substitutes them). Valid values without a video
    // base are still unused, just not unchecked.
    uint64_t video_width = 0;
    uint64_t video_height = 0;
    {
        const char *width_env = getenv("PA1Q_VIDEO_WIDTH");
        const char *height_env = getenv("PA1Q_VIDEO_HEIGHT");

        if (width_env && *width_env &&
            parse_size(width_env, &video_width) != 0) {
            fprintf(stderr, "load: bad PA1Q_VIDEO_WIDTH\n");
            return 2;
        }
        if (height_env && *height_env &&
            parse_size(height_env, &video_height) != 0) {
            fprintf(stderr, "load: bad PA1Q_VIDEO_HEIGHT\n");
            return 2;
        }
    }

    // An optional linear framebuffer, handed to the kernel exactly as the
    // module does: the Video block the module builds, not a test-only variant.
    if (video_env && *video_env) {
        struct pa1q_video_request request;
        struct pa1q_video frame;
        uint64_t video_pa;

        // Page aligned, like the module's fb check: BootProgress refuses a
        // base with low bits set, and a page offset cannot be represented
        // in the mapping the kernel builds.
        if (parse_size(video_env, &video_pa) != 0 || video_pa == 0 ||
            (video_pa & 0xfff) != 0) {
            fprintf(stderr, "load: bad PA1Q_VIDEO\n");
            return 2;
        }
        memset(&request, 0, sizeof(request));
        request.address = video_pa;
        // Test seam for the zero-block refusal below: dimensions inside
        // pa1q_video_setup limits but outside BootProgress geometry
        // (width > 8192, height < 294) make pa1q_video_boot_args zero
        // the block. Unset/empty keeps the panel defaults, like a
        // request with width/height 0 in the module.
        request.width = video_width;
        request.height = video_height;
        if (pa1q_video_setup(&request, &frame) != PA1Q_VIDEO_OK) {
            fprintf(stderr, "load: the video request is invalid\n");
            return 1;
        }
        // The module refuses a framebuffer inside the window (handoff.c);
        // the loader handing one to the kernel would point boot_args'
        // Video block into the payload it just laid out.
        if (pa1q_video_overlaps(&frame, window_base, window_size, 0)) {
            fprintf(stderr, "load: the framebuffer overlaps the window\n");
            return 1;
        }
        fb_bytes = frame.bytes;
        // The stub paints and cleans only the bar: entry.S stores
        // (fb_bytes >> 4) & ~7 bytes and cleans [base, base +
        // (fb_bytes >> 4)). host.S maps a single 1 GiB block for the
        // framebuffer, so a bar crossing into the next block would
        // paint unmapped. Refuse that here; mapping both blocks in
        // host.S is the deferred fix, not this minimal refusal.
        if (video_pa != 0 &&
            (video_pa & 0x3fffffff) + (fb_bytes >> 4) > 0x40000000) {
            fprintf(stderr, "load: the framebuffer bar crosses a 1 GiB block boundary\n");
            return 1;
        }
        pa1q_video_boot_args(&frame, video);
        // pa1q_video_boot_args zeroes the block for geometry BootProgress
        // refuses (handoff.c refuses the jump there). A set PA1Q_VIDEO
        // arriving here with a zero block would silently boot headless
        // while boot.sh dumps and checks a painted screen: refuse.
        if (video[0] == 0) {
            fprintf(stderr, "load: PA1Q_VIDEO geometry is outside the BootProgress limits\n");
            return 1;
        }
    }

    image = read_file(kernel_path, &image_size);
    adt = read_file(adt_path, &adt_size);
    if (image == NULL || adt == NULL) {
        free(image);
        free(adt);
        return 1;
    }

    // An output must never name an input: the temp+rename publish would
    // otherwise destroy the very kernel/ADT just read (inputs are fully
    // in memory, so nothing corrupts mid-run, but a successful rc 0 load
    // replaced the caller's kernel file). stat follows symlinks, so a
    // link onto an input refuses too. Too-long candidates are skipped:
    // the publish below refuses those by name with rc 2 either way.
    {
        static const char *const suffixes[] = {
            "/window.bin", "/window.bin.tmp", "/layout.env", "/layout.env.tmp"
        };
        struct stat kernel_st, adt_st;
        size_t i;

        if (stat(kernel_path, &kernel_st) == 0 && stat(adt_path, &adt_st) == 0) {
            for (i = 0; i < sizeof(suffixes) / sizeof(suffixes[0]); i++) {
                char candidate[4096];
                struct stat out_st;
                int n = snprintf(candidate, sizeof(candidate), "%s%s",
                                 output_dir, suffixes[i]);

                if (n < 0 || (size_t)n >= sizeof(candidate) ||
                    stat(candidate, &out_st) != 0)
                    continue;
                if (out_st.st_dev == kernel_st.st_dev &&
                    out_st.st_ino == kernel_st.st_ino) {
                    fprintf(stderr, "load: output %s would overwrite kernel input %s\n",
                            candidate, kernel_path);
                    free(image);
                    free(adt);
                    return 2;
                }
                if (out_st.st_dev == adt_st.st_dev &&
                    out_st.st_ino == adt_st.st_ino) {
                    fprintf(stderr, "load: output %s would overwrite ADT input %s\n",
                            candidate, adt_path);
                    free(image);
                    free(adt);
                    return 2;
                }
            }
        }
    }

    // Mirror the module. XNU matches MPIDR_EL1 against the cpu nodes' "reg", so
    // BOOT_MPIDR lets a run name a core other than the one QEMU starts: that is
    // the host-generated tree the phone jump used to hand XNU.
    {
        const char *mpidr_env = getenv("BOOT_MPIDR");
        uint64_t mpidr = 0;

        if (mpidr_env && *mpidr_env && parse_size(mpidr_env, &mpidr) != 0) {
            fprintf(stderr, "load: bad BOOT_MPIDR\n");
            return 2;
        }
        status = pa1q_adt_set_boot_cpu(adt, adt_size, mpidr);
        if (status < 0) {
            fprintf(stderr, "load: the tree names no cpu\n");
            return 1;
        }
        printf("load: boot cpu %d for MPIDR %#llx\n", status,
               (unsigned long long)mpidr);
    }

    status = pa1q_layout_check(image, image_size, adt, adt_size, 0, 0,
                               window_size, window_base, &used, &phys_base);
    if (status != PA1Q_OK) {
        fprintf(stderr, "load: the layout rejects the inputs (%d)\n", status);
        free(image);
        free(adt);
        return 1;
    }
    need = pa1q_window_need(used);
    if (need == 0 || need > window_size || used + PA1Q_BLOCK > window_size) {
        fprintf(stderr, "load: window %llu is too small for used %llu (need %llu)\n",
                (unsigned long long)window_size, (unsigned long long)used,
                (unsigned long long)need);
        free(image);
        free(adt);
        return 1;
    }

    window = calloc(1, (size_t)window_size);
    if (window == NULL) {
        perror("calloc");
        free(image);
        free(adt);
        return 1;
    }
    status = pa1q_layout(image, image_size, adt, adt_size, NULL, 0, NULL, 0,
                         window_base, window_size, video, command_line,
                         window, &layout);
    if (status != PA1Q_OK) {
        fprintf(stderr, "load: the layout failed (%d)\n", status);
        free(window);
        free(image);
        free(adt);
        return 1;
    }
    // need was sized from the check's used; a different layout answer
    // means the inputs were not the same bytes (handoff.c:2814).
    if (layout.used != used) {
        fprintf(stderr, "load: the layout used %llu, not %llu\n",
                (unsigned long long)layout.used, (unsigned long long)used);
        free(window);
        free(image);
        free(adt);
        return 1;
    }

    if (snprintf(path, sizeof(path), "%s/window.bin", output_dir) >=
            (int)sizeof(path) ||
        snprintf(tmp_path, sizeof(tmp_path), "%s/window.bin.tmp", output_dir) >=
            (int)sizeof(tmp_path)) {
        fprintf(stderr, "load: output path too long\n");
        free(window);
        free(image);
        free(adt);
        return 2;
    }
    // Publish via temp+rename, like virt-dt.c: fopen(window.bin, "wb")
    // truncates first, so a kill or short write mid-publish left a
    // partial window and destroyed a prior good one in the same dir.
    // Consumers read only after rc 0 today, but the partial state was
    // on disk in a reused out dir; rename makes each file whole.
    file = fopen(tmp_path, "wb");
    if (file == NULL) {
        perror(path);
        free(window);
        free(image);
        free(adt);
        return 1;
    }
    // Always close, even after a short write: || would skip fclose and
    // perror would then report whatever errno the short write left.
    {
        int written = fwrite(window, 1, (size_t)window_size, file) ==
                      (size_t)window_size;
        int closed = fclose(file) == 0;

        if (!written || !closed) {
            fprintf(stderr, "load: cannot write %s\n", path);
            remove(tmp_path);
            free(window);
            free(image);
            free(adt);
            return 1;
        }
    }
    if (rename(tmp_path, path) != 0) {
        fprintf(stderr, "load: cannot rename %s to %s\n", tmp_path, path);
        remove(tmp_path);
        free(window);
        free(image);
        free(adt);
        return 1;
    }

    if (pa1q_parse_kernel(image, image_size, &parsed) != PA1Q_OK) {
        fprintf(stderr, "load: the Mach-O does not parse\n");
        free(image);
        free(adt);
        return 1;
    }
    image_bytes = parsed.end - parsed.base;
    vector_symbol = find_symbol(image, image_size, "_ExceptionVectorsBase");
    // First symbol whose page end wraps: max-0x1000+1. Efff still fits.
    if (vector_symbol >= ~(uint64_t)0 - 0x1000 + 1) {
        fprintf(stderr, "load: _ExceptionVectorsBase %#llx leaves no room for its page\n",
                (unsigned long long)vector_symbol);
        free(window);
        free(image);
        free(adt);
        return 1;
    }

    if (snprintf(path, sizeof(path), "%s/layout.env", output_dir) >=
            (int)sizeof(path) ||
        snprintf(tmp_path, sizeof(tmp_path), "%s/layout.env.tmp", output_dir) >=
            (int)sizeof(tmp_path)) {
        fprintf(stderr, "load: output path too long\n");
        free(window);
        free(image);
        free(adt);
        return 2;
    }
    // Temp+rename publish, same rationale as window.bin above.
    file = fopen(tmp_path, "w");
    if (file == NULL) {
        perror(path);
        free(window);
        free(image);
        free(adt);
        return 1;
    }
    fprintf(file, "WINDOW_BASE=0x%llx\n", (unsigned long long)layout.physical_base);
    fprintf(file, "WINDOW_SIZE=0x%llx\n", (unsigned long long)layout.window_size);
    fprintf(file, "USED=0x%llx\n", (unsigned long long)layout.used);
    fprintf(file, "NEED=0x%llx\n", (unsigned long long)need);
    fprintf(file, "PHYS_BASE=0x%llx\n", (unsigned long long)layout.phys_base);
    fprintf(file, "ARGS_PA=0x%llx\n", (unsigned long long)layout.args);
    fprintf(file, "ENTRY_PA=0x%llx\n", (unsigned long long)layout.entry);
    fprintf(file, "LINK_BASE=0x%llx\n", (unsigned long long)layout.link_base);
    fprintf(file, "PHYS_END=0x%llx\n", (unsigned long long)(layout.phys_base + image_bytes));
    fprintf(file, "LINK_END=0x%llx\n", (unsigned long long)(layout.link_base + image_bytes));
    fprintf(file, "VECTOR_SYMBOL=0x%llx\n",
            (unsigned long long)vector_symbol);
    fprintf(file, "VECTOR_END=0x%llx\n",
            (unsigned long long)(vector_symbol ? vector_symbol + 0x1000 : 0));
    fprintf(file, "FB_BYTES=0x%llx\n", (unsigned long long)fb_bytes);
    // Always close, even after a failed write: || would skip fclose.
    {
        int written = !ferror(file);
        int closed = fclose(file) == 0;

        if (!written || !closed) {
            // boot.sh sources this file: a short write would surface there as a
            // missing NEED, not as this write failing.
            fprintf(stderr, "load: cannot write %s\n", path);
            remove(tmp_path);
            free(window);
            free(image);
            free(adt);
            return 1;
        }
    }
    if (rename(tmp_path, path) != 0) {
        fprintf(stderr, "load: cannot rename %s to %s\n", tmp_path, path);
        remove(tmp_path);
        free(window);
        free(image);
        free(adt);
        return 1;
    }

    printf("load: window %llx+%llx, kernel phys %llx, args %llx, tree %llx, used %llx, need %llx\n",
           (unsigned long long)layout.physical_base,
           (unsigned long long)layout.window_size,
           (unsigned long long)layout.phys_base,
           (unsigned long long)layout.args,
           (unsigned long long)layout.tree,
           (unsigned long long)layout.used,
           (unsigned long long)need);
    printf("load: entry %llx, device tree %llx\n",
           (unsigned long long)layout.entry,
           (unsigned long long)layout.device_tree);

    free(window);
    free(image);
    free(adt);
    return 0;
}
