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

#include "../window/pa1q_window.h"
#include "adt.h"
#include "pa1q_adt.h"

#define MAX_NODES 32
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

static int parse_node(const uint8_t *data, uint64_t size, uint64_t *at,
                      const char *parent, struct tree *tree, int depth) {
    uint32_t props;
    uint32_t children;
    struct node *node;

    if (depth > ADT_MAX_DEPTH || size - *at < 8) { return -1; }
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
        if (length > size - *at - 36) { return -1; }
        // The 4-byte alignment advance must also fit: a length that exactly
        // fills the buffer unaligned would move *at past size, and the child
        // walk's size-*at check would wrap instead of rejecting.
        if (align4(length) > size - *at - 36) { return -1; }
        if (node->count == MAX_PROPS) { return -1; }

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

    for (const char *const *path = (const char *const[]){
             "/device-tree", ROOT "/chosen", ROOT "/chosen/memory-map",
             ROOT "/chosen/manifest-properties", ROOT "/cpus", ROOT "/cpus/cpu0",
             ROOT "/arm-io", ROOT "/arm-io/intc", ROOT "/psci",
             ROOT "/defaults", ROOT "/options", ROOT "/product", NULL };
         *path != NULL; path++) {
        CHECK(find(&tree, *path) != NULL, *path);
    }

    // XNU copies model into a 32-byte buffer and target-type into 16 bytes, so
    // the properties are emitted at exactly those sizes for the live patch.
    prop = property(&tree, ROOT, "model");
    CHECK(prop != NULL && prop->length == 32 &&
          memcmp(prop->value, "Samsung Galaxy S25 (SM-S931B)", 30) == 0 &&
          prop->value[30] == 0, "root model");
    // pe_init copies this for the panic log; without it the log says
    // "Device: Not set yet".
    prop = property(&tree, ROOT, "target-type");
    CHECK(prop != NULL && prop->length == 16 &&
          memcmp(prop->value, "SM-S931B", 9) == 0, "root target-type");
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
    CHECK(u64_of(property(&tree, ROOT "/chosen", "dram-base")) == 0, "dram-base placeholder");
    CHECK(u64_of(property(&tree, ROOT "/chosen", "dram-size")) == 0, "dram-size placeholder");
    CHECK(u64_of(property(&tree, ROOT "/chosen", "darwinboot-memory-size")) == 0x10000000,
          "darwinboot-memory-size");
    prop = property(&tree, ROOT "/chosen", "nvram-proxy-data");
    CHECK(prop != NULL && nvram_ok(prop->value, prop->length), "nvram proxy checksums");
    CHECK(string_is(property(&tree, ROOT "/chosen", "psci-method"), "smc"),
          "chosen psci method defaults to smc");
    CHECK(string_is(property(&tree, ROOT "/psci", "method"), "smc"),
          "psci node method defaults to smc");

    prop = property(&tree, ROOT "/chosen/memory-map", "TrustCache");
    CHECK(prop != NULL && prop->length == 16, "the trust cache pair is 16 bytes");
    CHECK(property(&tree, ROOT "/chosen/memory-map", "RAMDisk") == NULL,
          "no ramdisk pair without a ramdisk");

    CHECK(u32_of(property(&tree, ROOT "/cpus/cpu0", "reg")) == 0, "cpu0 reg");
    CHECK(string_is(property(&tree, ROOT "/cpus/cpu0", "state"), "running"), "cpu0 state");
    CHECK(u32_of(property(&tree, ROOT "/cpus/cpu0", "timebase-frequency")) == 19200000,
          "timebase");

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
    }
    CHECK(find(&tree, ROOT "/cpus/cpu8") == NULL, "there is no ninth CPU");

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

    CHECK(build(buffer, sizeof(buffer), 0x10000000, 0, 1, &size) == 0, "ramdisk build");
    CHECK(pa1q_scan_adt(buffer, size, &adt) == PA1Q_OK, "scan with a ramdisk");
    CHECK(adt.has_ramdisk && !adt.has_trust, "ramdisk only");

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
    params.nvram_size = 0;
    params.memory_size = 0;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0, "zero window");
    params.memory_size = 0x10100000;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0,
          "unaligned window");
    params.memory_size = 0x400000000ull;
    CHECK(pa1q_adt_build(buffer, sizeof(buffer), &params, &written) != 0, "window too big");
    params.memory_size = 0x10000000;

    CHECK(pa1q_adt_build(buffer, 4096, &params, &written) != 0, "buffer too small");
    CHECK(written == 0, "a rejected build reports no size");

    // The builder itself. Each failure poisons its builder, so start fresh.
    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_prop(&builder, "orphan", "x", 1) != 0, "a property needs a node");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "name", 1) != 0, "name is reserved");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "value", 1) == 0, "a property");
    CHECK(adt_u32(&builder, "value", 2) != 0, "duplicate property");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "abcdefghijklmnopqrstuvwxyz012345") != 0,
          "a 32-byte name is too long");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_begin(&builder, "child") == 0, "open a child");
    CHECK(adt_end(&builder) == 0, "close the child");
    CHECK(adt_u32(&builder, "late", 1) != 0, "no properties after children");

    adt_init(&builder, buffer, sizeof(buffer));
    CHECK(adt_begin(&builder, "device-tree") == 0, "open a node");
    CHECK(adt_u32(&builder, "value", 1) == 0, "a property");
    CHECK(adt_end(&builder) == 0, "close the root");
    CHECK(adt_size(&builder) != 0, "a closed tree has a size");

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
    for (uint64_t n = 0; n < (uint64_t)length; n++) {
        if (pa1q_scan_adt(buffer, n, &declarations) == PA1Q_OK) {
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
