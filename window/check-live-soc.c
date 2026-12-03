// Host test for pa1q_adt_set_live_soc(): the injector rewrites the generated
// tree's platform properties from the live device tree, because a host-built
// tree names the host's GIC, counter frequency and PSCI conduit. The test
// reads the bytes back with its own walker, not the patcher's.
#include <stdio.h>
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

struct dump {
    uint64_t ranges_base;
    uint64_t ranges_span;
    uint64_t intc[4];
    uint32_t stride;
    char method[8];
    char psci_method[8];
    uint32_t timebase;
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
            out->stride = (uint32_t)rd64(field + 36);
            out->have_stride = 1;
        } else if (field_is(field, "method") && length >= 4) {
            for (uint32_t at = 0; at < 3; at++) {
                out->method[at] = (char)field[36 + at];
            }
            out->method[3] = 0;
            out->have_method = 1;
        } else if (field_is(field, "psci-method") && length >= 4) {
            for (uint32_t at = 0; at < 3; at++) {
                out->psci_method[at] = (char)field[36 + at];
            }
            out->psci_method[3] = 0;
            out->have_psci_method = 1;
        } else if (field_is(field, "timebase-frequency") && length == 4) {
            out->timebase = rd32(field + 36);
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
    CHECK(dump.have_reg);
    CHECK(dump.intc[0] == 0);
    CHECK(dump.intc[1] == live.gic_size);
    CHECK(dump.intc[2] == live.gicr_base - live.gic_base);
    CHECK(dump.intc[3] == live.gicr_size);
    CHECK(dump.have_stride);
    CHECK(dump.stride == live.gicr_stride);
    CHECK(dump.timebase_count == 8);
    CHECK(dump.timebase == live.timebase);
    CHECK(dump.have_psci_method);
    CHECK(strcmp(dump.psci_method, "hvc") == 0);
    CHECK(dump.have_method);
    CHECK(strcmp(dump.method, "hvc") == 0);

    // Every tree carries /psci; the live method replaces the generated "smc"
    // and a live tree that does not name one leaves it alone.
    params.soc = pa1q_adt_qemu_soc();
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_set_live_soc(tree, size, &live) == PA1Q_OK);
    memset(&dump, 0, sizeof(dump));
    {
        uint64_t offset = 0;
        CHECK(walk_read(tree, size, &offset, &dump) == 0);
    }
    CHECK(dump.have_method);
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
    CHECK(dump.timebase == 19200000);
    CHECK(dump.have_psci_method);
    CHECK(strcmp(dump.psci_method, "smc") == 0);
    CHECK(strcmp(dump.method, "smc") == 0);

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

        params.panic_log = 0;
        params.panic_log_size = 0;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_ERR_ADT);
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

    printf("live-soc: %s\n", failures == 0 ? "ok" : "FAILED");
    return failures != 0;
}
