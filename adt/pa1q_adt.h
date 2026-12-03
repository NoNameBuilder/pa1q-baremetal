// The pa1q Apple device tree.
//
// This is the same tree shape the OnePlus 13T booted with (SM8750, Pagani's
// DarwinBoot): one boot CPU, GICv3, the architecture timer, a Chosen node with
// the 64-byte seed, the volatile NVRAM bank, the DRAM/window placeholders the
// window writer fills, and the optional ramdisk and trust-cache pairs.
//
// Panel, touch and UFS are not DT-driven in the SM8750 XNU layer; those drivers
// address the SoC through their own tables, which is why the 13T tree has no
// nodes for them and still reached the display and touch bring-up.
#ifndef PA1Q_ADT_TREE_H
#define PA1Q_ADT_TREE_H

#include <stdint.h>

// SM8750: the same numbers the 13T's live.dtb exports for this SoC.
#define PA1Q_GIC_BASE 0x16000000ull
#define PA1Q_GIC_SIZE 0x00010000ull
#define PA1Q_GICR_BASE 0x16080000ull
#define PA1Q_GICR_SIZE 0x00200000ull
#define PA1Q_GICR_STRIDE 0x00040000ull
#define PA1Q_TIMEBASE 19200000u
#define PA1Q_NVRAM_BYTES 8192u
// XNU parses the bank with the size property, so both records move together.
// Each CHRP header stores its length in 16-byte units, so the size must be a
// multiple of 16; below 4 KiB the three headers would crowd the bank.
#define PA1Q_NVRAM_MIN 4096u
#define PA1Q_SEED_BYTES 64u

// Where the SoC's interrupt controller and timer live, and whether the tree
// carries a PSCI node. The defaults are the phone's; a host run can point the
// same tree shape at a machine that has a model for the addresses.
struct pa1q_adt_soc {
    uint64_t gic_base;
    uint64_t gic_size;
    uint64_t gicr_base;
    uint64_t gicr_size;
    uint64_t gicr_stride;
    uint32_t timebase;
    const char *cpu_compatible;  // default "arm,armv8"
    uint32_t clock;              // per-CPU clock-frequency, 0 omits it
    uint64_t arm_io_size;        // arm-io ranges span
    int redistributor_stride;    // emit intc/redistributor-stride
    // The conduit both /psci/method and /chosen/psci-method carry:
    // 0 = "smc", 1 = "hvc".
    int psci_hvc;
};

struct pa1q_adt_params {
    // The window the injector hands XNU. Must be 2 MiB aligned, 256 MiB..8 GiB.
    uint64_t memory_size;
    // 64 bytes from the kernel CSPRNG before Linux goes away.
    const uint8_t *random_seed;
    int trust_cache;
    int ramdisk;
    // 0 means one boot CPU. The phone has eight; a count above 1 marks cpu0
    // "running" and the rest "waiting", the split XNU's arm64 platform reads.
    uint32_t cpu_count;
    // Defaults: "Samsung Galaxy S25 (SM-S931B)" and "SM-S931B".
    const char *model;
    const char *product;
    // Physical region for XNU's embedded panic log, and its size. Zero leaves
    // the pram node out, which is what the shipping tree does; a real address
    // lets a failing boot leave its panic text where the next boot can read it.
    uint64_t panic_log;
    uint64_t panic_log_size;
    // 0 keeps the phone's numbers (pa1q_adt_default_soc()).
    const struct pa1q_adt_soc *soc;
    // The host fixtures below are zero by default, which keeps the phone tree
    // byte for byte. A guest on a machine whose RAM is not inside the phone's
    // window, or whose boot contract is not DarwinBoot's, fills them in.
    const char *compatible;  // single root compatible string; 0 = samsung,pa1q
    uint32_t nvram_size;     // chosen/nvram-bank-size; 0 = PA1Q_NVRAM_BYTES
    // Emit a zero-byte bank on purpose: IONVRAM::initImageFormat panics after
    // boot_progress_start, which is how the harness proves the panic channels.
    // The default nvram_size of 0 still means "the phone's bank".
    int nvram_empty;
    uint64_t dram_base;      // chosen/dram-base; 0 = the phone's placeholder
    uint64_t dram_size;      // chosen/dram-size; 0 = the phone's placeholder
    int vmm_present;         // defaults/vmm-present instead of sleep-disabled
    const char *product_model; // product/model; 0 = the product name
};

const struct pa1q_adt_soc *pa1q_adt_default_soc(void);
const struct pa1q_adt_soc *pa1q_adt_qemu_soc(void);

// Encode into buffer[0..size). Returns 0 and sets *written, or -1 (invalid
// parameters or the buffer is too small).
int pa1q_adt_build(uint8_t *buffer, uint64_t size,
                   const struct pa1q_adt_params *params, uint64_t *written);

#endif
