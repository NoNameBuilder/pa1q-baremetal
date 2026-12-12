// Host test for pa1q_adt_set_live_soc(): the injector rewrites the generated
// tree's platform properties from the live device tree, because a host-built
// tree names the host's GIC, counter frequency and PSCI conduit. The test
// reads the bytes back with its own walker, not the patcher's.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "pa1q_window.h"
#include "pa1q_adt.h"

static int failures;

#define CHECK(condition)                                            \
    do {                                                            \
        if (!(condition)) {                                         \
            fprintf(stderr, "live-soc: FAIL: %s\n", #condition);    \
            failures++;                                             \
        }                                                           \
    } while (0)

static uint32_t rd32(const uint8_t *at) {
    return (uint32_t)at[0] | ((uint32_t)at[1] << 8) | ((uint32_t)at[2] << 16) |
           ((uint32_t)at[3] << 24);
}

static uint64_t rd64(const uint8_t *at) {
    return (uint64_t)rd32(at) | ((uint64_t)rd32(at + 4) << 32);
}

static int field_is(const uint8_t *name32, const char *name) {
    for (uint32_t index = 0; index < 32; index++) {
        if (name[index] == 0) { return name32[index] == 0; }
        if (name32[index] != (uint8_t)name[index]) { return 0; }
    }
    return 0;
}

static int name_is(const uint8_t *name, uint32_t length, const char *text) {
    uint32_t index = 0;

    while (text[index] != 0) { index++; }
    if (length != index + 1) { return 0; }
    for (uint32_t at = 0; at <= index; at++) {
        if (name[at] != (uint8_t)text[at]) { return 0; }
    }
    return 1;
}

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

// Offset of the first property field (32-byte name + length cell) named
// `name` with length cell `length`, searching from `from`, or size.
static uint64_t find_field_from(const uint8_t *tree, uint64_t size,
                                const char *name, uint32_t length,
                                uint64_t from) {
    uint32_t name_length = 0;

    while (name[name_length] != 0) { name_length++; }
    for (uint64_t at = from; at + 36 <= size; at++) {
        uint32_t index = 0;

        while (index < name_length &&
               tree[at + index] == (uint8_t)name[index]) { index++; }
        if (index != name_length) { continue; }
        for (uint32_t pad = name_length; pad < 32; pad++) {
            if (tree[at + pad] != 0) { break; }
            if (pad == 31 && rd32(tree + at + 32) == length) { return at; }
        }
    }
    return size;
}

static uint64_t find_field(const uint8_t *tree, uint64_t size,
                           const char *name, uint32_t length) {
    return find_field_from(tree, size, name, length, 0);
}

// Grow one property value from oldlen to newlen bytes (both 4-aligned, so
// every later offset shifts by the delta), zero-filling the extension.
static void grow_field(uint8_t *tree, uint64_t *size, uint64_t at,
                       uint32_t oldlen, uint32_t newlen) {
    memmove(tree + at + 36 + newlen, tree + at + 36 + oldlen,
            *size - (at + 36 + oldlen));
    memset(tree + at + 36 + oldlen, 0, newlen - oldlen);
    wr32(tree + at + 32, newlen);
    *size += newlen - oldlen;
}

// A tiny hand builder for duplicate-property trees the generator never
// emits (two name/ranges/reg fields on one node, which the live walker
// refuses by name).
static uint8_t tb2[4096];
static uint64_t tlen3;

static void tw32b(uint32_t value) {
    wr32(tb2 + tlen3, value);
    tlen3 += 4;
}

static void tpropb(const char *name, const uint8_t *value, uint32_t length) {
    memset(tb2 + tlen3, 0, 32);
    memcpy(tb2 + tlen3, name, strlen(name));
    tlen3 += 32;
    tw32b(length);
    if (length != 0) {
        memcpy(tb2 + tlen3, value, length);
        tlen3 += length;
    }
    while ((tlen3 & 3) != 0) { tb2[tlen3++] = 0; }
}

static void tnameb(const char *value) {
    tpropb("name", (const uint8_t *)value, (uint32_t)strlen(value) + 1);
}

// One root node carrying `dup` twice after its name (dup_kind 1 = name,
// 2 = ranges, 3 = reg); returns the tree size in tb2.
static uint64_t build_dup_tree(int dup_kind) {
    uint8_t zeros[24] = { 0 };
    uint32_t props = 1;

    tlen3 = 0;
    tw32b(0);
    tw32b(0);
    tnameb("device-tree");
    if (dup_kind == 1) {
        tnameb("other");
        tnameb("third");
        props += 2;
    } else if (dup_kind == 2) {
        tpropb("ranges", zeros, 24);
        tpropb("ranges", zeros, 24);
        props += 2;
    } else {
        tpropb("reg", zeros, 16);
        tpropb("reg", zeros, 16);
        props += 2;
    }
    wr32(tb2, props);
    return tlen3;
}

// Rewrite one field so a test can build the trees the generator never emits:
// a node renamed (value != 0 matches the node's name property) or a property
// renamed (value == 0). The walkers compare the whole 32-byte property name,
// so a fresh name with NUL padding keeps the field well formed.
static int mutate(uint8_t *data, uint64_t size, uint64_t *offset,
                  const char *prop, const char *value, const char *replace) {
    uint32_t properties = rd32(data + *offset);
    uint32_t children = rd32(data + *offset + 4);
    uint64_t at = *offset + 8;

    for (uint32_t index = 0; index < properties; index++) {
        uint8_t *field = data + at;
        uint32_t length = rd32(field + 32);

        if (at + 36 > size || (uint64_t)length > size - at - 36) { return 0; }
        if (field_is(field, prop) &&
            (value == 0 ||
             (length >= strlen(value) + 1 &&
              memcmp(field + 36, value, strlen(value) + 1) == 0))) {
            if (value == 0) {
                memset(field, 0, 32);
                memcpy(field, replace, strlen(replace));
            } else {
                memcpy(field + 36, replace, strlen(replace) + 1);
            }
            return 1;
        }
        at += 36 + ((length + 3u) & ~3u);
    }
    *offset = at;
    for (uint32_t index = 0; index < children; index++) {
        if (mutate(data, size, offset, prop, value, replace) != 0) { return 1; }
    }
    return 0;
}

struct dump {
    uint64_t ranges_base;
    uint64_t ranges_span;
    uint64_t intc[4];
    uint64_t stride;
    char method[8];
    char psci_method[8];
    uint32_t method_length;
    uint32_t psci_method_length;
    uint32_t timebase;
    int timebase_mixed;
    int have_ranges;
    int have_reg;
    int have_stride;
    int have_method;
    int have_psci_method;
    int timebase_count;
    uint8_t seed[64];
    int have_seed;
    char model[33];
    int have_model;
};

static int walk_read(uint8_t *data, uint64_t size, uint64_t *offset,
                     struct dump *out) {
    uint32_t properties;
    uint32_t children;
    uint8_t *name = 0;
    uint32_t name_length = 0;

    if (*offset > size || size - *offset < 8) { return -1; }
    properties = rd32(data + *offset);
    children = rd32(data + *offset + 4);
    *offset += 8;
    for (uint32_t index = 0; index < properties; index++) {
        uint8_t *field = data + *offset;
        uint32_t length;

        if (size - *offset < 36) { return -1; }
        length = rd32(field + 32);
        if ((uint64_t)length > size - *offset - 36) { return -1; }
        if (field_is(field, "name")) {
            name = field + 36;
            name_length = length;
        } else if (field_is(field, "ranges") && length == 24) {
            out->ranges_base = rd64(field + 36 + 8);
            out->ranges_span = rd64(field + 36 + 16);
            out->have_ranges = 1;
        } else if (field_is(field, "reg") && length == 32 && name != 0 &&
                   name_is(name, name_length, "intc") != 0) {
            for (uint32_t at = 0; at < 4; at++) {
                out->intc[at] = rd64(field + 36 + at * 8);
            }
            out->have_reg = 1;
        } else if (field_is(field, "redistributor-stride") && length == 8) {
            out->stride = rd64(field + 36);
            out->have_stride = 1;
        } else if (field_is(field, "method") && length >= 4) {
            // Copy all four stored bytes and record the length: copying
            // only three and forcing a NUL would read "hvcX" back as "hvc".
            out->method_length = length;
            for (uint32_t at = 0; at < 4; at++) {
                out->method[at] = (char)field[36 + at];
            }
            out->have_method = 1;
        } else if (field_is(field, "psci-method") && length >= 4) {
            out->psci_method_length = length;
            for (uint32_t at = 0; at < 4; at++) {
                out->psci_method[at] = (char)field[36 + at];
            }
            out->have_psci_method = 1;
        } else if (field_is(field, "timebase-frequency") && length == 4) {
            // Keep the first value and flag any later disagreement: the
            // last value alone would pass a tree patched on one CPU only.
            if (out->timebase_count == 0) {
                out->timebase = rd32(field + 36);
            } else if (out->timebase != rd32(field + 36)) {
                out->timebase_mixed = 1;
            }
            out->timebase_count++;
        } else if (field_is(field, "random-seed") && length == 64) {
            for (uint32_t at = 0; at < 64; at++) {
                out->seed[at] = field[36 + at];
            }
            out->have_seed = 1;
        } else if (field_is(field, "model") && length == 32) {
            for (uint32_t at = 0; at < 32; at++) {
                out->model[at] = (char)field[36 + at];
            }
            out->model[32] = 0;
            out->have_model = 1;
        }
        *offset += 36 + ((length + 3u) & ~3u);
    }
    if ((uint64_t)children > (size - *offset) / 8) { return -1; }
    for (uint32_t index = 0; index < children; index++) {
        if (walk_read(data, size, offset, out) != 0) { return -1; }
    }
    return 0;
}

int main(void) {
    uint8_t seed[PA1Q_SEED_BYTES];
    uint8_t tree[65536];
    struct pa1q_adt_params params;
    struct pa1q_adt_live_soc live;
    struct dump dump;
    uint64_t size = 0;

    memset(seed, 9, sizeof(seed));
    memset(&params, 0, sizeof(params));
    params.memory_size = 0x10000000;
    params.random_seed = seed;
    params.cpu_count = 8;
    params.soc = 0; // the phone tree: it carries the redistributor stride

    memset(&live, 0, sizeof(live));
    live.gic_base = 0x09000000;
    live.gic_size = 0x00020000;
    live.gicr_base = 0x090a0000;
    live.gicr_size = 0x00100000;
    live.gicr_stride = 0x00020000;
    live.timebase = 24000000;
    live.psci_hvc = 1;

    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);

    // Idempotent: the same rewrite twice must give the same bytes.
    {
        uint8_t again[65536];

        memcpy(again, tree, size);
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        CHECK(memcmp(again, tree, size) == 0);
    }

    memset(&dump, 0, sizeof(dump));
    {
        uint64_t offset = 0;
        CHECK(walk_read(tree, size, &offset, &dump) == 0);
        CHECK(offset == size);
    }
    CHECK(dump.have_ranges);
    CHECK(dump.ranges_base == live.gic_base);
    // The span ends at the redistributors, from the live tree alone.
    CHECK(dump.ranges_span == live.gicr_base + live.gicr_size - live.gic_base);

    // Round-26: the ranges base cell is a full u64: a GIC base
    // past 4 GiB round-trips through the live rewrite.
    {
        static uint8_t bigtree[65536];
        struct pa1q_adt_live_soc biglive;
        struct dump bigdump;
        uint64_t bigsize = 0;
        uint64_t bigoff = 0;

        memset(&biglive, 0, sizeof(biglive));
        biglive.gic_base = 0x109000000ull;
        biglive.gic_size = 0x00020000;
        biglive.gicr_base = 0x1090a0000ull;
        biglive.gicr_size = 0x00100000;
        biglive.gicr_stride = 0x00020000;
        biglive.timebase = 24000000;
        biglive.psci_hvc = 1;
        CHECK(pa1q_adt_build(bigtree, sizeof(bigtree), &params, &bigsize) == 0);
        CHECK(pa1q_adt_set_live_soc(bigtree, bigsize, &biglive) == PA1Q_OK);
        memset(&bigdump, 0, sizeof(bigdump));
        CHECK(walk_read(bigtree, bigsize, &bigoff, &bigdump) == 0);
        CHECK(bigdump.ranges_base == biglive.gic_base);
    }
    CHECK(dump.have_reg);
    CHECK(dump.intc[0] == 0);
    CHECK(dump.intc[1] == live.gic_size);
    CHECK(dump.intc[2] == live.gicr_base - live.gic_base);
    CHECK(dump.intc[3] == live.gicr_size);
    CHECK(dump.have_stride);
    CHECK(dump.stride == live.gicr_stride);
    CHECK(dump.timebase_count == 8);
    CHECK(dump.timebase_mixed == 0);
    CHECK(dump.timebase == live.timebase);
    CHECK(dump.have_psci_method);
    CHECK(dump.psci_method_length == 4);
    CHECK(strcmp(dump.psci_method, "hvc") == 0);
    CHECK(dump.have_method);
    CHECK(dump.method_length == 4);
    CHECK(strcmp(dump.method, "hvc") == 0);

    // Every tree carries /psci; the live method replaces the generated "smc"
    // and a live tree that does not name one leaves it alone.
    params.soc = pa1q_adt_qemu_soc();
    // This block is about the conduit; the QEMU tree carries no stride
    // property, so a live stride here would (correctly) be refused.
    live.gicr_stride = 0;
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
    memset(&dump, 0, sizeof(dump));
    {
        uint64_t offset = 0;
        CHECK(walk_read(tree, size, &offset, &dump) == 0);
    }
    CHECK(dump.have_method);
    CHECK(dump.method_length == 4);
    CHECK(strcmp(dump.method, "hvc") == 0);

    memset(&live, 0, sizeof(live));
    live.psci_hvc = -1;
    live.timebase = 19200000;
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
    memset(&dump, 0, sizeof(dump));
    {
        uint64_t offset = 0;
        CHECK(walk_read(tree, size, &offset, &dump) == 0);
    }
    CHECK(dump.timebase_mixed == 0);
    CHECK(dump.timebase == 19200000);
    CHECK(dump.have_psci_method);
    CHECK(dump.psci_method_length == 4);
    CHECK(strcmp(dump.psci_method, "smc") == 0);
    CHECK(dump.method_length == 4);
    CHECK(strcmp(dump.method, "smc") == 0);

    // Round-30: the live walker children precheck divides by the
    // 8-byte node header: a dense zero-property tree passes.
    {
        uint32_t words[12] = {0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0};
        uint8_t dense[48];

        memcpy(dense, words, sizeof(dense));
        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(dense, sizeof(dense), &live) == PA1Q_OK);
    }

    // A live stride with no property to land in must be refused: keeping the
    // generated spacing would name the wrong redistributor frames.
    {
        uint8_t t[65536];
        uint8_t before[65536];
        uint64_t n = 0;

        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_build(t, sizeof(t), &params, &n) == 0);
        memcpy(before, t, n);
        CHECK(pa1q_adt_set_live_soc(t, n, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, t, n) == 0);
    }

    // A live tree that names the distributor but no usable redistributor must
    // leave the windows alone: a child-relative offset taken from a missing
    // redistributor would wrap around the address space.
    {
        struct dump before;
        uint8_t pristine[65536];
        uint64_t pristine_size = 0;
        struct dump patched;

        params.soc = 0; // the phone tree carries the stride this test compares
        CHECK(pa1q_adt_build(pristine, sizeof(pristine), &params, &pristine_size) == 0);
        memset(&before, 0, sizeof(before));
        {
            uint64_t offset = 0;
            CHECK(walk_read(pristine, pristine_size, &offset, &before) == 0);
        }
        memset(&live, 0, sizeof(live));
        // Distinct from the generated phone pair, so an equality below can
        // only hold if nothing was written.
        live.gic_base = 0x17000000;
        live.gic_size = 0x20000;
        live.gicr_stride = 0x80000;
        live.psci_hvc = -1;
        CHECK(before.have_ranges);
        CHECK(before.have_reg);
        CHECK(before.have_stride);
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&patched, 0, sizeof(patched));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &patched) == 0);
        }
        CHECK(patched.have_ranges == before.have_ranges);
        CHECK(patched.ranges_base == before.ranges_base);
        CHECK(patched.ranges_span == before.ranges_span);
        CHECK(patched.have_reg == before.have_reg);
        for (uint32_t at = 0; at < 4; at++) {
            CHECK(patched.intc[at] == before.intc[at]);
        }
        CHECK(patched.have_stride == before.have_stride);
        CHECK(patched.stride == before.stride);
    }

    // A seed supplied by the injector replaces the generated fixture; no seed
    // leaves the tree's bytes alone.
    {
        uint8_t fresh[64];

        memset(fresh, 0x5a, sizeof(fresh));
        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.seed = fresh;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.have_seed);
        CHECK(memcmp(dump.seed, fresh, sizeof(fresh)) == 0);

        live.seed = 0;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.have_seed);
        CHECK(memcmp(dump.seed, seed, PA1Q_SEED_BYTES) == 0);
    }

    // The root model names the SoC; the injector replaces the generated board
    // name with the live one, truncated to the 32 bytes XNU reads.
    {
        live.model = "Qualcomm Technologies, Inc. Sun SoC";
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.have_model);
        // XNU reads at most 31 characters and forces the last byte NUL.
        CHECK(strcmp(dump.model, "Qualcomm Technologies, Inc. Sun") == 0);
        live.model = 0;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.have_model);
        CHECK(strcmp(dump.model, "Samsung Galaxy S25 (SM-S931B)") == 0);
    }

    // Every value the injector supplies needs a property to land in: a tree
    // that lost the node, the property or the model must be refused, not
    // patched halfway and booted on the generated fallback.
    {
        uint8_t broken[65536];
        uint8_t before[65536];
        uint64_t broken_size = 0;

        memset(&live, 0, sizeof(live));
        live.psci_hvc = 1;
        live.timebase = 19200000;
        live.model = "Qualcomm Technologies, Inc. Sun SoC";

        // No /psci: ArmCpu would keep the generated conduit.
        CHECK(pa1q_adt_build(broken, sizeof(broken), &params, &broken_size) == 0);
        {
            uint64_t at = 0;
            CHECK(mutate(broken, broken_size, &at, "name", "psci", "pscx"));
        }
        memcpy(before, broken, broken_size);
        CHECK(pa1q_adt_set_live_soc(broken, broken_size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, broken, broken_size) == 0);

        // No /chosen/psci-method: the newer reader would keep it.
        CHECK(pa1q_adt_build(broken, sizeof(broken), &params, &broken_size) == 0);
        {
            uint64_t at = 0;
            CHECK(mutate(broken, broken_size, &at, "psci-method", 0,
                         "psci-methoX"));
        }
        memcpy(before, broken, broken_size);
        CHECK(pa1q_adt_set_live_soc(broken, broken_size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, broken, broken_size) == 0);

        // No timebase-frequency on the cpus.
        CHECK(pa1q_adt_build(broken, sizeof(broken), &params, &broken_size) == 0);
        {
            uint64_t at = 0;
            // Every cpu carries one; rename them all.
            int renamed = 0;
            while (mutate(broken, broken_size, &at, "timebase-frequency", 0,
                          "xtimebase-frequency")) {
                at = 0;
                renamed++;
            }
            CHECK(renamed > 0);
        }
        memcpy(before, broken, broken_size);
        CHECK(pa1q_adt_set_live_soc(broken, broken_size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, broken, broken_size) == 0);

        // No /cpus node: the cpu timebase-frequency properties are still
        // there, but no longer under the first /cpus, so they must not
        // lend the value (pe_identify_machine reads only /cpus children).
        CHECK(pa1q_adt_build(broken, sizeof(broken), &params, &broken_size) == 0);
        {
            uint64_t at = 0;
            CHECK(mutate(broken, broken_size, &at, "name", "cpus", "cpux"));
        }
        memcpy(before, broken, broken_size);
        CHECK(pa1q_adt_set_live_soc(broken, broken_size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, broken, broken_size) == 0);

        // No 32-byte root model to replace.
        CHECK(pa1q_adt_build(broken, sizeof(broken), &params, &broken_size) == 0);
        {
            uint64_t at = 0;
            CHECK(mutate(broken, broken_size, &at, "model", 0, "modex"));
        }
        memcpy(before, broken, broken_size);
        CHECK(pa1q_adt_set_live_soc(broken, broken_size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, broken, broken_size) == 0);

        // A live tree that has the GIC node but no usable pair is refused:
        // the generated phone windows are not this machine's.
        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.gic_present = 1;
        CHECK(pa1q_adt_build(broken, sizeof(broken), &params, &broken_size) == 0);
        memcpy(before, broken, broken_size);
        CHECK(pa1q_adt_set_live_soc(broken, broken_size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, broken, broken_size) == 0);
    }

    // A wrapping or overlapping live GIC pair is refused with the tree left
    // byte for byte alone: the guards in the patcher (gic_ok) are what keep
    // a nonsense child-relative offset out of intc/reg.
    {
        static const struct {
            uint64_t gic_base, gic_size, gicr_base, gicr_size;
        } bad_pairs[] = {
            {~0ull - 0xfffull, 0x2000, 0x10000, 0x10000},       // distributor wraps
            {0x16000000, 0x10000, ~0ull - 0xfffull, 0x2000},    // redistributor wraps
            {0x16000000, 0x20000, 0x16008000, 0x200000},         // redistributor overlaps
            {0x16000000, 0x10000, 0x15000000, 0x200000},         // redistributor below
            {0x16000000, 0, 0x16080000, 0x200000},               // zero distributor size
            {0x16000000, 0x10000, 0x16080000, 0},                // zero redistributor size
            {0x16000000, 0xf000, 0x16080000, 0x200000},          // distributor below payload 64 KiB floor
            {0x16000000, 0x10000, 0x16080000, 0x10000},          // redistributor below payload 128 KiB floor
        };

        for (uint32_t index = 0;
             index < sizeof(bad_pairs) / sizeof(bad_pairs[0]); index++) {
            uint8_t broken[65536];
            uint8_t before[65536];
            uint64_t broken_size = 0;

            memset(&live, 0, sizeof(live));
            live.gic_base = bad_pairs[index].gic_base;
            live.gic_size = bad_pairs[index].gic_size;
            live.gicr_base = bad_pairs[index].gicr_base;
            live.gicr_size = bad_pairs[index].gicr_size;
            live.gicr_stride = 0x40000;
            live.gic_present = 1;
            live.psci_hvc = -1;
            CHECK(pa1q_adt_build(broken, sizeof(broken), &params, &broken_size) == 0);
            memcpy(before, broken, broken_size);
            CHECK(pa1q_adt_set_live_soc(broken, broken_size, &live) == PA1Q_ERR_ADT);
            CHECK(memcmp(before, broken, broken_size) == 0);
        }
    }

    // pram.reg is read back from the same tree XNU gets: the panic path writes
    // through it with no null check, so the handoff must be able to name it.
    {
        uint64_t pa = 0;
        uint64_t bytes = 0;

        params.panic_log = 0xa1b80000;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK);
        CHECK(pa == params.panic_log);
        CHECK(bytes == params.panic_log_size);
        // The injector points pram at the phone's runtime ramoops region:
        // the rewrite lands in the same cells the read-back names.
        CHECK(pa1q_adt_set_pram(tree, size, 0x880b02000ull, 0x80000) == PA1Q_OK);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK);
        CHECK(pa == 0x880b02000ull);
        CHECK(bytes == 0x80000);
        CHECK(pa1q_adt_set_pram(tree, size, 0, 0x80000) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_pram(tree, size, 0x880b02000ull, 0) == PA1Q_ERR_ADT);
        // A refused rewrite leaves the pair it was handed in place.
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK);
        CHECK(pa == 0x880b02000ull);
        CHECK(bytes == 0x80000);
        // Round-26: pram cells are full u64: a size past 4 GiB
        // round-trips, then the pair returns to the phone values.
        CHECK(pa1q_adt_set_pram(tree, size, 0x90000000ull, 0x1000080000ull) == PA1Q_OK);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK &&
              pa == 0x90000000ull && bytes == 0x1000080000ull);
        CHECK(pa1q_adt_set_pram(tree, size, 0x880b02000ull, 0x80000) == PA1Q_OK);

        // embedded-panic-log-size reads back from the same tree: pe_init
        // maps nothing when it does not fit inside pram.reg, so the
        // handoff compares the pair before the jump. The generator sets
        // both from panic_log_size; patch the value bytes to build the
        // disagreeing tree the generator never emits.
        {
            uint64_t embedded = 0;
            uint64_t at = size;

            CHECK(pa1q_adt_panic_embedded(tree, size, &embedded) == PA1Q_OK);
            CHECK(embedded == params.panic_log_size);
            for (uint64_t index = 0; index + 32 <= size; index++) {
                if (memcmp(tree + index, "embedded-panic-log-size", 23) == 0) {
                    at = index;
                    break;
                }
            }
            CHECK(at != size);
            tree[at + 36] = 0;
            tree[at + 37] = 0;
            tree[at + 38] = 0x10;
            tree[at + 39] = 0;
            embedded = 0;
            CHECK(pa1q_adt_panic_embedded(tree, size, &embedded) == PA1Q_OK);
            CHECK(embedded == 0x100000);
        }

        params.panic_log = 0;
        params.panic_log_size = 0;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_ERR_ADT);
        {
            uint64_t embedded = 0xdead;

            CHECK(pa1q_adt_panic_embedded(tree, size, &embedded) == PA1Q_OK);
            CHECK(embedded == 0);
        }
    }

    // A malformed tree is rejected before any byte of it is written: the first
    // pass only validates.
    {
        uint8_t copy[65536];
        uint8_t reference[65536];
        uint8_t fresh[64];
        uint64_t reference_size = 0;

        memset(fresh, 0xa7, sizeof(fresh));
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x16000000;
        live.gic_size = 0x10000;
        live.gicr_base = 0x16080000;
        live.gicr_size = 0x200000;
        live.gicr_stride = 0x40000;
        live.timebase = 19200000;
        live.psci_hvc = 1;
        live.seed = fresh;
        CHECK(pa1q_adt_build(copy, sizeof(copy), &params, &size) == 0);
        CHECK(pa1q_adt_build(reference, sizeof(reference), &params, &reference_size) == 0);
        CHECK(size == reference_size);
        CHECK(pa1q_adt_set_live_soc(copy, size - 1, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(copy, reference, size) == 0);
    }

    // Clause-by-clause pins the generated tree cannot reach on its own:
    // entry guards, the gic_ok edges, postconditions behind renamed
    // nodes, duplicate properties, one wrong canonical length at a time,
    // the stride-zero guard, pram detection, live-walk depth, zero pram
    // cells, short-model zero fill, an explicit smc conduit over a stale
    // terminator byte, an extended model field name, and the reader /
    // setter guards. Each block resets params/live it depends on.
    {
        uint8_t before[65536];
        uint64_t pa = 0;
        uint64_t bytes = 0;
        uint64_t f;

        // Entry guards: NULL tree, NULL live, zero size.
        params.soc = 0;
        params.panic_log = 0;
        params.panic_log_size = 0;
        params.cpu_count = 8;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(NULL, size, &live) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_live_soc(tree, size, NULL) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_live_soc(tree, 0, &live) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);

        // gic_ok: a zero distributor base is unusable even when every
        // other clause holds, and a redistributor starting exactly at
        // the distributor end is usable (>=, not >).
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0;
        live.gic_size = 0x10000;
        live.gicr_base = 0x90000;
        live.gicr_size = 0x100000;
        live.gicr_stride = 0x20000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x09020000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.ranges_base == 0x09000000ull);
        CHECK(dump.ranges_span == 0x120000ull);
        CHECK(dump.intc[2] == 0x00020000ull && dump.intc[3] == 0x00100000ull);
        CHECK(dump.have_stride && dump.stride == 0x00020000ull);

        // Postconditions: a supplied seed whose /chosen was renamed, and
        // a valid GIC whose arm-io or intc node was renamed, refuse with
        // the tree untouched.
        {
            uint8_t fresh[64];

            memset(fresh, 0x5a, sizeof(fresh));
            CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
            {
                uint64_t at = 0;
                CHECK(mutate(tree, size, &at, "name", "chosen", "chozen"));
            }
            memcpy(before, tree, size);
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            live.seed = fresh;
            CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
            CHECK(memcmp(before, tree, size) == 0);
        }
        {
            static const struct { const char *from; const char *to; } renamed[] = {
                { "arm-io", "arm-ix" },
                { "intc", "intx" },
            };

            for (uint32_t index = 0; index < 2; index++) {
                uint64_t at = 0;

                CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
                CHECK(mutate(tree, size, &at, "name", renamed[index].from,
                             renamed[index].to));
                memcpy(before, tree, size);
                memset(&live, 0, sizeof(live));
                live.gic_base = 0x09000000;
                live.gic_size = 0x00020000;
                live.gicr_base = 0x090a0000;
                live.gicr_size = 0x00100000;
                live.gicr_stride = 0x00020000;
                live.gic_present = 1;
                live.psci_hvc = -1;
                CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
                CHECK(memcmp(before, tree, size) == 0);
            }
        }

        // Duplicate name/ranges/reg fields on one node refuse.
        for (int kind = 1; kind <= 3; kind++) {
            uint64_t n = build_dup_tree(kind);

            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);
        }

        // Canonical lengths, one property at a time. Cell patches keep
        // the 4-byte alignment advance identical (4->3, 8->7, 64->63,
        // 32->31); ranges/reg shrink physically instead. A refused
        // rewrite leaves the patched tree byte for byte alone.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        {
            uint32_t patched = 0;
            uint64_t from = 0;

            while ((f = find_field_from(tree, size, "timebase-frequency", 4,
                                        from)) != size) {
                wr32(tree + f + 32, 3);
                patched++;
                from = f + 36;
            }
            CHECK(patched == 8);
        }
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.timebase = 24000000;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f = find_field(tree, size, "ranges", 24);
        CHECK(f != size);
        memmove(tree + f + 36 + 20, tree + f + 36 + 24, size - (f + 36 + 24));
        wr32(tree + f + 32, 20);
        size -= 4;
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f = find_field(tree, size, "reg", 32);
        CHECK(f != size);
        memmove(tree + f + 36 + 28, tree + f + 36 + 32, size - (f + 36 + 32));
        wr32(tree + f + 32, 28);
        size -= 4;
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f = find_field(tree, size, "redistributor-stride", 8);
        CHECK(f != size);
        wr32(tree + f + 32, 7);
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        {
            static const char *const methods[] = { "psci-method", "method" };

            for (uint32_t index = 0; index < 2; index++) {
                CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
                f = find_field(tree, size, methods[index], 4);
                CHECK(f != size);
                wr32(tree + f + 32, 3);
                memcpy(before, tree, size);
                memset(&live, 0, sizeof(live));
                live.psci_hvc = 1;
                CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
                CHECK(memcmp(before, tree, size) == 0);
            }
        }

        {
            uint8_t fresh[64];

            memset(fresh, 0xa7, sizeof(fresh));
            CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
            f = find_field(tree, size, "random-seed", 64);
            CHECK(f != size);
            wr32(tree + f + 32, 63);
            memcpy(before, tree, size);
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            live.seed = fresh;
            CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
            CHECK(memcmp(before, tree, size) == 0);
        }

        {
            CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
            f = find_field(tree, size, "model", 32);
            CHECK(f != size);
            wr32(tree + f + 32, 31);
            memcpy(before, tree, size);
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            live.model = "Qualcomm Technologies, Inc. Sun SoC";
            CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
            CHECK(memcmp(before, tree, size) == 0);
        }

        {
            uint8_t fresh[64];

            memset(fresh, 0xa7, sizeof(fresh));
            CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
            f = find_field(tree, size, "random-seed", 64);
            CHECK(f != size);
            grow_field(tree, &size, f, 64, 68);
            memcpy(before, tree, size);
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            live.seed = fresh;
            CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
            CHECK(memcmp(before, tree, size) == 0);
        }

        {
            CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
            f = find_field(tree, size, "model", 32);
            CHECK(f != size);
            grow_field(tree, &size, f, 32, 36);
            memcpy(before, tree, size);
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            live.model = "Qualcomm Technologies, Inc. Sun SoC";
            CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
            CHECK(memcmp(before, tree, size) == 0);
        }

        // embedded-panic-log-size shorter than one cell refuses: pe_init
        // dereferences the first cell whatever the length, so a 3-byte
        // property makes XNU map bytes past the property. Reporting 0
        // here would hide a value XNU reads (round-3 differential).
        params.panic_log = 0xa1b80000;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_panic_embedded(tree, size, &bytes) == PA1Q_OK &&
              bytes == 0x80000);
        f = find_field(tree, size, "embedded-panic-log-size", 4);
        CHECK(f != size);
        wr32(tree + f + 32, 3);
        bytes = 0xdead;
        CHECK(pa1q_adt_panic_embedded(tree, size, &bytes) == PA1Q_ERR_ADT);
        params.panic_log = 0;
        params.panic_log_size = 0;

        // A zero live stride leaves the generated stride property alone
        // even while the rest of the GIC pair is rewritten.
        {
            struct dump pristine;
            uint8_t fresh_tree[65536];
            uint64_t fresh_size = 0;

            CHECK(pa1q_adt_build(fresh_tree, sizeof(fresh_tree), &params,
                                 &fresh_size) == 0);
            memset(&pristine, 0, sizeof(pristine));
            {
                uint64_t offset = 0;
                CHECK(walk_read(fresh_tree, fresh_size, &offset,
                                &pristine) == 0);
            }
            CHECK(pristine.have_stride && pristine.stride != 0);
            memset(&live, 0, sizeof(live));
            live.gic_base = 0x09000000;
            live.gic_size = 0x00020000;
            live.gicr_base = 0x090a0000;
            live.gicr_size = 0x00100000;
            live.gicr_stride = 0;
            live.gic_present = 1;
            live.psci_hvc = -1;
            CHECK(pa1q_adt_set_live_soc(fresh_tree, fresh_size, &live) == PA1Q_OK);
            memset(&dump, 0, sizeof(dump));
            {
                uint64_t offset = 0;
                CHECK(walk_read(fresh_tree, fresh_size, &offset, &dump) == 0);
            }
            CHECK(dump.ranges_base == 0x09000000ull);
            CHECK(dump.have_stride && dump.stride == pristine.stride);
        }

        // A renamed pram node is a decoy: neither reader nor setter sees a
        // pram pair. The live-walk depth limit refuses every entry point.
        params.panic_log = 0xa1b80000;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        {
            uint64_t at = 0;
            CHECK(mutate(tree, size, &at, "name", "pram", "prax"));
        }
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_pram(tree, size, 0x90000000ull, 0x1000) == PA1Q_ERR_ADT);
        params.panic_log = 0;
        params.panic_log_size = 0;

        {
            static uint8_t deep[8 * 72];
            uint64_t deep_size = 0;

            memset(deep, 0, sizeof(deep));
            for (uint32_t index = 0; index < 70; index++) {
                wr32(deep + deep_size + 4, 1);
                deep_size += 8;
            }
            deep_size += 8;
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            CHECK(pa1q_adt_set_live_soc(deep, deep_size, &live) == PA1Q_ERR_ADT);
            CHECK(pa1q_adt_pram(deep, deep_size, &pa, &bytes) == PA1Q_ERR_ADT);
            CHECK(pa1q_adt_panic_embedded(deep, deep_size, &bytes) == PA1Q_ERR_ADT);
        }

        // A pram pair with either cell zero is absent, not a region at 0
        // or a zero-length region.
        params.panic_log = 0xa1b80000;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f = find_field(tree, size, "reg", 16);
        CHECK(f != size);
        wr64(tree + f + 36, 0);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f = find_field(tree, size, "reg", 16);
        CHECK(f != size);
        wr64(tree + f + 36 + 8, 0);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_ERR_ADT);
        params.panic_log = 0;
        params.panic_log_size = 0;

        // A short live model fills the 32-byte property with its text
        // only: the generated board name must not bleed past it.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.model = "Tiny";
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.have_model && strcmp(dump.model, "Tiny") == 0);
        CHECK(dump.model[4] == 0 && dump.model[31] == 0);

        // An explicit smc conduit (psci_hvc == 0) is written to both
        // properties, terminator included, over a stale 'X' byte.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f = find_field(tree, size, "method", 4);
        CHECK(f != size);
        tree[f + 36 + 3] = 'X';
        f = find_field(tree, size, "psci-method", 4);
        CHECK(f != size);
        tree[f + 36 + 3] = 'X';
        memset(&live, 0, sizeof(live));
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.have_method && dump.method_length == 4 &&
              strcmp(dump.method, "smc") == 0);
        CHECK(dump.have_psci_method && dump.psci_method_length == 4 &&
              strcmp(dump.psci_method, "smc") == 0);

        // An extended field name (modelX) is not the model property.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        {
            uint64_t at = 0;
            CHECK(mutate(tree, size, &at, "model", 0, "modelX"));
        }
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.model = "Qualcomm Technologies, Inc. Sun SoC";
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        // Reader/setter guards: NULL, zero, short and trailing sizes
        // refuse on every entry point; the boundary pair ending exactly
        // at 2^64-1 is accepted and reads back.
        params.panic_log = 0xa1b80000;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_pram(NULL, size, &pa, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_pram(tree, 0, &pa, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_pram(tree, size, NULL, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_pram(tree, size, &pa, NULL) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_pram(tree, size - 1, &pa, &bytes) == PA1Q_ERR_ADT);
        memset(tree + size, 0, 64);
        CHECK(pa1q_adt_pram(tree, size + 16, &pa, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_panic_embedded(NULL, size, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_panic_embedded(tree, 0, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_panic_embedded(tree, size, NULL) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_panic_embedded(tree, size - 1, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_panic_embedded(tree, size + 16, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_pram(NULL, size, 0x90000000ull, 0x1000) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_pram(tree, 0, 0x90000000ull, 0x1000) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_pram(tree, size - 1, 0x90000000ull, 0x1000) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_pram(tree, size + 16, 0x90000000ull, 0x1000) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK &&
              pa == 0xa1b80000ull && bytes == 0x80000);
        CHECK(pa1q_adt_set_pram(tree, size, 0xfffffffffffff000ull, 0xfff) == PA1Q_OK);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK &&
              pa == 0xfffffffffffff000ull && bytes == 0xfff);
        params.panic_log = 0;
        params.panic_log_size = 0;
    }

    // Round-4 pins: an absent live timebase leaves the generated value
    // alone (handoff contract: timebase stays zero, patcher must not zero
    // the generated 19200000); an 8-byte root-only tree and a 43-byte tree
    // whose first property header is cut at 35 bytes refuse/pass exactly
    // at the walker bounds; overlong canonical lengths refuse; a stale
    // intc reg cell 0 is rewritten to 0; a second arm-io whose ranges is
    // not 24 must not lend its intc a valid parent; both conduit copies
    // write all three bytes; an overlong pram reg is absent to the
    // reader but the setter still finds a zero-cell pair; a stale model
    // tail byte is zeroed; trailing bytes refuse before any write; the
    // GIC and PSCI postconditions each need their own node even when the
    // sibling postcondition cannot mask them.
    {
        uint8_t before[65536];
        uint64_t pa2 = 0;
        uint64_t bytes2 = 0;
        uint64_t f2;

        params.soc = 0;
        params.panic_log = 0;
        params.panic_log_size = 0;
        params.cpu_count = 8;

        // Absent live timebase: OK, generated value untouched on all cpus.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.timebase = 0;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.timebase_count == 8 && dump.timebase_mixed == 0 &&
              dump.timebase == 19200000);

        // Exactly 8 bytes: a root header with no properties parses.
        {
            uint8_t tiny[8];

            memset(tiny, 0, sizeof(tiny));
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            CHECK(pa1q_adt_set_live_soc(tiny, sizeof(tiny), &live) == PA1Q_OK);
        }

        // 43 bytes: root claims one property, 35 remain for its header.
        // The exact-size allocation makes an overread an ASan failure.
        {
            uint8_t *tiny = malloc(43);

            CHECK(tiny != NULL);
            if (tiny != NULL) {
                memset(tiny, 0, 43);
                wr32(tiny, 1);
                CHECK(pa1q_adt_pram(tiny, 43, &pa2, &bytes2) == PA1Q_ERR_ADT);
                free(tiny);
            }
        }

        // Round-47: 44 bytes: root claims one property and its
        // zero-length header fits exactly at the end. Both the
        // live walker and the cpu walker accept it.
        {
            uint8_t tiny[44];
            uint64_t ebytes = 99;

            memset(tiny, 0, sizeof(tiny));
            wr32(tiny, 1);
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            CHECK(pa1q_adt_set_live_soc(tiny, sizeof(tiny), &live) == PA1Q_OK);
            CHECK(pa1q_adt_panic_embedded(tiny, sizeof(tiny), &ebytes) == PA1Q_OK &&
                  ebytes == 0);
            CHECK(pa1q_adt_cpu_count(tiny, sizeof(tiny)) == 0);
        }

        // timebase-frequency grown to 8 bytes on every cpu refuses.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        {
            uint64_t ats[8];
            uint32_t count = 0;
            uint64_t from = 0;

            while (count < 8 &&
                   (f2 = find_field_from(tree, size, "timebase-frequency", 4,
                                         from)) != size) {
                ats[count++] = f2;
                from = f2 + 36;
            }
            CHECK(count == 8);
            for (int index = 7; index >= 0; index--) {
                grow_field(tree, &size, ats[index], 4, 8);
            }
        }
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.timebase = 24000000;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        // Only the first cpu's timebase grown to 8 bytes refuses too:
        // cpu0 is the running child pe_identify_machine reads, and XNU
        // would take the stale u64 there even though the other cpus
        // carry patchable 4-byte values.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f2 = find_field(tree, size, "timebase-frequency", 4);
        CHECK(f2 != size);
        grow_field(tree, &size, f2, 4, 8);
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.timebase = 24000000;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        // intc reg grown to 36 bytes refuses under a valid live GIC.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f2 = find_field(tree, size, "reg", 32);
        CHECK(f2 != size);
        grow_field(tree, &size, f2, 32, 36);
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        // redistributor-stride grown to 12 bytes refuses.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f2 = find_field(tree, size, "redistributor-stride", 8);
        CHECK(f2 != size);
        grow_field(tree, &size, f2, 8, 12);
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        // Round-16: a second redistributor-stride on intc (its
        // interrupt-controller prop renamed onto the stride name)
        // refuses and touches nothing. XNU reads the first match,
        // so last-wins patching would write the wrong property.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f2 = find_field(tree, size, "interrupt-controller", 7);
        CHECK(f2 != size);
        memset(tree + f2, 0, 32);
        memcpy(tree + f2, "redistributor-stride", 20);
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        // A stale intc reg cell 0 is rewritten to the relative base 0.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f2 = find_field(tree, size, "reg", 32);
        CHECK(f2 != size);
        wr64(tree + f2 + 36, 0xdeadbeefull);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        f2 = find_field(tree, size, "reg", 32);
        CHECK(f2 != size && rd64(tree + f2 + 36) == 0);

        // Two arm-io siblings: the second's intc counts only when the
        // second ranges is exactly 24 (28 and 20 both refuse).
        for (uint32_t second = 0; second < 2; second++) {
            uint8_t zeros24[24] = { 0 };
            uint8_t zeros28[28] = { 0 };
            uint8_t zeros32[32] = { 0 };
            uint8_t zeros20[20] = { 0 };
            uint32_t second_len = second == 0 ? 28 : 20;
            const uint8_t *second_value = second == 0 ? zeros28 : zeros20;
            uint64_t n;

            tlen3 = 0;
            tw32b(1);
            tw32b(2);
            tnameb("device-tree");
            tw32b(2);
            tw32b(0);
            tnameb("arm-io");
            tpropb("ranges", zeros24, 24);
            tw32b(2);
            tw32b(1);
            tnameb("arm-io");
            tpropb("ranges", second_value, second_len);
            tw32b(2);
            tw32b(0);
            tnameb("intc");
            tpropb("reg", zeros32, 32);
            n = tlen3;
            memcpy(before, tb2, n);
            memset(&live, 0, sizeof(live));
            live.gic_base = 0x09000000;
            live.gic_size = 0x00020000;
            live.gicr_base = 0x090a0000;
            live.gicr_size = 0x00100000;
            live.gicr_stride = 0;
            live.gic_present = 1;
            live.psci_hvc = -1;
            CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);
            CHECK(memcmp(before, tb2, n) == 0);
        }

        // Two arm-io siblings, the second with a 32-byte ranges: the
        // intc under the FIRST arm-io (24-byte ranges) is rewritten and
        // the call passes, while the second ranges stays byte for byte.
        {
            uint8_t zeros24[24] = { 0 };
            uint8_t zeros32[32] = { 0 };
            uint8_t second32[32];
            uint64_t intc_at;
            uint64_t second_at;
            uint64_t n2;

            memset(second32, 0x5a, sizeof(second32));
            tlen3 = 0;
            tw32b(1);
            tw32b(2);
            tnameb("device-tree");
            tw32b(2);
            tw32b(1);
            tnameb("arm-io");
            tpropb("ranges", zeros24, 24);
            tw32b(2);
            tw32b(0);
            tnameb("intc");
            intc_at = tlen3 + 36;
            tpropb("reg", zeros32, 32);
            tw32b(2);
            tw32b(0);
            tnameb("arm-io");
            second_at = tlen3;
            tpropb("ranges", second32, 32);
            n2 = tlen3;
            memset(&live, 0, sizeof(live));
            live.gic_base = 0x09000000;
            live.gic_size = 0x00020000;
            live.gicr_base = 0x090a0000;
            live.gicr_size = 0x00100000;
            live.gicr_stride = 0;
            live.gic_present = 1;
            live.psci_hvc = -1;
            CHECK(pa1q_adt_set_live_soc(tb2, n2, &live) == PA1Q_OK);
            CHECK(rd64(tb2 + intc_at) == 0);
            CHECK(rd64(tb2 + intc_at + 8) == live.gic_size);
            CHECK(rd64(tb2 + intc_at + 16) ==
                  live.gicr_base - live.gic_base);
            CHECK(rd64(tb2 + intc_at + 24) == live.gicr_size);
            CHECK(memcmp(tb2 + second_at + 36, second32, 32) == 0);
        }

        // Depth gates: a namesake nested at depth 2 under a wrapper is
        // not the real arm-io/chosen/psci/pram, and must not be rewritten
        // (or, for pram, read) as if it were the depth-1 node.
        {
            uint8_t zeros24[24] = { 0 };
            uint8_t zeros32[32] = { 0 };
            uint64_t nested_at;
            uint64_t n3;

            tlen3 = 0;
            tw32b(1);
            tw32b(2);
            tnameb("device-tree");
            tw32b(2);
            tw32b(1);
            tnameb("arm-io");
            tpropb("ranges", zeros24, 24);
            tw32b(2);
            tw32b(0);
            tnameb("intc");
            tpropb("reg", zeros32, 32);
            tw32b(1);
            tw32b(1);
            tnameb("x");
            tw32b(2);
            tw32b(0);
            tnameb("arm-io");
            nested_at = tlen3 + 36;
            tpropb("ranges", zeros24, 24);
            n3 = tlen3;
            memset(&live, 0, sizeof(live));
            live.gic_base = 0x09000000;
            live.gic_size = 0x00020000;
            live.gicr_base = 0x090a0000;
            live.gicr_size = 0x00100000;
            live.gicr_stride = 0;
            live.gic_present = 1;
            live.psci_hvc = -1;
            CHECK(pa1q_adt_set_live_soc(tb2, n3, &live) == PA1Q_OK);
            CHECK(rd64(tb2 + nested_at + 8) == 0 &&
                  rd64(tb2 + nested_at + 16) == 0);
        }
        {
            uint8_t seed0[64] = { 0 };
            uint8_t seedAA[64];
            uint8_t seedBB[64];
            uint64_t nested_at;
            uint64_t n3;

            memset(seedAA, 0xAA, sizeof(seedAA));
            memset(seedBB, 0xBB, sizeof(seedBB));
            tlen3 = 0;
            tw32b(1);
            tw32b(2);
            tnameb("device-tree");
            tw32b(2);
            tw32b(0);
            tnameb("chosen");
            tpropb("random-seed", seed0, 64);
            tw32b(1);
            tw32b(1);
            tnameb("x");
            tw32b(2);
            tw32b(0);
            tnameb("chosen");
            nested_at = tlen3 + 36;
            tpropb("random-seed", seedAA, 64);
            n3 = tlen3;
            memset(&live, 0, sizeof(live));
            live.psci_hvc = -1;
            live.seed = seedBB;
            CHECK(pa1q_adt_set_live_soc(tb2, n3, &live) == PA1Q_OK);
            CHECK(memcmp(tb2 + nested_at, seedAA, 64) == 0);
        }
        {
            static const uint8_t smc4[4] = { 's', 'm', 'c', 0 };
            uint64_t nested_at;
            uint64_t n3;

            tlen3 = 0;
            tw32b(1);
            tw32b(3);
            tnameb("device-tree");
            tw32b(2);
            tw32b(0);
            tnameb("chosen");
            tpropb("psci-method", smc4, 4);
            tw32b(2);
            tw32b(0);
            tnameb("psci");
            tpropb("method", smc4, 4);
            tw32b(1);
            tw32b(1);
            tnameb("x");
            tw32b(2);
            tw32b(0);
            tnameb("psci");
            nested_at = tlen3 + 36;
            tpropb("method", smc4, 4);
            n3 = tlen3;
            memset(&live, 0, sizeof(live));
            live.psci_hvc = 1;
            CHECK(pa1q_adt_set_live_soc(tb2, n3, &live) == PA1Q_OK);
            CHECK(memcmp(tb2 + nested_at, "smc", 4) == 0);
        }
        {
            // A pram nested under a wrapper is not read: the depth-1
            // pram (the first) is the value; the nested one is ignored.
            uint8_t regA[16];
            uint8_t regB[16];
            uint64_t n3;
            uint64_t pa3 = 0;
            uint64_t bytes3 = 0;

            wr64(regA, 0x1000);
            wr64(regA + 8, 0x2000);
            wr64(regB, 0x3000);
            wr64(regB + 8, 0x4000);
            tlen3 = 0;
            tw32b(1);
            tw32b(2);
            tnameb("device-tree");
            tw32b(2);
            tw32b(0);
            tnameb("pram");
            tpropb("reg", regA, 16);
            tw32b(1);
            tw32b(1);
            tnameb("x");
            tw32b(2);
            tw32b(0);
            tnameb("pram");
            tpropb("reg", regB, 16);
            n3 = tlen3;
            CHECK(pa1q_adt_pram(tb2, n3, &pa3, &bytes3) == PA1Q_OK &&
                  pa3 == 0x1000 && bytes3 == 0x2000);
        }
        {
            // Two depth-1 pram siblings refuse: XNU reads the first
            // pram node, so a last-wins read-back would name a region
            // the panic path never writes through.
            uint8_t regA[16];
            uint8_t regB[16];
            uint64_t n3;
            uint64_t pa3 = 0;
            uint64_t bytes3 = 0;

            wr64(regA, 0x1000);
            wr64(regA + 8, 0x2000);
            wr64(regB, 0x3000);
            wr64(regB + 8, 0x4000);
            tlen3 = 0;
            tw32b(1);
            tw32b(2);
            tnameb("device-tree");
            tw32b(2);
            tw32b(0);
            tnameb("pram");
            tpropb("reg", regA, 16);
            tw32b(2);
            tw32b(0);
            tnameb("pram");
            tpropb("reg", regB, 16);
            n3 = tlen3;
            CHECK(pa1q_adt_pram(tb2, n3, &pa3, &bytes3) == PA1Q_ERR_ADT);
        }

        // Both conduit properties take all three letters of "hvc".
        {
            static const char *const methods[] = { "psci-method", "method" };

            for (uint32_t index = 0; index < 2; index++) {
                CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
                f2 = find_field(tree, size, methods[index], 4);
                CHECK(f2 != size);
                memcpy(tree + f2 + 36, "xxx", 3);
                memset(&live, 0, sizeof(live));
                live.psci_hvc = 1;
                CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
                memset(&dump, 0, sizeof(dump));
                {
                    uint64_t offset = 0;
                    CHECK(walk_read(tree, size, &offset, &dump) == 0);
                }
                if (index == 0) {
                    CHECK(dump.have_psci_method &&
                          strcmp(dump.psci_method, "hvc") == 0);
                } else {
                    CHECK(dump.have_method &&
                          strcmp(dump.method, "hvc") == 0);
                }
            }
        }

        // Round-4: an 8-byte chosen psci-method still takes the rewrite
        // (XNU psci_smp reads >= 3 via strncmp), but an 8-byte /psci
        // method is refused unchanged: the payload's psciConduit
        // requires length exactly 4 (ArmCpu.cpp:712-715).
        {
            static const char *const grown[] = { "psci-method", "method" };
            static uint8_t grown_before[65536];

            for (uint32_t index = 0; index < 2; index++) {
                CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
                f2 = find_field(tree, size, grown[index], 4);
                CHECK(f2 != size);
                grow_field(tree, &size, f2, 4, 8);
                memcpy(grown_before, tree, (size_t)size);
                memset(&live, 0, sizeof(live));
                live.psci_hvc = 1;
                if (index == 0) {
                    CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
                    CHECK(memcmp(tree + f2 + 36, "hvc", 4) == 0);
                } else {
                    CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
                    CHECK(memcmp(tree, grown_before, (size_t)size) == 0);
                }
            }
        }

        // pram reg grown to 24 bytes is absent to the reader.
        params.panic_log = 0xa1b80000;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f2 = find_field(tree, size, "reg", 16);
        CHECK(f2 != size);
        grow_field(tree, &size, f2, 16, 24);
        CHECK(pa1q_adt_pram(tree, size, &pa2, &bytes2) == PA1Q_ERR_ADT);

        // A zero-cell pram pair is still found by the setter.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f2 = find_field(tree, size, "reg", 16);
        CHECK(f2 != size);
        wr64(tree + f2 + 36, 0);
        CHECK(pa1q_adt_set_pram(tree, size, 0x90000000ull, 0x1000) == PA1Q_OK);
        CHECK(pa1q_adt_pram(tree, size, &pa2, &bytes2) == PA1Q_OK &&
              pa2 == 0x90000000ull && bytes2 == 0x1000);
        params.panic_log = 0;
        params.panic_log_size = 0;

        // A stale byte at model[31] is zeroed by a short live model.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        f2 = find_field(tree, size, "model", 32);
        CHECK(f2 != size);
        tree[f2 + 36 + 31] = 'X';
        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.model = "Tiny";
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
        memset(&dump, 0, sizeof(dump));
        {
            uint64_t offset = 0;
            CHECK(walk_read(tree, size, &offset, &dump) == 0);
        }
        CHECK(dump.have_model && strcmp(dump.model, "Tiny") == 0 &&
              dump.model[31] == 0);

        // Trailing bytes past the tree refuse before any byte is written.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        memset(tree + size, 0, 64);
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0x00020000;
        live.gic_present = 1;
        live.timebase = 19200000;
        live.psci_hvc = 1;
        CHECK(pa1q_adt_set_live_soc(tree, size + 16, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        // Renamed intc with a zero live stride: the stride postcondition
        // cannot mask a missing intc.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        {
            uint64_t at = 0;
            CHECK(mutate(tree, size, &at, "name", "intc", "intx"));
        }
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);

        // Renamed psci node under an explicit smc conduit (psci_hvc 0)
        // refuses: the node postcondition is not hvc-only.
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        {
            uint64_t at = 0;
            CHECK(mutate(tree, size, &at, "name", "psci", "pscx"));
        }
        memcpy(before, tree, size);
        memset(&live, 0, sizeof(live));
        live.psci_hvc = 0;
        CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);
    }

    // Round-20: duplicate timebase-frequency, model and psci-method
    // properties refuse (pointer guards in the live walker).
    {
        uint8_t four[4] = { 0 };
        uint8_t model32[32] = { 0 };
        uint64_t n = 0;

        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.timebase = 24000000;
        tlen3 = 0;
        tw32b(3);
        tw32b(0);
        tnameb("device-tree");
        tpropb("timebase-frequency", four, 4);
        tpropb("timebase-frequency", four, 4);
        n = tlen3;
        CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);

        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.model = "Qualcomm Technologies, Inc. Sun SoC";
        tlen3 = 0;
        tw32b(3);
        tw32b(0);
        tnameb("device-tree");
        tpropb("model", model32, 32);
        tpropb("model", model32, 32);
        n = tlen3;
        CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);

        memset(&live, 0, sizeof(live));
        live.psci_hvc = 1;
        tlen3 = 0;
        tw32b(1);
        tw32b(1);
        tnameb("device-tree");
        tw32b(3);
        tw32b(0);
        tnameb("psci");
        tpropb("psci-method", four, 4);
        tpropb("psci-method", four, 4);
        n = tlen3;
        CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);
    }

    // Round-21: duplicate method, random-seed and
    // embedded-panic-log-size properties refuse, as do two
    // depth-1 chosen nodes (XNU reads the first, so the embedded
    // size read back must not silently come from the second).
    {
        uint8_t four[4] = { 's', 'm', 'c', 0 };
        uint8_t seed64[64] = { 0 };
        uint64_t n = 0;
        uint64_t emb = 0;

        memset(&live, 0, sizeof(live));
        live.psci_hvc = 1;
        tlen3 = 0;
        tw32b(1);
        tw32b(2);
        tnameb("device-tree");
        tw32b(2);
        tw32b(0);
        tnameb("chosen");
        tpropb("psci-method", four, 4);
        tw32b(3);
        tw32b(0);
        tnameb("psci");
        tpropb("method", four, 4);
        tpropb("method", four, 4);
        n = tlen3;
        CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);

        memset(&live, 0, sizeof(live));
        live.psci_hvc = -1;
        live.seed = seed64;
        tlen3 = 0;
        tw32b(1);
        tw32b(1);
        tnameb("device-tree");
        tw32b(3);
        tw32b(0);
        tnameb("chosen");
        tpropb("random-seed", seed64, 64);
        tpropb("random-seed", seed64, 64);
        n = tlen3;
        CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);

        tlen3 = 0;
        tw32b(1);
        tw32b(1);
        tnameb("device-tree");
        tw32b(3);
        tw32b(0);
        tnameb("chosen");
        tpropb("embedded-panic-log-size", four, 4);
        tpropb("embedded-panic-log-size", four, 4);
        n = tlen3;
        CHECK(pa1q_adt_panic_embedded(tb2, n, &emb) == PA1Q_ERR_ADT);

        tlen3 = 0;
        tw32b(1);
        tw32b(2);
        tnameb("device-tree");
        tw32b(2);
        tw32b(0);
        tnameb("chosen");
        tpropb("embedded-panic-log-size", four, 4);
        tw32b(2);
        tw32b(0);
        tnameb("chosen");
        tpropb("embedded-panic-log-size", four, 4);
        n = tlen3;
        CHECK(pa1q_adt_panic_embedded(tb2, n, &emb) == PA1Q_ERR_ADT);

        // Round-3: an 8-byte embedded-panic-log-size reads back its first
        // cell, the word pe_init dereferences; the second cell is not
        // part of the value. A zero-length property refuses like the
        // 3-byte one above.
        {
            uint8_t eight[8];
            uint8_t none[1] = { 0 };

            wr32(eight, 0x80000);
            memset(eight + 4, 0x5a, 4);
            tlen3 = 0;
            tw32b(1);
            tw32b(1);
            tnameb("device-tree");
            tw32b(2);
            tw32b(0);
            tnameb("chosen");
            tpropb("embedded-panic-log-size", eight, 8);
            n = tlen3;
            emb = 0;
            CHECK(pa1q_adt_panic_embedded(tb2, n, &emb) == PA1Q_OK &&
                  emb == 0x80000);

            tlen3 = 0;
            tw32b(1);
            tw32b(1);
            tnameb("device-tree");
            tw32b(2);
            tw32b(0);
            tnameb("chosen");
            tpropb("embedded-panic-log-size", none, 0);
            n = tlen3;
            CHECK(pa1q_adt_panic_embedded(tb2, n, &emb) == PA1Q_ERR_ADT);
        }
    }

    // First-match lending: XNU reads the first arm-io (and its first
    // intc) and the first psci, so a valid later sibling must not lend
    // the flag for an unpatched first node.
    {
        static uint8_t saved[4096];
        uint8_t zeros24[24] = { 0 };
        uint8_t zeros28[28] = { 0 };
        uint8_t zeros32[32] = { 0 };
        uint8_t zeros36[36] = { 0 };
        static const uint8_t smc4[4] = { 's', 'm', 'c', 0 };
        static const uint8_t ab3[3] = { 'a', 'b', 0 };
        uint64_t n = 0;

        // First arm-io ranges is 28 bytes; the second arm-io and its
        // intc are well formed. Refuse, byte for byte unchanged.
        tlen3 = 0;
        tw32b(1);
        tw32b(2);
        tnameb("device-tree");
        tw32b(2);
        tw32b(1);
        tnameb("arm-io");
        tpropb("ranges", zeros28, 28);
        tw32b(2);
        tw32b(0);
        tnameb("intc");
        tpropb("reg", zeros32, 32);
        tw32b(2);
        tw32b(1);
        tnameb("arm-io");
        tpropb("ranges", zeros24, 24);
        tw32b(2);
        tw32b(0);
        tnameb("intc");
        tpropb("reg", zeros32, 32);
        n = tlen3;
        memcpy(saved, tb2, n);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(saved, tb2, n) == 0);

        // Two intc under the first arm-io: the first reg is 36 bytes,
        // the second is well formed. Refuse, unchanged.
        tlen3 = 0;
        tw32b(1);
        tw32b(1);
        tnameb("device-tree");
        tw32b(2);
        tw32b(2);
        tnameb("arm-io");
        tpropb("ranges", zeros24, 24);
        tw32b(2);
        tw32b(0);
        tnameb("intc");
        tpropb("reg", zeros36, 36);
        tw32b(2);
        tw32b(0);
        tnameb("intc");
        tpropb("reg", zeros32, 32);
        n = tlen3;
        memcpy(saved, tb2, n);
        memset(&live, 0, sizeof(live));
        live.gic_base = 0x09000000;
        live.gic_size = 0x00020000;
        live.gicr_base = 0x090a0000;
        live.gicr_size = 0x00100000;
        live.gicr_stride = 0;
        live.gic_present = 1;
        live.psci_hvc = -1;
        CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(saved, tb2, n) == 0);

        // First psci method is 3 bytes; the second psci is well formed
        // and chosen carries psci-method. Refuse, unchanged.
        tlen3 = 0;
        tw32b(1);
        tw32b(3);
        tnameb("device-tree");
        tw32b(2);
        tw32b(0);
        tnameb("chosen");
        tpropb("psci-method", smc4, 4);
        tw32b(2);
        tw32b(0);
        tnameb("psci");
        tpropb("method", ab3, 3);
        tw32b(2);
        tw32b(0);
        tnameb("psci");
        tpropb("method", smc4, 4);
        n = tlen3;
        memcpy(saved, tb2, n);
        memset(&live, 0, sizeof(live));
        live.psci_hvc = 1;
        CHECK(pa1q_adt_set_live_soc(tb2, n, &live) == PA1Q_ERR_ADT);
        CHECK(memcmp(saved, tb2, n) == 0);
    }

    printf("live-soc: %s\n", failures == 0 ? "ok" : "FAILED");
    return failures != 0;
}
