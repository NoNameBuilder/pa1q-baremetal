// Host test for pa1q_adt_set_boot_cpu(): the tree the injector stages must name
// the core that is actually running as "running", because XNU's
// ml_get_cpu_number_local() asserts when MPIDR_EL1 is not in the topology built
// from the cpu nodes' "reg".
#include <stdio.h>
#include <string.h>

#include "pa1q_window.h"
#include "pa1q_adt.h"

static int failures;

#define CHECK(condition)                                            \
    do {                                                            \
        if (!(condition)) {                                         \
            fprintf(stderr, "boot-cpu: FAIL: %s\n", #condition);    \
            failures++;                                             \
        }                                                           \
    } while (0)

// A second, independent reader of the same bytes: it reports each cpu node's
// "reg" and whether its "state" says running. The test must not trust the code
// it is testing to say what it did.
struct cpu {
    uint32_t reg;
    int running;
    int waiting;
};

static uint32_t rd32(const uint8_t *at) {
    return (uint32_t)at[0] | ((uint32_t)at[1] << 8) | ((uint32_t)at[2] << 16) |
           ((uint32_t)at[3] << 24);
}

static int field_is(const uint8_t *name32, const char *name) {
    for (uint32_t index = 0; index < 32; index++) {
        if (name[index] == 0) { return name32[index] == 0; }
        if (name32[index] != (uint8_t)name[index]) { return 0; }
    }
    return 0;
}

static int walk(const uint8_t *data, uint64_t size, uint64_t *offset,
                struct cpu *cpus, uint32_t *count) {
    uint32_t properties;
    uint32_t children;
    const uint8_t *reg = 0;
    const uint8_t *state = 0;
    int is_cpu = 0;

    if (*offset > size || size - *offset < 8) { return -1; }
    properties = rd32(data + *offset);
    children = rd32(data + *offset + 4);
    *offset += 8;
    for (uint32_t index = 0; index < properties; index++) {
        const uint8_t *field;
        uint32_t length;

        if (size - *offset < 36) { return -1; }
        field = data + *offset;
        length = rd32(field + 32);
        // Bound the padded advance, not just the value: the padding belongs
        // to the tree too, and length near 2^32 must not wrap the alignment.
        if ((((uint64_t)length + 3u) & ~3ull) > size - *offset - 36) { return -1; }
        if (field_is(field, "reg") && length == 4) { reg = field + 36; }
        if (field_is(field, "state") && length == 8) { state = field + 36; }
        if (field_is(field, "device_type") && length >= 4 &&
            memcmp(field + 36, "cpu", 4) == 0) {
            is_cpu = 1;
        }
        *offset += 36 + ((length + 3u) & ~3u);
    }
    if (is_cpu && reg != 0 && state != 0 && *count < 64) {
        cpus[*count].reg = rd32(reg);
        cpus[*count].running = memcmp(state, "running", 8) == 0;
        cpus[*count].waiting = memcmp(state, "waiting", 8) == 0;
        (*count)++;
    }
    for (uint32_t index = 0; index < children; index++) {
        if (walk(data, size, offset, cpus, count) != 0) { return -1; }
    }
    return 0;
}

static uint32_t running_reg(const uint8_t *tree, uint64_t size, uint32_t *running_count) {
    struct cpu cpus[64];
    uint32_t count = 0;
    uint64_t offset = 0;
    uint32_t reg = 0;

    *running_count = 0;
    if (walk(tree, size, &offset, cpus, &count) != 0) { return 0xffffffffu; }
    for (uint32_t index = 0; index < count; index++) {
        if (cpus[index].running) {
            (*running_count)++;
            reg = cpus[index].reg;
        }
    }
    return reg;
}

// Cpus whose state is neither exactly "running" nor exactly "waiting":
// set_boot_cpu owes every non-boot node the literal "waiting", because XNU
// splits the topology on that string. Garbage there must fail here.
static uint32_t bad_states(const uint8_t *tree, uint64_t size) {
    struct cpu cpus[64];
    uint32_t count = 0;
    uint64_t offset = 0;
    uint32_t bad = 0;

    if (walk(tree, size, &offset, cpus, &count) != 0) { return 0xffffffffu; }
    for (uint32_t index = 0; index < count; index++) {
        if (!cpus[index].running && !cpus[index].waiting) { bad++; }
    }
    return bad;
}

// Every cpu node's "reg", in tree order, read by this file's own walker.
static uint32_t regs_of(const uint8_t *tree, uint64_t size, uint32_t *regs,
                        uint32_t max) {
    struct cpu cpus[64];
    uint32_t count = 0;
    uint64_t offset = 0;

    if (walk(tree, size, &offset, cpus, &count) != 0) { return 0xffffffffu; }
    if (count > max) { count = max; }
    for (uint32_t index = 0; index < count; index++) { regs[index] = cpus[index].reg; }
    return count;
}

static void wr32(uint8_t *at, uint32_t value) {
    at[0] = (uint8_t)value;
    at[1] = (uint8_t)(value >> 8);
    at[2] = (uint8_t)(value >> 16);
    at[3] = (uint8_t)(value >> 24);
}

// Append one property to a hand-built tree (buffer pre-zeroed, so the
// name field tail and value padding stay zero).
static void add_prop(uint8_t *tree, uint64_t *off, const char *name,
                     const void *value, uint32_t length) {
    memcpy(tree + *off, name, strlen(name));
    wr32(tree + *off + 32, length);
    memcpy(tree + *off + 36, value, length);
    *off += 36 + ((length + 3u) & ~3u);
}

// Offset of the first property whose 32-byte name field is `name` and whose
// length cell is `length`, or size when there is none. Locates fixture byte
// patches by content, not by a magic offset a builder change would stale.
static uint64_t find_prop_from(const uint8_t *tree, uint64_t size,
                               const char *name, uint32_t length,
                               uint64_t from) {
    uint32_t name_length = 0;

    while (name[name_length] != 0) { name_length++; }
    for (uint64_t at = from; at + 36 <= size; at++) {
        uint32_t index = 0;

        while (index < name_length && tree[at + index] == (uint8_t)name[index]) { index++; }
        if (index != name_length) { continue; }
        for (uint32_t pad = name_length; pad < 32; pad++) {
            if (tree[at + pad] != 0) { break; }
            if (pad == 31 && rd32(tree + at + 32) == length) { return at; }
        }
    }
    return size;
}

static uint64_t find_prop(const uint8_t *tree, uint64_t size, const char *name,
                          uint32_t length) {
    return find_prop_from(tree, size, name, length, 0);
}

// Count of `cpu\0` device_type values (the only c-p-u-NUL run in a generated
// tree: node names are cpu0..cpu7, property names never spell it). Patching
// them to gpu proves the /cpus production path ignores device_type (XNU
// never reads it there); the generic fallback for cpus-less trees is
// pinned by the hand-built trees below.
static uint32_t patch_cpu_types(uint8_t *tree, uint64_t size) {
    uint32_t patched = 0;

    for (uint64_t at = 0; at + 4 <= size; at++) {
        if (tree[at] == 'c' && tree[at + 1] == 'p' && tree[at + 2] == 'u' &&
            tree[at + 3] == 0) {
            tree[at] = 'g';
            patched++;
            at += 3;
        }
    }
    return patched;
}

int main(void) {
    static const uint32_t real[8] = {0x0, 0x100, 0x200, 0x300,
                                     0x400, 0x500, 0x10000, 0x10100};
    uint8_t seed[PA1Q_SEED_BYTES];
    uint8_t tree[65536];
    struct pa1q_adt_params params;
    struct pa1q_adt declarations;
    uint64_t size = 0;
    uint32_t running;
    uint32_t got[8];

    // Round-13: wr32 writes all four bytes in order (every other
    // wr32 value in this file has byte1==byte2 or byte2==byte3).
    { uint8_t w[4]; wr32(w, 0x01020304u);
      CHECK(w[0] == 0x04 && w[1] == 0x03 && w[2] == 0x02 && w[3] == 0x01); }

    memset(seed, 7, sizeof(seed));
    memset(&params, 0, sizeof(params));
    params.memory_size = 0x10000000;
    params.random_seed = seed;
    params.cpu_count = 8;

    // A core the tree already names: that node runs, the rest wait. The
    // regs themselves must not move: set_boot_cpu changes states only, so a
    // copy that also rewrote another node's reg would duplicate the boot
    // core and lose a real one while running_reg still looked right.
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(regs_of(tree, size, got, 8) == 8);
    // Round-13: find_prop stops at a junk pad byte (a missed prop is
    // not skipped over), and the generic cpu walk compares all of
    // device_type ("cpu\0", not a 3-byte prefix). In a tree that names
    // /cpus the production count follows XNU instead, which iterates
    // the first /cpus children without looking at device_type at all,
    // so the cpux node still counts here (regs_of keeps the generic
    // shape and drops it).
    {
        uint64_t at = find_prop(tree, size, "device_type", 4);

        tree[at + 12] = 1;
        CHECK(find_prop(tree, size, "device_type", 4) != at);
        tree[at + 12] = 0;
        tree[at + 36 + 3] = 'x';
        CHECK(pa1q_adt_cpu_count(tree, size) == 8);
        CHECK(regs_of(tree, size, got, 8) == 7);
        tree[at + 36 + 3] = 0;
    }
    // Round-13: a property whose padded length runs past the buffer
    // refuses instead of reading on.
    {
        uint8_t shorty[48] = {0};

        wr32(shorty, 1);
        memcpy(shorty + 8, "reg", 4);
        wr32(shorty + 40, 5);
        CHECK(running_reg(shorty, 48, &running) == 0xffffffffu);
    }
    CHECK(regs_of(tree, size, got, 8) == 8);
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 3) == 3);
    CHECK(running_reg(tree, size, &running) == 3);
    CHECK(running == 1);
    CHECK(bad_states(tree, size) == 0);
    {
        uint32_t after[8];

        CHECK(regs_of(tree, size, after, 8) == 8);
        for (uint32_t index = 0; index < 8; index++) { CHECK(after[index] == got[index]); }
    }
    CHECK(pa1q_scan_adt(tree, size, &declarations) == PA1Q_OK);

    // A core it does not name: the first node takes the identity, so the match
    // is still unique and the tree still scans. Every other node's reg must
    // keep its generated id: a fallback that wrote the mpidr into every slot
    // still left running_reg right while duplicating the boot core.
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 0x300) == 0);
    CHECK(running_reg(tree, size, &running) == 0x300);
    CHECK(running == 1);
    CHECK(regs_of(tree, size, got, 8) == 8);
    CHECK(got[0] == 0x300);
    for (uint32_t index = 1; index < 8; index++) { CHECK(got[index] == index); }
    CHECK(pa1q_scan_adt(tree, size, &declarations) == PA1Q_OK);

    // Repeating the call is idempotent, regs included.
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 0x300) == 0);
    CHECK(running_reg(tree, size, &running) == 0x300);
    CHECK(running == 1);
    CHECK(regs_of(tree, size, got, 8) == 8);
    CHECK(got[0] == 0x300);
    for (uint32_t index = 1; index < 8; index++) { CHECK(got[index] == index); }

    // The live tree's ids: 0x0, 0x100, ... 0x10100. A generated tree numbers
    // the cores 0..7; after the copy the nodes carry the firmware's values,
    // the states do not move, and the running core is found by its real id.
    memset(got, 0, sizeof(got));
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_cpu_count(tree, size) == 8);
    CHECK(pa1q_adt_cpu_count(tree, size - 4) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_cpu_count(0, size) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_set_cpu_regs(tree, size, NULL, 8) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_set_cpu_regs(tree, size, NULL, 0) == PA1Q_OK);
    // Round-47: a one-slot capacity with a null regs array refuses
    // like the eight-slot one; only zero capacity may pass null.
    CHECK(pa1q_adt_set_cpu_regs(tree, size, NULL, 1) == PA1Q_ERR_ADT);
    // Round-47: a bare 8-byte root header is a complete cpu-less
    // tree for the cpu walker, header read exactly at the end.
    {
        uint8_t bare[8] = {0};

        CHECK(pa1q_adt_cpu_count(bare, 8) == 0);
        CHECK(pa1q_adt_set_cpu_regs(bare, 8, real, 1) == PA1Q_OK);
    }
    // Round-39: a null scan output refuses before any deref.
    CHECK(pa1q_scan_adt(tree, size, NULL) == PA1Q_ERR_ADT);
    // set_pram needs a tree that names a pram node: on the panic-less tree an
    // immediate ERR says nothing about the wrap clause, because the no-pram
    // refusal behind it returns the same code. With pram present, only the
    // wrap clause can refuse the wrapping pair; the valid pair must land
    // byte for byte (read back through pa1q_adt_pram, not the writer).
    {
        uint64_t pa = 0;
        uint64_t bytes = 0;

        params.panic_log = 0xa1b80000ull;
        params.panic_log_size = 0x80000;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK);
        CHECK(pa == 0xa1b80000ull && bytes == 0x80000);
        CHECK(pa1q_adt_set_pram(tree, size, 0xfffffffffffff000ull, 0x2000) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK);
        CHECK(pa == 0xa1b80000ull && bytes == 0x80000);
        CHECK(pa1q_adt_set_pram(tree, size, 0x90000000ull, 0x100000) == PA1Q_OK);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_OK);
        CHECK(pa == 0x90000000ull && bytes == 0x100000);
        params.panic_log = 0;
        params.panic_log_size = 0;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_pram(tree, size, &pa, &bytes) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_pram(tree, size, 0x90000000ull, 0x100000) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    }

    // More cpu nodes than the slot table holds must refuse, not silently
    // cap: a capped walk let set_boot_cpu overwrite slot 0's reg when the
    // boot core was node 65. Since 7f10b3d the builder refuses
    // cpu_count > 64 for every SoC shape (qemu stride-0 included), so a
    // 65-node tree can no longer come from pa1q_adt_build: pin 64 builds
    // and counts, 65 refuses at build, and a hand-built 65-node tree
    // still refuses in the window walker and caps in this file's walker.
    params.soc = pa1q_adt_qemu_soc();
    params.cpu_count = 64;
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    { uint32_t many[64]; CHECK(regs_of(tree, size, many, 64) == 64); }
    CHECK(pa1q_adt_cpu_count(tree, size) == 64);
    params.cpu_count = 65;
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) != 0);
    CHECK(size == 0);
    {
        static uint8_t many_tree[16384];
        uint64_t many_size = 0;
        uint32_t zero = 0;
        uint32_t many[64];

        memset(many_tree, 0, sizeof(many_tree));
        wr32(many_tree + many_size, 1);
        wr32(many_tree + many_size + 4, 1);
        many_size += 8;
        add_prop(many_tree, &many_size, "name", "device-tree", 12);
        wr32(many_tree + many_size, 1);
        wr32(many_tree + many_size + 4, 65);
        many_size += 8;
        add_prop(many_tree, &many_size, "name", "cpus", 5);
        for (uint32_t index = 0; index < 65; index++) {
            char name[16];

            snprintf(name, sizeof(name), "cpu%u", index);
            wr32(many_tree + many_size, 4);
            many_size += 8;
            add_prop(many_tree, &many_size, "name", name,
                     (uint32_t)strlen(name) + 1);
            add_prop(many_tree, &many_size, "device_type", "cpu", 4);
            add_prop(many_tree, &many_size, "reg", &zero, 4);
            add_prop(many_tree, &many_size, "state", "waiting", 8);
        }
        // Round-13: the walk caps at 64 cpus (a <= cap writes slot 64).
        CHECK(regs_of(many_tree, many_size, many, 64) == 64);
        CHECK(pa1q_adt_cpu_count(many_tree, many_size) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_boot_cpu(many_tree, many_size, 64) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_cpu_regs(many_tree, many_size, real, 8) == PA1Q_ERR_ADT);
    }
    params.soc = NULL;
    params.cpu_count = 8;

    // An SoC whose arm-io span wraps past 2^64 must refuse at build: the
    // written span end (gic_base + arm_io_size) wrapped while every other
    // end check passed.
    {
        struct pa1q_adt_soc wrapped = *pa1q_adt_qemu_soc();

        wrapped.gic_base = 0xfffffffffe000000ull;
        wrapped.gic_size = 0x10000;
        wrapped.gicr_base = wrapped.gic_base + 0x10000;
        wrapped.gicr_size = 0x10000;
        wrapped.arm_io_size = 0x300000000ull;
        wrapped.gicr_stride = 0;
        wrapped.redistributor_stride = 0;
        params.soc = &wrapped;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) != 0);
        params.soc = NULL;
    }

    // The arm-io span may end exactly at 2^64-1: only a sum past it
    // wraps. Ending at ~0 is representable and must build.
    {
        struct pa1q_adt_soc edge = *pa1q_adt_qemu_soc();

        edge.gic_base = 0xffffffff00000000ull;
        edge.gic_size = 0x10000;
        edge.gicr_base = edge.gic_base + 0x10000;
        edge.gicr_size = 0x10000;
        edge.arm_io_size = 0xffffffffull;
        edge.gicr_stride = 0;
        edge.redistributor_stride = 0;
        params.soc = &edge;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        params.soc = NULL;
    }

    // The arm-io span must cover the distributor: with gic_base near
    // the top, gic_end wraps small and the gicr_base >= gic_end test
    // passes vacuously, so only the arm_io >= gic_size clause refuses
    // this nonsense span (gicr inside a distributor smaller than it).
    {
        struct pa1q_adt_soc wrapped = *pa1q_adt_qemu_soc();

        wrapped.gic_base = 0xfffffffffffff000ull;
        wrapped.gic_size = 0x2000;
        wrapped.gicr_base = wrapped.gic_base;
        wrapped.gicr_size = 0x800;
        wrapped.arm_io_size = 0x800;
        wrapped.gicr_stride = 0;
        wrapped.redistributor_stride = 0;
        params.soc = &wrapped;
        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) != 0);
        params.soc = NULL;
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_set_cpu_regs(tree, size, real, 8) == PA1Q_OK);
    CHECK(regs_of(tree, size, got, 8) == 8);
    for (uint32_t index = 0; index < 8; index++) { CHECK(got[index] == real[index]); }
    CHECK(running_reg(tree, size, &running) == 0);
    CHECK(running == 1);
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 0x300) == 3);
    CHECK(running_reg(tree, size, &running) == 0x300);
    CHECK(running == 1);
    CHECK(bad_states(tree, size) == 0);
    CHECK(pa1q_scan_adt(tree, size, &declarations) == PA1Q_OK);

    // The last node matches too (a `< count - 1` loop would fall back to
    // node 0), and a raw MPIDR with AFF3 set matches on the low 24 bits
    // (the mask in set_boot_cpu), as the caller's MPIDR_EL1 read needs.
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 0x10100) == 7);
    CHECK(running_reg(tree, size, &running) == 0x10100);
    CHECK(running == 1);
    CHECK(bad_states(tree, size) == 0);
    // Bit 32 alone would not pin the mask: the (uint32_t) compare drops it
    // anyway. Bit 24 survives the cast, so only the mask keeps this at node 3.
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 0x101000300ull) == 3);
    CHECK(running_reg(tree, size, &running) == 0x300);
    CHECK(running == 1);

    // Duplicate regs: the first match wins, the twin keeps waiting.
    {
        static const uint32_t dup[8] = {0x100, 0x100, 2, 3, 4, 5, 6, 7};

        CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
        CHECK(pa1q_adt_set_cpu_regs(tree, size, dup, 8) == PA1Q_OK);
        CHECK(pa1q_adt_set_boot_cpu(tree, size, 0x100) == 0);
        CHECK(running_reg(tree, size, &running) == 0x100);
        CHECK(running == 1);
        CHECK(bad_states(tree, size) == 0);
    }

    // A live list shorter than the tree writes only what it has; an empty list
    // or a count past the end is not an error. The rest keep their ids, and
    // the written prefix is exactly the live list, node for node.
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_set_cpu_regs(tree, size, real, 2) == PA1Q_OK);
    CHECK(regs_of(tree, size, got, 8) == 8);
    CHECK(got[0] == real[0] && got[1] == real[1]);
    for (uint32_t index = 2; index < 8; index++) { CHECK(got[index] == index); }
    CHECK(pa1q_adt_set_cpu_regs(tree, size, real, 64) == PA1Q_OK);
    CHECK(regs_of(tree, size, got, 8) == 8);
    for (uint32_t index = 0; index < 8; index++) { CHECK(got[index] == real[index]); }
    {
        uint32_t before[8];

        CHECK(regs_of(tree, size, before, 8) == 8);
        CHECK(pa1q_adt_set_cpu_regs(tree, size, real, 0) == PA1Q_OK);
        CHECK(regs_of(tree, size, got, 8) == 8);
        for (uint32_t index = 0; index < 8; index++) { CHECK(got[index] == before[index]); }
    }

    // A tree cut short is refused and left byte for byte alone, not patched
    // into something invalid on the way to the error.
    {
        static uint8_t before[65536];

        memcpy(before, tree, size);
        CHECK(pa1q_adt_set_cpu_regs(tree, size - 4, real, 8) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);
        CHECK(pa1q_adt_set_cpu_regs(0, size, real, 8) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_boot_cpu(tree, size - 4, 0) == PA1Q_ERR_ADT);
        CHECK(memcmp(before, tree, size) == 0);
        CHECK(pa1q_adt_set_boot_cpu(0, size, 0) == PA1Q_ERR_ADT);
    }

    // Trailing bytes past the tree are refused too: the walk must end
    // exactly at size, or silently accepted slack would hide a second tree.
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    memset(tree + size, 0, 64);
    CHECK(pa1q_scan_adt(tree, size + 16, &declarations) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_cpu_count(tree, size + 16) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_set_boot_cpu(tree, size + 16, 0) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_set_cpu_regs(tree, size + 16, real, 8) == PA1Q_ERR_ADT);

    // Scan readback, not smoke: the declarations must name the window size
    // the builder wrote, at the offset it sits. The >4 GiB size also pins
    // the scanner's 64-bit read: a 32-bit read would return its low word.
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_scan_adt(tree, size, &declarations) == PA1Q_OK);
    CHECK(declarations.has_window_size == 1);
    CHECK(declarations.window_size == params.memory_size);
    CHECK(declarations.window_offset + 8 <= size);
    CHECK((((uint64_t)rd32(tree + declarations.window_offset)) |
           (((uint64_t)rd32(tree + declarations.window_offset + 4)) << 32)) ==
          params.memory_size);
    params.memory_size = 0x100000000ull;
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_scan_adt(tree, size, &declarations) == PA1Q_OK);
    CHECK(declarations.window_size == 0x100000000ull);
    params.memory_size = 0x10000000;
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);

    // CPU identification under /cpus, one patch at a time. The generated
    // tree always spells device_type "cpu" with reg/state at the exact
    // lengths, so only a byte patch can tell the shapes apart: XNU's
    // ml_parse_cpu_topology iterates every child of the first /cpus and
    // never reads device_type, reads "reg" at sizes 1/2/4/8 (truncating
    // to 32 bits), and splits boot state with strncmp(state,"running",
    // propSize). A patch XNU would still read as a core must still count
    // (and be patched); a shape the in-place rewrite cannot express
    // (state shorter than the 8-byte strings) must refuse.
    {
        uint64_t at = find_prop(tree, size, "device_type", 4);

        CHECK(at + 36 + 4 <= size && memcmp(tree + at + 36, "cpu", 4) == 0);
        tree[at + 36] = 'g';
        CHECK(pa1q_adt_cpu_count(tree, size) == 8);
        // The gpu-typed cpu0 is still patched: set_boot_cpu(1) marks
        // it waiting and cpu1 running (builder regs are 0..7).
        CHECK(pa1q_adt_set_boot_cpu(tree, size, 1) == 1);
        CHECK(memcmp(tree + find_prop(tree, size, "state", 8) + 36,
                     "waiting", 8) == 0);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(patch_cpu_types(tree, size) == 8);
    CHECK(pa1q_adt_cpu_count(tree, size) == 8);
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 0) == 0);
    CHECK(pa1q_adt_set_cpu_regs(tree, size, real, 8) == PA1Q_OK);
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    {
        // reg at length 8 (4 real bytes + 4 inserted): XNU accepts the
        // size at 8 and truncates to its 32-bit phys_id, so the node
        // still counts and the patch lands in its low cell.
        uint64_t at = find_prop(tree, size, "reg", 4);

        CHECK(at != size);
        memmove(tree + at + 36 + 8, tree + at + 36 + 4, size - (at + 36 + 4));
        memset(tree + at + 36 + 4, 0, 4);
        wr32(tree + at + 32, 8);
        size += 4;
        CHECK(pa1q_adt_cpu_count(tree, size) == 8);
        CHECK(pa1q_adt_set_cpu_regs(tree, size, real, 1) == PA1Q_OK);
        CHECK(rd32(tree + at + 36) == real[0]);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    {
        // state at length 4 ("runn" of "running"): XNU's strncmp over
        // the property size still calls that running, and the rewrite
        // cannot fit the 8-byte strings in 4 bytes, so it refuses
        // instead of leaving a second running core unpatched.
        uint64_t at = find_prop(tree, size, "state", 8);

        CHECK(at != size);
        memmove(tree + at + 36 + 4, tree + at + 36 + 8, size - (at + 36 + 8));
        wr32(tree + at + 32, 4);
        size -= 4;
        CHECK(pa1q_adt_cpu_count(tree, size) == PA1Q_ERR_ADT);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    {
        // state at length 7 ("running" with no NUL): same refusal.
        uint64_t at = find_prop(tree, size, "state", 8);

        CHECK(at != size);
        wr32(tree + at + 32, 7);
        CHECK(pa1q_adt_cpu_count(tree, size) == PA1Q_ERR_ADT);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    {
        // state at length 12 (8 real bytes + 4 inserted): strncmp over
        // 12 bytes still splits running/waiting on the patched prefix,
        // so the node counts and patches in place.
        uint64_t at = find_prop(tree, size, "state", 8);

        CHECK(at != size);
        memmove(tree + at + 36 + 12, tree + at + 36 + 8, size - (at + 36 + 8));
        memset(tree + at + 36 + 8, 0, 4);
        wr32(tree + at + 32, 12);
        size += 4;
        CHECK(pa1q_adt_cpu_count(tree, size) == 8);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    {
        // device_type at length 3: under /cpus XNU never reads the
        // property, so the length cannot drop the node there (the
        // generic fallback in a cpus-less tree still requires >= 4).
        uint64_t at = find_prop(tree, size, "device_type", 4);

        CHECK(at != size);
        wr32(tree + at + 32, 3);
        CHECK(pa1q_adt_cpu_count(tree, size) == 8);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    {
        // A cpu-shaped stray before /cpus is invisible to XNU: it must
        // not count, take a reg patch, or lose its state to set_boot_cpu.
        static uint8_t t[2048];
        uint64_t ts = 0;
        uint32_t zero = 0;
        uint32_t one = 1;
        uint32_t patch[2] = {0xAA, 0xBB};
        uint64_t r0;
        uint64_t r1;
        uint64_t r2;

        memset(t, 0, sizeof(t));
        wr32(t + ts, 1); wr32(t + ts + 4, 2); ts += 8;
        add_prop(t, &ts, "name", "device-tree", 12);
        wr32(t + ts, 4); wr32(t + ts + 4, 0); ts += 8;
        add_prop(t, &ts, "name", "stray", 6);
        add_prop(t, &ts, "device_type", "cpu", 4);
        add_prop(t, &ts, "reg", &zero, 4);
        add_prop(t, &ts, "state", "running", 8);
        wr32(t + ts, 1); wr32(t + ts + 4, 2); ts += 8;
        add_prop(t, &ts, "name", "cpus", 5);
        wr32(t + ts, 4); wr32(t + ts + 4, 0); ts += 8;
        add_prop(t, &ts, "name", "cpu0", 5);
        add_prop(t, &ts, "device_type", "cpu", 4);
        add_prop(t, &ts, "reg", &zero, 4);
        add_prop(t, &ts, "state", "running", 8);
        wr32(t + ts, 4); wr32(t + ts + 4, 0); ts += 8;
        add_prop(t, &ts, "name", "cpu1", 5);
        add_prop(t, &ts, "device_type", "cpu", 4);
        add_prop(t, &ts, "reg", &one, 4);
        add_prop(t, &ts, "state", "waiting", 8);
        CHECK(pa1q_adt_cpu_count(t, ts) == 2);
        CHECK(pa1q_adt_set_cpu_regs(t, ts, patch, 2) == PA1Q_OK);
        r0 = find_prop(t, ts, "reg", 4);
        r1 = find_prop_from(t, ts, "reg", 4, r0 + 36);
        r2 = find_prop_from(t, ts, "reg", 4, r1 + 36);
        CHECK(rd32(t + r0 + 36) == 0 && rd32(t + r1 + 36) == 0xAA &&
              rd32(t + r2 + 36) == 0xBB);
        CHECK(pa1q_adt_set_boot_cpu(t, ts, 0xBB) == 1);
        CHECK(memcmp(t + find_prop(t, ts, "state", 8) + 36,
                     "running", 8) == 0);
    }
    {
        // A second /cpus sibling is invisible to XNU (first match wins):
        // its children neither count nor take patches.
        static uint8_t t[2048];
        uint64_t ts = 0;
        uint32_t seven = 7;
        uint32_t nine = 9;
        uint32_t patch[1] = {0xAA};
        uint64_t r0;
        uint64_t r1;

        memset(t, 0, sizeof(t));
        wr32(t + ts, 1); wr32(t + ts + 4, 2); ts += 8;
        add_prop(t, &ts, "name", "device-tree", 12);
        wr32(t + ts, 1); wr32(t + ts + 4, 1); ts += 8;
        add_prop(t, &ts, "name", "cpus", 5);
        wr32(t + ts, 4); wr32(t + ts + 4, 0); ts += 8;
        add_prop(t, &ts, "name", "cpu0", 5);
        add_prop(t, &ts, "device_type", "cpu", 4);
        add_prop(t, &ts, "reg", &seven, 4);
        add_prop(t, &ts, "state", "running", 8);
        wr32(t + ts, 1); wr32(t + ts + 4, 1); ts += 8;
        add_prop(t, &ts, "name", "cpus", 5);
        wr32(t + ts, 4); wr32(t + ts + 4, 0); ts += 8;
        add_prop(t, &ts, "name", "cpu0", 5);
        add_prop(t, &ts, "device_type", "cpu", 4);
        add_prop(t, &ts, "reg", &nine, 4);
        add_prop(t, &ts, "state", "waiting", 8);
        CHECK(pa1q_adt_cpu_count(t, ts) == 1);
        CHECK(pa1q_adt_set_cpu_regs(t, ts, patch, 1) == PA1Q_OK);
        r0 = find_prop(t, ts, "reg", 4);
        r1 = find_prop_from(t, ts, "reg", 4, r0 + 36);
        CHECK(rd32(t + r0 + 36) == 0xAA && rd32(t + r1 + 36) == 9);
    }
    {
        // A cpu nested under a /cpus cluster child: XNU reads the
        // cluster itself as a core and panics without its reg/state,
        // so the collect refuses rather than patching the invisible cpu.
        static uint8_t t[2048];
        uint64_t ts = 0;
        uint32_t zero = 0;

        memset(t, 0, sizeof(t));
        wr32(t + ts, 1); wr32(t + ts + 4, 1); ts += 8;
        add_prop(t, &ts, "name", "device-tree", 12);
        wr32(t + ts, 1); wr32(t + ts + 4, 1); ts += 8;
        add_prop(t, &ts, "name", "cpus", 5);
        wr32(t + ts, 1); wr32(t + ts + 4, 1); ts += 8;
        add_prop(t, &ts, "name", "cluster", 8);
        wr32(t + ts, 4); wr32(t + ts + 4, 0); ts += 8;
        add_prop(t, &ts, "name", "cpu0", 5);
        add_prop(t, &ts, "device_type", "cpu", 4);
        add_prop(t, &ts, "reg", &zero, 4);
        add_prop(t, &ts, "state", "running", 8);
        CHECK(pa1q_adt_cpu_count(t, ts) == PA1Q_ERR_ADT);
    }
    {
        // Round-16: a second "reg" on a cpu node (its state prop
        // renamed onto the reg name) refuses at every entry point.
        // XNU reads the first name match, so last-wins patching
        // would write a property nothing reads.
        uint64_t at = find_prop(tree, size, "state", 8);
        uint32_t reg_before;

        CHECK(at != size);
        memset(tree + at, 0, 32);
        memcpy(tree + at, "reg", 3);
        reg_before = rd32(tree + find_prop(tree, size, "reg", 4) + 36);
        CHECK(pa1q_adt_cpu_count(tree, size) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_boot_cpu(tree, size, 0) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_cpu_regs(tree, size, real, 8) == PA1Q_ERR_ADT);
        CHECK(rd32(tree + find_prop(tree, size, "reg", 4) + 36) == reg_before);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    {
        // Round-19: a wrong-length first "state" then a correct
        // second refuses. The seen flag, not the recorded pointer,
        // is what refuses here: the first state leaves it null.
        static uint8_t dup[512];
        uint64_t dup_size = 0;
        uint32_t zero = 0;

        memset(dup, 0, sizeof(dup));
        wr32(dup + dup_size, 1);
        wr32(dup + dup_size + 4, 1);
        dup_size += 8;
        add_prop(dup, &dup_size, "name", "device-tree", 12);
        wr32(dup + dup_size, 5);
        dup_size += 8;
        add_prop(dup, &dup_size, "name", "cpu0", 5);
        add_prop(dup, &dup_size, "device_type", "cpu", 4);
        add_prop(dup, &dup_size, "reg", &zero, 4);
        add_prop(dup, &dup_size, "state", "wait", 4);
        add_prop(dup, &dup_size, "state", "waiting", 8);
        CHECK(pa1q_adt_cpu_count(dup, dup_size) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_boot_cpu(dup, dup_size, 0) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_cpu_regs(dup, dup_size, real, 1) == PA1Q_ERR_ADT);
    }
    {
        // Round-20: two correct-length "device_type" properties on
        // one cpu node refuse: the seen flag, not the recorded value.
        static uint8_t dup[512];
        uint64_t dup_size = 0;
        uint32_t zero = 0;

        memset(dup, 0, sizeof(dup));
        wr32(dup + dup_size, 1);
        wr32(dup + dup_size + 4, 1);
        dup_size += 8;
        add_prop(dup, &dup_size, "name", "device-tree", 12);
        wr32(dup + dup_size, 5);
        dup_size += 8;
        add_prop(dup, &dup_size, "name", "cpu0", 5);
        add_prop(dup, &dup_size, "device_type", "cpu", 4);
        add_prop(dup, &dup_size, "device_type", "cpu", 4);
        add_prop(dup, &dup_size, "reg", &zero, 4);
        add_prop(dup, &dup_size, "state", "wait", 4);
        CHECK(pa1q_adt_cpu_count(dup, dup_size) == PA1Q_ERR_ADT);
    }

    // Round-23: a device_type grown past 4 bytes ("cpu\0" plus
    // padding zeros) still counts the cpu: the type check is a
    // minimum length, not exact.
    {
        static uint8_t dup[4096];
        static const char cpu8[8] = { 'c', 'p', 'u', 0, 0, 0, 0, 0 };
        uint32_t zero = 0;
        uint64_t dup_size = 0;

        memset(dup, 0, sizeof(dup));
        wr32(dup + dup_size, 1);
        wr32(dup + dup_size + 4, 1);
        dup_size += 8;
        add_prop(dup, &dup_size, "name", "device-tree", 12);
        wr32(dup + dup_size, 4);
        dup_size += 8;
        add_prop(dup, &dup_size, "name", "cpu0", 5);
        add_prop(dup, &dup_size, "device_type", cpu8, 8);
        add_prop(dup, &dup_size, "reg", &zero, 4);
        add_prop(dup, &dup_size, "state", "waiting", 8);
        CHECK(pa1q_adt_cpu_count(dup, dup_size) == 1);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);

    // Walk guards no generated tree reaches: nesting past the depth limit
    // and a property length past the buffer refuse at every entry point.
    {
        static uint8_t deep[8 * 72];
        uint64_t deep_size = 0;

        memset(deep, 0, sizeof(deep));
        for (uint32_t index = 0; index < 70; index++) {
            wr32(deep + deep_size + 4, 1);
            deep_size += 8;
        }
        deep_size += 8;
        CHECK(pa1q_adt_cpu_count(deep, deep_size) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_boot_cpu(deep, deep_size, 0) == PA1Q_ERR_ADT);
        CHECK(pa1q_adt_set_cpu_regs(deep, deep_size, real, 8) == PA1Q_ERR_ADT);
    }
    wr32(tree + 8 + 32, 0xffffffffu);
    CHECK(pa1q_adt_cpu_count(tree, size) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 0) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_set_cpu_regs(tree, size, real, 8) == PA1Q_ERR_ADT);
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);

    // The cpu count is the tree's, not a constant: 1-cpu and 4-cpu trees
    // count and match at their own last index.
    params.cpu_count = 1;
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_cpu_count(tree, size) == 1);
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 0) == 0);
    CHECK(running_reg(tree, size, &running) == 0);
    CHECK(running == 1);
    params.cpu_count = 4;
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    CHECK(pa1q_adt_cpu_count(tree, size) == 4);
    CHECK(pa1q_adt_set_boot_cpu(tree, size, 3) == 3);
    CHECK(running_reg(tree, size, &running) == 3);
    CHECK(running == 1);
    CHECK(bad_states(tree, size) == 0);
    params.cpu_count = 8;

    // The waiting copy writes all 8 bytes: a stale byte 7 on a non-boot
    // node must not survive, or the node's state reads back as neither
    // "waiting" nor "running" to the 8-byte compare XNU splits on.
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);
    {
        uint64_t at = find_prop(tree, size, "state", 8);

        CHECK(at != size);
        tree[at + 36 + 7] = 'X';
        CHECK(bad_states(tree, size) == 1);
        CHECK(pa1q_adt_set_boot_cpu(tree, size, 1) == 1);
        CHECK(bad_states(tree, size) == 0);
        CHECK(running_reg(tree, size, &running) == 1);
        CHECK(running == 1);
    }
    CHECK(pa1q_adt_build(tree, sizeof(tree), &params, &size) == 0);

    if (failures != 0) { return 1; }
    printf("boot-cpu: pass\n");
    return 0;
}
