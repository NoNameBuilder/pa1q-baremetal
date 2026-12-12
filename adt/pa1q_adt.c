// The pa1q Apple device tree. See pa1q_adt.h.
#include "pa1q_adt.h"

#include "adt.h"

#include <stdio.h>
#include <string.h>

static const char default_model[] = "Samsung Galaxy S25 (SM-S931B)";
static const char default_product[] = "SM-S931B";


static void zero_bytes(uint8_t *at, uint64_t length) {
    for (uint64_t index = 0; index < length; index++) { at[index] = 0; }
}

static void write_u16(uint8_t *at, uint16_t value) {
    at[0] = (uint8_t)value;
    at[1] = (uint8_t)(value >> 8);
}

static void write_u32(uint8_t *at, uint32_t value) {
    at[0] = (uint8_t)value;
    at[1] = (uint8_t)(value >> 8);
    at[2] = (uint8_t)(value >> 16);
    at[3] = (uint8_t)(value >> 24);
}

static int padded_string(struct adt_builder *tree, const char *name,
                         const char *value, uint32_t size) {
    char text[32];

    // No size/length guards here: the only callers pass the literals 32/16
    // with values the builder's own length check already refused overlong.
    zero_bytes((uint8_t *)text, sizeof(text));
    memcpy(text, value, strlen(value));
    return adt_prop(tree, name, text, size);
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
    write_u16(at + 2, (uint16_t)(size / 16));
    for (uint32_t index = 0; name[index] != 0; index++) {
        at[4 + index] = (uint8_t)name[index];
    }
    for (uint32_t index = 0; index < 16; index++) { checksum += at[index]; }
    while (checksum > 255) { checksum = (checksum & 255) + (checksum >> 8); }
    at[1] = (uint8_t)checksum;
}

static int nvram_bank(uint8_t *bank, uint32_t size) {
    // Each CHRP header stores its length in 16-byte units, so a bank that is
    // not a multiple of 16 would be described as shorter than it is.
    if (size < PA1Q_NVRAM_MIN || size > PA1Q_NVRAM_BYTES || (size & 15u) != 0) {
        return -1;
    }
    zero_bytes(bank, size);
    nvram_header(bank, 32, "nvram");
    nvram_header(bank + 32, 2064, "common");
    nvram_header(bank + 2096, size - 2096, "free");
    write_u32(bank + 16, adler32(bank + 20, size - 20));
    return 0;
}

static int memory_size_valid(uint64_t size) {
    return size >= 0x10000000ull && size <= 0x200000000ull &&
           (size & 0x1fffffull) == 0;
}

static int chosen(struct adt_builder *tree, const struct pa1q_adt_params *params,
                  const uint8_t *bank, uint32_t nvram_size, int psci_hvc) {
    static const uint8_t empty_pair[16] = { 0 };

    if (adt_begin(tree, "chosen") != 0) { return -1; }
    if (adt_prop(tree, "random-seed", params->random_seed, PA1Q_SEED_BYTES) != 0) { return -1; }
    // Do not emit unique-chip-id/chip-id here. With both present at the exact
    // IOPlatformExpert lengths, this payload stops right after NVRAM
    // unserialize; host tests pass and only the gate shows it. Revisit only
    // with a live per-unit value and a full boot to prove it.
    if (adt_u32(tree, "nvram-bank-size", nvram_size) != 0) { return -1; }
    if (adt_u32(tree, "nvram-bank-count", 1) != 0) { return -1; }
    if (adt_u32(tree, "nvram-current-bank", 0) != 0) { return -1; }
    if (adt_prop(tree, "nvram-proxy-data", bank, nvram_size) != 0) { return -1; }
    if (adt_string(tree, "osenvironment", "main") != 0) { return -1; }
    if (adt_string(tree, "crypto-hash-method", "sha2-384") != 0) { return -1; }
    // Two readers, two homes: this payload's ArmCpu reads /psci/method, and
    // the newer xnu-12377 gic_v3_irq line reads /chosen/psci-method. Emit the
    // conduit in both so either payload sees the live value.
    if (adt_string(tree, "psci-method", psci_hvc ? "hvc" : "smc") != 0) { return -1; }
    if (adt_u64(tree, "dram-base", params->dram_base) != 0) { return -1; }
    if (adt_u64(tree, "dram-size", params->dram_size) != 0) { return -1; }
    if (adt_u64(tree, "darwinboot-memory-size", params->memory_size) != 0) { return -1; }
    if (params->panic_log) {
        if (adt_u32(tree, "embedded-panic-log-size",
                    (uint32_t)params->panic_log_size) != 0) { return -1; }
    }

    // AppleImage4 expects the container even when it carries nothing.
    if (adt_begin(tree, "memory-map") != 0) { return -1; }
    if (params->trust_cache) {
        if (adt_prop(tree, "TrustCache", empty_pair, sizeof(empty_pair)) != 0) { return -1; }
    }
    if (params->ramdisk) {
        if (adt_prop(tree, "RAMDisk", empty_pair, sizeof(empty_pair)) != 0) { return -1; }
    }
    if (adt_end(tree) != 0) { return -1; }

    if (adt_begin(tree, "manifest-properties") != 0) { return -1; }
    if (adt_end(tree) != 0) { return -1; }

    return adt_end(tree);
}

static const struct pa1q_adt_soc phone_soc = {
    PA1Q_GIC_BASE, PA1Q_GIC_SIZE, PA1Q_GICR_BASE, PA1Q_GICR_SIZE,
    PA1Q_GICR_STRIDE, PA1Q_TIMEBASE, "arm,armv8",
    0, 0x00280000ull, 1, 0,
};

// QEMU virt's own numbers, from its `-machine virt,dumpdtb=`. The node shape is
// still the phone's; only the interrupt controller, timer and PSCI conduit move,
// so a host boot exercises the platform the phone will run. The injector rewrites
// these from the live tree at load, so they are only the fallback a dry run and
// the host tool see.
static const struct pa1q_adt_soc qemu_soc = {
    0x08000000ull, 0x00010000ull, 0x080a0000ull, 0x00f60000ull,
    0x00020000ull, 62500000u, "arm,cortex-a710",
    1000000000u, 0x04000000ull, 0, 0,
};

const struct pa1q_adt_soc *pa1q_adt_default_soc(void) {
    return &phone_soc;
}

const struct pa1q_adt_soc *pa1q_adt_qemu_soc(void) {
    return &qemu_soc;
}

static int soc_valid(const struct pa1q_adt_soc *soc, uint32_t cpu_count) {
    uint64_t gic_end;
    uint64_t gicr_end;
    uint64_t span_end;

    // A caller-supplied SoC is trusted for its numbers, not for arithmetic:
    // a wrapped end or a redistributor below the distributor encoded a
    // nonsense offset into intc/reg and still built a tree.
    if (soc->cpu_compatible == 0 || soc->cpu_compatible[0] == 0) { return -1; }
    // timebase-frequency is emitted unconditionally and downstream code
    // divides by it; a zero would build a tree that divides by zero.
    if (soc->timebase == 0) { return -1; }
    if (soc->gic_size == 0 || soc->gicr_size == 0 || soc->arm_io_size == 0) { return -1; }
    gic_end = soc->gic_base + soc->gic_size;
    gicr_end = soc->gicr_base + soc->gicr_size;
    // The gic_end wrap needs no clause of its own: arm_io_size >= gic_size
    // (below) plus the arm-io wrap check bounds the sum.
    if (gicr_end < soc->gicr_base) { return -1; }
    if (soc->gicr_base < gic_end) { return -1; }
    span_end = (soc->gicr_base - soc->gic_base) + soc->gicr_size;
    if (soc->arm_io_size < soc->gic_size || soc->arm_io_size < span_end) { return -1; }
    // The span end written into arm-io/ranges is gic_base + arm_io_size:
    // it must not wrap past 2^64 (the gic/gicr ends above are checked).
    if (soc->arm_io_size > ~(uint64_t)0 - soc->gic_base) { return -1; }
    // The window-side cpu walker caps at 64 cpu nodes regardless of
    // SoC shape: a stride-0 SoC (qemu) must not build a tree here
    // that the walker then refuses to read back.
    if (cpu_count > 64) { return -1; }
    if (soc->redistributor_stride) {
        if (soc->gicr_stride == 0) { return -1; }
        if ((uint64_t)cpu_count > soc->gicr_size / soc->gicr_stride) { return -1; }
    }
    return 0;
}

static int cpus(struct adt_builder *tree, uint32_t count,
                const struct pa1q_adt_soc *soc) {
    if (count == 0) { count = 1; }
    if (adt_begin(tree, "cpus") != 0) { return -1; }
    for (uint32_t index = 0; index < count; index++) {
        char name[16];

        snprintf(name, sizeof(name), "cpu%u", index);
        if (adt_begin(tree, name) != 0) { return -1; }
        // XNU treats every "running" node as a boot CPU; the rest are started
        // through the platform's PSCI hook. That is the same split the 13T's
        // tree conversion made, and the shape the QEMU boot already proved.
        if (adt_string(tree, "state", index == 0 ? "running" : "waiting") != 0) { return -1; }
        if (adt_u32(tree, "reg", index) != 0) { return -1; }
        if (adt_string(tree, "device_type", "cpu") != 0) { return -1; }
        if (adt_string(tree, "compatible", soc->cpu_compatible) != 0) { return -1; }
        if (adt_u32(tree, "timebase-frequency", soc->timebase) != 0) { return -1; }
        if (soc->clock != 0 && adt_u32(tree, "clock-frequency", soc->clock) != 0) {
            return -1;
        }
        if (adt_end(tree) != 0) { return -1; }
    }
    return adt_end(tree);
}

static int psci(struct adt_builder *tree, int psci_hvc) {
    // The payload's ArmCpu driver opens /psci and reads its method before it
    // starts a secondary core. The live patcher replaces the generated conduit
    // with the one the running kernel uses, so "smc" is only a fallback.
    if (adt_begin(tree, "psci") != 0) { return -1; }
    if (adt_string(tree, "method", psci_hvc ? "hvc" : "smc") != 0) { return -1; }
    if (adt_string(tree, "compatible", "arm,psci-1.0") != 0) { return -1; }
    return adt_end(tree);
}

static int arm_io(struct adt_builder *tree, const struct pa1q_adt_soc *soc) {
    // The 13T shipped these three u64s, not a 2/2-cell tuple: child base,
    // parent base, span. XNU's ArmDTPlatform read them and booted, so the
    // shape below is the measured one, not an inference from the cell counts.
    uint8_t ranges[24];
    uint8_t reg[32];

    write_u32(ranges + 0, 0);
    write_u32(ranges + 4, 0);
    write_u32(ranges + 8, (uint32_t)soc->gic_base);
    write_u32(ranges + 12, (uint32_t)(soc->gic_base >> 32));
    write_u32(ranges + 16, (uint32_t)soc->arm_io_size);
    write_u32(ranges + 20, (uint32_t)(soc->arm_io_size >> 32));

    write_u32(reg + 0, 0);
    write_u32(reg + 4, 0);
    write_u32(reg + 8, (uint32_t)soc->gic_size);
    write_u32(reg + 12, (uint32_t)(soc->gic_size >> 32));
    write_u32(reg + 16, (uint32_t)(soc->gicr_base - soc->gic_base));
    write_u32(reg + 20, (uint32_t)((soc->gicr_base - soc->gic_base) >> 32));
    write_u32(reg + 24, (uint32_t)soc->gicr_size);
    write_u32(reg + 28, (uint32_t)(soc->gicr_size >> 32));

    if (adt_begin(tree, "arm-io") != 0) { return -1; }
    if (adt_string(tree, "device_type", "arm-io") != 0) { return -1; }
    if (adt_u32(tree, "#address-cells", 2) != 0) { return -1; }
    if (adt_u32(tree, "#size-cells", 2) != 0) { return -1; }
    if (adt_prop(tree, "ranges", ranges, sizeof(ranges)) != 0) { return -1; }
    if (adt_begin(tree, "intc") != 0) { return -1; }
    // "intc" is the node the payload's ArmCpu driver opens
    // (/arm-io/intc, UniXNU drivers/ArmCpu/ArmCpu.cpp). The newer
    // gic_v3_irq.c line in xnu-12377 looks for /arm-io/gic instead; that is a
    // different kernel than this repo builds (iPadOS 17.7.11, Darwin 23.6),
    // so do not rename this without also changing the payload.
    if (adt_string(tree, "compatible", "arm,gic-v3") != 0) { return -1; }
    // pe_arm_map_interrupt_controller() finds the GIC by looking for a property
    // named "interrupt-controller" with the value "master", not by compatible
    // (pexpert/arm/pe_identify_machine.c). Without it gPicBase stays 0 and no
    // interrupt is ever mapped.
    if (adt_string(tree, "interrupt-controller", "master") != 0) { return -1; }
    if (adt_prop(tree, "reg", reg, sizeof(reg)) != 0) { return -1; }
    if (soc->redistributor_stride &&
        adt_u64(tree, "redistributor-stride", soc->gicr_stride) != 0) {
        return -1;
    }
    if (adt_end(tree) != 0) { return -1; }
    return adt_end(tree);
}

static int product(struct adt_builder *tree, const char *name, const char *model) {
    if (adt_begin(tree, "product") != 0) { return -1; }
    if (adt_string(tree, "product-name", name) != 0) { return -1; }
    if (adt_string(tree, "model", model) != 0) { return -1; }
    return adt_end(tree);
}

int pa1q_adt_build(uint8_t *buffer, uint64_t size,
                   const struct pa1q_adt_params *params, uint64_t *written) {
    struct adt_builder tree;
    const struct pa1q_adt_soc *params_soc;
    uint8_t bank[PA1Q_NVRAM_BYTES];
    uint32_t nvram_size;
    const char *model;
    const char *name;

    if (written != 0) { *written = 0; }
    // No buffer==0 clause: adt_init poisons a NULL buffer and the first
    // adt_begin refuses, leaving *written 0. No seed clause either: the
    // random-seed property's NULL value refuses in adt_prop.
    if (params == 0 || written == 0) { return -1; }
    if (!memory_size_valid(params->memory_size)) { return -1; }
    if ((params->panic_log == 0) != (params->panic_log_size == 0)) { return -1; }
    if (params->panic_log &&
        ((params->panic_log & 0xfffULL) || (params->panic_log_size & 0xfffULL) ||
         params->panic_log_size > 0xffffffffULL ||
         params->panic_log_size > ~0ULL - params->panic_log)) { return -1; }

    zero_bytes(bank, sizeof(bank));
    if (params->nvram_empty) {
        nvram_size = 0;
    } else {
        nvram_size = params->nvram_size != 0 ? params->nvram_size : PA1Q_NVRAM_BYTES;
        if (nvram_bank(bank, nvram_size) != 0) { return -1; }
    }
    params_soc = params->soc != 0 ? params->soc : pa1q_adt_default_soc();
    if (soc_valid(params_soc, params->cpu_count == 0 ? 1 : params->cpu_count) != 0) {
        return -1;
    }
    model = params->model != 0 ? params->model : default_model;
    name = params->product != 0 ? params->product : default_product;
    // model/target-type land in fixed 32/16-byte buffers in XNU. A longer
    // value used to truncate silently there while /product kept the full
    // string, so the tree disagreed with itself; refuse it at the builder.
    if (model[0] == 0 || name[0] == 0 || strlen(model) >= 32 || strlen(name) >= 16) { return -1; }
    if (params->product_model != 0 && params->product_model[0] == 0) { return -1; }

    adt_init(&tree, buffer, size);
    if (adt_begin(&tree, "device-tree") != 0) { return -1; }
    // XNU copies these into a 16-byte target-type buffer and a 32-byte model
    // buffer, keeping the last byte NUL. Emit at exactly those sizes so the
    // injector can replace the value from the live tree without moving bytes.
    if (padded_string(&tree, "model", model, 32) != 0) { return -1; }
    // pe_init copies this into gTargetTypeBuffer for the panic log; without it
    // the log says "Device: Not set yet". The product name identifies the board
    // and fits the 16-byte buffer, unlike the marketing model.
    if (padded_string(&tree, "target-type", name, 16) != 0) { return -1; }
    if (params->compatible != 0) {
        size_t compatible_length = strlen(params->compatible);

        if (compatible_length == 0 || compatible_length >= 0xffffffffu) { return -1; }
        if (adt_prop(&tree, "compatible", params->compatible,
                     (uint32_t)(compatible_length + 1)) != 0) { return -1; }
    } else if (adt_prop(&tree, "compatible", "samsung,pa1q\0qcom,sm8750", 25) != 0) {
        return -1;
    }

    if (chosen(&tree, params, bank, nvram_size, params_soc->psci_hvc) != 0) {
        return -1;
    }

    if (cpus(&tree, params->cpu_count, params_soc) != 0) { return -1; }
    if (psci(&tree, params_soc->psci_hvc) != 0) { return -1; }
    if (arm_io(&tree, params_soc) != 0) { return -1; }

    // XNU finds its embedded panic log through the pram node's reg[0]. iBoot
    // fills it in on Apple hardware; here the caller names the region.
    if (params->panic_log) {
        uint64_t pair[2];

        pair[0] = params->panic_log;
        pair[1] = params->panic_log_size;
        if (adt_begin(&tree, "pram") != 0) { return -1; }
        if (adt_prop(&tree, "reg", pair, sizeof(pair)) != 0) { return -1; }
        if (adt_end(&tree) != 0) { return -1; }
    }

    if (adt_begin(&tree, "defaults") != 0) { return -1; }
    if (params->vmm_present) {
        if (adt_u32(&tree, "vmm-present", 1) != 0) { return -1; }
    } else if (adt_u32(&tree, "sleep-disabled", 1) != 0) {
        return -1;
    }
    if (adt_end(&tree) != 0) { return -1; }

    if (adt_begin(&tree, "options") != 0) { return -1; }
    if (adt_end(&tree) != 0) { return -1; }

    if (product(&tree, name,
                params->product_model != 0 ? params->product_model : name) != 0) {
        return -1;
    }
    if (adt_end(&tree) != 0) { return -1; }

    *written = adt_size(&tree);
    return *written != 0 ? 0 : -1;
}
