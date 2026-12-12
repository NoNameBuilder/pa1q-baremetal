// pa1q window layout: the Mach-O parser, the ADT placeholder scan, and the boot_args.
//
// A line-for-line port of the checks Pagani's DarwinBoot.c makes (ParseKernel and
// AdtNode), so the bare-metal loader rejects exactly what the only SM8750 loader
// that has booted rejects. Freestanding: no libc, no allocation, no globals.
#include "pa1q_window.h"

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t rd64(const uint8_t *p) {
    return (uint64_t)rd32(p) | ((uint64_t)rd32(p + 4) << 32);
}

static void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static void wr16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

static void wr64(uint8_t *p, uint64_t v) {
    wr32(p, (uint32_t)v);
    wr32(p + 4, (uint32_t)(v >> 32));
}

static void zero(uint8_t *p, uint64_t n) {
    for (uint64_t i = 0; i < n; i++) { p[i] = 0; }
}

static void copy(uint8_t *d, const uint8_t *s, uint64_t n) {
    for (uint64_t i = 0; i < n; i++) { d[i] = s[i]; }
}

static uint64_t align_up(uint64_t v, uint64_t a) {
    return (v + a - 1) & ~(a - 1);
}

static int name_is(const uint8_t *name, uint32_t length, const char *s) {
    uint32_t n = 0;

    while (s[n] != 0) { n++; }
    if (length != n + 1) { return 0; }
    for (uint32_t i = 0; i <= n; i++) {
        if (name[i] != (uint8_t)s[i]) { return 0; }
    }
    return 1;
}

// The 32-byte property name field, compared as a C string.
static int field_is(const uint8_t *name32, const char *s) {
    for (uint32_t i = 0; i < 32; i++) {
        if (s[i] == 0) { return name32[i] == 0; }
        if (name32[i] != (uint8_t)s[i]) { return 0; }
    }
    return 0;
}

int pa1q_parse_kernel(const uint8_t *image, uint64_t size, struct pa1q_kernel *kernel) {
    uint64_t offset;
    uint64_t end;
    uint32_t count;
    int has_entry = 0;

    if (image == 0 || kernel == 0) { return PA1Q_ERR_TRUNCATED; }
    if (size < 32) { return PA1Q_ERR_TRUNCATED; }
    if (rd32(image) != 0xfeedfacf || rd32(image + 4) != 0x0100000c ||
        rd32(image + 8) != 0 || rd32(image + 12) != 2 ||
        (rd32(image + 24) & 0x80000000u) != 0) {
        // MH_DYLIB_IN_CACHE: XNU's start.s hangs or slides from the first
        // segment when it is set, not from the lowest vmaddr used below.
        return PA1Q_ERR_NOT_MACHO;
    }
    if (rd32(image + 20) > size - 32) { return PA1Q_ERR_COMMANDS; }

    zero((uint8_t *)kernel, sizeof(*kernel));
    count = rd32(image + 16);
    end = 32 + rd32(image + 20);
    offset = 32;

    for (uint32_t index = 0; index < count; index++) {
        uint32_t command;
        uint32_t length;

        if (end - offset < 8) { return PA1Q_ERR_COMMANDS; }
        command = rd32(image + offset);
        length = rd32(image + offset + 4);
        if (length < 8 || (length & 7) || length > end - offset) { return PA1Q_ERR_COMMANDS; }

        if (command == 0x19) { // LC_SEGMENT_64
            struct pa1q_segment *segment;

            if (length < 72 || rd32(image + offset + 64) > (length - 72) / 80) { return PA1Q_ERR_SEGMENT; }
            if (rd64(image + offset + 24) == 0) {
                // Address zero is __PAGEZERO only with no file bytes and
                // no protection: skip it, never store it as the base. Any
                // other segment at zero would write virtBase 0.
                if (rd64(image + offset + 48) == 0 &&
                    rd32(image + offset + 60) == 0) {
                    offset += length;
                    continue;
                }
                return PA1Q_ERR_SEGMENT;
            }
            if (rd64(image + offset + 32) == 0 && rd64(image + offset + 48) != 0) {
                // File bytes past a zero vmsize: malformed, not __PAGEZERO.
                // Skipping it would zero-fill a range the header promised.
                return PA1Q_ERR_SEGMENT;
            }
            if (rd64(image + offset + 32) == 0) {
                // No bytes at all (__PAGEZERO, or a zero-size segment):
                // nothing to map or copy, so it is not stored.
                offset += length;
                continue;
            }
            if (kernel->count == PA1Q_MAX_SEGMENTS) { return PA1Q_ERR_SEGMENT; }

            segment = &kernel->segments[kernel->count++];
            segment->address = rd64(image + offset + 24);
            segment->size = rd64(image + offset + 32);
            segment->file_offset = rd64(image + offset + 40);
            segment->file_size = rd64(image + offset + 48);
            segment->protection = rd32(image + offset + 60);

            if (segment->size > PA1Q_MAX_WINDOW ||
                segment->address > ~(uint64_t)0 - segment->size ||
                segment->file_size > segment->size ||
                segment->file_offset > size ||
                segment->file_size > size - segment->file_offset) {
                return PA1Q_ERR_SEGMENT;
            }
        } else if (command == 5) { // LC_UNIXTHREAD
            if (has_entry || length != 288 || rd32(image + offset + 8) != 6 ||
                rd32(image + offset + 12) != 68) {
                return PA1Q_ERR_ENTRY;
            }
            kernel->entry = rd64(image + offset + 272);
            has_entry = 1;
        }
        offset += length;
    }

    if (offset != end || !has_entry || kernel->count == 0) { return PA1Q_ERR_COMMANDS; }

    kernel->base = ~(uint64_t)0;
    {
        int executable = 0;

        for (uint32_t index = 0; index < kernel->count; index++) {
            struct pa1q_segment *segment = &kernel->segments[index];

            if (segment->address < kernel->base) { kernel->base = segment->address; }
            if (segment->address + segment->size > kernel->end) { kernel->end = segment->address + segment->size; }
            if (kernel->entry - segment->address < segment->file_size &&
                (segment->protection & 5) == 5) {
                executable = 1;
            }
            {
                // Overlap on 16 KiB-page-rounded ranges (arm64): two
                // segments sharing a page collide even when their exact
                // ranges are disjoint. The end saturates at ~0 instead
                // of wrapping when the last page is at the top.
                uint64_t start = segment->address & ~(uint64_t)16383;
                uint64_t end = segment->address + segment->size;

                end = end > ~(uint64_t)0 - 16383ull ? ~(uint64_t)0
                    : (end + 16383) & ~(uint64_t)16383;
                for (uint32_t other = 0; other < index; other++) {
                    const struct pa1q_segment *o = &kernel->segments[other];
                    uint64_t other_start = o->address & ~(uint64_t)16383;
                    uint64_t other_end = o->address + o->size;

                    other_end = other_end > ~(uint64_t)0 - 16383ull ? ~(uint64_t)0
                        : (other_end + 16383) & ~(uint64_t)16383;
                    if (start < other_end && other_start < end) {
                        return PA1Q_ERR_OVERLAP;
                    }
                }
            }
        }
        // XNU reads the mach header at its link address (start.s loads
        // flags via _mh_execute_header; getsegdatafromheader walks the
        // in-memory commands). The layout copies the base segment's file
        // bytes to the kernel base, so that segment must carry the header
        // from file offset 0 or the bytes there are payload, not a header.
        // Scoped to kernel-VA images: the pa1q payload Mach-O is a PIC
        // blob linked low (0x100000000) whose header page is never read
        // at its entry, and the layout rebases it the same way.
        for (uint32_t index = 0; index < kernel->count; index++) {
            const struct pa1q_segment *segment = &kernel->segments[index];

            if (kernel->base >= 0xffff000000000000ull &&
                segment->address == kernel->base && segment->file_offset != 0) {
                return PA1Q_ERR_SEGMENT;
            }
        }
        if (!executable || (kernel->entry & 3) || (kernel->base & (PA1Q_PAGE - 1))) {
            return PA1Q_ERR_ENTRY;
        }
    }
    return PA1Q_OK;
}

struct adt_state {
    uint64_t ramdisk;
    uint64_t trust;
    uint64_t memory;
    uint64_t dram_base;
    uint64_t dram_size;
    int has_ramdisk;
    int has_trust;
    int has_memory;
    int has_dram_base;
    int has_dram_size;
    int packed;
    int chosen_seen; // a second depth-1 chosen refuses (XNU reads the first)
    int mmap_seen;   // a second memory-map under chosen refuses (ditto)
};

static int adt_node(const uint8_t *data, uint64_t size, uint64_t *offset, int depth, int parent,
                    struct adt_state *state) {
    uint32_t properties;
    uint32_t children;
    const uint8_t *name = 0;
    uint32_t name_length = 0;
    uint64_t ramdisk = 0;
    uint64_t trust = 0;
    uint64_t memory = 0;
    uint64_t dram_base = 0;
    uint64_t dram_size = 0;
    int has_ramdisk = 0;
    int has_trust = 0;
    int has_memory = 0;
    int has_dram_base = 0;
    int has_dram_size = 0;
    int path;

    if (depth > 64 || size - *offset < 8) { return -1; }
    properties = rd32(data + *offset);
    children = rd32(data + *offset + 4);
    *offset += 8;
    if ((uint64_t)properties > (size - *offset) / 36) { return -1; }

    for (uint32_t index = 0; index < properties; index++) {
        const uint8_t *header;
        uint32_t length;

        if (size - *offset < 36) { return -1; }
        header = data + *offset;
        length = rd32(header + 32);
        *offset += 36;
        if (length > size - *offset) { return -1; }

        if (field_is(header, "name")) {
            if (name != 0) { return -1; }
            name = data + *offset;
            name_length = length;
        }
        if (field_is(header, "RAMDisk") || field_is(header, "PackedRAMDisk")) {
            if (field_is(header, "PackedRAMDisk")) {
                if (state->packed) { return -1; }
                state->packed = 1;
            }
            if (has_ramdisk || length != 16) { return -1; }
            has_ramdisk = 1;
            ramdisk = *offset;
        }
        if (field_is(header, "TrustCache")) {
            if (has_trust || length != 16) { return -1; }
            has_trust = 1;
            trust = *offset;
        }
        if (field_is(header, "darwinboot-memory-size")) {
            if (has_memory || length != 8) { return -1; }
            has_memory = 1;
            memory = *offset;
        }
        if (field_is(header, "dram-base")) {
            if (has_dram_base || length != 8) { return -1; }
            has_dram_base = 1;
            dram_base = *offset;
        }
        if (field_is(header, "dram-size")) {
            if (has_dram_size || length != 8) { return -1; }
            has_dram_size = 1;
            dram_size = *offset;
        }
        *offset += length;
        if ((*offset & 3) != 0) {
            uint64_t aligned = (*offset + 3) & ~(uint64_t)3;

            if (aligned > size) { return -1; }
            *offset = aligned;
        }
    }

    path = 3;
    if (depth == 0) { path = 0; }
    if (depth == 1 && parent == 0 && name != 0 && name_is(name, name_length, "chosen")) { path = 1; }
    if (depth == 2 && parent == 1 && name != 0 && name_is(name, name_length, "memory-map")) { path = 2; }

    // XNU path lookup takes the first name match, so a second chosen
    // or memory-map node's properties would be recorded and patched
    // where nothing reads them. Refuse field-carrying or not.
    if (path == 1) {
        if (state->chosen_seen) { return -1; }
        state->chosen_seen = 1;
    }
    if (path == 2) {
        if (state->mmap_seen) { return -1; }
        state->mmap_seen = 1;
    }

    if (path == 2 && has_ramdisk) {
        if (state->has_ramdisk) { return -1; }
        state->has_ramdisk = 1;
        state->ramdisk = ramdisk;
    }
    if (path == 2 && has_trust) {
        if (state->has_trust) { return -1; }
        state->has_trust = 1;
        state->trust = trust;
    }
    if (has_memory) {
        if (path != 1 || state->has_memory) { return -1; }
        state->has_memory = 1;
        state->memory = memory;
    }
    if (has_dram_base) {
        if (path != 1 || state->has_dram_base) { return -1; }
        state->has_dram_base = 1;
        state->dram_base = dram_base;
    }
    if (has_dram_size) {
        if (path != 1 || state->has_dram_size) { return -1; }
        state->has_dram_size = 1;
        state->dram_size = dram_size;
    }
    if ((uint64_t)children > (size - *offset) / 8) { return -1; }
    for (uint32_t index = 0; index < children; index++) {
        if (adt_node(data, size, offset, depth + 1, path, state) != 0) { return -1; }
    }
    return 0;
}

int pa1q_scan_adt(const uint8_t *adt, uint64_t size, struct pa1q_adt *out) {
    struct adt_state state;
    uint64_t offset = 0;

    if (adt == 0 || out == 0) { return PA1Q_ERR_ADT; }
    zero((uint8_t *)&state, sizeof(state));
    if (adt_node(adt, size, &offset, 0, 0, &state) != 0) { return PA1Q_ERR_ADT; }
    if (offset != size) { return PA1Q_ERR_ADT; }

    zero((uint8_t *)out, sizeof(*out));
    out->has_window_size = state.has_memory;
    out->window_size = state.has_memory ? rd64(adt + state.memory) : 0;
    out->window_offset = state.has_memory ? state.memory : 0;
    out->has_ramdisk = state.has_ramdisk;
    out->ramdisk_offset = state.ramdisk;
    out->has_trust = state.has_trust;
    out->trust_offset = state.trust;
    out->has_dram_base = state.has_dram_base;
    out->dram_base_offset = state.dram_base;
    out->has_dram_size = state.has_dram_size;
    out->dram_size_offset = state.dram_size;
    out->packed = state.packed;
    return PA1Q_OK;
}

// XNU builds its CPU topology from each cpu node's "reg" and matches it against
// MPIDR_EL1: ml_readprop(child, "reg") and ml_get_cpu_number() in
// osfmk/arm64/machine_routines.c, and ml_get_cpu_number_local() asserts when the
// core it runs on is not in that list. iBoot writes the tree from the core that
// is executing; a tree generated on the host names core 0, and a jump from any
// other core leaves XNU without a match. "running" and "waiting" are both seven
// letters plus NUL, so the fix is a copy in place and nothing moves.
//
// The first cpu node is used when no node names this core, and its "reg" is
// overwritten as well: from then on the running node is the core that runs.
#define PA1Q_ADT_MAX_CPUS 64

struct pa1q_cpu_slot {
    uint8_t *reg;
    uint8_t *state;
};

// XNU's topology comes from one place only: the direct children of the
// first depth-1 "cpus" node (SecureDTLookupEntry "/cpus" takes the first
// name match, then ml_parse_cpu_topology iterates its children without
// looking at device_type). A stray cpu-shaped node elsewhere, a nested
// cpu under a cluster, or a child of a second "cpus" is invisible to XNU,
// so patching it must not count as patching the topology. Both shapes are
// collected here and the caller picks: when the tree names a "cpus" node
// the XNU list wins; a tree with none (XNU asserts on lookup there, so it
// can never boot) keeps the generic device_type list the hand-built
// minimal fixtures exercise.
struct pa1q_cpu_slots {
    struct pa1q_cpu_slot generic[PA1Q_ADT_MAX_CPUS];
    uint32_t generic_count;
    struct pa1q_cpu_slot cpus[PA1Q_ADT_MAX_CPUS];
    uint32_t cpus_count;
    int cpus_seen;
};

static int cpu_walk(uint8_t *data, uint64_t size, uint64_t *offset,
                    struct pa1q_cpu_slots *slots, int depth,
                    int parent_first_cpus) {
    uint32_t properties;
    uint32_t children;
    uint8_t *reg = 0;
    uint32_t reg_length = 0;
    uint8_t *state = 0;
    uint32_t state_length = 0;
    uint8_t *type = 0;
    uint32_t type_length = 0;
    uint8_t *name = 0;
    uint32_t name_length = 0;
    int reg_seen = 0;
    int state_seen = 0;
    int type_seen = 0;
    int first_cpus = 0;

    // Same limit as the other ADT walkers: this runs on the kernel stack,
    // and a tree nested past the scan's limit must not recurse past it here.
    if (depth > 64) { return -1; }
    if (*offset > size || size - *offset < 8) { return -1; }
    properties = rd32(data + *offset);
    children = rd32(data + *offset + 4);
    *offset += 8;
    for (uint32_t index = 0; index < properties; index++) {
        uint8_t *field;
        uint32_t length;

        if (*offset > size || size - *offset < 36) { return -1; }
        field = data + *offset;
        length = rd32(field + 32);
        if ((uint64_t)length > size - *offset - 36) { return -1; }
        // A repeated handled property is corruption, not last-wins:
        // XNU reads the first name match, so patching a later
        // duplicate would write a property nothing reads.
        if (field_is(field, "name")) {
            if (name == 0) { name = field + 36; name_length = length; }
        }
        if (field_is(field, "reg")) {
            if (reg != 0 || reg_seen) { return -1; }
            reg_seen = 1;
            reg = field + 36; reg_length = length;
        }
        if (field_is(field, "state")) {
            if (state != 0 || state_seen) { return -1; }
            state_seen = 1;
            state = field + 36; state_length = length;
        }
        if (field_is(field, "device_type")) {
            if (type != 0 || type_seen) { return -1; }
            type_seen = 1;
            type = field + 36; type_length = length;
        }
        // 64-bit padding: a length near UINT32_MAX would wrap the 32-bit add
        // and desynchronize the walk from the buffer.
        *offset += 36 + (((uint64_t)length + 3) & ~3ull);
        if (*offset > size) { return -1; }
    }
    if (depth == 1 && name != 0 && name_is(name, name_length, "cpus") &&
        !slots->cpus_seen) {
        slots->cpus_seen = 1;
        first_cpus = 1;
    }
    if (parent_first_cpus) {
        // A direct child of the first "cpus": XNU treats every one as a
        // core and panics without its "reg" (ML_READPROP_MANDATORY, sizes
        // 1/2/4/8) or "state" (ml_is_boot_cpu). The in-place patch needs
        // a 4-byte reg cell (an 8-byte reg patches its low cell, which is
        // the value XNU truncates to phys_id) and room for the 8-byte
        // state string; anything else refuses instead of leaving the
        // node unpatched under a second running core.
        if (!reg_seen || (reg_length != 4 && reg_length != 8) ||
            !state_seen || state_length < 8) { return -1; }
        if (slots->cpus_count >= PA1Q_ADT_MAX_CPUS) { return -1; }
        slots->cpus[slots->cpus_count].reg = reg;
        slots->cpus[slots->cpus_count].state = state;
        slots->cpus_count++;
    }
    if (type != 0 && type_length >= 4 && type[0] == 'c' && type[1] == 'p' &&
        type[2] == 'u' && type[3] == 0 && reg_seen && reg_length == 4 &&
        state_seen && state_length == 8) {
        // Past the slot table the walk must refuse, not silently drop the
        // node: a capped count made set_boot_cpu overwrite slot 0's reg
        // when the boot core was node 65, duplicating its MPIDR.
        if (slots->generic_count >= PA1Q_ADT_MAX_CPUS) { return -1; }
        slots->generic[slots->generic_count].reg = reg;
        slots->generic[slots->generic_count].state = state;
        slots->generic_count++;
    }
    for (uint32_t index = 0; index < children; index++) {
        if (cpu_walk(data, size, offset, slots, depth + 1, first_cpus) != 0) {
            return -1;
        }
    }
    return 0;
}

static int cpu_collect(uint8_t *adt, uint64_t size,
                       struct pa1q_cpu_slot *slots, uint32_t *count) {
    struct pa1q_cpu_slots all;
    const struct pa1q_cpu_slot *chosen;
    uint64_t offset = 0;

    all.generic_count = 0;
    all.cpus_count = 0;
    all.cpus_seen = 0;
    if (cpu_walk(adt, size, &offset, &all, 0, 0) != 0 || offset != size) {
        return -1;
    }
    chosen = all.cpus_seen ? all.cpus : all.generic;
    *count = all.cpus_seen ? all.cpus_count : all.generic_count;
    for (uint32_t index = 0; index < *count; index++) {
        slots[index] = chosen[index];
    }
    return 0;
}

int pa1q_adt_set_boot_cpu(uint8_t *adt, uint64_t size, uint64_t mpidr) {
    static const uint8_t running[8] = {'r', 'u', 'n', 'n', 'i', 'n', 'g', 0};
    static const uint8_t waiting[8] = {'w', 'a', 'i', 't', 'i', 'n', 'g', 0};
    struct pa1q_cpu_slot slots[PA1Q_ADT_MAX_CPUS];
    uint32_t count = 0;
    uint32_t boot = 0;
    int found = 0;

    if (adt == 0 || size == 0) { return PA1Q_ERR_ADT; }
    mpidr &= 0x00ffffffull; // AFF2 | AFF1 | AFF0
    if (cpu_collect(adt, size, slots, &count) != 0) {
        return PA1Q_ERR_ADT;
    }
    if (count == 0) { return PA1Q_ERR_ADT; }
    for (uint32_t index = 0; index < count; index++) {
        if (rd32(slots[index].reg) == (uint32_t)mpidr) {
            boot = index;
            found = 1;
            break;
        }
    }
    if (!found) { wr32(slots[0].reg, (uint32_t)mpidr); }
    for (uint32_t index = 0; index < count; index++) {
        copy(slots[index].state, index == boot ? running : waiting, 8);
    }
    return (int)boot;
}

int pa1q_adt_cpu_count(const uint8_t *adt, uint64_t size) {
    struct pa1q_cpu_slot slots[PA1Q_ADT_MAX_CPUS];
    uint32_t count = 0;

    if (adt == 0 || size == 0) { return PA1Q_ERR_ADT; }
    if (cpu_collect((uint8_t *)adt, size, slots, &count) != 0) {
        return PA1Q_ERR_ADT;
    }
    return (int)count;
}

int pa1q_adt_set_cpu_regs(uint8_t *adt, uint64_t size, const uint32_t *regs,
                          uint32_t count) {
    struct pa1q_cpu_slot slots[PA1Q_ADT_MAX_CPUS];
    uint32_t nodes = 0;

    if (adt == 0 || size == 0) { return PA1Q_ERR_ADT; }
    if (count != 0 && regs == 0) { return PA1Q_ERR_ADT; }
    if (cpu_collect(adt, size, slots, &nodes) != 0) { return PA1Q_ERR_ADT; }
    if (count > nodes) { count = nodes; }
    for (uint32_t index = 0; index < count; index++) {
        wr32(slots[index].reg, regs[index]);
    }
    return PA1Q_OK;
}

// The live-tree patcher. Everything it needs is a property the generated tree
// already carries, so the rewrite never changes a length: the intc reg is four
// u64s, the arm-io ranges are three, "smc" and "hvc" are both three letters.
struct live_soc_fix {
    const struct pa1q_adt_live_soc *live;
    int gic_ok;   // the live distributor and redistributor windows are usable
    int arm_io;   // the arm-io ranges were rewritten this pass
    int intc;
    int stride;   // the live redistributor stride had a property to go into
    int psci_chosen;
    int psci_node;
    int timebase; // a supplied timebase had a property to go into
    int seed;     // a supplied seed was validated (and written on pass 2)
    int model;    // the live root model replaced the generated one
    int write;    // 0 = validate the walk, 1 = apply it
    // pram.reg: XNU's panic path writes through this pair, so the injector
    // reads it from the tree it is about to hand over.
    int pram;
    uint64_t pram_pa;
    uint64_t pram_size;
    int chosen_seen; // a second depth-1 chosen refuses (XNU reads the first)
    int pram_seen;   // a second depth-1 pram refuses (XNU reads the first)
    int cpus_seen;   // only the first depth-1 cpus may lend timebase
    int armio_seen;  // only the first depth-1 arm-io may lend the GIC pair
    int intc_seen;   // only the first intc under it may lend the pair either
    int psci_seen;   // only the first depth-1 psci may lend the conduit
    int pram_set; // rewrite pram.reg with pram_set_pa/size on the write pass
    uint64_t pram_set_pa;
    uint64_t pram_set_size;
    uint32_t panic_embedded; // /chosen/embedded-panic-log-size, 0 when absent
};

static int live_soc_walk(uint8_t *data, uint64_t size, uint64_t *offset,
                         struct live_soc_fix *fix, int depth,
                         const uint8_t *parent, uint32_t parent_length,
                         int parent_arm_io, int parent_first_cpus) {
    uint32_t properties;
    uint32_t children;
    uint8_t *name = 0;
    uint8_t *ranges = 0;
    uint8_t *reg = 0;
    uint8_t *stride = 0;
    uint8_t *timebase = 0;
    uint8_t *method = 0;
    uint8_t *psci_method = 0;
    uint8_t *seed = 0;
    uint8_t *embedded = 0;
    uint8_t *model = 0;
    uint32_t name_length = 0;
    uint32_t ranges_length = 0;
    uint32_t reg_length = 0;
    uint32_t stride_length = 0;
    uint32_t timebase_length = 0;
    uint32_t method_length = 0;
    uint32_t psci_method_length = 0;
    uint32_t seed_length = 0;
    uint32_t embedded_length = 0;
    uint32_t model_length = 0;
    int first_armio = 0;
    int first_cpus = 0;

    // Same limit as the generic node walker: this runs on the kernel stack.
    if (depth > 64) { return -1; }
    if (*offset > size || size - *offset < 8) { return -1; }
    properties = rd32(data + *offset);
    children = rd32(data + *offset + 4);
    *offset += 8;
    for (uint32_t index = 0; index < properties; index++) {
        uint8_t *field;
        uint32_t length;

        if (*offset > size || size - *offset < 36) { return -1; }
        field = data + *offset;
        length = rd32(field + 32);
        if ((uint64_t)length > size - *offset - 36) { return -1; }
        if (field_is(field, "name")) {
            if (name != 0) { return -1; }
            name = field + 36;
            name_length = length;
        } else if (field_is(field, "ranges")) {
            if (ranges != 0) { return -1; }
            ranges = field + 36;
            ranges_length = length;
        } else if (field_is(field, "reg")) {
            if (reg != 0) { return -1; }
            reg = field + 36;
            reg_length = length;
        // Repeated handled properties refuse (like name/ranges/reg
        // above): XNU reads the first match, so last-wins patching
        // would write a property nothing reads.
        } else if (field_is(field, "redistributor-stride")) {
            if (stride != 0) { return -1; }
            stride = field + 36;
            stride_length = length;
        } else if (field_is(field, "timebase-frequency")) {
            if (timebase != 0) { return -1; }
            timebase = field + 36;
            timebase_length = length;
        } else if (field_is(field, "method")) {
            if (method != 0) { return -1; }
            method = field + 36;
            method_length = length;
        } else if (field_is(field, "psci-method")) {
            if (psci_method != 0) { return -1; }
            psci_method = field + 36;
            psci_method_length = length;
        } else if (field_is(field, "random-seed")) {
            if (seed != 0) { return -1; }
            seed = field + 36;
            seed_length = length;
        } else if (field_is(field, "model")) {
            if (model != 0) { return -1; }
            model = field + 36;
            model_length = length;
        } else if (field_is(field, "embedded-panic-log-size")) {
            if (embedded != 0) { return -1; }
            embedded = field + 36;
            embedded_length = length;
        }
        *offset += 36 + (((uint64_t)length + 3) & ~3ull);
        if (*offset > size) { return -1; }
    }
    // pe_identify_machine reads timebase-frequency only from a running
    // direct child of the first /cpus, so a stray copy elsewhere must not
    // lend the value for cpu children that carry none (or an 8-byte one
    // XNU would read as u64). Strict like the round-1 GIC latches.
    if (depth == 1 && name != 0 && name_length != 0 &&
        name_is(name, name_length, "cpus") != 0 && !fix->cpus_seen) {
        fix->cpus_seen = 1;
        first_cpus = 1;
    }
    if (parent_first_cpus && timebase != 0 && fix->live != 0 &&
        fix->live->timebase != 0) {
        if (timebase_length != 4) { return -1; }
        if (fix->write) {
            wr32(timebase, fix->live->timebase);
        }
        fix->timebase = 1;
    }
    if (name != 0 && name_length != 0 && depth == 1 &&
        name_is(name, name_length, "arm-io") != 0) {
        // XNU path lookup takes the first arm-io, so a later sibling must
        // not lend a valid pair for an unpatched first one.
        if (!fix->armio_seen) {
            fix->armio_seen = 1;
            first_armio = 1;
        }
        if (first_armio && ranges != 0 && ranges_length == 24 && fix->gic_ok &&
            fix->live != 0) {
            // The span must cover the redistributors on every machine, so it is
            // the live end, not the larger of the live and generated values:
            // the generated one names the phone's SoC. gic_ok already ruled
            // out a wrapped window, so this subtraction cannot underflow.
            uint64_t span = fix->live->gicr_base + fix->live->gicr_size -
                            fix->live->gic_base;

            if (fix->write) {
                wr64(ranges + 8, fix->live->gic_base);
                wr64(ranges + 16, span);
            }
            fix->arm_io = 1;
        }
    }
    if (name != 0 && name_length != 0 && depth == 2 && parent != 0 &&
        parent_length != 0 && name_is(parent, parent_length, "arm-io") != 0 &&
        name_is(name, name_length, "intc") != 0) {
        // The reg is relative to the arm-io range, so both must be rewritten
        // for the pair to name anything; the requirement is checked after the
        // pass, not by walk order (a tree may put intc before arm-io).
        // Only the first intc under that arm-io counts: XNU reads it, so a
        // second intc must not lend a valid reg for an unpatched first.
        int first_intc = parent_arm_io && !fix->intc_seen;

        if (first_intc) {
            fix->intc_seen = 1;
        }
        if (reg != 0 && reg_length == 32 && fix->gic_ok && fix->live != 0 &&
            first_intc) {
            // reg is relative to the arm-io range's parent base, and the range
            // above was just moved to gic_base, so the distributor offset is 0.
            if (stride != 0 && stride_length == 8 &&
                fix->live->gicr_stride != 0) {
                if (fix->write) {
                    wr64(stride, fix->live->gicr_stride);
                }
                fix->stride = 1;
            }
            if (fix->write) {
                wr64(reg + 0, 0);
                wr64(reg + 8, fix->live->gic_size);
                wr64(reg + 16, fix->live->gicr_base - fix->live->gic_base);
                wr64(reg + 24, fix->live->gicr_size);
            }
            fix->intc = 1;
        }
    }
    if (name != 0 && name_length != 0 && depth == 1 &&
        name_is(name, name_length, "chosen") != 0) {
        if (fix->chosen_seen) { return -1; }
        fix->chosen_seen = 1;
        // The newer xnu-12377 gic line reads the conduit from here; this
        // payload's ArmCpu reads /psci/method. Keep both in step. The live
        // value is at most three letters, so the length never changes.
        if (fix->live != 0 && psci_method != 0 && psci_method_length >= 4 &&
            fix->live->psci_hvc >= 0) {
            const char *text = fix->live->psci_hvc != 0 ? "hvc" : "smc";

            if (fix->write) {
                copy(psci_method, (const uint8_t *)text, 3);
                psci_method[3] = 0;
            }
            fix->psci_chosen = 1;
        }
        // pe_init maps the panic base for exactly this many bytes at
        // pram.reg[0] and maps nothing when it does not fit inside reg[1];
        // collect it on every pass so the reader below can report it.
        if (embedded != 0) {
            // pe_init dereferences the first cell whatever the length
            // (pe_init.c reads panic_region_length[0] after a successful
            // SecureDTGetProperty, size unchecked): a length of 4 or more
            // reports that cell exactly, while a shorter property reads
            // into the next property header. Refuse the shorter shapes
            // instead of reporting 0 for a value XNU would map.
            if (embedded_length < 4) { return -1; }
            fix->panic_embedded = rd32(embedded);
        }
        // The seed is the one property XNU consumes for early_random(); a
        // fixture value baked on the host would make its canary predictable.
        // A seed that was supplied but cannot be written is an error, so the
        // caller does not report a fresh seed it did not get.
        if (fix->live != 0 && fix->live->seed != 0) {
            if (seed == 0 || seed_length != 64) { return -1; }
            if (fix->write) {
                copy(seed, fix->live->seed, 64);
            }
            fix->seed = 1;
        }
    }
    if (name != 0 && name_length != 0 && depth == 1 &&
        name_is(name, name_length, "psci") != 0) {
        // XNU reads the first psci's method; a later sibling must not lend
        // the conduit for an unpatched first one.
        int first_psci = !fix->psci_seen;

        if (first_psci) {
            fix->psci_seen = 1;
        }
        // The payload's psciConduit requires length exactly 4 (UniXNU
        // ArmCpu.cpp:712-715); a longer method would be rewritten here
        // and still rejected downstream, so refuse it like the seed.
        if (first_psci && fix->live != 0 && method != 0 && method_length == 4 &&
            fix->live->psci_hvc >= 0) {
            const char *text = fix->live->psci_hvc != 0 ? "hvc" : "smc";

            if (fix->write) {
                copy(method, (const uint8_t *)text, 3);
                method[3] = 0;
            }
            fix->psci_node = 1;
        }
    }
    if (name != 0 && name_length != 0 && depth == 1 &&
        name_is(name, name_length, "pram") != 0) {
        if (fix->pram_seen) { return -1; }
        fix->pram_seen = 1;
    }
    if (name != 0 && name_length != 0 && depth == 1 &&
        name_is(name, name_length, "pram") != 0 &&
        reg != 0 && reg_length == 16) {
        // <address size> as two host-order 64-bit cells, the shape the
        // generator writes and pe_init reads.
        fix->pram_pa = rd64(reg);
        fix->pram_size = rd64(reg + 8);
        fix->pram = fix->pram_pa != 0 && fix->pram_size != 0;
        if (fix->pram_set) {
            if (fix->write) {
                wr64(reg, fix->pram_set_pa);
                wr64(reg + 8, fix->pram_set_size);
            }
            fix->pram_pa = fix->pram_set_pa;
            fix->pram_size = fix->pram_set_size;
            fix->pram = fix->pram_pa != 0 && fix->pram_size != 0;
        }
    }
    // The root model names the SoC the firmware is running on; the generated
    // one names the board. Replace it when the live tree has one that fits the
    // 32-byte property XNU reads.
    if (depth == 0 && fix->live != 0 && fix->live->model != 0) {
        if (model == 0 || model_length != 32) { return -1; }
        if (fix->write) {
            uint32_t used = 0;

            while (used < 31 && fix->live->model[used] != 0) { used++; }
            zero(model, 32);
            copy(model, (const uint8_t *)fix->live->model, used);
        }
        fix->model = 1;
    }
    if ((uint64_t)children > (size - *offset) / 8) { return -1; }
    for (uint32_t index = 0; index < children; index++) {
        if (live_soc_walk(data, size, offset, fix, depth + 1, name,
                          name_length,
                          first_armio &&
                          ranges != 0 && ranges_length == 24 &&
                          fix->gic_ok && fix->live != 0,
                          first_cpus) != 0) {
            return -1;
        }
    }
    return 0;
}

int pa1q_adt_set_live_soc(uint8_t *adt, uint64_t size,
                          const struct pa1q_adt_live_soc *live) {
    struct live_soc_fix fix;
    uint64_t offset = 0;

    if (adt == 0 || size == 0 || live == 0) { return PA1Q_ERR_ADT; }
    zero((uint8_t *)&fix, sizeof(fix));
    fix.live = live;
    // A redistributor the live tree did not place, one that starts before the
    // distributor, or a window that wraps leaves the generated pair in place:
    // a child-relative offset computed from those would describe nothing.
    // The payload's mapGic refuses a distributor under 64 KiB or a
    // redistributor window under one 128 KiB frame (ArmCpu.cpp:441);
    // below those floors the patched reg describes windows no consumer
    // will map, so they are not usable here either.
    fix.gic_ok = live->gic_base != 0 && live->gic_size >= 0x10000 &&
                 live->gic_base + live->gic_size > live->gic_base &&
                 live->gicr_size >= 0x20000 &&
                 live->gicr_base + live->gicr_size > live->gicr_base &&
                 live->gicr_base >= live->gic_base + live->gic_size;
    // First pass validates the whole tree, second applies the rewrite, so a
    // malformed tree is rejected before any byte of it has changed.
    if (live_soc_walk(adt, size, &offset, &fix, 0, 0, 0, 0, 0) != 0 || offset != size) {
        return PA1Q_ERR_ADT;
    }
    // A tree with no /chosen (or no seed in it) would otherwise report success
    // while the caller's seed was never applied.
    if (live->seed != 0 && !fix.seed) {
        return PA1Q_ERR_ADT;
    }
    // The live GIC pair was supplied, so a tree without the nodes that carry
    // it would keep the generated phone values and boot on the wrong bank.
    if (fix.gic_ok && (!fix.arm_io || !fix.intc)) {
        return PA1Q_ERR_ADT;
    }
    // A live stride with no property to land in would leave the redistributor
    // frames at the generated spacing, which is a different machine's.
    if (fix.gic_ok && live->gicr_stride != 0 && !fix.stride) {
        return PA1Q_ERR_ADT;
    }
    if (live->psci_hvc >= 0 && (!fix.psci_node || !fix.psci_chosen)) {
        return PA1Q_ERR_ADT;
    }
    if (live->timebase != 0 && !fix.timebase) {
        return PA1Q_ERR_ADT;
    }
    if (live->gic_present && !fix.gic_ok) {
        return PA1Q_ERR_ADT;
    }
    if (live->model != 0 && !fix.model) {
        return PA1Q_ERR_ADT;
    }
    offset = 0;
    fix.arm_io = fix.intc = fix.psci_chosen = fix.psci_node = 0;
    fix.timebase = fix.model = fix.stride = 0;
    fix.chosen_seen = fix.pram_seen = fix.cpus_seen = 0;
    fix.armio_seen = fix.intc_seen = fix.psci_seen = 0;
    fix.write = 1;
    if (live_soc_walk(adt, size, &offset, &fix, 0, 0, 0, 0, 0) != 0 || offset != size) {
        return PA1Q_ERR_ADT;
    }
    return PA1Q_OK;
}

int pa1q_adt_pram(const uint8_t *adt, uint64_t size, uint64_t *pa,
                  uint64_t *bytes) {
    struct live_soc_fix fix;
    uint64_t offset = 0;

    if (adt == 0 || size == 0 || pa == 0 || bytes == 0) { return PA1Q_ERR_ADT; }
    zero((uint8_t *)&fix, sizeof(fix));
    if (live_soc_walk((uint8_t *)adt, size, &offset, &fix, 0, 0, 0, 0, 0) != 0 ||
        offset != size) {
        return PA1Q_ERR_ADT;
    }
    if (!fix.pram) { return PA1Q_ERR_ADT; }
    *pa = fix.pram_pa;
    *bytes = fix.pram_size;
    return PA1Q_OK;
}

int pa1q_adt_set_pram(uint8_t *adt, uint64_t size, uint64_t pa,
                      uint64_t bytes) {
    struct live_soc_fix fix;
    uint64_t offset = 0;

    if (adt == 0 || size == 0 || pa == 0 || bytes == 0 ||
        bytes > ~0ull - pa) { return PA1Q_ERR_ADT; }
    zero((uint8_t *)&fix, sizeof(fix));
    fix.pram_set = 1;
    fix.pram_set_pa = pa;
    fix.pram_set_size = bytes;
    if (live_soc_walk(adt, size, &offset, &fix, 0, 0, 0, 0, 0) != 0 ||
        offset != size || !fix.pram) {
        return PA1Q_ERR_ADT;
    }
    offset = 0;
    zero((uint8_t *)&fix, sizeof(fix));
    fix.pram_set = 1;
    fix.pram_set_pa = pa;
    fix.pram_set_size = bytes;
    fix.write = 1;
    if (live_soc_walk(adt, size, &offset, &fix, 0, 0, 0, 0, 0) != 0 ||
        offset != size || !fix.pram ||
        fix.pram_pa != pa || fix.pram_size != bytes) {
        return PA1Q_ERR_ADT;
    }
    return PA1Q_OK;
}

int pa1q_adt_panic_embedded(const uint8_t *adt, uint64_t size,
                            uint64_t *bytes) {
    struct live_soc_fix fix;
    uint64_t offset = 0;

    if (adt == 0 || size == 0 || bytes == 0) { return PA1Q_ERR_ADT; }
    zero((uint8_t *)&fix, sizeof(fix));
    if (live_soc_walk((uint8_t *)adt, size, &offset, &fix, 0, 0, 0, 0, 0) != 0 ||
        offset != size) {
        return PA1Q_ERR_ADT;
    }
    *bytes = fix.panic_embedded;
    return PA1Q_OK;
}

static int window_size_valid(uint64_t size) {
    return size >= PA1Q_MIN_WINDOW && size <= PA1Q_MAX_WINDOW && (size & (PA1Q_BLOCK - 1)) == 0;
}

static int ranges_overlap(uint64_t start, uint64_t size, uint64_t other, uint64_t other_size) {
    return start < other + other_size && other < start + size;
}

int pa1q_choose_window(uint64_t memory_start, uint64_t memory_end, uint64_t size,
                       const struct pa1q_exclude *exclude, uint32_t count,
                       uint64_t *base) {
    uint64_t candidate;

    if (base == 0 || (exclude == 0 && count != 0)) { return PA1Q_ERR_WINDOW; }
    if (!window_size_valid(size) || memory_start >= memory_end) { return PA1Q_ERR_WINDOW; }
    if (memory_end - memory_start < size) { return PA1Q_ERR_WINDOW; }

    // The top of RAM first, then a 2 MiB step down: the exclude list is short
    // (a module, a stack, page tables), so the loop ends in a few iterations.
    candidate = (memory_end - size) & ~(PA1Q_BLOCK - 1);
    for (;;) {
        int clear = 1;
        uint64_t blocked_start = 0;

        if (candidate < memory_start) { break; }
        for (uint32_t index = 0; index < count; index++) {
            if (exclude[index].end <= exclude[index].start) { continue; }
            if (ranges_overlap(candidate, size, exclude[index].start,
                               exclude[index].end - exclude[index].start)) {
                clear = 0;
                blocked_start = exclude[index].start;
                break;
            }
        }
        if (clear) {
            *base = candidate;
            return PA1Q_OK;
        }
        // Step straight below the blocking exclusion instead of
        // one block at a time: a crafted memory map with a huge
        // span and a covering exclusion took ~10^12 iterations.
        // The next candidate must end at or below blocked_start,
        // and overlap means blocked_start < candidate + size, so
        // this strictly decreases.
        if (blocked_start < size) { break; }
        {
            uint64_t next = (blocked_start - size) & ~(PA1Q_BLOCK - 1);

            if (next >= candidate) { break; }
            candidate = next;
        }
    }
    return PA1Q_ERR_WINDOW;
}

// The claim is one pageblock-aligned range: alloc_contig_range() isolates whole
// pageblocks, and the stub page sits just above the bytes the layout writes.
uint64_t pa1q_window_need(uint64_t used) {
    if (used > ~(uint64_t)0 - PA1Q_PAGE - (PA1Q_BLOCK - 1)) {
        return 0;
    }
    return (used + PA1Q_PAGE + PA1Q_BLOCK - 1) & ~(PA1Q_BLOCK - 1);
}

// Walk [low, high) and emit the 2 MiB-aligned runs the exclusions leave. The
// exclusions come from the device tree in no particular order and may overlap,
// so they are copied and sorted by start first. Alignment is inward: a window
// must start on a block boundary and end on one, and the bytes outside the gap
// are somebody else's.
uint32_t pa1q_gaps(uint64_t low, uint64_t high,
                   const struct pa1q_exclude *exclude, uint32_t count,
                   struct pa1q_gap *gaps, uint32_t max) {
    struct pa1q_exclude sorted[PA1Q_MAX_EXCLUDE];
    uint32_t used = 0;
    uint32_t out = 0;
    uint32_t index;
    uint64_t cursor;

    if (gaps == 0 || low >= high) { return 0; }
    if (count != 0 && exclude == 0) { return 0; }
    if (count > PA1Q_MAX_EXCLUDE) { return 0; }
    for (index = 0; index < count; index++) {
        uint64_t start = exclude[index].start;
        uint64_t end = exclude[index].end;
        uint32_t at;

        if (start < low) { start = low; }
        if (end > high) { end = high; }
        if (start >= end) { continue; }
        at = used;
        while (at > 0 && sorted[at - 1].start > start) {
            sorted[at] = sorted[at - 1];
            at--;
        }
        sorted[at].start = start;
        sorted[at].end = end;
        used++;
    }

    cursor = low;
    for (index = 0; index <= used; index++) {
        uint64_t next = (index < used) ? sorted[index].start : high;
        uint64_t gap_end = next & ~(PA1Q_BLOCK - 1);
        // Aligning up a cursor within one block of 2^64 wrapped to 0 and
        // emitted a gap starting at the bottom of the address space. At
        // the top no aligned start fits, so the gap is empty: the sentinel
        // ~0 keeps the start<end test below false.
        uint64_t gap_start = cursor > ~(uint64_t)0 - (PA1Q_BLOCK - 1)
            ? ~(uint64_t)0
            : (cursor + PA1Q_BLOCK - 1) & ~(PA1Q_BLOCK - 1);

        if (gap_start < gap_end && out < max) {
            gaps[out].start = gap_start;
            gaps[out].end = gap_end;
            out++;
        }
        if (index < used && sorted[index].end > cursor) {
            cursor = sorted[index].end;
        }
    }
    return out;
}

// Everything pa1q_layout() decides before it writes a byte. It is shared with
// pa1q_layout_check() so the injector can size the window from the Mach-O
// header alone: the 19 MB image and the layout scratch are unmovable pages, and
// taking them before the window is claimed fragments the free block the claim
// needs.
struct pa1q_placement {
    struct pa1q_kernel kernel;
    struct pa1q_adt declarations;
    uint64_t window_size;
    uint64_t phys_base;
    uint64_t args;
    uint64_t tree;
    uint64_t ramdisk_address;
    uint64_t ramdisk_bytes;
    uint64_t trust_address;
    uint64_t used;
};

static int layout_prepare(const uint8_t *image, uint64_t image_size,
                          const uint8_t *adt, uint64_t adt_size,
                          uint64_t ramdisk_size, uint64_t trust_size,
                          uint64_t window_size, uint64_t window_base,
                          struct pa1q_placement *placement) {
    struct pa1q_kernel *kernel = &placement->kernel;
    struct pa1q_adt *declarations = &placement->declarations;
    uint64_t offset;
    uint64_t phys_base;
    uint64_t args;
    uint64_t tree;
    uint64_t ramdisk_address;
    uint64_t ramdisk_bytes;
    uint64_t trust_address;
    uint64_t used;
    int status;

    // boot_args carries the tree length in a uint32_t (deviceTreeLength), so
    // a tree past 4 GiB would be handed to XNU truncated. Refuse it before
    // the scan walks a claimed length the caller may not have backed.
    if (adt_size > 0xffffffffull) { return PA1Q_ERR_SPACE; }
    status = pa1q_parse_kernel(image, image_size, kernel);
    if (status != PA1Q_OK) { return status; }
    status = pa1q_scan_adt(adt, adt_size, declarations);
    if (status != PA1Q_OK) { return status; }

    if (window_size == 0) {
        window_size = declarations->has_window_size ? declarations->window_size : PA1Q_DEFAULT_WINDOW;
    }
    if (!window_size_valid(window_size)) { return PA1Q_ERR_WINDOW; }
    // XNU's bootstrap page tables (start.s, create_l2_block_entries) map the
    // kernel with 2 MiB block entries. A block entry carries only the physical
    // address above bit 20; the low 21 bits of the virtual address are the
    // offset inside the block. virtBase (kernel.base) and physBase must
    // therefore have the same low 21 bits, or the KVA mapping lands the kernel
    // `offset` bytes away from the bytes this layout wrote. iBoot loads at a
    // congruent address; the injector's window is only 2 MiB aligned, so put
    // physBase `offset` bytes into it. The padding below the kernel is unused.
    if ((window_base & (PA1Q_BLOCK - 1)) != 0 ||
        window_base > ~(uint64_t)0 - window_size) {
        return PA1Q_ERR_WINDOW;
    }
    offset = kernel->base & (PA1Q_BLOCK - 1);
    // XNU switches to 16 KiB pages when memSize (window_size - offset)
    // exceeds 1 GiB, and rounds memSize to that page. The parser accepts
    // any 4 KiB-aligned base, so a base whose offset is not 16 KiB-aligned
    // would hand XNU a memSize it truncates; refuse it here instead.
    if ((window_size - offset > (1ull << 30)) && (offset & 16383)) {
        return PA1Q_ERR_SPACE;
    }
    // virtBase + memSize must not wrap either: XNU derives its memory ends
    // from that sum, so a base within memSize of 2^64 would wrap to a small
    // identity. This subsumes the DeviceTree VA guard below for any tree
    // that fits the window (its end is inside memSize by construction).
    if (kernel->base > ~(uint64_t)0 - (window_size - offset)) {
        return PA1Q_ERR_SPACE;
    }
    phys_base = window_base + offset;
    // align_up() below must not wrap: each of these is placed by adding to the
    // one before it, and a wrapped length would pass the `used` check and then
    // copy past the window.
    if (ramdisk_size > window_size || trust_size > window_size) {
        return PA1Q_ERR_SPACE;
    }
    // The ADT names the window DarwinBoot would hand over. The late load may
    // shrink it to the largest hole in the live memory map, never grow it: a
    // tree that promised less than the kernel gets is as wrong as one that
    // promised more. The copy in the window is patched to the actual size below.
    if (declarations->has_window_size && window_size > declarations->window_size) {
        return PA1Q_ERR_WINDOW;
    }

    // The caller and the tree must agree about the ramdisk, the trust cache and the
    // DRAM pair, exactly as the UEFI loader requires.
    if (ramdisk_size != 0) {
        if (!declarations->has_ramdisk) { return PA1Q_ERR_ADT; }
    } else if (declarations->has_ramdisk) {
        return PA1Q_ERR_ADT;
    }
    if (trust_size != 0) {
        if (!declarations->has_trust) { return PA1Q_ERR_ADT; }
    } else if (declarations->has_trust) {
        return PA1Q_ERR_ADT;
    }
    // XNU panics without the pair (arm_init.c:578-584), so both absent is
    // as unusable as half a pair: refuse here instead of handing over a
    // tree the kernel dies on before VM init.
    if (!declarations->has_dram_base || !declarations->has_dram_size) { return PA1Q_ERR_ADT; }
    if (declarations->packed) { return PA1Q_ERR_ADT; } // dense ramdisks only, for now

    // The aggregate span, not each segment, is what the copy below adds to
    // phys_base. A crafted image with one segment at 0 and one near the top
    // wraps the sum and copies before the window; reject the span itself.
    if (kernel->end - kernel->base > window_size - offset) {
        return PA1Q_ERR_SPACE;
    }
    args = align_up(phys_base + (kernel->end - kernel->base), 16384);
    tree = args + PA1Q_PAGE;
    ramdisk_address = align_up(tree + adt_size, PA1Q_PAGE);
    ramdisk_bytes = align_up(ramdisk_size, PA1Q_PAGE);
    trust_address = ramdisk_address + ramdisk_bytes;
    // A sum above wrapped past 2^64 breaks the chain's order; the used check
    // below subtracts window_base and could wrap back to a small pass.
    if (args < phys_base || tree < args || ramdisk_address < tree ||
        trust_address < ramdisk_address) {
        return PA1Q_ERR_SPACE;
    }
    used = align_up(trust_address + trust_size, 16384) - window_base;
    if (used > window_size - PA1Q_BLOCK) { return PA1Q_ERR_SPACE; }
    // boot_args' DeviceTree is kernel->base + (tree - phys_base). A crafted
    // base near 2^64 wraps that VA small while every physical placement
    // above still fits the window; refuse the unrepresentable VA here so
    // pa1q_layout and pa1q_layout_check agree. The end of the tree must
    // fit too: a start that fits but a VA+adt_size that wraps would hand
    // XNU a length running past the top of the address space.
    if (kernel->base > ~(uint64_t)0 - (tree - phys_base) - adt_size) {
        return PA1Q_ERR_SPACE;
    }

    placement->window_size = window_size;
    placement->phys_base = phys_base;
    placement->args = args;
    placement->tree = tree;
    placement->ramdisk_address = ramdisk_address;
    placement->ramdisk_bytes = ramdisk_bytes;
    placement->trust_address = trust_address;
    placement->used = used;
    return PA1Q_OK;
}

// Validate the inputs and report the bytes the layout will write, without
// writing them. The injector calls this with only the Mach-O header in memory,
// so the image is still in the loader's buffer when the window is claimed.
int pa1q_layout_check(const uint8_t *image, uint64_t image_size,
                      const uint8_t *adt, uint64_t adt_size,
                      uint64_t ramdisk_size, uint64_t trust_size,
                      uint64_t window_size, uint64_t window_base,
                      uint64_t *used, uint64_t *phys_base) {
    struct pa1q_placement placement;
    int status;

    if (used == 0) { return PA1Q_ERR_WINDOW; }
    status = layout_prepare(image, image_size, adt, adt_size, ramdisk_size,
                            trust_size, window_size, window_base, &placement);
    if (status != PA1Q_OK) { return status; }
    *used = placement.used;
    if (phys_base != 0) { *phys_base = placement.phys_base; }
    return PA1Q_OK;
}

int pa1q_layout(const uint8_t *image, uint64_t image_size,
                const uint8_t *adt, uint64_t adt_size,
                const uint8_t *ramdisk, uint64_t ramdisk_size,
                const uint8_t *trust, uint64_t trust_size,
                uint64_t window_base, uint64_t window_size,
                const uint64_t video[6], const char *command_line,
                uint8_t *window, struct pa1q_window *out) {
    struct pa1q_placement placement;
    struct pa1q_kernel *kernel = &placement.kernel;
    struct pa1q_adt *declarations = &placement.declarations;
    uint64_t offset;
    uint8_t *args_bytes;
    uint8_t *tree_bytes;
    int status;

    if (window == 0 || out == 0 || video == 0) { return PA1Q_ERR_WINDOW; }
    if ((ramdisk != 0) != (ramdisk_size != 0)) { return PA1Q_ERR_ADT; }
    if ((trust != 0) != (trust_size != 0)) { return PA1Q_ERR_ADT; }
    // boot_args' commandLine field holds 1023 chars plus the NUL. The loader
    // refuses longer strings, but a direct insmod bypasses it; refuse here
    // too instead of silently booting XNU on a mid-token truncated string.
    if (command_line != 0) {
        uint64_t length = 0;

        while (command_line[length] != 0) {
            length++;
            if (length > 1023) { return PA1Q_ERR_TRUNCATED; }
        }
    }
    status = layout_prepare(image, image_size, adt, adt_size, ramdisk_size,
                            trust_size, window_size, window_base, &placement);
    if (status != PA1Q_OK) { return status; }
    window_size = placement.window_size;
    offset = kernel->base & (PA1Q_BLOCK - 1);

    zero(window, placement.used);

    for (uint32_t index = 0; index < kernel->count; index++) {
        const struct pa1q_segment *segment = &kernel->segments[index];

        copy(window + offset + (segment->address - kernel->base),
             image + segment->file_offset, segment->file_size);
    }

    args_bytes = window + (placement.args - window_base);
    wr16(args_bytes + 0x00, 2); // Revision
    wr16(args_bytes + 0x02, 2); // Version
    wr64(args_bytes + 0x08, kernel->base);
    wr64(args_bytes + 0x10, placement.phys_base);
    wr64(args_bytes + 0x18, window_size - offset);
    wr64(args_bytes + 0x20, window_base + placement.used);
    for (int index = 0; index < 6; index++) {
        wr64(args_bytes + 0x28 + index * 8, video[index]);
    }
    wr64(args_bytes + 0x60, kernel->base + (placement.tree - placement.phys_base)); // DeviceTree, virtual
    wr32(args_bytes + 0x68, (uint32_t)adt_size);
    {
        uint64_t index = 0;

        if (command_line != 0) {
            for (; command_line[index] != 0; index++) {
                args_bytes[0x6c + index] = (uint8_t)command_line[index];
            }
        }
        args_bytes[0x6c + index] = 0;
    }
    wr64(args_bytes + 0x478, window_size);

    tree_bytes = window + (placement.tree - window_base);
    copy(tree_bytes, adt, adt_size);

    if (declarations->has_dram_base) {
        wr64(tree_bytes + declarations->dram_base_offset, window_base);
    }
    if (declarations->has_dram_size) {
        wr64(tree_bytes + declarations->dram_size_offset, window_size);
    }
    if (declarations->has_window_size) {
        // The tree's own size field follows the actual window, so a consumer
        // that reads it instead of chosen/dram-size sees the same memory.
        wr64(tree_bytes + declarations->window_offset, window_size);
    }
    if (ramdisk_size != 0) {
        wr64(tree_bytes + declarations->ramdisk_offset, placement.ramdisk_address);
        wr64(tree_bytes + declarations->ramdisk_offset + 8, placement.ramdisk_bytes);
        copy(window + (placement.ramdisk_address - window_base), ramdisk, ramdisk_size);
    }
    if (trust_size != 0) {
        wr64(tree_bytes + declarations->trust_offset, placement.trust_address);
        wr64(tree_bytes + declarations->trust_offset + 8, trust_size);
        copy(window + (placement.trust_address - window_base), trust, trust_size);
    }

    out->physical_base = window_base;
    out->window_size = window_size;
    out->phys_base = placement.phys_base;
    out->link_base = kernel->base;
    out->args = placement.args;
    out->tree = placement.tree;
    out->tree_size = adt_size;
    out->ramdisk = ramdisk_size != 0 ? placement.ramdisk_address : 0;
    out->ramdisk_size = ramdisk_size != 0 ? placement.ramdisk_bytes : 0;
    out->trust = trust_size != 0 ? placement.trust_address : 0;
    out->trust_size = trust_size;
    out->used = placement.used;
    out->entry = placement.phys_base + (kernel->entry - kernel->base);
    out->device_tree = kernel->base + (placement.tree - placement.phys_base);
    return PA1Q_OK;
}
