// Lay out a real kernel image and a real ADT with the same code the injector runs.
//
//   check-real KERNEL ADT
//
// KERNEL is the Mach-O the kernel build produced, ADT the tree adtgen emitted.
// The only thing simulated is the trust-cache payload (the ADT's TrustCache entry
// needs bytes, and the layout only cares about their size) and the window base.
//
// Prints the numbers the EL1 module will use and fails if the window cannot hold
// the image. Nothing here touches a phone.
#include "pa1q_window.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

int main(int argc, char **argv) {
    static const uint64_t window_base = 0x48000000ull;
    static uint64_t video[6];
    uint8_t *image;
    uint8_t *adt;
    uint8_t *trust;
    uint8_t *window;
    uint64_t image_size = 0;
    uint64_t adt_size = 0;
    uint64_t window_size;
    struct pa1q_adt declarations;
    struct pa1q_window layout;
    struct pa1q_kernel kernel;
    int status;

    if (argc != 3) {
        fprintf(stderr, "usage: %s KERNEL ADT\n", argv[0]);
        return 2;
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
    window = malloc((size_t)window_size);
    trust = malloc(4096);
    if (window == 0 || trust == 0) {
        fprintf(stderr, "no memory for the window\n");
        return 1;
    }
    memset(trust, 0x5a, 4096);
    video[0] = window_base; // the frame the caller passes; 0 means none
    status = pa1q_layout(image, image_size, adt, adt_size, 0, 0, trust, 4096,
                         window_base, window_size, video, "-v", window, &layout);
    if (status != PA1Q_OK) {
        fprintf(stderr, "window: layout error %d (image %llu bytes, window %llu)\n",
                status, (unsigned long long)image_size, (unsigned long long)window_size);
        return 1;
    }
    if (layout.used > window_size - PA1Q_BLOCK) {
        fprintf(stderr, "window: used %llu does not leave 2 MiB\n",
                (unsigned long long)layout.used);
        return 1;
    }
    if (layout.entry < window_base || layout.entry - window_base >= layout.used ||
        (layout.entry & 3) != 0) {
        fprintf(stderr, "window: entry %llx outside the image\n",
                (unsigned long long)layout.entry);
        return 1;
    }
    printf("kernel: %llu bytes, %u segments, base %llx, entry vmaddr %llx\n",
           (unsigned long long)image_size, kernel.count,
           (unsigned long long)kernel.base, (unsigned long long)kernel.entry);
    printf("window: base %llx size %llu used %llu, args %llx, tree %llx (%llu bytes)\n",
           (unsigned long long)layout.physical_base, (unsigned long long)layout.window_size,
           (unsigned long long)layout.used, (unsigned long long)layout.args,
           (unsigned long long)layout.tree, (unsigned long long)layout.tree_size);
    printf("handoff: entry %llx, device tree %llx, trust %llx+%llu\n",
           (unsigned long long)layout.entry, (unsigned long long)layout.device_tree,
           (unsigned long long)layout.trust, (unsigned long long)layout.trust_size);
    free(window);
    free(trust);
    free(image);
    free(adt);
    return 0;
}
