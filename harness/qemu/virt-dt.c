// Host tool: write the Apple-format device tree that QEMU virt needs.
//
// The pa1q kernel's platform expert reads the same node shape the phone's tree
// has (adt/pa1q_adt.c); only the SoC addresses differ, because QEMU's GIC and
// PL011 are not an SM8750's. Everything here is a real QEMU virt address, taken
// from the machine's own FDT (`-machine virt,dumpdtb=`), not a guess:
//
//   RAM        0x40000000
//   GICv3 dist 0x08000000 + 0x10000
//   GICv3 rdp  0x080a0000 + 0xf60000
//   PL011      0x09000000
//   timebase   62.5 MHz
//
//   virt-dt --output virt.adt [--memory 0x10000000] [--dram-size 0x20000000]
//           [--cpus 1] [--seed HEX128]
//
// The seed defaults to 00..3f so a failing run is reproducible.
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#include "adt.h"

#define QEMU_GIC_BASE    0x08000000ull
#define QEMU_GIC_SIZE    0x00010000ull
#define QEMU_GICR_OFFSET 0x000a0000ull
#define QEMU_GICR_SIZE   0x00f60000ull
#define QEMU_ARM_IO_BASE 0x08000000ull
#define QEMU_ARM_IO_SIZE 0x04000000ull
#define QEMU_TIMEBASE    62500000u
#define QEMU_CLOCK       1000000000u
#define QEMU_DRAM_BASE   0x40000000ull
#define QEMU_NVRAM_BYTES 8192u
#define QEMU_SEED_BYTES  64u

static void zero_bytes(uint8_t *at, uint64_t length) {
    for (uint64_t index = 0; index < length; index++) { at[index] = 0; }
}

static void write_u32(uint8_t *at, uint32_t value) {
    at[0] = (uint8_t)value;
    at[1] = (uint8_t)(value >> 8);
    at[2] = (uint8_t)(value >> 16);
    at[3] = (uint8_t)(value >> 24);
}

static void write_u64(uint8_t *at, uint64_t value) {
    write_u32(at, (uint32_t)value);
    write_u32(at + 4, (uint32_t)(value >> 32));
}

static uint32_t adler32(const uint8_t *data, uint64_t length) {
    uint32_t a = 1;
    uint32_t b = 0;

    for (uint64_t index = 0; index < length; index++) {
        a = (a + data[index]) % 65521u;
        b = (b + a) % 65521u;
    }
    return (b << 16) | a;
}

// One CHRP NVRAM header: 0x70, checksum, size/16, name[12].
static void nvram_header(uint8_t *at, uint32_t size, const char *name) {
    uint32_t checksum = 0;

    zero_bytes(at, 16);
    at[0] = 0x70;
    at[2] = (uint8_t)(size / 16);
    at[3] = (uint8_t)(size / 16 >> 8);
    for (uint32_t index = 0; name[index] != 0 && index < 12; index++) {
        at[4 + index] = (uint8_t)name[index];
    }
    for (uint32_t index = 0; index < 16; index++) { checksum += at[index]; }
    while (checksum > 255) { checksum = (checksum & 255) + (checksum >> 8); }
    at[1] = (uint8_t)checksum;
}

static void nvram_bank(uint8_t *bank) {
    zero_bytes(bank, QEMU_NVRAM_BYTES);
    nvram_header(bank, 32, "nvram");
    nvram_header(bank + 32, 2064, "common");
    nvram_header(bank + 2096, QEMU_NVRAM_BYTES - 2096, "free");
    write_u32(bank + 16, adler32(bank + 20, QEMU_NVRAM_BYTES - 20));
}

static int chosen(struct adt_builder *tree, const uint8_t *seed,
                  const uint8_t *bank, uint64_t memory_size, uint64_t dram_size,
                  uint64_t panic_log_size, uint32_t nvram_size) {
    if (adt_begin(tree, "chosen") != 0) { return -1; }
    if (adt_prop(tree, "random-seed", seed, QEMU_SEED_BYTES) != 0) { return -1; }
    if (adt_u32(tree, "nvram-bank-size", nvram_size) != 0) { return -1; }
    if (adt_u32(tree, "nvram-bank-count", 1) != 0) { return -1; }
    if (adt_u32(tree, "nvram-current-bank", 0) != 0) { return -1; }
    if (adt_prop(tree, "nvram-proxy-data", bank, QEMU_NVRAM_BYTES) != 0) { return -1; }
    if (adt_string(tree, "osenvironment", "main") != 0) { return -1; }
    if (adt_string(tree, "crypto-hash-method", "sha2-384") != 0) { return -1; }
    if (adt_u64(tree, "dram-base", QEMU_DRAM_BASE) != 0) { return -1; }
    if (adt_u64(tree, "dram-size", dram_size) != 0) { return -1; }
    if (adt_u64(tree, "darwinboot-memory-size", memory_size) != 0) { return -1; }
    if (panic_log_size != 0 &&
        adt_u32(tree, "embedded-panic-log-size", (uint32_t)panic_log_size) != 0) {
        return -1;
    }

    if (adt_begin(tree, "memory-map") != 0) { return -1; }
    if (adt_end(tree) != 0) { return -1; } // memory-map

    if (adt_begin(tree, "manifest-properties") != 0) { return -1; }
    if (adt_end(tree) != 0) { return -1; } // manifest-properties
    return adt_end(tree);                  // chosen
}

// QEMU numbers its CPUs with MPIDR affinity level 0, so cpuN is reg N. The
// pa1q kernel builds its per-CPU table from these nodes and matches each CPU
// by MPIDR at reset, so the reg values are the MPIDRs QEMU will present.
//
// Only the boot CPU is "running"; XNU treats every "running" node as the boot
// CPU and asserts when it finds a second one (machine_routines.c:1141). The
// rest are "waiting", the same split the real device-tree conversion makes
// (enc3l scripts/unixnu/devicetree.py).
static int cpus(struct adt_builder *tree, uint32_t count) {
    char name[16];

    if (adt_begin(tree, "cpus") != 0) { return -1; }
    for (uint32_t index = 0; index < count; index++) {
        snprintf(name, sizeof(name), "cpu%u", index);
        if (adt_begin(tree, name) != 0) { return -1; }
        if (adt_string(tree, "state", index == 0 ? "running" : "waiting") != 0) { return -1; }
        if (adt_u32(tree, "reg", index) != 0) { return -1; }
        if (adt_string(tree, "device_type", "cpu") != 0) { return -1; }
        if (adt_string(tree, "compatible", "arm,cortex-a710") != 0) { return -1; }
        if (adt_u32(tree, "timebase-frequency", QEMU_TIMEBASE) != 0) { return -1; }
        if (adt_u32(tree, "clock-frequency", QEMU_CLOCK) != 0) { return -1; }
        if (adt_end(tree) != 0) { return -1; } // cpuN
    }
    return adt_end(tree);                      // cpus
}

static int psci(struct adt_builder *tree) {
    // XNU's ArmCpu reads /psci/method to pick the conduit; without the node it
    // reports no PSCI (-1001) and never starts a secondary. QEMU virt serves
    // PSCI over SMC at EL2 with virtualization=on.
    if (adt_begin(tree, "psci") != 0) { return -1; }
    if (adt_string(tree, "method", "smc") != 0) { return -1; }
    if (adt_string(tree, "compatible", "arm,psci-1.0") != 0) { return -1; }
    return adt_end(tree);
}

static int arm_io(struct adt_builder *tree) {
    // The 13T's tree carried this as three u64s (child base, parent base,
    // span); QEMU virt's arm-io window is 0x08000000..0x0c000000.
    uint8_t ranges[24];
    uint8_t reg[32];

    write_u64(ranges + 0, 0);
    write_u64(ranges + 8, QEMU_ARM_IO_BASE);
    write_u64(ranges + 16, QEMU_ARM_IO_SIZE);

    write_u64(reg + 0, 0);
    write_u64(reg + 8, QEMU_GIC_SIZE);
    write_u64(reg + 16, QEMU_GICR_OFFSET);
    write_u64(reg + 24, QEMU_GICR_SIZE);

    if (adt_begin(tree, "arm-io") != 0) { return -1; }
    if (adt_string(tree, "device_type", "arm-io") != 0) { return -1; }
    if (adt_u32(tree, "#address-cells", 2) != 0) { return -1; }
    if (adt_u32(tree, "#size-cells", 2) != 0) { return -1; }
    if (adt_prop(tree, "ranges", ranges, sizeof(ranges)) != 0) { return -1; }
    if (adt_begin(tree, "intc") != 0) { return -1; }
    if (adt_string(tree, "compatible", "arm,gic-v3") != 0) { return -1; }
    // The same lookup XNU makes on the phone: property name "interrupt-controller",
    // value "master". QEMU boots without it, but then gPicBase is never mapped and
    // the harness would not exercise the path the phone takes.
    if (adt_string(tree, "interrupt-controller", "master") != 0) { return -1; }
    if (adt_prop(tree, "reg", reg, sizeof(reg)) != 0) { return -1; }
    if (adt_end(tree) != 0) { return -1; } // intc
    return adt_end(tree);                  // arm-io
}

static int hex_nibble(char digit) {
    if (digit >= '0' && digit <= '9') { return digit - '0'; }
    if (digit >= 'a' && digit <= 'f') { return digit - 'a' + 10; }
    if (digit >= 'A' && digit <= 'F') { return digit - 'A' + 10; }
    return -1;
}

static int parse_seed(const char *text, uint8_t *seed) {
    if (strlen(text) != QEMU_SEED_BYTES * 2) { return -1; }
    for (uint32_t index = 0; index < QEMU_SEED_BYTES; index++) {
        int high = hex_nibble(text[index * 2]);
        int low = hex_nibble(text[index * 2 + 1]);

        if (high < 0 || low < 0) { return -1; }
        seed[index] = (uint8_t)((high << 4) | low);
    }
    return 0;
}

static int parse_size(const char *text, uint64_t *value) {
    char *end = NULL;

    errno = 0;
    *value = strtoull(text, &end, 0);
    return errno == 0 && end != text && *end == 0 ? 0 : -1;
}

// XNU reads the embedded panic log from the pram node's reg[0] together with
// chosen/embedded-panic-log-size (pexpert/arm/pe_init.c check_for_panic_log).
static int pram(struct adt_builder *tree, uint64_t address, uint64_t size) {
    uint64_t pair[2];

    pair[0] = address;
    pair[1] = size;
    if (adt_begin(tree, "pram") != 0) { return -1; }
    if (adt_prop(tree, "reg", pair, sizeof(pair)) != 0) { return -1; }
    return adt_end(tree);
}

static void usage(void) {
    fprintf(stderr, "usage: virt-dt --output FILE [--memory SIZE] "
                    "[--dram-size SIZE] [--cpus COUNT] [--seed HEX128] "
                    "[--panic-log ADDR] [--panic-log-size SIZE] "
                    "[--nvram-size SIZE]\n");
}

int main(int argc, char **argv) {
    const char *output = NULL;
    const char *seed_text = NULL;
    uint64_t memory_size = 0x10000000ull;
    uint64_t dram_size = 0x20000000ull;
    uint64_t panic_log = 0;
    uint64_t panic_log_size = 0;
    uint32_t cpu_count = 1;
    // Deliberate fault: a zero bank size makes IODTNVRAM::initImageFormat panic
    // after boot_progress_start. With a framebuffer the panic screen is painted
    // and boot_progress_panic halts; VIDEO_PA=0 leaves the embedded log as the
    // only channel. See harness/qemu/out/panic-channels/README.md.
    uint32_t nvram_size = QEMU_NVRAM_BYTES;
    uint8_t seed[QEMU_SEED_BYTES];
    uint8_t bank[QEMU_NVRAM_BYTES];
    struct adt_builder tree;
    uint8_t *buffer;
    uint64_t size = 0;
    FILE *file;

    for (int index = 1; index < argc; index++) {
        if (strcmp(argv[index], "--output") == 0 && index + 1 < argc) {
            output = argv[++index];
        } else if (strcmp(argv[index], "--memory") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &memory_size) != 0) {
                fprintf(stderr, "virt-dt: bad --memory\n");
                return 2;
            }
        } else if (strcmp(argv[index], "--dram-size") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &dram_size) != 0) {
                fprintf(stderr, "virt-dt: bad --dram-size\n");
                return 2;
            }
        } else if (strcmp(argv[index], "--cpus") == 0 && index + 1 < argc) {
            char *end = NULL;
            unsigned long value = strtoul(argv[++index], &end, 0);
            if (end == argv[index] || *end != 0 || value == 0 || value > 32) {
                fprintf(stderr, "virt-dt: bad --cpus\n");
                return 2;
            }
            cpu_count = (uint32_t)value;
        } else if (strcmp(argv[index], "--nvram-size") == 0 && index + 1 < argc) {
            nvram_size = (uint32_t)strtoull(argv[++index], NULL, 0);
        } else if (strcmp(argv[index], "--seed") == 0 && index + 1 < argc) {
            seed_text = argv[++index];
        } else if (strcmp(argv[index], "--panic-log") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &panic_log) != 0) {
                fprintf(stderr, "virt-dt: bad --panic-log\n");
                return 2;
            }
        } else if (strcmp(argv[index], "--panic-log-size") == 0 && index + 1 < argc) {
            if (parse_size(argv[++index], &panic_log_size) != 0) {
                fprintf(stderr, "virt-dt: bad --panic-log-size\n");
                return 2;
            }
        } else {
            usage();
            return 2;
        }
    }
    if (output == NULL) { usage(); return 2; }
    if (panic_log != 0 &&
        ((panic_log & 0xfffULL) || panic_log_size < 0x10000ULL ||
         (panic_log_size & 0xfffULL) ||
         panic_log + panic_log_size > QEMU_DRAM_BASE + dram_size)) {
        fprintf(stderr, "virt-dt: --panic-log needs a page-aligned region of at "
                        "least 64 KiB inside DRAM\n");
        return 2;
    }
    if (memory_size < 0x10000000ull || memory_size > 0x200000000ull ||
        (memory_size & 0x1fffffull) != 0) {
        fprintf(stderr, "virt-dt: --memory must be 256 MiB..8 GiB in 2 MiB steps\n");
        return 2;
    }
    if (seed_text != NULL) {
        if (parse_seed(seed_text, seed) != 0) {
            fprintf(stderr, "virt-dt: --seed needs 128 hex digits\n");
            return 2;
        }
    } else {
        for (uint32_t index = 0; index < QEMU_SEED_BYTES; index++) {
            seed[index] = (uint8_t)index;
        }
    }
    nvram_bank(bank);

    buffer = malloc(65536);
    if (buffer == NULL) { perror("virt-dt: malloc"); return 1; }
    adt_init(&tree, buffer, 65536);
#define STEP(expr) do { \
        if ((expr) != 0) { \
            fprintf(stderr, "virt-dt: step failed at line %d\n", __LINE__); \
            free(buffer); \
            return 1; \
        } \
    } while (0)
    STEP(adt_begin(&tree, "device-tree"));
    STEP(adt_string(&tree, "model", "qemu-entry-fixture"));
    STEP(adt_string(&tree, "compatible", "linux,dummy-virt"));
    STEP(chosen(&tree, seed, bank, memory_size, dram_size, panic_log_size, nvram_size));
    STEP(cpus(&tree, cpu_count));
    STEP(psci(&tree));
    STEP(arm_io(&tree));
    if (panic_log != 0) {
        STEP(pram(&tree, panic_log, panic_log_size));
    }
    STEP(adt_begin(&tree, "defaults"));
    STEP(adt_u32(&tree, "vmm-present", 1));
    STEP(adt_end(&tree));
    STEP(adt_begin(&tree, "options"));
    STEP(adt_end(&tree));
    STEP(adt_begin(&tree, "product"));
    STEP(adt_string(&tree, "product-name", "QEMU virt"));
    STEP(adt_string(&tree, "model", "linux,dummy-virt"));
    STEP(adt_end(&tree));
    STEP(adt_end(&tree));
#undef STEP
    size = adt_size(&tree);
    if (size == 0) {
        fprintf(stderr, "virt-dt: the tree did not close (depth %u, failed %d, offset %llu)\n",
                tree.depth, tree.failed, (unsigned long long)tree.offset);
        free(buffer);
        return 1;
    }

    file = fopen(output, "wb");
    if (file == NULL) { perror(output); free(buffer); return 1; }
    if (fwrite(buffer, 1, (size_t)size, file) != (size_t)size) {
        perror(output);
        fclose(file);
        free(buffer);
        return 1;
    }
    fclose(file);
    printf("virt-dt: %llu bytes, %llu MiB ceiling, %u cpu%s, GIC %llx, timebase %u\n",
           (unsigned long long)size, (unsigned long long)(memory_size >> 20),
           cpu_count, cpu_count == 1 ? "" : "s",
           (unsigned long long)QEMU_GIC_BASE, QEMU_TIMEBASE);
    free(buffer);
    return 0;
}
