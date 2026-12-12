// Host checks for the flat device tree: decode it strictly, assert the pa1q
// contract, and prove the failure paths fail.
//
//   adt-check                 run every check
//   adt-check --parse FILE    decode FILE and print its paths
//   adt-check --truncate FILE require every proper prefix of FILE to fail
//                             the fixture decoder
//   adt-check --scan-truncate FILE
//                             require every proper prefix of FILE to fail
//                             the production scanner (pa1q_scan_adt)
//   adt-check --prop FILE NODE NAME
//                             print a property's cells
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <sys/mman.h>

#include "../window/pa1q_window.h"
#include "adt.h"
#include "pa1q_adt.h"

// Round-4: the builder allows 64 CPUs (pa1q_adt.c soc_valid), so a
// generated tree carries 11 scaffold + 64 cpu nodes (+ pram) = 76.
// This fixture parser must decode every tree the builder can emit
// (e.g. virt-dt --cpus 21-32) instead of refusing it as unparseable.
#define MAX_NODES 80
#define MAX_PROPS 24
#define MAX_PATH 192
#define ROOT "/device-tree"

struct prop {
    char name[32];
    const uint8_t *value;
    uint32_t length;
};

struct node {
    char path[MAX_PATH];
    struct prop props[MAX_PROPS];
    uint32_t count;
};

struct tree {
    struct node nodes[MAX_NODES];
    uint32_t count;
};

static int failures;

#define CHECK(condition, message)                                              \
    do {                                                                       \
        if (!(condition)) {                                                    \
            fprintf(stderr, "adt: FAIL: %s (%s:%d)\n", message, __FILE__,     \
                    __LINE__);                                                 \
            failures++;                                                        \
        }                                                                      \
    } while (0)

static uint32_t rd32(const uint8_t *at) {
    return (uint32_t)at[0] | ((uint32_t)at[1] << 8) |
           ((uint32_t)at[2] << 16) | ((uint32_t)at[3] << 24);
}

static uint64_t rd64(const uint8_t *at) {
    return (uint64_t)rd32(at) | ((uint64_t)rd32(at + 4) << 32);
}

static uint64_t align4(uint64_t value) { return (value + 3u) & ~(uint64_t)3u; }

static void wr32(uint8_t *at, uint32_t value) {
    at[0] = (uint8_t)value;
    at[1] = (uint8_t)(value >> 8);
    at[2] = (uint8_t)(value >> 16);
    at[3] = (uint8_t)(value >> 24);
}

static void wr64(uint8_t *at, uint64_t value) {
    wr32(at, (uint32_t)value);
    wr32(at + 4, (uint32_t)(value >> 32));
}

static struct node *find(struct tree *tree, const char *path) {
    for (uint32_t index = 0; index < tree->count; index++) {
        if (strcmp(tree->nodes[index].path, path) == 0) {
            return &tree->nodes[index];
        }
    }
    return NULL;
}

static struct prop *property(struct tree *tree, const char *path, const char *name) {
    struct node *node = find(tree, path);

    if (node == NULL) { return NULL; }
    for (uint32_t index = 0; index < node->count; index++) {
        if (strcmp(node->props[index].name, name) == 0) {
            return &node->props[index];
        }
    }
    return NULL;
}

static int prop_index(struct tree *tree, const char *path, const char *name) {
    struct node *node = find(tree, path);

    if (node == NULL) { return -1; }
    for (uint32_t index = 0; index < node->count; index++) {
        if (strcmp(node->props[index].name, name) == 0) { return (int)index; }
    }
    return -1;
}

static int parse_node(const uint8_t *data, uint64_t size, uint64_t *at,
                      const char *parent, struct tree *tree, int depth) {
    uint32_t props;
    uint32_t children;
    struct node *node;

    // No depth clause: the MAX_NODES cap below refuses a chain past 80
    // nodes long before depth could pass ADT_MAX_DEPTH.
    if (size - *at < 8) { return -1; }
    props = rd32(data + *at);
    children = rd32(data + *at + 4);
    *at += 8;
    if (props > MAX_PROPS || tree->count == MAX_NODES) { return -1; }

    node = &tree->nodes[tree->count];
    node->count = 0;
    node->path[0] = 0;
    for (uint32_t index = 0; index < props; index++) {
        uint32_t length;
        uint32_t name_length = 0;

        if (size - *at < 36) { return -1; }
        length = rd32(data + *at + 32);
        // The 4-byte alignment advance must also fit: a length that exactly
        // fills the buffer unaligned would move *at past size, and the child
        // walk's size-*at check would wrap instead of rejecting. align4(len)
        // >= len, so this one clause also covers length itself.
        if (align4(length) > size - *at - 36) { return -1; }
        // No count clause: props > MAX_PROPS refused above bounds the loop.

        // The name is a NUL-terminated string inside name[32].
        for (; name_length < 32 && data[*at + name_length] != 0; name_length++) { }
        if (name_length == 32 || name_length == 0) { return -1; }
        memcpy(node->props[node->count].name, data + *at, name_length);
        node->props[node->count].name[name_length] = 0;
        node->props[node->count].value = data + *at + 36;
        node->props[node->count].length = length;
        node->count++;
        *at += 36 + align4(length);
    }
    if (node->count == 0 || strcmp(node->props[0].name, "name") != 0) { return -1; }
    if (node->props[0].length == 0 ||
        node->props[0].value[node->props[0].length - 1] != 0) { return -1; }
    if (parent[0] == 0) {
        snprintf(node->path, sizeof(node->path), "/%s", node->props[0].value);
    } else {
        snprintf(node->path, sizeof(node->path), "%s/%s", parent,
                 node->props[0].value);
    }
    tree->count++;

    for (uint32_t index = 0; index < children; index++) {
        if (parse_node(data, size, at, node->path, tree, depth + 1) != 0) {
            return -1;
        }
    }
    return 0;
}

static int parse(const uint8_t *data, uint64_t size, struct tree *tree) {
    uint64_t at = 0;

    memset(tree, 0, sizeof(*tree));
    if (parse_node(data, size, &at, "", tree, 0) != 0) { return -1; }
    return at == size ? 0 : -1;
}

static int string_is(const struct prop *prop, const char *value) {
    size_t length = strlen(value) + 1;

    return prop != NULL && prop->length == length &&
           memcmp(prop->value, value, length) == 0;
}

static uint32_t u32_of(const struct prop *prop) {
    return prop != NULL && prop->length == 4 ? rd32(prop->value) : 0xffffffffu;
}

static uint64_t u64_of(const struct prop *prop) {
    return prop != NULL && prop->length == 8 ? rd64(prop->value) : 0xffffffffffffffffull;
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

static int nvram_ok(const uint8_t *bank, uint32_t length) {
    static const uint32_t offsets[] = { 0, 32, 2096 };

    if (length < PA1Q_NVRAM_MIN || length > PA1Q_NVRAM_BYTES) { return 0; }
    for (uint32_t index = 0; index < 3; index++) {
        uint32_t at = offsets[index];
        uint32_t sum = 0;
        uint32_t expected = bank[at + 1];

        if (bank[at] != 0x70) { return 0; }
        bank += at;
        for (uint32_t byte = 0; byte < 16; byte++) {
            sum += byte == 1 ? 0 : bank[byte];
        }
        while (sum > 255) { sum = (sum & 255) + (sum >> 8); }
        if (sum != expected) { return 0; }
        bank -= at;
    }
    return rd32(bank + 16) == adler32(bank + 20, length - 20);
}

// The checksum recompute above hides a wrong header name or size field: a
// bank whose headers said anything at all would still checksum. Pin the
// three headers' signature, size-in-16s, name and zero pad to byte 15.
static int nvram_headers_ok(const uint8_t *bank, uint32_t length) {
    static const char *const names[] = { "nvram", "common", "free" };
    static const uint32_t offsets[] = { 0, 32, 2096 };
    static const uint32_t sizes[] = { 32, 2064, 0 };

    if (length < 2096 + 16) { return 0; }
    for (uint32_t index = 0; index < 3; index++) {
        uint32_t at = offsets[index];
        uint32_t segment = index == 2 ? length - 2096 : sizes[index];
        uint32_t stored = (uint32_t)bank[at + 2] | ((uint32_t)bank[at + 3] << 8);
        size_t name_length = strlen(names[index]);

        if (bank[at] != 0x70 || stored != segment / 16 ||
            memcmp(bank + at + 4, names[index], name_length) != 0) {
            return 0;
        }
        for (uint32_t pad = 4 + (uint32_t)name_length; pad < 16; pad++) {
            if (bank[at + pad] != 0) { return 0; }
        }
    }
    return 1;
}

static int zero_pair_ok(const struct prop *prop) {
    if (prop == NULL || prop->length != 16) { return 0; }
    for (uint32_t index = 0; index < 16; index++) {
        if (prop->value[index] != 0) { return 0; }
    }
    return 1;
}

static int build(uint8_t *buffer, uint64_t size, uint64_t memory, int trust,
                 int ramdisk, uint64_t *written) {
    uint8_t seed[PA1Q_SEED_BYTES];
    struct pa1q_adt_params params;

    for (uint32_t index = 0; index < PA1Q_SEED_BYTES; index++) {
        seed[index] = (uint8_t)index;
    }
    memset(&params, 0, sizeof(params));
    params.memory_size = memory;
    params.random_seed = seed;
    params.trust_cache = trust;
    params.ramdisk = ramdisk;
    return pa1q_adt_build(buffer, size, &params, written);
}

static void check_tree(void) {
    uint8_t buffer[65536];
    uint64_t size = 0;
    struct tree tree;
    struct prop *prop;

    memset(buffer, 0x5a, sizeof(buffer));
    CHECK(build(buffer, sizeof(buffer), 0x10000000, 1, 0, &size) == 0,
          "the 256 MiB tree builds");
    CHECK(size > 0 && size <= 16384, "the tree stays under one 16 KiB page");
    CHECK(parse(buffer, size, &tree) == 0, "the encoder's output parses back");

    // Property order inside a node is part of the emitted bytes: readers
    // take these by name, so a swap is invisible to every other check.
    CHECK(prop_index(&tree, ROOT "/chosen", "dram-base") >= 0 &&
          prop_index(&tree, ROOT "/chosen", "dram-base") <
          prop_index(&tree, ROOT "/chosen", "dram-size"),
          "dram-base precedes dram-size in chosen");
    CHECK(prop_index(&tree, ROOT "/chosen", "nvram-bank-count") >= 0 &&
          prop_index(&tree, ROOT "/chosen", "nvram-bank-count") <
          prop_index(&tree, ROOT "/chosen", "nvram-current-bank"),
          "nvram-bank-count precedes nvram-current-bank in chosen");
    CHECK(prop_index(&tree, ROOT, "model") >= 0 &&
          prop_index(&tree, ROOT, "model") < prop_index(&tree, ROOT, "target-type"),
          "root model precedes target-type");
    CHECK(prop_index(&tree, ROOT "/chosen", "osenvironment") >= 0 &&
          prop_index(&tree, ROOT "/chosen", "osenvironment") <
          prop_index(&tree, ROOT "/chosen", "crypto-hash-method"),
          "osenvironment precedes crypto-hash-method in chosen");
    CHECK(prop_index(&tree, ROOT "/arm-io/intc", "compatible") >= 0 &&
          prop_index(&tree, ROOT "/arm-io/intc", "compatible") <
          prop_index(&tree, ROOT "/arm-io/intc", "interrupt-controller"),
          "intc compatible precedes interrupt-controller");

    for (const char *const *path = (const char *const[]){
             "/device-tree", ROOT "/chosen", ROOT "/chosen/memory-map",
             ROOT "/chosen/manifest-properties", ROOT "/cpus", ROOT "/cpus/cpu0",
             ROOT "/arm-io", ROOT "/arm-io/intc", ROOT "/psci",
             ROOT "/defaults", ROOT "/options", ROOT "/product", NULL };
         *path != NULL; path++) {
        CHECK(find(&tree, *path) != NULL, *path);
    }

    // Exact DFS order and no extra nodes: XNU walks this shape, and a
    // reordered or duplicated node passed the existence checks above.
    {
        static const char *const want[] = {
            ROOT, ROOT "/chosen", ROOT "/chosen/memory-map",
            ROOT "/chosen/manifest-properties", ROOT "/cpus", ROOT "/cpus/cpu0",
            ROOT "/psci", ROOT "/arm-io", ROOT "/arm-io/intc",
            ROOT "/defaults", ROOT "/options", ROOT "/product",
        };

        CHECK(tree.count == sizeof(want) / sizeof(want[0]),
              "the default tree carries exactly twelve nodes");
        for (uint32_t index = 0; index < tree.count &&
             index < sizeof(want) / sizeof(want[0]); index++) {
            CHECK(strcmp(tree.nodes[index].path, want[index]) == 0,
                  "node order is the emitted order");
        }
        // The empty nodes carry only their name property.
        prop = property(&tree, ROOT "/chosen/manifest-properties", "name");
        CHECK(prop != NULL && find(&tree, ROOT "/chosen/manifest-properties") != NULL &&
              find(&tree, ROOT "/chosen/manifest-properties")->count == 1,
              "manifest-properties is empty but for its name");
        CHECK(find(&tree, ROOT "/options") != NULL &&
              find(&tree, ROOT "/options")->count == 1,
              "options is empty but for its name");
    }

    // XNU copies model into a 32-byte buffer and target-type into 16 bytes, so
    // the properties are emitted at exactly those sizes for the live patch.
    // Full-width compare including the zero tail: a partial compare let a
    // stale byte survive past the string in either padded slot.
    {
        uint8_t want[32];

        memset(want, 0, sizeof(want));
        memcpy(want, "Samsung Galaxy S25 (SM-S931B)", 29);
        prop = property(&tree, ROOT, "model");
        CHECK(prop != NULL && prop->length == 32 &&
              memcmp(prop->value, want, 32) == 0, "root model, zero tail included");
        memset(want, 0, sizeof(want));
        memcpy(want, "SM-S931B", 8);
        // pe_init copies target-type for the panic log; without it the log
        // says "Device: Not set yet".
        prop = property(&tree, ROOT, "target-type");
        CHECK(prop != NULL && prop->length == 16 &&
              memcmp(prop->value, want, 16) == 0, "root target-type, zero tail included");
    }
    prop = property(&tree, ROOT, "compatible");
    CHECK(prop != NULL && prop->length == 25 &&
          memcmp(prop->value, "samsung,pa1q\0qcom,sm8750", 25) == 0,
          "root compatible is the board and the SoC");

    prop = property(&tree, ROOT "/chosen", "random-seed");
    CHECK(prop != NULL && prop->length == PA1Q_SEED_BYTES, "seed is 64 bytes");
    for (uint32_t index = 0; prop != NULL && index < PA1Q_SEED_BYTES; index++) {
        if (prop->value[index] != (uint8_t)index) {
            CHECK(0, "seed bytes are the caller's");
            break;
        }
    }
    CHECK(string_is(property(&tree, ROOT "/chosen", "osenvironment"), "main"),
          "osenvironment");
    CHECK(string_is(property(&tree, ROOT "/chosen", "crypto-hash-method"), "sha2-384"),
          "crypto hash method");
    CHECK(u32_of(property(&tree, ROOT "/chosen", "nvram-bank-size")) == 8192,
          "nvram bank size");
    CHECK(u32_of(property(&tree, ROOT "/chosen", "nvram-bank-count")) == 1,
          "nvram bank count is one");
    CHECK(u32_of(property(&tree, ROOT "/chosen", "nvram-current-bank")) == 0,
          "nvram current bank is zero");
    CHECK(u64_of(property(&tree, ROOT "/chosen", "dram-base")) == 0, "dram-base placeholder");
    CHECK(u64_of(property(&tree, ROOT "/chosen", "dram-size")) == 0, "dram-size placeholder");
    CHECK(u64_of(property(&tree, ROOT "/chosen", "darwinboot-memory-size")) == 0x10000000,
          "darwinboot-memory-size");
    prop = property(&tree, ROOT "/chosen", "nvram-proxy-data");
    CHECK(prop != NULL && nvram_ok(prop->value, prop->length), "nvram proxy checksums");
    CHECK(prop != NULL && nvram_headers_ok(prop->value, prop->length),
          "nvram headers name/size/pad are exact");
    CHECK(string_is(property(&tree, ROOT "/chosen", "psci-method"), "smc"),
          "chosen psci method defaults to smc");
    CHECK(string_is(property(&tree, ROOT "/psci", "method"), "smc"),
          "psci node method defaults to smc");
    CHECK(string_is(property(&tree, ROOT "/psci", "compatible"), "arm,psci-1.0"),
          "psci compatible");

    // No panic_log in this build: neither the pram node nor the embedded
    // size property may appear.
    CHECK(find(&tree, ROOT "/pram") == NULL, "no pram node without a panic region");
    CHECK(property(&tree, ROOT "/chosen", "embedded-panic-log-size") == NULL,
          "no embedded panic size without a panic region");

    // The defaults node swaps sleep-disabled for vmm-present, never both.
    CHECK(u32_of(property(&tree, ROOT "/defaults", "sleep-disabled")) == 1,
          "sleep-disabled by default");
    CHECK(property(&tree, ROOT "/defaults", "vmm-present") == NULL,
          "no vmm-present by default");

    prop = property(&tree, ROOT "/chosen/memory-map", "TrustCache");
    CHECK(prop != NULL && prop->length == 16, "the trust cache pair is 16 bytes");
    CHECK(zero_pair_ok(prop), "the trust cache pair is sixteen zero bytes");
    if (prop != NULL && prop->length == 16) {
        uint8_t pair[16];
        struct prop copy = *prop;

        memcpy(pair, prop->value, sizeof(pair));
        pair[15] = 1;
        copy.value = pair;
        CHECK(!zero_pair_ok(&copy), "the trust cache pair's last byte is checked");
    }
    CHECK(property(&tree, ROOT "/chosen/memory-map", "RAMDisk") == NULL,
          "no ramdisk pair without a ramdisk");

    CHECK(u32_of(property(&tree, ROOT "/cpus/cpu0", "reg")) == 0, "cpu0 reg");
    CHECK(string_is(property(&tree, ROOT "/cpus/cpu0", "state"), "running"), "cpu0 state");
    CHECK(u32_of(property(&tree, ROOT "/cpus/cpu0", "timebase-frequency")) == 19200000,
          "timebase");
    CHECK(string_is(property(&tree, ROOT "/cpus/cpu0", "device_type"), "cpu"),
          "cpu0 device_type");
    CHECK(string_is(property(&tree, ROOT "/cpus/cpu0", "compatible"), "arm,armv8"),
          "cpu0 compatible is the phone SoC's");
    CHECK(property(&tree, ROOT "/cpus/cpu0", "clock-frequency") == NULL,
          "the phone SoC carries no per-CPU clock-frequency");

    CHECK(string_is(property(&tree, ROOT "/arm-io", "device_type"), "arm-io"),
          "arm-io device_type");
    CHECK(u32_of(property(&tree, ROOT "/arm-io", "#address-cells")) == 2,
          "arm-io address cells");
    CHECK(u32_of(property(&tree, ROOT "/arm-io", "#size-cells")) == 2,
          "arm-io size cells");
    CHECK(prop_index(&tree, ROOT "/arm-io", "#address-cells") >= 0 &&
          prop_index(&tree, ROOT "/arm-io", "#address-cells") <
          prop_index(&tree, ROOT "/arm-io", "#size-cells"),
          "arm-io address cells precede size cells");

    prop = property(&tree, ROOT "/arm-io", "ranges");
    CHECK(prop != NULL && prop->length == 24, "arm-io ranges is three cells");
    CHECK(prop != NULL && rd64(prop->value) == 0, "ranges child base");
    CHECK(prop != NULL && rd64(prop->value + 8) == 0x16000000ull, "ranges parent base");
    CHECK(prop != NULL && rd64(prop->value + 16) == 0x00280000ull, "ranges span");

    prop = property(&tree, ROOT "/arm-io/intc", "reg");
    CHECK(prop != NULL && prop->length == 32, "intc reg is four cells");
    CHECK(prop != NULL && rd64(prop->value) == 0, "GIC distributor base, child-relative");
    CHECK(prop != NULL && rd64(prop->value + 8) == 0x00010000ull, "GIC distributor size");
    CHECK(prop != NULL && rd64(prop->value + 16) == 0x00080000ull,
          "GIC redistributor base, child-relative");
    CHECK(prop != NULL && rd64(prop->value + 24) == 0x00200000ull,
          "GIC redistributor size");
    CHECK(u64_of(property(&tree, ROOT "/arm-io/intc", "redistributor-stride")) ==
          0x00040000ull, "GIC redistributor stride");
    CHECK(string_is(property(&tree, ROOT "/arm-io/intc", "compatible"), "arm,gic-v3"),
          "GIC compatible");
    CHECK(string_is(property(&tree, ROOT "/arm-io/intc", "interrupt-controller"), "master"),
          "GIC is the master interrupt controller, the property XNU scans for");

    CHECK(string_is(property(&tree, ROOT "/product", "product-name"), "SM-S931B"),
          "product name");
    CHECK(string_is(property(&tree, ROOT "/product", "model"), "SM-S931B"), "product model");
    CHECK(prop_index(&tree, ROOT "/product", "product-name") >= 0 &&
          prop_index(&tree, ROOT "/product", "product-name") <
          prop_index(&tree, ROOT "/product", "model"),
          "product-name precedes model in product");

    // The panic region pair: chosen/embedded-panic-log-size must equal the
    // pram reg size the same build emits. The fixture build() above never
    // sets panic_log, so without this block a wrong or missing size
    // property passes every check while pram.reg stays right.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES];

        memset(&params, 0, sizeof(params));
        memset(seed, 0, sizeof(seed));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.panic_log = 0xa1b80000ull;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "a panic-region tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the panic tree parses back");
        CHECK(u32_of(property(&tree, ROOT "/chosen", "embedded-panic-log-size")) == 0x80000,
              "embedded-panic-log-size equals the pram size");
        prop = property(&tree, ROOT "/pram", "reg");
        CHECK(prop != NULL && prop->length == 16 &&
              rd64(prop->value) == 0xa1b80000ull && rd64(prop->value + 8) == 0x80000ull,
              "pram reg names the panic region");
        CHECK(property(&tree, ROOT "/chosen", "embedded-panic-log-size") != NULL,
              "the panic size property is present");
    }

    // XNU parses the proxy image using the size property, so a caller-chosen
    // bank size must move both records together.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES];

        memset(&params, 0, sizeof(params));
        memset(seed, 0, sizeof(seed));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.nvram_size = 4096;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "a 4 KiB nvram bank builds");
        CHECK(parse(buffer, size, &tree) == 0, "the 4 KiB tree parses back");
        CHECK(u32_of(property(&tree, ROOT "/chosen", "nvram-bank-size")) == 4096,
              "nvram size follows the caller");
        prop = property(&tree, ROOT "/chosen", "nvram-proxy-data");
        CHECK(prop != NULL && prop->length == 4096 &&
              nvram_ok(prop->value, prop->length), "proxy data matches the size");
        CHECK(prop != NULL && nvram_headers_ok(prop->value, prop->length),
              "4 KiB nvram headers name/size/pad are exact");
        if (prop != NULL && prop->length == 4096) {
            uint8_t bank[4096];

            memcpy(bank, prop->value, sizeof(bank));
            bank[15] = 1;
            CHECK(!nvram_headers_ok(bank, prop->length),
                  "the nvram header pad reaches byte 15");
            // Outside the three CHRP headers (0-47, 2096-2111) the bank
            // is the zero_bytes fill: stack residue there is invisible to
            // the header/adler checks, which are self-consistent over it.
            {
                int bank_dirty = 0;
                uint32_t off;

                for (off = 48; off < prop->length; off++) {
                    if (off >= 2096 && off < 2112) {
                        continue;
                    }
                    if (bank[off] != 0) {
                        bank_dirty = 1;
                    }
                }
                CHECK(!bank_dirty, "proxy bank is zero outside its headers");
            }
        }
        CHECK(u32_of(property(&tree, ROOT "/chosen", "nvram-bank-count")) == 1 &&
              u32_of(property(&tree, ROOT "/chosen", "nvram-current-bank")) == 0,
              "4 KiB bank count/current follow size");
    }

    // A 5872-byte bank: its free segment (3776 bytes, 236 units) makes the
    // header byte sum fold twice, landing on exactly 256 before the last
    // fold to 1. A fold that stops at 256 stores 0 instead; every smaller
    // bank's sum stops at or below 255 either way, so only this size sees it.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.nvram_size = 5872;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "a 5872-byte nvram bank builds");
        CHECK(parse(buffer, size, &tree) == 0, "the 5872-byte tree parses back");
        prop = property(&tree, ROOT "/chosen", "nvram-proxy-data");
        CHECK(prop != NULL && prop->length == 5872 &&
              nvram_ok(prop->value, prop->length) &&
              prop->value[2096 + 1] == 1,
              "the 5872-byte free header checksum folds to 1");
    }

    // A 5856-byte bank: its free segment (3760 bytes, 235 units) makes
    // the header byte sum fold to exactly 255. The fold must stop
    // there (>255, not >=255): stopping at 255 in either the producer
    // or this oracle loops forever (255 is that fold's fixed point).
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.nvram_size = 5856;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "a 5856-byte nvram bank builds");
        CHECK(parse(buffer, size, &tree) == 0, "the 5856-byte tree parses back");
        prop = property(&tree, ROOT "/chosen", "nvram-proxy-data");
        CHECK(prop != NULL && prop->length == 5856 &&
              nvram_ok(prop->value, prop->length) &&
              prop->value[2096 + 1] == 255,
              "the 5856-byte free header checksum folds to exactly 255");
    }

    // DRAM cells above 4 GiB: the u64 high half is the part every sub-4 GiB
    // fixture left unexercised, and 8 GiB is the builder's exact ceiling.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x200000000ull;
        params.random_seed = seed;
        params.dram_base = 0x200001000ull;
        params.dram_size = 0x100020000ull;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "an 8 GiB tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the 8 GiB tree parses back");
        CHECK(u64_of(property(&tree, ROOT "/chosen", "dram-base")) == 0x200001000ull,
              "dram-base keeps its high half");
        CHECK(u64_of(property(&tree, ROOT "/chosen", "dram-size")) == 0x100020000ull,
              "dram-size keeps its high half");
        CHECK(u64_of(property(&tree, ROOT "/chosen", "darwinboot-memory-size")) ==
              0x200000000ull, "memory size keeps its high half");
        params.memory_size = 0x200200000ull;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) != 0,
              "past the 8 GiB ceiling is refused");
    }

    // nvram_empty emits the zero-byte bank on purpose (harness panic proof).
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.nvram_empty = 1;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "an empty nvram bank builds");
        CHECK(parse(buffer, size, &tree) == 0, "the empty-bank tree parses back");
        CHECK(u32_of(property(&tree, ROOT "/chosen", "nvram-bank-size")) == 0,
              "empty bank size is zero");
        prop = property(&tree, ROOT "/chosen", "nvram-proxy-data");
        CHECK(prop != NULL && prop->length == 0, "empty proxy data is present, zero bytes");
    }

    // nvram_empty wins over a nonzero size: the empty check precedes
    // bank-size selection, so size 4096 with empty set still emits the
    // zero-byte bank, not a 4096-byte one.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.nvram_empty = 1;
        params.nvram_size = 4096;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "empty-with-size nvram builds");
        CHECK(parse(buffer, size, &tree) == 0, "the empty-with-size tree parses back");
        CHECK(u32_of(property(&tree, ROOT "/chosen", "nvram-bank-size")) == 0,
              "empty wins over nvram_size");
        prop = property(&tree, ROOT "/chosen", "nvram-proxy-data");
        CHECK(prop != NULL && prop->length == 0,
              "empty-with-size proxy data is zero bytes");
    }

    // Round-5: nvram_empty is a truthiness flag, not a ==1 comparison:
    // 2 takes the same empty-bank path.
    {
        struct pa1q_adt_params nvparams;
        uint8_t nvseed[PA1Q_SEED_BYTES] = { 0 };

        memset(&nvparams, 0, sizeof(nvparams));
        nvparams.memory_size = 0x10000000;
        nvparams.random_seed = nvseed;
        nvparams.nvram_empty = 2;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &nvparams, &size) == 0,
              "nvram_empty 2 builds");
        CHECK(parse(buffer, size, &tree) == 0, "the nvram_empty 2 tree parses back");
        CHECK(u32_of(property(&tree, ROOT "/chosen", "nvram-bank-size")) == 0,
              "nvram_empty 2 bank size is zero");
        prop = property(&tree, ROOT "/chosen", "nvram-proxy-data");
        CHECK(prop != NULL && prop->length == 0, "nvram_empty 2 proxy data is zero bytes");
    }

    // vmm_present swaps the defaults pair the other way.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.vmm_present = 1;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "a vmm tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the vmm tree parses back");
        CHECK(u32_of(property(&tree, ROOT "/defaults", "vmm-present")) == 1,
              "vmm-present when asked");
        CHECK(property(&tree, ROOT "/defaults", "sleep-disabled") == NULL,
              "no sleep-disabled under vmm-present");
        CHECK(property(&tree, ROOT "/chosen/memory-map", "RAMDisk") == NULL,
              "no ramdisk pair without a ramdisk");
    }

    // Round-5: vmm_present is truthy-only: 2 takes the same path as 1.
    {
        struct pa1q_adt_params vmparams;
        uint8_t vmseed[PA1Q_SEED_BYTES] = { 0 };

        memset(&vmparams, 0, sizeof(vmparams));
        vmparams.memory_size = 0x10000000;
        vmparams.random_seed = vmseed;
        vmparams.vmm_present = 2;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &vmparams, &size) == 0,
              "a vmm_present 2 tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the vmm_present 2 tree parses back");
        CHECK(u32_of(property(&tree, ROOT "/defaults", "vmm-present")) == 1,
              "vmm-present when asked with 2");
        CHECK(property(&tree, ROOT "/defaults", "sleep-disabled") == NULL,
              "no sleep-disabled under vmm-present 2");
    }

    // A ramdisk without a trust cache: the pair is sixteen zero bytes.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.ramdisk = 1;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "a ramdisk tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the ramdisk tree parses back");
        CHECK(zero_pair_ok(property(&tree, ROOT "/chosen/memory-map", "RAMDisk")),
              "the ramdisk pair is sixteen zero bytes");
        CHECK(property(&tree, ROOT "/chosen/memory-map", "TrustCache") == NULL,
              "no trust pair without a trust cache");
    }

    // Round-5: ramdisk/trust_cache are truthy-only flags: 2 emits the
    // same sixteen zero bytes as 1.
    {
        struct pa1q_adt_params rtparams;
        uint8_t rtseed[PA1Q_SEED_BYTES] = { 0 };

        memset(&rtparams, 0, sizeof(rtparams));
        rtparams.memory_size = 0x10000000;
        rtparams.random_seed = rtseed;
        rtparams.ramdisk = 2;
        rtparams.trust_cache = 2;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &rtparams, &size) == 0,
              "a ramdisk/trust flag 2 tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the flag-2 tree parses back");
        CHECK(zero_pair_ok(property(&tree, ROOT "/chosen/memory-map", "RAMDisk")),
              "the ramdisk pair is sixteen zero bytes with flag 2");
        CHECK(zero_pair_ok(property(&tree, ROOT "/chosen/memory-map", "TrustCache")),
              "the trust pair is sixteen zero bytes with flag 2");
    }

    // Caller model/product/compatible/product_model, read back whole. The
    // full-width memcmp includes the zero tails the partial checks skipped.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };
        uint8_t want[32];

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.model = "Custom Model X";
        params.product = "CustomProd";
        params.product_model = "Acme Model";
        params.compatible = "acme,board";
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "a custom-identity tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the custom tree parses back");
        memset(want, 0, sizeof(want));
        memcpy(want, "Custom Model X", 14);
        prop = property(&tree, ROOT, "model");
        CHECK(prop != NULL && prop->length == 32 &&
              memcmp(prop->value, want, 32) == 0, "custom root model, zero tail included");
        memset(want, 0, sizeof(want));
        memcpy(want, "CustomProd", 10);
        prop = property(&tree, ROOT, "target-type");
        CHECK(prop != NULL && prop->length == 16 &&
              memcmp(prop->value, want, 16) == 0, "custom target-type, zero tail included");
        CHECK(string_is(property(&tree, ROOT, "compatible"), "acme,board"),
              "custom compatible, exact bytes and length");
        CHECK(string_is(property(&tree, ROOT "/product", "product-name"), "CustomProd"),
              "custom product-name");
        CHECK(string_is(property(&tree, ROOT "/product", "model"), "Acme Model"),
              "product model is product_model, not the product name");
    }

    /* product_model NULL with a caller product: product/model falls
     * back to the caller product name, not the SM-S931B default. */
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.product = "CustomProd"; /* product_model stays NULL */
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "custom product without product_model builds");
        CHECK(parse(buffer, size, &tree) == 0, "the fallback tree parses back");
        CHECK(string_is(property(&tree, ROOT "/product", "model"), "CustomProd"),
              "product model falls back to caller product");
    }

    // Padded-string boundaries: 31/15 fit, 32/16 do not.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };
        char model31[32];
        char model32[33];
        char product15[16];
        char product16[17];

        memset(model31, 'm', 31); model31[31] = 0;
        memset(model32, 'm', 32); model32[32] = 0;
        memset(product15, 'p', 15); product15[15] = 0;
        memset(product16, 'p', 16); product16[16] = 0;
        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.model = model31;
        params.product = product15;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "31-char model and 15-char product fit");
        // Fitting is not enough: the 32-byte slot must hold all 31 chars
        // and a zero at byte 31, or the live model's replace-in-place copy
        // reads a stale byte as part of the name.
        CHECK(parse(buffer, size, &tree) == 0, "the 31-char-model tree parses back");
        {
            uint8_t want[32];
            struct prop *model_prop;

            memset(want, 0, sizeof(want));
            memcpy(want, model31, 31);
            model_prop = property(&tree, ROOT, "model");
            CHECK(model_prop != NULL && model_prop->length == 32 &&
                  memcmp(model_prop->value, want, 32) == 0,
                  "31-char model fills 31 bytes and leaves byte 31 zero");
        }
        params.model = model32;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) != 0,
              "a 32-char model is refused");
        params.model = model31;
        params.product = product16;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) != 0,
              "a 16-char product is refused");
        // Empty is refused with the same force as overlong: an empty model
        // or product name built a tree whose identity strings were all
        // zero, and an empty compatible a one-byte root value.
        params.model = "";
        params.product = product15;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) != 0,
              "an empty model is refused");
        params.model = model31;
        params.product = "";
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) != 0,
              "an empty product is refused");
        params.product = product15;
        params.compatible = "";
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) != 0,
              "an empty compatible is refused");
        params.compatible = 0;
        params.product_model = "";
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) != 0,
              "an empty product_model is refused");
    }

    // The QEMU SoC: its CPUs name themselves, carry a clock, and tick at
    // the QEMU rate. Phone numbers were the only ones ever read back.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.cpu_count = 2;
        params.soc = pa1q_adt_qemu_soc();
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "the qemu tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the qemu tree parses back");
        for (uint32_t index = 0; index < 2; index++) {
            char path[64];

            snprintf(path, sizeof(path), ROOT "/cpus/cpu%u", index);
            CHECK(string_is(property(&tree, path, "device_type"), "cpu"),
                  "qemu cpu device_type");
            CHECK(string_is(property(&tree, path, "compatible"), "arm,cortex-a710"),
                  "qemu cpu compatible");
            CHECK(u32_of(property(&tree, path, "clock-frequency")) == 1000000000u,
                  "qemu cpu clock-frequency");
            CHECK(u32_of(property(&tree, path, "timebase-frequency")) == 62500000,
                  "qemu cpu timebase-frequency");
        }
        CHECK(string_is(property(&tree, ROOT "/arm-io", "device_type"), "arm-io"),
              "qemu arm-io device_type");
        CHECK(u32_of(property(&tree, ROOT "/arm-io", "#address-cells")) == 2 &&
              u32_of(property(&tree, ROOT "/arm-io", "#size-cells")) == 2,
              "qemu arm-io cells");
        // arm-io/ranges is three u64 cells (child 0, parent GIC base, span):
        // the span is the QEMU arm_io_size, the number XNU maps the window
        // from. The intc reg offsets alone never read it.
        prop = property(&tree, ROOT "/arm-io", "ranges");
        CHECK(prop != NULL && prop->length == 24 &&
              rd64(prop->value) == 0 && rd64(prop->value + 8) == 0x08000000ull &&
              rd64(prop->value + 16) == 0x04000000ull,
              "qemu arm-io ranges span the QEMU arm_io_size");
        // The QEMU SoC carries a nonzero redistributor stride but its flag
        // is off, so intc must not name one.
        CHECK(property(&tree, ROOT "/arm-io/intc", "redistributor-stride") == NULL,
              "qemu intc names no redistributor-stride");
        // Both PSCI readers must see this SoC's own conduit, "smc": a qemu
        // psci_hvc flip silently boots secondaries down the wrong conduit.
        CHECK(string_is(property(&tree, ROOT "/psci", "method"), "smc"),
              "qemu psci method is smc");
        CHECK(string_is(property(&tree, ROOT "/chosen", "psci-method"), "smc"),
              "qemu chosen psci-method is smc");
    }

    // The hvc conduit: both readers must see "hvc", never one each.
    {
        struct pa1q_adt_params params;
        struct pa1q_adt_soc soc = *pa1q_adt_default_soc();
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };

        soc.psci_hvc = 1;
        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.soc = &soc;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "an hvc tree builds");
        CHECK(parse(buffer, size, &tree) == 0, "the hvc tree parses back");
        CHECK(string_is(property(&tree, ROOT "/chosen", "psci-method"), "hvc"),
              "chosen psci-method is hvc");
        CHECK(string_is(property(&tree, ROOT "/psci", "method"), "hvc"),
              "psci node method is hvc");
        CHECK(string_is(property(&tree, ROOT "/psci", "compatible"), "arm,psci-1.0"),
              "hvc psci compatible");
    }
}

static void check_cpus(void) {
    uint8_t buffer[65536];
    uint8_t seed[PA1Q_SEED_BYTES];
    struct pa1q_adt_params params;
    struct tree tree;
    uint64_t size = 0;

    for (uint32_t index = 0; index < PA1Q_SEED_BYTES; index++) {
        seed[index] = (uint8_t)index;
    }
    memset(&params, 0, sizeof(params));
    params.memory_size = 0x10000000;
    params.random_seed = seed;
    params.cpu_count = 8;
    memset(buffer, 0x5a, sizeof(buffer));
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
          "the eight-CPU tree builds");
    CHECK(parse(buffer, size, &tree) == 0, "the eight-CPU tree parses back");
    CHECK(prop_index(&tree, ROOT "/cpus/cpu0", "state") >= 0 &&
          prop_index(&tree, ROOT "/cpus/cpu0", "state") <
          prop_index(&tree, ROOT "/cpus/cpu0", "reg"),
          "cpu state precedes reg");
    CHECK(prop_index(&tree, ROOT "/cpus/cpu0", "device_type") >= 0 &&
          prop_index(&tree, ROOT "/cpus/cpu0", "device_type") <
          prop_index(&tree, ROOT "/cpus/cpu0", "compatible"),
          "cpu device_type precedes compatible");

    // The phone has eight cores, and XNU treats one running node as the boot
    // CPU and starts the rest through PSCI. This is the same split the QEMU
    // boot has already run against an eight-CPU ADT.
    for (uint32_t index = 0; index < 8; index++) {
        char path[64];

        snprintf(path, sizeof(path), ROOT "/cpus/cpu%u", index);
        CHECK(find(&tree, path) != NULL, path);
        CHECK(u32_of(property(&tree, path, "reg")) == index, "cpuN reg is N");
        CHECK(string_is(property(&tree, path, "state"),
                        index == 0 ? "running" : "waiting"),
              "one running CPU, the rest waiting");
        CHECK(string_is(property(&tree, path, "device_type"), "cpu"),
              "every cpu device_type");
        CHECK(string_is(property(&tree, path, "compatible"), "arm,armv8"),
              "every cpu compatible");
        CHECK(u32_of(property(&tree, path, "timebase-frequency")) == 19200000,
              "every cpu timebase-frequency");
        CHECK(property(&tree, path, "clock-frequency") == NULL,
              "no phone cpu carries clock-frequency");
    }
    CHECK(find(&tree, ROOT "/cpus/cpu8") == NULL, "there is no ninth CPU");

    // Round-4 pin: trees with 21, 32 and the maximum 64 CPUs all parse
    // back (the old MAX_NODES=32 cap refused every tree past 21 CPUs).
    // The qemu SoC (no redistributor stride cap) builds them; the phone
    // SoC legitimately refuses counts its GICR window cannot hold.
    {
        static const uint32_t counts[] = {21, 32, 64};

        params.soc = pa1q_adt_qemu_soc();
        for (uint32_t index = 0; index < 3; index++) {
            char last[64];
            uint32_t cpus = counts[index];

            params.cpu_count = cpus;
            snprintf(last, sizeof(last), ROOT "/cpus/cpu%u", cpus - 1);
            CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
                  "a many-CPU tree builds");
            CHECK(parse(buffer, size, &tree) == 0, "a many-CPU tree parses back");
            CHECK(tree.count == cpus + 11, "a many-CPU tree carries every cpu node");
            CHECK(find(&tree, last) != NULL, last);
        }
        params.cpu_count = 65;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) != 0,
              "65 CPUs is refused by the builder");
        params.soc = 0;
    }

    params.cpu_count = 0;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
          "the default tree builds");
    CHECK(parse(buffer, size, &tree) == 0, "the default tree parses back");
    CHECK(find(&tree, ROOT "/cpus/cpu1") == NULL, "the default is one CPU");
}

static void check_determinism(void) {
    uint8_t first[65536];
    uint8_t second[65536];
    uint64_t first_size = 0;
    uint64_t second_size = 0;

    // Different fill patterns, so a byte the encoder leaves uninitialised
    // (property padding, above all) cannot pass as deterministic.
    memset(first, 0xaa, sizeof(first));
    memset(second, 0x55, sizeof(second));
    CHECK(build(first, sizeof(first), 0x10000000, 1, 0, &first_size) == 0,
          "first build");
    CHECK(build(second, sizeof(second), 0x10000000, 1, 0, &second_size) == 0,
          "second build");
    CHECK(first_size == second_size && memcmp(first, second, first_size) == 0,
          "the same inputs produce the same bytes");
}

// A tiny hand builder for scan fixtures the generator never emits (wrong
// property lengths kept structurally consistent, misplaced properties,
// duplicate nodes/properties): append-only, node headers patched at tend().
static uint8_t tb[16384];
static uint64_t tlen2;

static void tw32(uint32_t value) {
    wr32(tb + tlen2, value);
    tlen2 += 4;
}

static uint64_t tbegin(void) {
    uint64_t at = tlen2;

    tw32(0);
    tw32(0);
    return at;
}

static void tend(uint64_t at, uint32_t props, uint32_t children) {
    wr32(tb + at, props);
    wr32(tb + at + 4, children);
}

static void tprop(const char *name, const void *value, uint32_t length) {
    memset(tb + tlen2, 0, 32);
    memcpy(tb + tlen2, name, strlen(name));
    tlen2 += 32;
    tw32(length);
    if (length != 0) {
        memcpy(tb + tlen2, value, length);
        tlen2 += length;
    }
    while ((tlen2 & 3) != 0) { tb[tlen2++] = 0; }
}

static void tname(const char *value) {
    tprop("name", value, (uint32_t)strlen(value) + 1);
}

static void tu64prop(const char *name, uint64_t value) {
    uint8_t bytes[8];

    wr64(bytes, value);
    tprop(name, bytes, 8);
}

static void tpairprop(const char *name, uint64_t first, uint64_t second) {
    uint8_t bytes[16];

    wr64(bytes, first);
    wr64(bytes + 8, second);
    tprop(name, bytes, 16);
}

// Variants over one skeleton: root -> chosen -> memory-map (x1 or x2).
// 0 valid        1 no darwinboot-memory-size   2 duplicate root name
// 3 RAMDisk len8 4 TrustCache len8             5 memory length 4
// 6 dram-base len4                            7 dram-size len4
// 8 PackedRAMDisk len8 in memory-map           9 two RAMDisk memory-maps
// 10 two TrustCache memory-maps               11 RAMDisk on chosen
// 12 TrustCache on chosen                     13 memory on root
// 14 dram-base on memory-map                  15 dram-size on root
// 16 PackedRAMDisk on root and chosen         17 node named chosenX
// 18 darwinboot-memory-sizeX property         19 PackedRAMDisk in memory-map
// 20 duplicate darwinboot-memory-size          21 duplicate dram-base
// 22 duplicate dram-size                       23 duplicate RAMDisk
// 24 duplicate TrustCache                      25 node named chosenZ (no NUL)
// 26 memory-map under a non-chosen parent
static uint64_t build_scan_tree(int variant) {
    uint64_t root;
    uint64_t chosen;
    uint64_t memmap;
    uint32_t root_props = 0;
    uint32_t chosen_props = 0;
    uint32_t memmap_props = 0;
    uint32_t chosen_children = 1;
    uint32_t root_children = 1;

    tlen2 = 0;
    root = tbegin();
    tname("/device-tree");
    root_props++;
    if (variant == 2) { tname("other"); root_props++; }
    if (variant == 13) { tu64prop("darwinboot-memory-size", 0x10000000); root_props++; }
    if (variant == 15) { tu64prop("dram-size", 0x20000000); root_props++; }
    if (variant == 16) { tpairprop("PackedRAMDisk", 0, 0); root_props++; }

    chosen = tbegin();
    // Variant 25's name value is "chosenZ" with no NUL terminator (7 bytes):
    // a name_is that stops one byte early reads it as "chosen".
    if (variant == 25) {
        tprop("name", "chosenZ", 7);
    } else {
        tname(variant == 17 ? "chosenX" : "chosen");
    }
    chosen_props++;
    if (variant == 5) {
        uint8_t bytes[4];

        wr32(bytes, 0x10000000u);
        tprop("darwinboot-memory-size", bytes, 4);
        chosen_props++;
    } else if (variant != 1 && variant != 13 && variant != 18) {
        tu64prop("darwinboot-memory-size", 0x10000000);
        chosen_props++;
    }
    if (variant == 18) {
        tu64prop("darwinboot-memory-sizeX", 0x10000000);
        chosen_props++;
    }
    if (variant == 20) {
        tu64prop("darwinboot-memory-size", 0x10000000);
        chosen_props++;
    }
    if (variant == 6) {
        uint8_t bytes[4];

        wr32(bytes, 0x80000000u);
        tprop("dram-base", bytes, 4);
        chosen_props++;
    } else if (variant != 14) {
        tu64prop("dram-base", 0x80000000);
        chosen_props++;
    }
    if (variant == 21) {
        tu64prop("dram-base", 0x80000000);
        chosen_props++;
    }
    if (variant == 7) {
        uint8_t bytes[4];

        wr32(bytes, 0x20000000u);
        tprop("dram-size", bytes, 4);
        chosen_props++;
    } else if (variant != 15) {
        tu64prop("dram-size", 0x20000000);
        chosen_props++;
    }
    if (variant == 22) {
        tu64prop("dram-size", 0x20000000);
        chosen_props++;
    }
    if (variant == 11) { tpairprop("RAMDisk", 0, 0); chosen_props++; }
    if (variant == 12) { tpairprop("TrustCache", 0, 0); chosen_props++; }
    if (variant == 16) { tpairprop("PackedRAMDisk", 0, 0); chosen_props++; }

    memmap = tbegin();
    tname("memory-map");
    memmap_props++;
    if (variant == 3 || variant == 8) {
        uint8_t bytes[8] = { 0 };

        tprop(variant == 3 ? "RAMDisk" : "PackedRAMDisk", bytes, 8);
        memmap_props++;
    } else if (variant == 4) {
        uint8_t bytes[8] = { 0 };

        tprop("TrustCache", bytes, 8);
        memmap_props++;
    } else if (variant == 19) {
        tpairprop("PackedRAMDisk", 0, 0);
        memmap_props++;
    } else if (variant == 11) {
        tpairprop("TrustCache", 0, 0);
        memmap_props++;
    } else if (variant == 12 || variant == 16) {
        tpairprop("RAMDisk", 0, 0);
        memmap_props++;
    } else if (variant == 10) {
        tpairprop("TrustCache", 0, 0);
        memmap_props++;
    } else if (variant == 23) {
        tpairprop("RAMDisk", 0, 0);
        memmap_props++;
        tpairprop("RAMDisk", 0, 0);
        memmap_props++;
    } else if (variant == 24) {
        tpairprop("TrustCache", 0, 0);
        memmap_props++;
        tpairprop("TrustCache", 0, 0);
        memmap_props++;
    } else if (variant == 26) {
        // Name only here: variant 26's pair lives under the wrong parent.
    } else if (variant != 9) {
        tpairprop("RAMDisk", 0, 0);
        memmap_props++;
        tpairprop("TrustCache", 0, 0);
        memmap_props++;
    } else {
        tpairprop("RAMDisk", 0, 0);
        memmap_props++;
    }
    if (variant == 14) {
        tu64prop("dram-base", 0x80000000);
        memmap_props++;
    }
    tend(memmap, memmap_props, 0);

    if (variant == 9 || variant == 10) {
        uint64_t second = tbegin();
        uint32_t second_props = 0;

        tname("memory-map");
        second_props++;
        tpairprop(variant == 9 ? "RAMDisk" : "TrustCache", 0, 0);
        second_props++;
        tend(second, second_props, 0);
        chosen_children = 2;
    }
    if (variant == 26) {
        uint64_t other = tbegin();
        uint64_t wrong;

        tname("other");
        wrong = tbegin();
        tname("memory-map");
        tpairprop("RAMDisk", 0, 0);
        tpairprop("TrustCache", 0, 0);
        tend(wrong, 3, 0);
        tend(other, 1, 1);
        root_children = 2;
    }
    tend(chosen, chosen_props, chosen_children);
    tend(root, root_props, root_children);
    return tlen2;
}

static void check_scan(void) {
    uint8_t buffer[65536];
    uint64_t size = 0;
    struct pa1q_adt adt;

    CHECK(build(buffer, sizeof(buffer), 0x10000000, 1, 0, &size) == 0, "scan build");
    CHECK(pa1q_scan_adt(buffer, size, &adt) == PA1Q_OK, "the window writer reads the tree");
    CHECK(adt.has_window_size && adt.window_size == 0x10000000, "window size placeholder");
    CHECK(adt.has_trust && adt.trust_offset != 0, "trust cache placeholder");
    CHECK(!adt.has_ramdisk, "no ramdisk placeholder");
    CHECK(!adt.packed, "dense by default");
    CHECK(adt.has_dram_base && adt.has_dram_size, "DRAM placeholders");
    // Dereference every scanner offset: the window writer writes through
    // these, so each must land exactly on its property's value bytes.
    CHECK(rd64(buffer + adt.window_offset) == 0x10000000,
          "window_offset lands on darwinboot-memory-size");
    CHECK(rd64(buffer + adt.dram_base_offset) == 0 &&
          rd64(buffer + adt.dram_size_offset) == 0,
          "DRAM offsets land on the placeholders");
    CHECK(rd64(buffer + adt.trust_offset) == 0 && rd64(buffer + adt.trust_offset + 8) == 0,
          "trust_offset lands on the zero pair");

    CHECK(build(buffer, sizeof(buffer), 0x10000000, 0, 1, &size) == 0, "ramdisk build");
    CHECK(pa1q_scan_adt(buffer, size, &adt) == PA1Q_OK, "scan with a ramdisk");
    CHECK(adt.has_ramdisk && !adt.has_trust, "ramdisk only");
    CHECK(rd64(buffer + adt.ramdisk_offset) == 0 &&
          rd64(buffer + adt.ramdisk_offset + 8) == 0,
          "ramdisk_offset lands on the zero pair");

    // The pram readers/setter the handoff runs, on a panic tree built here.
    {
        struct pa1q_adt_params params;
        uint8_t seed[PA1Q_SEED_BYTES] = { 0 };
        uint64_t pa = 0;
        uint64_t bytes = 0;

        memset(&params, 0, sizeof(params));
        params.memory_size = 0x10000000;
        params.random_seed = seed;
        params.panic_log = 0xa1b80000ull;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &size) == 0,
              "scan panic build");
        CHECK(pa1q_adt_pram(buffer, size, &pa, &bytes) == PA1Q_OK &&
              pa == 0xa1b80000ull && bytes == 0x80000,
              "pa1q_adt_pram reads the generated pair");
        CHECK(pa1q_adt_panic_embedded(buffer, size, &bytes) == PA1Q_OK &&
              bytes == 0x80000, "embedded panic size reads back");
        CHECK(pa1q_adt_set_pram(buffer, size, 0x90000000ull, 0x1000) == PA1Q_OK,
              "pa1q_adt_set_pram rewrites in place");
        CHECK(pa1q_adt_pram(buffer, size, &pa, &bytes) == PA1Q_OK &&
              pa == 0x90000000ull && bytes == 0x1000,
              "the rewritten pram pair reads back");
    }

    // Scanner guards no generated tree reaches: NULL arguments, nesting
    // past the depth limit, and each hand-built clause below. Every
    // variant is structurally consistent, so only the clause it names
    // can refuse (or fail to record) it.
    {
        uint64_t variant_size = build_scan_tree(0);
        struct pa1q_adt hand;

        CHECK(pa1q_scan_adt(tb, variant_size, &hand) == PA1Q_OK &&
              hand.has_window_size && hand.window_size == 0x10000000 &&
              hand.has_ramdisk && hand.has_trust &&
              hand.has_dram_base && hand.has_dram_size && !hand.packed,
              "the hand-built base tree scans with every placeholder");
        // One byte past the tree: the walk ends inside the buffer, which
        // is not the tree's end. A scanner that forgets its final offset
        // check records the placeholders and reports success.
        tb[variant_size] = 0xaa;
        CHECK(pa1q_scan_adt(tb, variant_size + 1, &hand) == PA1Q_ERR_ADT,
              "scan refuses a trailing byte past the tree");
        CHECK(pa1q_scan_adt(NULL, variant_size, &hand) == PA1Q_ERR_ADT,
              "scan refuses a NULL tree");
        CHECK(pa1q_scan_adt(tb, variant_size, NULL) == PA1Q_ERR_ADT,
              "scan refuses a NULL out");

        variant_size = build_scan_tree(1);
        CHECK(pa1q_scan_adt(tb, variant_size, &hand) == PA1Q_OK &&
              !hand.has_window_size && hand.window_size == 0 &&
              hand.window_offset == 0 && hand.has_dram_base,
              "a tree with no memory size scans as windowless");

        variant_size = build_scan_tree(18);
        CHECK(pa1q_scan_adt(tb, variant_size, &hand) == PA1Q_OK &&
              !hand.has_window_size && hand.window_size == 0,
              "an extended property name is not darwinboot-memory-size");

        variant_size = build_scan_tree(19);
        CHECK(pa1q_scan_adt(tb, variant_size, &hand) == PA1Q_OK &&
              hand.packed && hand.has_ramdisk,
              "a packed ramdisk scans as packed");

        variant_size = build_scan_tree(11);
        CHECK(pa1q_scan_adt(tb, variant_size, &hand) == PA1Q_OK &&
              !hand.has_ramdisk && hand.has_trust,
              "a RAMDisk outside memory-map is not recorded");

        variant_size = build_scan_tree(12);
        CHECK(pa1q_scan_adt(tb, variant_size, &hand) == PA1Q_OK &&
              !hand.has_trust && hand.has_ramdisk,
              "a TrustCache outside memory-map is not recorded");

        variant_size = build_scan_tree(26);
        CHECK(pa1q_scan_adt(tb, variant_size, &hand) == PA1Q_OK &&
              !hand.has_ramdisk && !hand.has_trust && hand.has_window_size,
              "a memory-map outside chosen records no placeholders");

        // Each of these is refused by exactly one clause: a duplicate root
        // name, one wrong property length at a time (RAMDisk, TrustCache,
        // memory, dram-base, dram-size, packed), a second memory-map
        // recording the same placeholder, a memory property outside
        // chosen, a second packed marker, a chosenX node name, a
        // same-node duplicate of each recorded property, or a chosen
        // name whose last byte is not the NUL its length promises.
        static const int refused[] = { 2, 3, 4, 5, 6, 7, 8, 9, 10, 13, 14, 15, 16, 17,
                                       20, 21, 22, 23, 24, 25 };

        for (uint32_t index = 0; index < sizeof(refused) / sizeof(refused[0]); index++) {
            variant_size = build_scan_tree(refused[index]);
            CHECK(pa1q_scan_adt(tb, variant_size, &hand) == PA1Q_ERR_ADT,
                  "a hand-built tree breaking one scanner clause is refused");
        }

        // Depth boundary: 65 nested nodes put the deepest at depth 64,
        // which the limit admits; the 66th is depth 65 and refuses. A
        // >= in place of > refuses the admitted chain.
        {
            uint8_t deep[8 * 72];

            for (uint32_t nodes = 65; nodes <= 66; nodes++) {
                uint64_t deep_size = 0;

                memset(deep, 0, sizeof(deep));
                for (uint32_t index = 0; index + 1 < nodes; index++) {
                    wr32(deep + deep_size + 4, 1);
                    deep_size += 8;
                }
                deep_size += 8;
                CHECK(pa1q_scan_adt(deep, deep_size, &hand) ==
                          (nodes == 65 ? PA1Q_OK : PA1Q_ERR_ADT),
                      "scan admits depth 64 and refuses depth 65");
            }
        }

        // Nesting past the depth limit: 70 single-child nodes, no props.
        {
            uint8_t deep[8 * 72];
            uint64_t deep_size = 0;

            memset(deep, 0, sizeof(deep));
            for (uint32_t index = 0; index < 70; index++) {
                wr32(deep + deep_size + 4, 1);
                deep_size += 8;
            }
            deep_size += 8;
            CHECK(pa1q_scan_adt(deep, deep_size, &hand) == PA1Q_ERR_ADT,
                  "scan refuses nesting past the depth limit");
        }
    }

}

// 1 when a build with this SoC is refused. Each soc_valid clause gets its
// own mutant below, so deleting any one clause turns a case green-to-red
// here (the control pins the unmutated SoC building).
static int soc_build_fails(struct pa1q_adt_soc *soc, uint32_t cpu_count) {
    uint8_t buffer[65536];
    uint8_t seed[PA1Q_SEED_BYTES] = { 0 };
    struct pa1q_adt_params params;
    uint64_t written = 0;

    memset(&params, 0, sizeof(params));
    params.memory_size = 0x10000000;
    params.random_seed = seed;
    params.cpu_count = cpu_count;
    params.soc = soc;
    return pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0;
}

// Round-6: the duplicate scan advances by each property's stored
// length read back through read_u32: a property past 64 KiB (byte 2
// of the length set) and one past 16 MiB (byte 3 set) still scan to
// the repeated name and refuse, poisoning the tree.
static void check_huge_duplicate(uint32_t value_length) {
    uint8_t *huge_buffer = malloc((size_t)value_length + 8192);
    uint8_t *huge_value = malloc(value_length);
    struct adt_builder huge_builder;

    CHECK(huge_buffer != NULL && huge_value != NULL, "huge duplicate buffers");
    if (huge_buffer == NULL || huge_value == NULL) {
        free(huge_buffer);
        free(huge_value);
        return;
    }
    memset(huge_value, 0x5a, value_length);
    adt_init(&huge_builder, huge_buffer, (size_t)value_length + 8192);
    CHECK(adt_begin(&huge_builder, "r") == 0, "open a node for the huge scan");
    CHECK(adt_prop(&huge_builder, "big", huge_value, value_length) == 0,
          "a huge property");
    CHECK(adt_prop(&huge_builder, "x", "v", 1) == 0,
          "a property after the huge one");
    CHECK(adt_prop(&huge_builder, "x", "w", 1) == -1,
          "a duplicate after a huge property is refused");
    CHECK(adt_end(&huge_builder) == -1, "a huge duplicate poisons the end");
    CHECK(adt_size(&huge_builder) == 0, "a huge duplicate reports no size");
    free(huge_buffer);
    free(huge_value);
}

static void check_rejections(void) {
    uint8_t buffer[65536];
    uint8_t seed[PA1Q_SEED_BYTES] = { 0 };
    struct pa1q_adt_params params;
    struct adt_builder builder;
    uint64_t written = 1;

    memset(&params, 0, sizeof(params));
    params.memory_size = 0x10000000;
    params.random_seed = seed;

    CHECK(pa1q_adt_build(NULL, sizeof(buffer), &params, &written) != 0, "no buffer");
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), NULL, &written) != 0, "no params");
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, NULL) != 0, "no written");
    // The header promises exactly -1, and a caller distinguishing refusal
    // kinds reads it: nonzero pins would pass a drifted code.
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), NULL, &written) == -1,
          "no params is exactly -1");
    params.memory_size = 0;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) == -1,
          "zero window is exactly -1");
    params.memory_size = 0x10000000;
    params.random_seed = NULL;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0, "no seed");
    params.random_seed = seed;
    params.nvram_size = 2048;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "nvram bank smaller than its headers");
    params.nvram_size = PA1Q_NVRAM_BYTES + 1;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "nvram bank larger than the buffer");
    params.nvram_size = 4097;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "nvram bank not a whole 16-byte header unit");
    // 4104 is 8-aligned but not 16-aligned: only the &15 mask refuses it
    // (4097 above fails an &7 mask too).
    params.nvram_size = 4104;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "nvram bank 8-aligned but not 16-aligned");
    // 4080 is 16-aligned and above the 2048-byte fixture, so only the
    // minimum-size clause (4096) refuses it.
    params.nvram_size = 4080;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "nvram bank just below the minimum size");
    // 8208 is 16-aligned, so only the size ceiling can refuse it (8193 was
    // refused by alignment too, masking the ceiling clause).
    params.nvram_size = 8208;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "nvram bank past the ceiling, alignment clean");
    params.nvram_size = 0;
    params.memory_size = 0;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0, "zero window");
    // The floor is the header contract (256 MiB): an aligned 128 MiB window
    // passes alignment and the ceiling, so only the lower bound refuses it.
    params.memory_size = 0x8000000ull;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "window below the 256 MiB floor");
    params.memory_size = 0x10100000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "unaligned window");
    // One byte of misalignment refuses too: a mask narrowed to the low
    // 21 bits would still catch 0x10100000's bit but not this one's.
    params.memory_size = 0x10000001ull;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "window misaligned by one byte");
    // 0x10200000 is a 2 MiB multiple but not a 4 MiB one: the header
    // contract mask is 2 MiB (pa1q_adt.h), so this window builds.
    params.memory_size = 0x10200000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) == 0,
          "a 2 MiB-multiple window builds");
    params.memory_size = 0x10000000;
    params.memory_size = 0x400000000ull;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0, "window too big");
    // One 2 MiB block past the 8 GiB ceiling refuses: the 16 GiB case
    // above is refused by any ceiling at or under it.
    params.memory_size = 0x200200000ull;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "window one block past the 8 GiB ceiling");
    params.memory_size = 0x10000000;

    // The panic pair, refused by the builder itself (gen.c's CLI prechecks
    // name only the zero cases, so these clauses had no direct pin).
    params.panic_log = 0xa1b80000ull;
    params.panic_log_size = 0;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "panic address without a size");
    params.panic_log = 0;
    params.panic_log_size = 0x80000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "panic size without an address");
    params.panic_log = 0xa1b80001ull;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "unaligned panic address");
    params.panic_log = 0xa1b80000ull + 0x800;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "half-page-offset panic address");
    params.panic_log = 0xa1b80000ull;
    params.panic_log = 0xa1b80000ull;
    params.panic_log_size = 0x80001;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "unaligned panic size");
    // Round-5: misaligned by half a page (0x800) is still misaligned:
    // the mask is the full page, not 0x7ff.
    params.panic_log_size = 0x80800;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "panic size misaligned by half a page");
    params.panic_log_size = 0x80000;
    params.panic_log_size = 0x100000000ull;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "panic size past u32");
    params.panic_log = 0xfffffffffffff000ull;
    params.panic_log_size = 0x2000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "panic region wrapping past 2^64");
    // One page at that address ends exactly at 2^64: the wrap bound is
    // size > 0xfff there, so 0x1000 refuses (a +1 threshold would build
    // a pram reg that wraps to zero).
    params.panic_log_size = 0x1000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "panic region ending exactly at 2^64");
    params.panic_log = 0xa1b80000ull;
    params.panic_log_size = 0x80000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) == 0,
          "the valid panic pair builds");
    // The builder's own contract is page alignment, not 32 KiB: a panic
    // address one page past a 32 KiB boundary, and a non-32 KiB multiple
    // size, both build (virt-dt accepts exactly these).
    params.panic_log = 0xa1b81000ull;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) == 0,
          "page-aligned panic address past a 32 KiB boundary builds");
    params.panic_log = 0xa1b80000ull;
    params.panic_log_size = 0x11000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) == 0,
          "a 0x11000 panic size builds");
    // An address above 4 GiB lands whole in pram/reg's first cell pair:
    // a 32-bit write would truncate it to the low word.
    params.panic_log = 0x100000000ull + 0xa1b80000ull;
    params.panic_log_size = 0x80000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) == 0,
          "a panic address above 4 GiB builds");
    {
        struct tree panic_tree;
        struct prop *pram;

        CHECK(parse(buffer, written, &panic_tree) == 0,
              "the above-4 GiB panic tree parses back");
        pram = property(&panic_tree, ROOT "/pram", "reg");
        CHECK(pram != NULL && pram->length == 16 &&
              rd64(pram->value) == 0x100000000ull + 0xa1b80000ull &&
              rd64(pram->value + 8) == 0x80000,
              "pram reg carries the full 64-bit panic address");
    }
    params.panic_log = 0;
    params.panic_log_size = 0;

    // soc_valid, one mutant per clause over a copy of the phone SoC.
    {
        struct pa1q_adt_soc soc;

#define SOC_MUTANT(field, value, cpu_count, message) \
        do { \
            soc = *pa1q_adt_default_soc(); \
            soc.field = (value); \
            CHECK(soc_build_fails(&soc, cpu_count), message); \
        } while (0)

        soc = *pa1q_adt_default_soc();
        CHECK(!soc_build_fails(&soc, 1), "control: the phone SoC builds");
        CHECK(!soc_build_fails(&soc, 8), "control: eight CPUs fit the phone GICR");
        // Round-5: the redistributor-stride flag is truthy-only on the
        // emit side (2 still emits), and any nonzero timebase emits
        // whole (1, not just the builtin 19200000).
        soc = *pa1q_adt_default_soc();
        soc.redistributor_stride = 2;
        soc.gicr_stride = 0x40000;
        params.soc = &soc;
        params.cpu_count = 1;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) == 0,
              "a stride flag of 2 builds");
        {
            struct tree soc_tree;
            struct prop *stride;

            CHECK(parse(buffer, written, &soc_tree) == 0,
                  "the stride-flag tree parses back");
            stride = property(&soc_tree, ROOT "/arm-io/intc", "redistributor-stride");
            CHECK(stride != NULL && u64_of(stride) == 0x40000,
                  "stride flag 2 still emits redistributor-stride");
        }
        soc = *pa1q_adt_default_soc();
        soc.timebase = 1;
        params.soc = &soc;
        CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) == 0,
              "a timebase of 1 builds");
        {
            struct tree soc_tree;

            CHECK(parse(buffer, written, &soc_tree) == 0,
                  "the timebase-1 tree parses back");
            CHECK(u32_of(property(&soc_tree, ROOT "/cpus/cpu0", "timebase-frequency")) == 1,
                  "timebase 1 is emitted whole");
        }
        params.soc = 0;
        params.cpu_count = 0;
        SOC_MUTANT(gicr_base, soc.gic_base + soc.gic_size - 1, 1,
                   "soc whose redistributor starts one byte inside the distributor");
        SOC_MUTANT(arm_io_size, 0x200000ull, 1,
                   "soc whose arm-io span covers the distributor but not the redistributors");
        soc = *pa1q_adt_default_soc();
        soc.gic_base = 0;
        soc.gic_size = 0x1000;
        soc.gicr_base = 0x1000;
        soc.gicr_size = 0xfffffffffffff000ull;
        soc.arm_io_size = 0x1000;
        soc.redistributor_stride = 0;
        CHECK(soc_build_fails(&soc, 1),
              "soc whose redistributor end wraps exactly to zero");
        soc = *pa1q_adt_default_soc();
        SOC_MUTANT(cpu_compatible, 0, 1, "soc with no compatible string");
        SOC_MUTANT(cpu_compatible, "", 1, "soc with an empty compatible");
        SOC_MUTANT(timebase, 0, 1, "soc with a zero timebase");
        SOC_MUTANT(gic_size, 0, 1, "soc with a zero distributor size");
        SOC_MUTANT(gicr_size, 0, 1, "soc with a zero redistributor size");
        SOC_MUTANT(arm_io_size, 0, 1, "soc with a zero arm-io span");
        soc = *pa1q_adt_default_soc();
        soc.gic_size = ~0ull - soc.gic_base + 1;
        CHECK(soc_build_fails(&soc, 1), "soc whose distributor end wraps");
        soc = *pa1q_adt_default_soc();
        soc.gicr_size = ~0ull - soc.gicr_base + 1;
        CHECK(soc_build_fails(&soc, 1), "soc whose redistributor end wraps");
        SOC_MUTANT(gicr_base, 0x16008000ull, 1,
                   "soc whose redistributor overlaps the distributor");
        SOC_MUTANT(arm_io_size, 0x10000ull, 1,
                   "soc whose arm-io span is shorter than the GIC span");
        SOC_MUTANT(arm_io_size, ~0ull - 0x1000ull, 1,
                   "soc whose arm-io end wraps past 2^64");
        // Threshold-exact: gic_base 0x1000 with arm_io_size
        // 0xfffffffffffff000 puts gic_base+arm_io_size exactly at 2^64,
        // so the wrap check (> ~0 - gic_base) refuses; a +1 threshold
        // would build. The far-past case above refuses under both.
        soc = *pa1q_adt_default_soc();
        soc.gic_base = 0x1000;
        soc.gic_size = 0x1000;
        soc.gicr_base = 0x2000;
        soc.gicr_size = 0x1000;
        soc.arm_io_size = 0xfffffffffffff000ull;
        soc.redistributor_stride = 0;
        CHECK(soc_build_fails(&soc, 1),
              "soc whose arm-io end lands exactly on 2^64");
        SOC_MUTANT(gicr_stride, 0, 1, "soc with stride on but a zero stride");
        // The stride gates apply only when the flag is on: the phone SoC
        // (flag off) with a zero stride must still build.
        soc = *pa1q_adt_default_soc();
        soc.redistributor_stride = 0;
        soc.gicr_stride = 0;
        CHECK(!soc_build_fails(&soc, 1),
              "soc with stride off and a zero stride builds");
        soc = *pa1q_adt_default_soc();
        CHECK(soc_build_fails(&soc, 9), "nine CPUs past the redistributor frames");
        // The zero-size clause unmasked: with the stride gate off, a zero
        // redistributor size is refused by the size clause alone (with the
        // gate on, cpu 1 already fails the frame count).
        soc = *pa1q_adt_default_soc();
        soc.gicr_size = 0;
        soc.redistributor_stride = 0;
        CHECK(soc_build_fails(&soc, 1),
              "soc with stride off and a zero redistributor size");
        // The redistributor-end wrap unmasked: gicr_base+gicr_size wraps to
        // 0x1000 and the span computes to 0, so every later clause passes;
        // only the wrap clause refuses it.
        soc = *pa1q_adt_default_soc();
        soc.gic_base = 0x1000ull;
        soc.gic_size = 0x1000ull;
        soc.gicr_base = ~0ull - 0x1000ull + 1;
        soc.gicr_size = 0x2000ull;
        soc.arm_io_size = 0x10000ull;
        soc.redistributor_stride = 0;
        CHECK(soc_build_fails(&soc, 1),
              "soc whose redistributor end wraps with stride off");
        // A zero cpu_count falls back to one boot CPU: a redistributor
        // smaller than one frame refuses it (with no fallback, 0 CPUs fit
        // any size, including none).
        soc = *pa1q_adt_default_soc();
        soc.gicr_size = 0x10000ull;
        CHECK(soc_build_fails(&soc, 0),
              "soc with no frame for the fallback boot CPU");
        // The fallback is exactly one CPU: a one-frame stride-gated
        // redistributor builds at cpu_count 0 (a fallback of 8 would
        // refuse the frame count).
        soc = *pa1q_adt_default_soc();
        soc.redistributor_stride = 1;
        soc.gicr_stride = 0x40000;
        soc.gicr_size = 0x40000;
        CHECK(!soc_build_fails(&soc, 0),
              "one-frame redistributor builds for the fallback boot CPU");
        // A redistributor starting exactly where the distributor ends is
        // adjacent, not overlapping: the window scanner admits it
        // (pa1q_window.c gic_ok), so the builder must too.
        soc = *pa1q_adt_default_soc();
        soc.gicr_base = soc.gic_base + soc.gic_size;
        CHECK(!soc_build_fails(&soc, 1),
              "soc with the redistributor adjacent to the distributor builds");
        // The arm-io span may end exactly at 2^64-1: only a sum past it
        // wraps. (The window suite pins the same edge.)
        soc = *pa1q_adt_default_soc();
        soc.gic_base = 0xffffffff00000000ull;
        soc.gic_size = 0x10000;
        soc.gicr_base = soc.gic_base + 0x10000;
        soc.gicr_size = 0x10000;
        soc.arm_io_size = 0xffffffffull;
        soc.gicr_stride = 0;
        soc.redistributor_stride = 0;
        CHECK(!soc_build_fails(&soc, 1),
              "soc whose arm-io span ends exactly at 2^64-1 builds");

        // Round-4 builder positives: refuse-side pins alone let a dropped
        // write pass, so each soc field the tree carries is read back.
        {
            struct tree soc_tree;
            struct pa1q_adt_params soc_params;
            struct prop *prop2;
            uint64_t soc_written = 0;

            memset(&soc_params, 0, sizeof(soc_params));
            soc_params.memory_size = 0x10000000;
            soc_params.random_seed = seed;
            soc_params.cpu_count = 1;

            // clock-frequency is emitted per cpu only when the soc names one.
            soc = *pa1q_adt_default_soc();
            soc.clock = 1;
            soc_params.soc = &soc;
            CHECK(pa1q_adt_build(buffer, sizeof(buffer), &soc_params, &soc_written) == 0,
                  "soc with clock 1 builds");
            CHECK(parse(buffer, soc_written, &soc_tree) == 0,
                  "the clock soc tree parses back");
            prop2 = property(&soc_tree, ROOT "/cpus/cpu0", "clock-frequency");
            CHECK(prop2 != NULL && prop2->length == 4 && rd32(prop2->value) == 1,
                  "clock 1 is written to cpu0");

            // psci_hvc is a conduit, not a boolean: 2 must read as hvc in
            // both homes or the two readers disagree.
            soc = *pa1q_adt_default_soc();
            soc.psci_hvc = 2;
            soc_params.soc = &soc;
            CHECK(pa1q_adt_build(buffer, sizeof(buffer), &soc_params, &soc_written) == 0,
                  "soc with psci_hvc 2 builds");
            CHECK(parse(buffer, soc_written, &soc_tree) == 0,
                  "the hvc soc tree parses back");
            CHECK(string_is(property(&soc_tree, ROOT "/chosen", "psci-method"), "hvc"),
                  "psci_hvc 2 reads hvc at chosen");
            CHECK(string_is(property(&soc_tree, ROOT "/psci", "method"), "hvc"),
                  "psci_hvc 2 reads hvc at psci");

            // Every ranges/reg cell carries its high word: all five soc
            // addresses/sizes sit above 4 GiB here, so a dropped >>32 in
            // any one write shows as a zero high cell.
            soc = *pa1q_adt_default_soc();
            soc.gic_base = 0x100000000ull;
            soc.gic_size = 0x100000000ull;
            soc.gicr_base = 0x200000000ull;
            soc.gicr_size = 0x100000000ull;
            soc.arm_io_size = 0x200000000ull;
            soc.gicr_stride = 0;
            soc.redistributor_stride = 0;
            soc_params.soc = &soc;
            CHECK(pa1q_adt_build(buffer, sizeof(buffer), &soc_params, &soc_written) == 0,
                  "soc above 4 GiB builds");
            CHECK(parse(buffer, soc_written, &soc_tree) == 0,
                  "the above-4 GiB soc tree parses back");
            prop2 = property(&soc_tree, ROOT "/arm-io", "ranges");
            CHECK(prop2 != NULL && prop2->length == 24 &&
                  rd64(prop2->value + 8) == 0x100000000ull,
                  "ranges carries the full gic base");
            CHECK(prop2 != NULL && rd64(prop2->value + 16) == 0x200000000ull,
                  "ranges carries the full arm-io span");
            prop2 = property(&soc_tree, ROOT "/arm-io/intc", "reg");
            CHECK(prop2 != NULL && prop2->length == 32 &&
                  rd64(prop2->value + 8) == 0x100000000ull,
                  "intc reg carries the full distributor size");
            CHECK(prop2 != NULL && rd64(prop2->value + 16) == 0x100000000ull,
                  "intc reg carries the full redistributor offset");
            CHECK(prop2 != NULL && rd64(prop2->value + 24) == 0x100000000ull,
                  "intc reg carries the full redistributor size");

            // The stride property lands when the flag is on, at the soc's
            // own stride; the phone default (flag on, stride 0x280000) is
            // covered by the golden tree, these pin the write itself.
            soc = *pa1q_adt_default_soc();
            soc.gicr_stride = 2;
            soc_params.soc = &soc;
            CHECK(pa1q_adt_build(buffer, sizeof(buffer), &soc_params, &soc_written) == 0,
                  "soc with stride 2 builds");
            CHECK(parse(buffer, soc_written, &soc_tree) == 0,
                  "the stride soc tree parses back");
            prop2 = property(&soc_tree, ROOT "/arm-io/intc", "redistributor-stride");
            CHECK(prop2 != NULL && prop2->length == 8 && rd64(prop2->value) == 2,
                  "stride 2 is written at intc");

            soc = *pa1q_adt_qemu_soc();
            soc.redistributor_stride = 1;
            soc_params.soc = &soc;
            CHECK(pa1q_adt_build(buffer, sizeof(buffer), &soc_params, &soc_written) == 0,
                  "qemu soc with the stride flag on builds");
            CHECK(parse(buffer, soc_written, &soc_tree) == 0,
                  "the qemu-stride tree parses back");
            prop2 = property(&soc_tree, ROOT "/arm-io/intc", "redistributor-stride");
            CHECK(prop2 != NULL && prop2->length == 8 && rd64(prop2->value) == 0x20000,
                  "the qemu stride is written at intc");

            // The flag is read as truthy, not as ==1: 2 with a zero stride
            // refuses like 1 does.
            soc = *pa1q_adt_default_soc();
            soc.redistributor_stride = 2;
            soc.gicr_stride = 0;
            CHECK(soc_build_fails(&soc, 1),
                  "soc with stride flag 2 and a zero stride");
        }

#undef SOC_MUTANT
    }

    CHECK(pa1q_adt_build(buffer, 4096, &params, &written) != 0, "buffer too small");
    CHECK(written == 0, "a rejected build reports no size");

    // The builder itself. Each failure poisons its builder, so start fresh.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_prop(&builder, "orphan", "x", 1) != 0, "a property needs a node");
    CHECK(adt_begin(&builder, "device-tree") != 0,
          "an orphan property poisons the builder");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "name", 1) != 0, "name is reserved");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "value", 1) == 0, "a property");
    CHECK(adt_u32(&builder, "value", 2) != 0, "duplicate property");

    // A failed property poisons the node: ending it refuses too, instead
    // of emitting a half-written node with a success size.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "value", 1) == 0, "a property");
    CHECK(adt_u32(&builder, "value", 2) != 0, "duplicate property");
    CHECK(adt_end(&builder) != 0, "ending a failed node is refused");
    CHECK(adt_size(&builder) == 0, "a failed node reports no size");

    // Round-adtgen: the property header zeroing covers byte 31 of
    // the name field even in a dirty buffer, so a 31-byte name's
    // duplicate check still sees its terminator.
    memset(buffer, 0xff, sizeof(buffer));
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "r") == 0, "open a node in a dirty buffer");
    CHECK(adt_u32(&builder, "abcdefghijklmnopqrstuvwxyz01234", 1) == 0,
          "31-byte name into dirty buffer");
    CHECK(buffer[79] == 0, "name field byte 31 is zeroed");
    CHECK(adt_u32(&builder, "abcdefghijklmnopqrstuvwxyz01234", 2) != 0,
          "duplicate 31-byte name refused with dirty buffer");

    // A failed reserve poisons the builder across calls: with 16 bytes the
    // node header fits but its name property does not, and ending the
    // half-open node must refuse instead of reporting the header size.
    {
        uint8_t tiny[16];

        adt_init(&builder, tiny, sizeof(tiny));
        CHECK(adt_begin(&builder, "x") != 0, "a node past a tiny buffer is refused");
        CHECK(adt_end(&builder) != 0, "ending after a failed reserve is refused");
        CHECK(adt_size(&builder) == 0, "a failed reserve reports no size");
    }

    // The duplicate scan advances by each property's stored length: after
    // a 300-byte property (length byte 1 set) a repeated name still scans
    // back to the first "x" and refuses.
    {
        uint8_t big[300];

        memset(big, 0x5a, sizeof(big));
        adt_init(&builder, buffer, sizeof(buffer));
        CHECK(adt_begin(&builder, "r") == 0, "open a node for the scan");
        CHECK(adt_prop(&builder, "big", big, sizeof(big)) == 0, "a 300-byte property");
        CHECK(adt_prop(&builder, "x", "v", 1) == 0, "a property after the big one");
        CHECK(adt_prop(&builder, "x", "w", 1) != 0,
              "a duplicate after a 300-byte property is refused");
    }
    check_huge_duplicate(70000);
    check_huge_duplicate(16777216u);

    // A 32-byte property name fills name[32] without its NUL: refused like
    // a 32-byte node name, while 31 bytes (plus the NUL) still fit.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "abcdefghijklmnopqrstuvwxyz012345", 1) != 0,
          "a 32-byte property name is too long");
    CHECK(adt_end(&builder) != 0, "a bad property name poisons the node");
    CHECK(adt_size(&builder) == 0, "a bad property name reports no size");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "abcdefghijklmnopqrstuvwxyz01234", 1) == 0,
          "a 31-byte property name fits");

    // A shorter name that is a prefix of an existing property is a
    // different property, not a duplicate: the header field past the
    // shorter name is its NUL terminator, and "value"[4] is 'e'.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "value", 1) == 0, "a property");
    CHECK(adt_u32(&builder, "valu", 2) == 0,
          "a prefix of an existing property name is not a duplicate");

    // NULL inputs refuse cleanly instead of dereferencing: a NULL string
    // value, a NULL node name and a NULL property name.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_string(&builder, "x", NULL) != 0, "a NULL string value is refused");

    // text_length counts bytes, not signed chars: a UTF-8 string (0xc3
    // 0xa9, both negative as signed char) still measures 2, so the
    // property carries 3 bytes ending in the NUL.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_string(&builder, "x", "\xc3\xa9") == 0, "a non-ASCII string value");
    CHECK(adt_end(&builder) == 0, "close the node");
    // The "name" property (36 + align4(12)) precedes "x" at offset 56.
    CHECK(rd32(buffer + 56 + 32) == 3, "a non-ASCII string measures its bytes");
    CHECK(memcmp(buffer + 56 + 36, "\xc3\xa9\0", 3) == 0,
          "the string bytes and NUL land intact");

    // same_name compares bytes, not signed chars: a duplicated
    // non-ASCII property name is still a duplicate.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, "\xc3\xa9", "v", 1) == 0, "a non-ASCII property name");
    CHECK(adt_prop(&builder, "\xc3\xa9", "w", 1) != 0,
          "a duplicate non-ASCII property name is refused");
    CHECK(adt_end(&builder) != 0, "the duplicate poisons the node");
    CHECK(adt_size(&builder) == 0, "the duplicate reports no size");

    // similar names differing in the second byte are not duplicates:
    // "ab" then "ac" both go in (same_name steps one byte at a time).
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "r") == 0, "open a node");
    CHECK(adt_prop(&builder, "ab", "x", 1) == 0, "a first property");
    CHECK(adt_prop(&builder, "ac", "y", 1) == 0,
          "a name differing in byte 2 is not a duplicate");

    // A string at the u32 wrap point (length 0xffffffff) is refused:
    // accepting it would emit a zero-length property and report success.
    {
        char *huge = mmap(NULL, 0x100000000ull, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);

        CHECK(huge != MAP_FAILED, "map the wrap-point string");
        if (huge != MAP_FAILED) {
            memset(huge, 'a', 0x100000000ull);
            huge[0xffffffffu] = 0;
            adt_init(&builder, buffer, sizeof(buffer));
            CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
            CHECK(adt_string(&builder, "x", huge) != 0,
                  "a wrap-point string is refused");
            CHECK(adt_end(&builder) != 0, "the wrap-point string poisons the node");
            CHECK(adt_size(&builder) == 0, "the wrap-point string reports no size");
            munmap(huge, 0x100000000ull);
        }
    }

    // A string one byte below the wrap point (length 0xfffffffe) is
    // accepted when the buffer can hold it: the gate is >= 0xffffffff,
    // not >= 0xfffffffe. The string and the builder buffer share one
    // mapping (the copy is a forward byte loop; the header zeroing
    // clobbers the string head, which no longer matters once measured)
    // so the fixture touches one 4 GiB mapping, not two. The root node
    // occupies 56 bytes, so the string starts there and the buffer is
    // sized to the byte: 56 + 36 + align4(0xffffffff).
    {
        const uint64_t maplen = 0x100001000ull;
        char *huge = mmap(NULL, maplen, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);

        CHECK(huge != MAP_FAILED, "map the just-below-wrap string");
        if (huge != MAP_FAILED) {
            memset(huge + 56, 'a', 0xfffffffeull);
            huge[56 + 0xfffffffeull] = 0;
            adt_init(&builder, (uint8_t *)huge, 0x10000005cull);
            CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
            CHECK(adt_string(&builder, "x", huge + 56) == 0,
                  "a just-below-wrap string into a buffer that holds it");
            munmap(huge, maplen);
        }
    }

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, NULL) != 0, "a NULL node name is refused");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, NULL, "x", 1) != 0, "a NULL property name is refused");

    // Ending a tree that was never opened refuses instead of walking the
    // frame stack below zero.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_end(&builder) != 0, "ending an unopened tree is refused");

    // A failed begin poisons the size: a closed tree that then fails to
    // open a 32-byte name reports no size at all.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_end(&builder) == 0, "close the root");
    CHECK(adt_size(&builder) != 0, "a closed tree has a size");
    CHECK(adt_begin(&builder, "abcdefghijklmnopqrstuvwxyz012345") != 0,
          "a 32-byte name is too long");
    CHECK(adt_size(&builder) == 0, "a failed tree reports no size");

    // A child header that ends exactly at the buffer end must refuse
    // before writing it: the root ("r") occupies 48 of 52 bytes, so the
    // child's 8-byte header does not fit. Seen under ASan, where the
    // unguarded write overruns the exact allocation.
    {
        uint8_t *exact = malloc(52);

        CHECK(exact != NULL, "an exact buffer");
        adt_init(&builder, exact, 52);
        CHECK(adt_begin(&builder, "r") == 0, "open a node in an exact buffer");
        CHECK(adt_begin(&builder, "c") != 0,
              "a child header past the buffer is refused before writing");
        free(exact);
    }
    {
        uint8_t *exact = malloc(55);

        CHECK(exact != NULL, "a 55-byte buffer");
        adt_init(&builder, exact, 55);
        CHECK(adt_begin(&builder, "r") == 0, "open a node in a 55-byte buffer");
        CHECK(adt_begin(&builder, "c") != 0,
              "a child header with 7 bytes left is refused before writing");
        free(exact);
    }
    {
        // A zero-length property whose 36-byte header ends exactly at
        // the buffer end: the header is zeroed in place, one byte past
        // it would overrun the exact allocation (seen under ASan).
        uint8_t *exact = malloc(84);

        CHECK(exact != NULL, "an 84-byte buffer");
        adt_init(&builder, exact, 84);
        CHECK(adt_begin(&builder, "r") == 0, "open a node in an 84-byte buffer");
        CHECK(adt_prop(&builder, "x", NULL, 0) == 0,
              "a header ending exactly at the buffer end");
        free(exact);
    }

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "abcdefghijklmnopqrstuvwxyz012345") != 0,
          "a 32-byte name is too long");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_begin(&builder, "child") == 0, "open a child");
    CHECK(adt_end(&builder) == 0, "close the child");
    CHECK(adt_u32(&builder, "late", 1) != 0, "no properties after children");
    CHECK(adt_end(&builder) != 0, "a post-child property poisons the node");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "value", 1) == 0, "a property");
    CHECK(adt_end(&builder) == 0, "close the root");
    CHECK(adt_size(&builder) != 0, "a closed tree has a size");
    CHECK(adt_end(&builder) != 0, "ending a closed tree is refused");
    CHECK(adt_size(&builder) == 0, "a double end reports no size");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "reopen a node");
    CHECK(adt_size(&builder) == 0, "an open tree has no size");

    // One property whose 3-byte value exactly fills the buffer: the aligned
    // advance (4) would carry the cursor past the end, and the child walk
    // reads there. The window parser rejects this; so must this one.
    {
        struct tree tree;

        memset(buffer, 0, sizeof(buffer));
        buffer[0] = 1;              // one property
        buffer[4] = 1;              // one child
        memcpy(buffer + 8, "name", 4);
        buffer[40] = 3;             // value length 3 (unaligned tail)
        buffer[44] = 'x';
        buffer[45] = 'y';
        buffer[46] = 0;
        CHECK(parse(buffer, 47, &tree) != 0,
              "an unaligned property filling the buffer is rejected");
    }

    // Exact fit: the built size accepts, one byte less refuses, and a
    // refusal reports no size.
    {
        uint64_t exact = 0;

        CHECK(build(buffer, sizeof(buffer), 0x10000000, 0, 0, &exact) == 0 && exact > 0,
              "exact-fit control builds");
        CHECK(build(buffer, exact, 0x10000000, 0, 0, &written) == 0 && written == exact,
              "a buffer of exactly the tree size accepts");
        written = 1;
        CHECK(build(buffer, exact - 1, 0x10000000, 0, 0, &written) != 0 && written == 0,
              "one byte short refuses and reports no size");
    }

    // Builder name/value boundaries.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "abcdefghijklmnopqrstuvwxyz01234") == 0,
          "a 31-byte node name fits");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "") != 0, "an empty node name is refused");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, "", "v", 1) != 0, "an empty property name is refused");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, "x", NULL, 4) != 0,
          "a NULL value with a length is refused");
    CHECK(adt_end(&builder) != 0, "a NULL value poisons the node");
    CHECK(adt_size(&builder) == 0, "a NULL value reports no size");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, "x", NULL, 0) == 0, "a zero-length NULL value accepts");
    CHECK(adt_end(&builder) == 0 && adt_size(&builder) != 0,
          "the zero-length property closes into a sized tree");
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, "x", NULL, 0) == 0, "a zero-length property");
    CHECK(adt_prop(&builder, "x", NULL, 0) != 0,
          "a duplicate zero-length property is refused");
    CHECK(adt_end(&builder) != 0, "the duplicate poisons the node");
    CHECK(adt_size(&builder) == 0, "the duplicate reports no size");

    // A begin whose name property does not fit the buffer is refused,
    // not silently opened: the header fits in 16 bytes, the property
    // record does not.
    adt_init(&builder, buffer, 16);
    CHECK(adt_begin(&builder, "x") != 0,
          "a begin whose name property does not fit is refused");

    // Depth: 64 nested begins fit, the next refuses. The bound is the
    // literal 64, not ADT_MAX_DEPTH: the window scanner hardcodes 64
    // (pa1q_window.c) and refuses deeper trees, so a macro drift in
    // either direction must fail here rather than follow the macro.
    adt_init(&builder, buffer, sizeof(buffer));
    for (uint32_t depth = 0; depth < 64; depth++) {
        CHECK(adt_begin(&builder, "n") == 0, "nesting to the depth limit");
    }
    CHECK(adt_begin(&builder, "n") != 0, "one past the depth limit is refused");
    CHECK(adt_end(&builder) != 0, "the depth refusal poisons the builder");

    // Decoder caps, exactly: 80 nodes / 24 props parse, one more refuses;
    // a 96-char path survives untruncated (MAX_PATH is 192). Raw trees:
    // node = props+children u32s, prop = name[32] + u32 len + value.
    {
        struct tree t;
        uint8_t raw[16384];

#define RAW_PROP(at, pname, pval, plen) \
        do { \
            uint8_t *rec = raw + (at); \
            memset(rec, 0, 36); \
            memcpy(rec, pname, strlen(pname)); \
            wr32(rec + 32, (plen)); \
            memcpy(rec + 36, pval, (plen)); \
            (at) += 36 + (((plen) + 3u) & ~3u); \
        } while (0)

        for (uint32_t nodes = 80; nodes <= 81; nodes++) {
            uint64_t at = 0;

            memset(raw, 0, sizeof(raw));
            for (uint32_t index = 0; index < nodes; index++) {
                wr32(raw + at, 1);
                wr32(raw + at + 4, index + 1 < nodes ? 1 : 0);
                at += 8;
                RAW_PROP(at, "name", "n", 2);
            }
            CHECK(parse(raw, at, &t) == (nodes == 80 ? 0 : -1),
                  "an 80-node chain parses and an 81st node refuses");
        }
        for (uint32_t props = 24; props <= 25; props++) {
            uint64_t at = 0;
            char v4[4] = { 1, 0, 0, 0 };

            memset(raw, 0, sizeof(raw));
            wr32(raw + at, props);
            wr32(raw + at + 4, 0);
            at += 8;
            RAW_PROP(at, "name", "r", 2);
            for (uint32_t index = 1; index < props; index++) {
                char pname[8];

                snprintf(pname, sizeof(pname), "p%u", index - 1);
                RAW_PROP(at, pname, v4, 4);
            }
            CHECK(parse(raw, at, &t) == (props == 24 ? 0 : -1),
                  "a 24-property root parses and a 25th refuses");
        }
        {
            uint64_t at = 0;
            char va[32], vb[32], vc[32], want[128];

            memset(va, 'a', 31);
            va[31] = 0;
            memset(vb, 'b', 31);
            vb[31] = 0;
            memset(vc, 'c', 31);
            vc[31] = 0;
            snprintf(want, sizeof(want), "/%s/%s/%s", va, vb, vc);
            memset(raw, 0, sizeof(raw));
            wr32(raw + at, 1);
            wr32(raw + at + 4, 1);
            at += 8;
            RAW_PROP(at, "name", va, 32);
            wr32(raw + at, 1);
            wr32(raw + at + 4, 1);
            at += 8;
            RAW_PROP(at, "name", vb, 32);
            wr32(raw + at, 1);
            wr32(raw + at + 4, 0);
            at += 8;
            RAW_PROP(at, "name", vc, 32);
            CHECK(parse(raw, at, &t) == 0, "a 96-char path tree parses");
            CHECK(find(&t, want) != NULL, "a 96-char path is not truncated");
        }
#undef RAW_PROP
    }

    // duplicate(): alignment and the terminator check, past the 4-byte
    // unit the u32 duplicate case above exercised.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, "a", "x", 1) == 0, "one-byte property");
    CHECK(adt_prop(&builder, "a", "y", 1) != 0, "one-byte duplicate is refused");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, "a", "x", 1) == 0, "one-byte property");
    CHECK(adt_prop(&builder, "b", "x", 1) == 0, "a different one-byte name accepts");
    CHECK(adt_end(&builder) == 0 && adt_size(&builder) != 0,
          "both one-byte properties survive");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_prop(&builder, "valu", "x", 1) == 0, "prefix property");
    CHECK(adt_prop(&builder, "value", "x", 1) == 0,
          "the longer name past the zero terminator accepts");
    CHECK(adt_prop(&builder, "value", "y", 1) != 0,
          "repeating the longer name is refused");
}

static int load_tree(const char *path, uint8_t **buffer, struct tree *tree) {
    FILE *file = fopen(path, "rb");
    long length;

    if (file == NULL) { perror(path); return -1; }
    if (fseek(file, 0, SEEK_END) != 0 || (length = ftell(file)) < 0 ||
        fseek(file, 0, SEEK_SET) != 0) {
        perror(path);
        fclose(file);
        return -1;
    }
    *buffer = malloc((size_t)length);
    if (*buffer == NULL ||
        fread(*buffer, 1, (size_t)length, file) != (size_t)length) {
        perror(path);
        fclose(file);
        free(*buffer);
        *buffer = NULL;
        return -1;
    }
    fclose(file);
    if (parse(*buffer, (uint64_t)length, tree) != 0) {
        fprintf(stderr, "%s: not a flat device tree\n", path);
        free(*buffer);
        *buffer = NULL;
        return -1;
    }
    return 0;
}

static int print_file(const char *path) {
    uint8_t *buffer;
    struct tree tree;

    if (load_tree(path, &buffer, &tree) != 0) { return 1; }
    for (uint32_t index = 0; index < tree.count; index++) {
        printf("%s\n", tree.nodes[index].path);
    }
    free(buffer);
    return 0;
}

// Print a node's "reg" as its 64-bit cells: the caller needs the address and
// the length of the region the tree names (pram is <address size>).
static int reg_file(const char *path, const char *node_path) {
    uint8_t *buffer;
    struct tree tree;
    struct prop *prop;
    int status = 1;

    if (load_tree(path, &buffer, &tree) != 0) { return 1; }
    prop = property(&tree, node_path, "reg");
    if (prop == NULL || prop->length == 0 || prop->length % sizeof(uint64_t) != 0) {
        fprintf(stderr, "%s: %s has no 64-bit reg\n", path, node_path);
    } else {
        for (uint32_t at = 0; at < prop->length; at += (uint32_t)sizeof(uint64_t)) {
            printf("%s0x%llx", at == 0 ? "" : " ",
                   (unsigned long long)rd64(prop->value + at));
        }
        putchar('\n');
        status = 0;
    }
    free(buffer);
    return status;
}

// Feed the strict decoder every proper prefix of FILE, in-process. A prefix
// shorter than the whole tree must always lose: parse() demands the walk end
// exactly at the buffer end with every counted child present, so no cut can
// satisfy it. Under the sanitizer build an over-read at any length is a hard
// failure instead of a kernel oops on the phone.
static int truncate_file(const char *path) {
    FILE *file = fopen(path, "rb");
    uint8_t *buffer;
    long length;
    struct tree tree;

    if (file == NULL) { perror(path); return 1; }
    if (fseek(file, 0, SEEK_END) != 0 || (length = ftell(file)) < 0 ||
        fseek(file, 0, SEEK_SET) != 0) {
        perror(path);
        fclose(file);
        return 1;
    }
    buffer = malloc(length > 0 ? (size_t)length : 1);
    if (buffer == NULL ||
        fread(buffer, 1, (size_t)length, file) != (size_t)length) {
        perror(path);
        fclose(file);
        free(buffer);
        return 1;
    }
    fclose(file);
    if (parse(buffer, (uint64_t)length, &tree) != 0) {
        fprintf(stderr, "%s: not a flat device tree\n", path);
        free(buffer);
        return 1;
    }
    for (uint64_t n = 0; n < (uint64_t)length; n++) {
        if (parse(buffer, n, &tree) == 0) {
            fprintf(stderr, "adt: FAIL: a %llu-byte prefix parsed as a tree\n",
                    (unsigned long long)n);
            free(buffer);
            return 1;
        }
    }
    printf("adt: truncation sweep clean (%ld bytes)\n", length);
    free(buffer);
    return 0;
}

// Print any property's cells (u64 when the length allows, else u32): the
// shell pins chosen sizes the same way it pins reg pairs, instead of
// trusting the generator's own --memory/--panic-log-size plumbing.
static int prop_file(const char *path, const char *node_path, const char *name) {
    uint8_t *buffer;
    struct tree tree;
    struct prop *prop;
    int status = 1;

    if (load_tree(path, &buffer, &tree) != 0) { return 1; }
    prop = property(&tree, node_path, name);
    if (prop == NULL || prop->length == 0) {
        fprintf(stderr, "%s: %s has no %s\n", path, node_path, name);
    } else if (prop->length % sizeof(uint64_t) == 0) {
        for (uint32_t at = 0; at < prop->length; at += (uint32_t)sizeof(uint64_t)) {
            printf("%s0x%llx", at == 0 ? "" : " ",
                   (unsigned long long)rd64(prop->value + at));
        }
        putchar('\n');
        status = 0;
    } else if (prop->length % sizeof(uint32_t) == 0) {
        for (uint32_t at = 0; at < prop->length; at += (uint32_t)sizeof(uint32_t)) {
            printf("%s0x%x", at == 0 ? "" : " ", rd32(prop->value + at));
        }
        putchar('\n');
        status = 0;
    } else {
        fprintf(stderr, "%s: %s %s is %u bytes, not whole cells\n",
                path, node_path, name, prop->length);
    }
    free(buffer);
    return status;
}

// The production scanner (pa1q_scan_adt) over every proper prefix: the
// fixture decoder's truncation sweep says nothing about the scanner the
// injector actually runs on a short read.
static int scan_truncate_file(const char *path) {
    FILE *file = fopen(path, "rb");
    uint8_t *buffer;
    long length;
    struct pa1q_adt declarations;

    if (file == NULL) { perror(path); return 1; }
    if (fseek(file, 0, SEEK_END) != 0 || (length = ftell(file)) < 0 ||
        fseek(file, 0, SEEK_SET) != 0) {
        perror(path);
        fclose(file);
        return 1;
    }
    buffer = malloc(length > 0 ? (size_t)length : 1);
    if (buffer == NULL ||
        fread(buffer, 1, (size_t)length, file) != (size_t)length) {
        perror(path);
        fclose(file);
        free(buffer);
        return 1;
    }
    fclose(file);
    if (pa1q_scan_adt(buffer, (uint64_t)length, &declarations) != PA1Q_OK) {
        fprintf(stderr, "adt: FAIL: the production scanner refuses the whole tree\n");
        free(buffer);
        return 1;
    }
    // Each prefix gets an exact-size copy: scanning the full buffer with a
    // short length would let a missing bounds check read the real bytes
    // past n and pass; an exact allocation turns that read into a
    // sanitizer fault (and a wild one into a crash) instead.
    for (uint64_t n = 0; n < (uint64_t)length; n++) {
        uint8_t *prefix = malloc(n != 0 ? (size_t)n : 1);
        int rc;

        if (prefix == NULL) {
            perror(path);
            free(buffer);
            return 1;
        }
        if (n != 0) { memcpy(prefix, buffer, (size_t)n); }
        rc = pa1q_scan_adt(prefix, n, &declarations);
        free(prefix);
        if (rc == PA1Q_OK) {
            fprintf(stderr, "adt: FAIL: a %llu-byte prefix scans as a tree\n",
                    (unsigned long long)n);
            free(buffer);
            return 1;
        }
    }
    printf("adt: scanner truncation sweep clean (%ld bytes)\n", length);
    free(buffer);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "--parse") == 0) {
        return print_file(argv[2]);
    }
    if (argc == 3 && strcmp(argv[1], "--truncate") == 0) {
        return truncate_file(argv[2]);
    }
    if (argc == 3 && strcmp(argv[1], "--scan-truncate") == 0) {
        return scan_truncate_file(argv[2]);
    }
    if (argc == 4 && strcmp(argv[1], "--reg") == 0) {
        return reg_file(argv[2], argv[3]);
    }
    if (argc == 5 && strcmp(argv[1], "--prop") == 0) {
        return prop_file(argv[2], argv[3], argv[4]);
    }
    if (argc != 1) {
        fprintf(stderr, "usage: %s [--parse FILE] [--truncate FILE] [--scan-truncate FILE] [--reg FILE NODE] [--prop FILE NODE NAME]\n", argv[0]);
        return 2;
    }

    check_tree();
    check_cpus();
    check_determinism();
    check_scan();
    check_rejections();

    if (failures != 0) {
        fprintf(stderr, "adt: %d check(s) failed\n", failures);
        return 1;
    }
    printf("adt: pass\n");
    return 0;
}
