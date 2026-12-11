// The pa1q window: the bytes an injector puts in RAM, and the boot_args XNU reads.
//
// This is the layout Pagani's UEFI loader (DarwinBoot.c) produces, and the one the
// bare-metal track must reproduce without UEFI:
//
//   window base ─┬─ (padding: virtBase's low 2 MiB bits, unused)
//                ├─ kernel segments, each at physBase + (vmaddr - kernel base)
//                ├─ boot_args          (16 KiB aligned after the last segment)
//                ├─ ADT / device tree  (one page after the args)
//                ├─ ramdisk            (page aligned)
//                └─ trust cache
//
// The code is freestanding: no libc, no globals, no allocation. The injector calls
// pa1q_layout() on the window it has already claimed; the host test calls the same
// function on a malloc'd buffer.
#ifndef PA1Q_WINDOW_H
#define PA1Q_WINDOW_H

#ifdef __KERNEL__
#include <linux/types.h>
#else
#include <stdint.h>
#endif

#define PA1Q_BOOT_ARGS_SIZE 0x480
#define PA1Q_PAGE           4096u
#define PA1Q_BLOCK          (2ull * 1024u * 1024u)
#define PA1Q_DEFAULT_WINDOW 0x10000000ull // 256 MiB, DarwinBoot's default
// The ADT declares the window DarwinBoot would use; the late load may shrink it
// to the largest hole in the live memory map. The layout's own check (the image
// must fit with a block to spare) is the real floor.
#define PA1Q_MIN_WINDOW     0x1000000ull  // 16 MiB
#define PA1Q_MAX_WINDOW     0x200000000ull
#define PA1Q_MAX_SEGMENTS   64
#define PA1Q_MAX_EXCLUDE    128

struct pa1q_segment {
    uint64_t address;
    uint64_t size;
    uint64_t file_offset;
    uint64_t file_size;
    uint32_t protection;
};

struct pa1q_kernel {
    struct pa1q_segment segments[PA1Q_MAX_SEGMENTS];
    uint32_t count;
    uint64_t base;  // lowest vmaddr
    uint64_t end;   // highest vmaddr + vmsize
    uint64_t entry; // virtual entry point
};

// Where the ADT expects the loader to write a physical address and a length.
struct pa1q_adt {
    int has_window_size;
    uint64_t window_size;
    uint64_t window_offset; // where the size value sits in the tree
    int has_ramdisk;
    uint64_t ramdisk_offset; // into the ADT
    int has_trust;
    uint64_t trust_offset;
    int has_dram_base;
    uint64_t dram_base_offset;
    int has_dram_size;
    uint64_t dram_size_offset;
    int packed; // the ramdisk is DBRDISK1-packed (not expanded here)
};

struct pa1q_window {
    uint64_t physical_base; // the 2 MiB-aligned container the injector claimed
    uint64_t window_size;
    uint64_t phys_base;     // kernel physical base (boot_args physBase)
    uint64_t link_base;     // the kernel's lowest vmaddr (boot_args virtBase)
    uint64_t args;
    uint64_t tree;
    uint64_t tree_size;
    uint64_t ramdisk;
    uint64_t ramdisk_size;
    uint64_t trust;
    uint64_t trust_size;
    uint64_t used;
    uint64_t entry;         // physical entry
    uint64_t device_tree;   // the virtual address boot_args carries
};

// Negative on failure; the value names the first check that failed.
enum {
    PA1Q_OK = 0,
    PA1Q_ERR_TRUNCATED = -1,
    PA1Q_ERR_NOT_MACHO = -2,
    PA1Q_ERR_COMMANDS = -3,
    PA1Q_ERR_SEGMENT = -4,
    PA1Q_ERR_ENTRY = -5,
    PA1Q_ERR_OVERLAP = -6,
    PA1Q_ERR_WINDOW = -7,
    PA1Q_ERR_ADT = -8,
    PA1Q_ERR_SPACE = -9,
};

// A physical range the window must not cover: the caller's own code, stack and
// page tables are the ones that matter (the window overwrites everything else).
struct pa1q_exclude {
    uint64_t start;
    uint64_t end; // exclusive
};

int pa1q_parse_kernel(const uint8_t *image, uint64_t size, struct pa1q_kernel *kernel);
int pa1q_scan_adt(const uint8_t *adt, uint64_t size, struct pa1q_adt *out);

// Point the tree's running CPU at the core that is executing, so XNU's
// ml_get_cpu_number() finds MPIDR_EL1 in the topology the tree describes. The
// state strings keep their length, so the buffer does not move. Returns the
// index of the node marked "running", or PA1Q_ERR_ADT when the tree has no cpu
// node. Call it on the copy that is about to become boot_args' tree.
int pa1q_adt_set_boot_cpu(uint8_t *adt, uint64_t size, uint64_t mpidr);

// Write the cpu nodes' "reg" values from the live tree. A host-generated tree
// numbers the cores 0..N-1; the firmware names them by affinity (0x0, 0x100,
// 0x10000, ...), and XNU starts a secondary by the value it finds here. Sets
// the first `count` nodes in tree order and leaves the rest alone, so a live
// list shorter than the tree still gives a consistent tree.
int pa1q_adt_set_cpu_regs(uint8_t *adt, uint64_t size, const uint32_t *regs,
                          uint32_t count);

// Number of cpu nodes the tree describes, or PA1Q_ERR_ADT. The injector uses
// it to refuse a live list whose length differs: a short list patches the
// first nodes and leaves the rest naming cores that do not exist.
int pa1q_adt_cpu_count(const uint8_t *adt, uint64_t size);

// The platform values the injector reads from the live device tree before it
// builds boot_args. A tree generated on the host carries the host's numbers;
// the firmware's tree is the only authority for where this machine's GIC sits,
// how fast its counter ticks, and which conduit PSCI uses.
struct pa1q_adt_live_soc {
    uint64_t gic_base;
    uint64_t gic_size;
    uint64_t gicr_base;
    uint64_t gicr_size;
    uint64_t gicr_stride;
    uint32_t timebase;
    // The live tree has an arm,gic-v3 node. When that node exists but its
    // windows are unusable, the generated phone values are not this machine's
    // and the injector refuses instead of booting on a dead GIC.
    int gic_present;
    int psci_hvc; // 1 = "hvc", 0 = "smc", -1 = leave the tree's value;
                  // rewrites both /psci/method and /chosen/psci-method
    // 64 bytes to replace /chosen/random-seed, or 0 to leave the generated
    // seed alone. XNU feeds this to early_random(), so the injector draws it
    // from the running kernel instead of shipping the host fixture.
    const uint8_t *seed;
    // The live root model, or 0 to keep the generated one. The generated
    // property is sized to XNU's 32-byte buffer, so this replaces it in place.
    const char *model;
};

// Rewrite the arm-io span, the intc reg/stride, every cpu's timebase and the
// psci method from `live`. The generated tree must carry every property a
// supplied field needs: a seed, model, timebase, PSCI pair or usable GIC that
// has nowhere to go is PA1Q_ERR_ADT, not a partial patch.
int pa1q_adt_set_live_soc(uint8_t *adt, uint64_t size,
                          const struct pa1q_adt_live_soc *live);

// Read the generated tree's pram.reg: the address and length XNU's panic path
// writes to. A tree the handoff cannot name there is unusable.
int pa1q_adt_pram(const uint8_t *adt, uint64_t size, uint64_t *pa,
                  uint64_t *bytes);

// Point pram.reg at another region, in place. The generated tree is built on
// the host, which cannot name a region the phone's firmware allocates at
// boot (ramoops): the injector rewrites the pair with the runtime address
// before the jump, and a tree with no pram.reg to rewrite is PA1Q_ERR_ADT.
int pa1q_adt_set_pram(uint8_t *adt, uint64_t size, uint64_t pa,
                      uint64_t bytes);

// Read /chosen/embedded-panic-log-size: the byte count pe_init maps at
// pram.reg[0]. Zero when the tree carries no such property. XNU maps no
// panic base when the value is below its panic header or past pram.reg[1],
// so the handoff refuses those trees before the jump instead of letting
// the panic save spin on a null base until the watchdog.
int pa1q_adt_panic_embedded(const uint8_t *adt, uint64_t size,
                            uint64_t *bytes);

// Pick the highest 2 MiB-aligned window of `size` bytes below `memory_end` that
// does not intersect any exclude range. The late load has no memory manager to
// ask: this is how the injector stays out of its own way.
int pa1q_choose_window(uint64_t memory_start, uint64_t memory_end, uint64_t size,
                       const struct pa1q_exclude *exclude, uint32_t count,
                       uint64_t *base);

// A 2 MiB-aligned run of RAM that no exclusion covers.
struct pa1q_gap {
    uint64_t start;
    uint64_t end; // exclusive, 2 MiB aligned
};

// Split [low, high) into the runs between the exclusions, aligned inward to
// whole 2 MiB blocks. The late load uses this instead of pa1q_choose_window():
// a phone's /memory is not one range, and the reserved-memory children (the
// trusted-UI VM, the splash carveout) sit inside it. Returns how many gaps were
// written, at most `max`, in ascending address order.
uint32_t pa1q_gaps(uint64_t low, uint64_t high,
                   const struct pa1q_exclude *exclude, uint32_t count,
                   struct pa1q_gap *gaps, uint32_t max);

int pa1q_layout(const uint8_t *image, uint64_t image_size,
                const uint8_t *adt, uint64_t adt_size,
                const uint8_t *ramdisk, uint64_t ramdisk_size,
                const uint8_t *trust, uint64_t trust_size,
                uint64_t window_base, uint64_t window_size,
                const uint64_t video[6], const char *command_line,
                uint8_t *window, struct pa1q_window *out);

// Validate everything pa1q_layout() would validate, and report the number of
// bytes it will write, without writing them. The injector calls this with only
// the Mach-O header in memory, so the image's own pages cannot fragment the
// range it is about to claim. Returns PA1Q_OK, or the first failing check.
int pa1q_layout_check(const uint8_t *image, uint64_t image_size,
                      const uint8_t *adt, uint64_t adt_size,
                      uint64_t ramdisk_size, uint64_t trust_size,
                      uint64_t window_size, uint64_t window_base,
                      uint64_t *used, uint64_t *phys_base);

// The bytes an injector must claim for a layout that writes `used` bytes:
// rounded up to whole 2 MiB pageblocks, with one page above the layout for the
// stub. alloc_contig_range() isolates whole pageblocks, so a claim rounded to
// 16 KiB would make the last pageblock's tail part of the isolation without
// being part of the range the injector checked. Returns 0 if `used` cannot be
// represented.
uint64_t pa1q_window_need(uint64_t used);

#endif
