// SPDX-License-Identifier: GPL-2.0
/*
 * pa1q late-load handoff.
 *
 * The module is the caller the stub contract describes: it reads the kernel
 * Mach-O, the Apple tree and (optionally) the trust cache and ramdisk from the
 * loader's address space, takes the memory it is about to overwrite away from
 * the page allocator, lays the window out with the same code the host tests
 * run, with every other CPU already powered off by the loader (sysfs),
 * cleans what it wrote, and enters the stub at its
 * physical address with an identity mapping for the one page the stub itself
 * occupies.
 *
 * Nothing is written to a partition and nothing survives a reboot. `go=0` (the
 * default) does every check -- including the allocation of the memory it would
 * overwrite -- and then gives the memory back: it proves the inputs, the
 * addresses and the availability of the range without touching live RAM.
 * Dry probes keep pageblock migratetypes intact (CMA probes only over
 * all-CMA ranges, MOVABLE probes only over all-MOVABLE ones; see
 * reserve_range).
 *
 * The loader passes its buffers as user pointers. init_module runs in the
 * loader's context, so copy_from_user is the reader; the buffers must stay
 * mapped until init returns (the loader is blocked in the syscall).
 *
 * Parameters, all unsigned longs except cmdline and go/bar/kick/wdt (uint):
 *
 *   image=ADDR image_len=N         the Mach-O (required)
 *   adt=ADDR adt_len=N             the Apple device tree (required)
 *   trust=ADDR trust_len=N         trust cache (0: the tree must not name one)
 *   ramdisk=ADDR ramdisk_len=N     dense ramdisk (0: none)
 *   window=ADDR                    force a window base (0: choose the top)
 *   ram_end=ADDR                   DRAM end (0: the kernel's System RAM)
 *   fb=ADDR fb_row=N fb_width=N fb_height=N fb_depth=N
 *                                  the framebuffer, for the bar and boot_args.
 *                                  Only an address named here is written; the
 *                                  tree's splash region is reported, never
 *                                  painted (Android's display driver owns the
 *                                  panel by the time a module loads, and may
 *                                  have taken the region back). The geometry
 *                                  defaults to the panel.
 *   fb_pid=N fb_va=ADDR            resolve the framebuffer from a live userspace
 *                                  mapping instead of fb=. The page-table walk
 *                                  refuses a mapping that is not one physically
 *                                  contiguous PFN run. Both are required
 *                                  together, and they are exclusive with fb=.
 *   cmdline="..."                  boot-args (default "debug=0x14e"); in
 *                                  linux mode, the kernel command line
 *   linux=1 dtb=ADDR dtb_len=N     Linux payload mode: image=/image_len= is
 *                                  a PA1QLIN1 packed blob (linux/pack.py),
 *                                  or a raw arm64 Image with the DTB passed
 *                                  separately as dtb=/dtb_len=. No fb/bar/
 *                                  kick/boot_args: the payload owns the
 *                                  display and its own /chosen/bootargs.
 *   go=1                           verify the loader powered the other CPUs
 *                                  off (sysfs), and enter the stub
 *   bar=1                          paint the fb= region and return; no window,
 *                                  no CPU parked, no jump. This is the scanout
 *                                  test that needs no reboot: if the panel
 *                                  turns blue, the DPU is reading that buffer.
 */
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>
#if IS_ENABLED(CONFIG_KPROBES)
#include <linux/kprobes.h>
#endif
#include <linux/kallsyms.h>
#include <linux/vmalloc.h>
#include <linux/mm.h>
#include <linux/sched/mm.h>
#include <linux/cpu.h>
#include <linux/cpumask.h>
#if __has_include(<linux/sched/task.h>)
#include <linux/sched/task.h>
#endif
#include <linux/migrate.h>
#include <linux/pid.h>
#include <linux/page-flags.h>
#include <linux/uaccess.h>
#include <linux/io.h>
#include <linux/ioport.h>
#include <linux/gfp.h>
#include <linux/slab.h>
#include <linux/irqflags.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/of_reserved_mem.h>
#include <linux/font.h>
#if __has_include(<linux/stdarg.h>)
#include <linux/stdarg.h>
#else
// 4.14 pulls va_list from the compiler through linux/kernel.h.
#include <stdarg.h>
#endif
#include <linux/string.h>
#include <asm/byteorder.h>
#include <asm/memory.h>
#if __has_include(<asm/trans_pgd.h>)
#include <asm/trans_pgd.h>
#else
// The transitional tables arrived after 4.14. The fallback below builds the
// same one-page identity map, so only the interface the allocator and the
// function pointer use is needed here.
struct trans_pgd_info {
    void *(*trans_alloc_page)(void *arg);
    void *trans_alloc_arg;
};
#endif

#include "compat.h"
#include "dpu_kick.h"

#include "stub_img.h"
#include "../window/pa1q_video.h"
#include "../window/pa1q_window.h"
#include "../window/pa1q_screen.h"

// page_is_ram() is __weak EXPORT_SYMBOL_GPL in vmlinux (kernel/resource.c),
// so it is absent from every Module.symvers and modpost refuses a strong
// undefined reference to it. Declared weak here, the loader resolves it from
// the vmlinux ksymtab at insmod (kernel/module/main.c resolve_symbol_wait())
// despite the missing symvers entry. The weak reference is NULL only on a
// kernel without page_is_ram(), where range_is_ram() then lets the
// DT-reserved check alone decide.
extern int page_is_ram(unsigned long pfn) __attribute__((weak));

// The stub's stack is ordinary RAM. The stub never touches SP and XNU installs
// its own early stack, so the pages need no particular address: alloc_pages()
// is enough. Keeping the stack out of the window claim means the claim stays a
// single pageblock-aligned range, and a bank that starts exactly at the window
// base is not rejected for the pageblock below it.
#define PA1Q_STACK_BYTES (16 * PA1Q_PAGE)

// PA1Q_PAGE is the layout's page (window/pa1q_window.h, freestanding for XNU),
// but the kernel side mixes it with PAGE_SIZE pfn walks throughout this file.
// A 16K-page kernel build would silently mis-size the stack, the stub page and
// the reserved-range checks. Fail the build instead of the jump.
static_assert(PA1Q_PAGE == PAGE_SIZE,
              "PA1Q_PAGE must match the kernel page size");

static unsigned long image_ptr;
static unsigned long image_len;
static unsigned long adt_ptr;
static unsigned long adt_len;
static unsigned long trust_ptr;
static unsigned long trust_len;
static unsigned long ramdisk_ptr;
static unsigned long ramdisk_len;
static unsigned long window_force;
static unsigned long ram_end_param;
static unsigned long fb_pa;
static unsigned long fb_pid;
static unsigned long fb_user_va;
static unsigned long fb_row;
static unsigned long fb_width;
static unsigned long fb_height;
static unsigned long fb_depth;
static char *cmdline = (char *)"debug=0x14e";
static unsigned int go;
static unsigned int bar;
// 1: after each painted frame, flush the DPU pipes so the command-mode panel
// re-fetches it (injector/dpu_kick.c). 0: memory only, which the panel does
// not show.
static unsigned int kick;
// 1: call the Gunyah watchdog SMC before the branch. 0: skip it. A platform
// without Gunyah traps the SMC as an undefined instruction, so the QEMU go
// harness passes 0; the phone keeps the default.
static unsigned int wdt = 1;
// Linux payload mode (linux=1): image=/image_len= carry the PA1QLIN1 blob,
// or a raw Image when dtb=/dtb_len= name a separate DTB. User pointers like
// image=/adt= above (copy_from_user in the loader's context), not physical.
static unsigned int linux_mode;
static unsigned long dtb_ptr;
static unsigned long dtb_len;

/* pa1qgo's /proc/kallsyms reading: the runtime addresses of the four
 * unexported symbols. All three of the required ones nonzero means the module
 * can skip the kprobe (which patches kernel text through stop_machine). */
static unsigned long kln_idmap;
static unsigned long kln_clean;
static unsigned long kln_font;
static unsigned long kln_random;

module_param_named(image, image_ptr, ulong, 0444);
module_param_named(image_len, image_len, ulong, 0444);
module_param_named(adt, adt_ptr, ulong, 0444);
module_param_named(adt_len, adt_len, ulong, 0444);
module_param_named(trust, trust_ptr, ulong, 0444);
module_param_named(trust_len, trust_len, ulong, 0444);
module_param_named(ramdisk, ramdisk_ptr, ulong, 0444);
module_param_named(ramdisk_len, ramdisk_len, ulong, 0444);
module_param_named(window, window_force, ulong, 0444);
module_param_named(ram_end, ram_end_param, ulong, 0444);
module_param_named(fb, fb_pa, ulong, 0444);
module_param_named(fb_pid, fb_pid, ulong, 0444);
module_param_named(fb_va, fb_user_va, ulong, 0444);
module_param_named(fb_row, fb_row, ulong, 0444);
module_param_named(fb_width, fb_width, ulong, 0444);
module_param_named(fb_height, fb_height, ulong, 0444);
module_param_named(fb_depth, fb_depth, ulong, 0444);

// Readback for a breadcrumb the stub or the payload left in memory before the
// jump: dump a physical range to the log on the next boot.
static unsigned long peek;
static unsigned long peek_bytes;
module_param(peek, ulong, 0444);
module_param_named(peek_bytes, peek_bytes, ulong, 0444);
module_param(cmdline, charp, 0444);
module_param(go, uint, 0444);
module_param(bar, uint, 0444);
module_param(kick, uint, 0444);
module_param(wdt, uint, 0444);
module_param_named(linux, linux_mode, uint, 0444);
module_param_named(dtb, dtb_ptr, ulong, 0444);
module_param_named(dtb_len, dtb_len, ulong, 0444);
module_param_named(kln_idmap, kln_idmap, ulong, 0444);
module_param_named(kln_clean, kln_clean, ulong, 0444);
module_param_named(kln_font, kln_font, ulong, 0444);
module_param_named(kln_random, kln_random, ulong, 0444);

typedef unsigned long (*kln_t)(const char *);

static kln_t kln;
static int (*idmap_page)(struct trans_pgd_info *, phys_addr_t *, unsigned long *, void *);
static void (*clean_poc)(unsigned long, unsigned long);
static void (*clean_area)(unsigned long, unsigned long);

// The 4.14 clean takes (start, size); the jump path passes (start, end).
static void clean_poc_area(unsigned long start, unsigned long end)
{
    clean_area(start, end - start);
}

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 16, 0)
// 4.14 does not export the four helpers the code calls directly. Each local
// definition forwards to the address kallsyms gives, so the call sites keep
// one spelling and the 6.6 build keeps the plain calls.
static unsigned long (*pa1q_pfnblock_flags)(struct page *, unsigned long,
                                            unsigned long, unsigned long);
static struct task_struct *(*pa1q_find_task)(pid_t);
static int (*pa1q_alloc_contig)(unsigned long, unsigned long, unsigned int,
                                gfp_t);
static void (*pa1q_free_contig)(unsigned long, unsigned long);

unsigned long get_pfnblock_flags_mask(struct page *page, unsigned long pfn,
                                      unsigned long end_bitidx,
                                      unsigned long mask)
{
    return pa1q_pfnblock_flags(page, pfn, end_bitidx, mask);
}

struct task_struct *find_task_by_vpid(pid_t nr)
{
    return pa1q_find_task(nr);
}

int alloc_contig_range(unsigned long start, unsigned long end,
                       unsigned migratetype, gfp_t gfp_mask)
{
    return pa1q_alloc_contig(start, end, migratetype, gfp_mask);
}

void free_contig_range(unsigned long pfn, unsigned nr_pages)
{
    pa1q_free_contig(pfn, nr_pages);
}
#endif

// The pages trans_pgd_idmap_page() allocates for the identity map. They are
// allocated after the window is reserved, so they cannot be inside it.
#define IDMAP_MAX 8
static phys_addr_t idmap_pages[IDMAP_MAX];
static int idmap_count;

// Physical ranges taken from the page allocator for this handoff.
#define RESERVE_MAX 4
static struct {
    unsigned long pfn;
    unsigned long pages;
    int held;
} reservations[RESERVE_MAX];
static int reservation_count;

// The scratch bound is computed from the kernel's segment span. The parse
// structure is ~2.5 KiB, too large for init_module's 2 KiB stack frame.
static struct pa1q_kernel scratch_probe;

void pa1q_enter(unsigned long ttbr0, unsigned long t0sz, const void *jump) __noreturn;
// Linux variant: identical TTBR0 switch, but the stub hands the payload
// x0 = DTB with x1 = x2 = x3 = 0 (see injector/enter.S).
void pa1q_enter_linux(unsigned long ttbr0, unsigned long t0sz, const void *jump) __noreturn;

struct pa1q_jump {
    uint64_t args;
    uint64_t entry;
    uint64_t window;
    uint64_t window_bytes;
    uint64_t fb;
    uint64_t fb_bytes;
    uint64_t stack;
    uint64_t stub;
};

static void *idmap_alloc(void *arg)
{
    unsigned long page = __get_free_pages(GFP_ATOMIC | __GFP_ZERO, 0);

    if (!page) {
        return NULL;
    }
    if (idmap_count >= IDMAP_MAX) {
        // A table page past the record cap would never be freed on the error
        // path and could not be checked against the window below. Refusing
        // the allocation fails the identity map cleanly instead.
        free_pages(page, 0);
        return NULL;
    }
    idmap_pages[idmap_count++] = (phys_addr_t)virt_to_phys((void *)page);
    return (void *)page;
}

// trans_pgd_idmap_page() for a kernel that has no trans_pgd: one page
// translated to itself, built bottom-up for a 48-bit VA (T0SZ = 16). That is
// what the 6.6 version does for a page below 2^48, and the A715F's DRAM is.
// PMD_TYPE_TABLE is the same table descriptor at every level.
//
// The tables must come from the linear map: the page-table walker reads them
// by physical address, and __pa() of a module's own .bss (vmalloc) is garbage.
static int idmap_page_builtin(struct trans_pgd_info *info, phys_addr_t *ttbr0,
                              unsigned long *t0sz, void *page)
{
    phys_addr_t dst = virt_to_phys(page) & PAGE_MASK;
    unsigned long tcr;
    u64 *l0;
    u64 *l1;
    u64 *l2;
    u64 *l3;

    // The walk below is 4-level, 4 KiB, 48-bit by construction. Under any
    // other granule the same table descriptors under TTBR0 would fault at the
    // branch, after the other CPUs are parked.
    __asm__ volatile("mrs %0, tcr_el1" : "=r"(tcr));
    // TG0 (bits 15:14) must name the 4 KiB granule (0b00, already implied by
    // PAGE_SHIFT) and T0SZ (bits 5:0) must be 16 for a 48-bit VA. Testing
    // T0SZ[1:0] alone accepted T0SZ 12/20 and refused 22/25 at this 4-level
    // walk's top.
    if (PAGE_SHIFT != 12 || ((tcr >> 14) & 0x3) != 0 || (tcr & 0x3f) != 16) {
        pr_err("pa1q: built-in identity map needs a 4 KiB granule and 48-bit VA\n");
        return -EINVAL;
    }
    l0 = idmap_alloc(info);
    l1 = idmap_alloc(info);
    l2 = idmap_alloc(info);
    l3 = idmap_alloc(info);

    if (!l0 || !l1 || !l2 || !l3) {
        return -ENOMEM;
    }
    l0[(dst >> 39) & 0x1ff] = __pa(l1) | PMD_TYPE_TABLE;
    l1[(dst >> 30) & 0x1ff] = __pa(l2) | PMD_TYPE_TABLE;
    l2[(dst >> 21) & 0x1ff] = __pa(l3) | PMD_TYPE_TABLE;
    l3[(dst >> 12) & 0x1ff] =
        pte_val(pfn_pte(__phys_to_pfn(dst), PAGE_KERNEL_ROX));

    *ttbr0 = phys_to_ttbr(__pa(l0));
    *t0sz = 16;
    return 0;
}

// The live /cpus children carry the firmware's own "reg" values: the affinity
// MPIDR_EL1 holds on each core and the value PSCI takes to start one. A tree
// built on the host numbers the cores 0..N-1 instead, so XNU's secondary
// bring-up would name the wrong cores. of_get_property hands back the raw
// big-endian cells.
static uint32_t live_cpu_regs(uint32_t *regs, uint32_t max)
{
    struct device_node *cpus;
    struct device_node *node;
    uint32_t count = 0;

    cpus = of_find_node_by_name(NULL, "cpus");
    if (!cpus) {
        return 0;
    }
    for_each_child_of_node(cpus, node) {
        const __be32 *reg;
        const char *type = NULL;
        int length = 0;

        if (count >= max) {
            // for_each_child_of_node holds this child's reference.
            of_node_put(node);
            break;
        }
        // /cpus can carry children that are not cores (cpu-map, caches). A
        // node that names a device_type must name "cpu"; one that omits it is
        // still a core when it has a reg, which is how many arm64 trees do it.
        if (of_property_read_string(node, "device_type", &type) == 0 &&
            strcmp(type, "cpu") != 0) {
            continue;
        }
        reg = of_get_property(node, "reg", &length);
        // XNU compares this value with MPIDR_EL1, which carries only AFF0..AFF2
        // in the low 24 bits. A one-cell reg is the MPIDR; a two-cell reg is
        // the same value big-endian, so its low half is the last cell.
        if (!reg || (length != 4 && length != 8)) {
            continue;
        }
        regs[count++] = be32_to_cpu(reg[(length / 4) - 1]) & 0x00ffffffu;
    }
    of_node_put(cpus);
    return count;
}

// The platform values the generated tree cannot know: where the firmware put
// the GIC and its redistributors, how far apart they sit, how fast the counter
// ticks, and which conduit PSCI uses. A field the live tree does not name stays
// zero (-1 for psci_hvc), and the patcher leaves that property alone.
static int live_soc_from_dt(struct pa1q_adt_live_soc *out)
{
    struct device_node *gic;
    const __be32 *prop;
    int length;
    int found = 0;

    memset(out, 0, sizeof(*out));
    out->psci_hvc = -1;

    gic = of_find_compatible_node(NULL, NULL, "arm,gic-v3");
    if (gic) {
        struct resource dist;
        struct resource red;

        out->gic_present = 1;

        if (of_address_to_resource(gic, 0, &dist) == 0) {
            out->gic_base = dist.start;
            out->gic_size = (uint64_t)dist.end - (uint64_t)dist.start + 1;
            found = 1;
        }
        if (of_address_to_resource(gic, 1, &red) == 0) {
            out->gicr_base = red.start;
            out->gicr_size = (uint64_t)red.end - (uint64_t)red.start + 1;
        }
        prop = of_get_property(gic, "redistributor-stride", &length);
        if (prop && length >= 8) {
            // This firmware writes the binding's one-cell property as a 64-bit
            // value (two cells): reading the first cell alone sees 0 and would
            // silently keep the generated stride on a machine that differs.
            out->gicr_stride = ((uint64_t)be32_to_cpu(prop[0]) << 32) |
                               be32_to_cpu(prop[1]);
        } else if (prop && length >= 4) {
            out->gicr_stride = be32_to_cpu(prop[0]);
        }
        of_node_put(gic);
        // A pair that does not describe two clean windows is worse than the
        // generated one: clear it so neither the patcher nor the log claims it.
        if (!(out->gic_base != 0 && out->gic_size != 0 &&
              out->gic_base + out->gic_size > out->gic_base &&
              out->gicr_base >= out->gic_base + out->gic_size &&
              out->gicr_size != 0 &&
              out->gicr_base + out->gicr_size > out->gicr_base)) {
            out->gic_base = 0;
            out->gic_size = 0;
            out->gicr_base = 0;
            out->gicr_size = 0;
            out->gicr_stride = 0;
            found = 0;
        }
    }
    {
        // CNTFRQ_EL0 is the frequency the firmware actually programmed, so it
        // is the authority; the tree property is only a fallback for a
        // platform that leaves the register zero.
        uint64_t frequency;

        __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(frequency));
        if (frequency != 0 && frequency <= 0xffffffffULL) {
            out->timebase = (uint32_t)frequency;
        }
    }
    if (out->timebase == 0) {
        struct device_node *cpus = of_find_node_by_path("/cpus");

        if (cpus) {
            prop = of_get_property(cpus, "timebase-frequency", &length);
            if (prop && length >= 4) {
                out->timebase = be32_to_cpu(prop[0]);
            }
            of_node_put(cpus);
        }
    }
    if (out->timebase == 0) {
        struct device_node *timer =
            of_find_compatible_node(NULL, NULL, "arm,armv8-timer");

        if (timer) {
            prop = of_get_property(timer, "clock-frequency", &length);
            if (prop && length >= 4) {
                out->timebase = be32_to_cpu(prop[0]);
            }
            of_node_put(timer);
        }
    }
    {
        // Qualcomm trees put the PSCI node under /soc, so the path alone is
        // not enough; the compatible strings are fixed by the binding. A node
        // with no method is not usable either, so try every source before
        // giving up: using /psci first and stopping there would discard a
        // working arm,psci-1.0 node. With none, psci_hvc stays -1 and the
        // generated conduit is kept, which is what older kernels that expose no
        // node expect.
        static const char *const compatible[] = {
            "arm,psci-1.0", "arm,psci-0.2", "arm,psci",
        };
        struct device_node *psci = of_find_node_by_path("/psci");
        unsigned int index = 0;
        int seen = 0;

        for (;;) {
            if (psci) {
                seen = 1;
                prop = of_get_property(psci, "method", &length);
                if (prop && length >= 3) {
                    out->psci_hvc = strncmp((const char *)prop, "hvc", 3) == 0;
                    of_node_put(psci);
                    break;
                }
                of_node_put(psci);
            }
            if (index >= 3) {
                break;
            }
            psci = of_find_compatible_node(NULL, NULL, compatible[index]);
            index++;
        }
        if (seen && out->psci_hvc < 0) {
            pr_warn("pa1q: the live PSCI node has no method; keeping the generated conduit\n");
        }
    }
    {
        struct device_node *root = of_find_node_by_path("/");

        if (root) {
            const char *model = NULL;

            if (of_property_read_string(root, "model", &model) == 0 && model &&
                model[0] != 0) {
                out->model = model;
            }
            of_node_put(root);
        }
    }
    return found ? 0 : -ENOENT;
}

// The bootloader leaves the panel showing its own splash in a reserved region
// it adds to the tree -- the node the vendor's display driver maps for
// continuous splash. It is not in the static DTBs (the bootloader patches it
// in), so ask the live tree rather than carry an address that would be wrong
// on another build. The node's name and label have not stayed the same: this
// firmware names it "splash_region" and labels it "cont_splash_region", so
// match either, by name or by the label the display driver looks for.
static int find_splash(uint64_t *pa, uint64_t *size)
{
    struct device_node *parent, *node = NULL;
    struct resource resource;
    int status;

    parent = of_find_node_by_name(NULL, "reserved-memory");
    if (!parent) {
        return -ENOENT;
    }
    for_each_child_of_node(parent, node) {
        if (of_node_name_eq(node, "splash_region") ||
            of_node_name_eq(node, "cont_splash_region") ||
            of_property_match_string(node, "label", "cont_splash_region") >= 0) {
            break;
        }
    }
    of_node_put(parent);
    if (!node) {
        return -ENOENT;
    }
    status = of_address_to_resource(node, 0, &resource);
    of_node_put(node);
    if (status) {
        return status;
    }
    *pa = (uint64_t)resource.start;
    *size = (uint64_t)resource.end - (uint64_t)resource.start + 1;
    return 0;
}

// A normal (non-PFNMAP) mapping -- a dma-buf heap that used vm_insert_page()
// instead of remap_pfn_range() -- is walked with get_user_pages_remote(). The
// pages are pinned only for the duration of the walk: the PA is recorded and
// the references are dropped. This path is not used for the scanout mapping
// unless the VMA says it is normal; a PFNMAP VMA takes follow_pfn() above.
#define FB_GUP_PAGES 64
static int resolve_fb_pages(unsigned long pid, struct mm_struct *mm,
                            unsigned long va, uint64_t span,
                            unsigned long *pa_out)
{
    struct page **pages;
    unsigned long first_pa = 0;
    unsigned long previous = 0;
    uint64_t offset = 0;
    unsigned int runs = 0;
    int status = 0;

    *pa_out = 0;
    pr_info("pa1q: fb pid %lu va %lx: normal mapping, using get_user_pages\n",
            pid, va);
    pages = kmalloc_array(FB_GUP_PAGES, sizeof(*pages), GFP_KERNEL);
    if (!pages) {
        pr_err("pa1q: fb_va=%lx: cannot allocate the page table for the resolve\n",
               va);
        return -ENOMEM;
    }
    while (offset < span) {
        unsigned long want = (unsigned long)((span - offset) >> PAGE_SHIFT);
        int got;
        int index;
        int locked = 1;

        if (want > FB_GUP_PAGES) {
            want = FB_GUP_PAGES;
        }
        // GUP expects mmap_lock held on entry and clears *locked if a fault
        // retry made it drop and reacquire the lock internally; unlock only
        // when it says the lock is still ours (mm/process_vm_access.c idiom).
        down_read(PA1Q_MMAP_LOCK(mm));
        got = (int)pa1q_gup_remote(mm, va + offset, want, FOLL_GET, pages,
                                   &locked);
        if (locked) {
            up_read(PA1Q_MMAP_LOCK(mm));
        }
        if (got <= 0) {
            pr_err("pa1q: fb_va=%lx+%llu: get_user_pages_remote failed (%d)\n",
                   va, (unsigned long long)offset, got ? got : -EFAULT);
            status = got ? got : -EFAULT;
            break;
        }
        for (index = 0; index < got; index++) {
            unsigned long pfn = page_to_pfn(pages[index]);
            unsigned long pa;

            if (!pfn_valid(pfn)) {
                pr_err("pa1q: fb_va=%lx+%llu: page %d is not System RAM\n",
                       va, (unsigned long long)offset, index);
                status = -EINVAL;
                break;
            }
            pa = (unsigned long)page_to_phys(pages[index]);
            if (!runs) {
                first_pa = pa;
                runs = 1;
            } else if (pa != previous + PAGE_SIZE) {
                runs++;
            }
            previous = pa;
        }
        for (index = 0; index < got; index++) {
            put_page(pages[index]);
        }
        if (status) {
            break;
        }
        offset += (uint64_t)got << PAGE_SHIFT;
        if ((unsigned long)got < want) {
            pr_err("pa1q: fb_va=%lx+%llu: only %d of %lu pages resolved\n",
                   va, (unsigned long long)offset, got, want);
            status = -EFAULT;
            break;
        }
    }
    kfree(pages);
    if (status) {
        return status;
    }
    if (runs != 1) {
        pr_err("pa1q: fb_va=%lx+%llu: %u physical runs, not one; XNU has no "
               "scatter-gather framebuffer\n", va, (unsigned long long)span,
               runs);
        return -EINVAL;
    }
    *pa_out = first_pa;
    pr_info("pa1q: fb pid %lu va %lx: %llu bytes -> pa %lx, %llu pages, one run\n",
            pid, va, (unsigned long long)span, *pa_out,
            (unsigned long long)(span >> PAGE_SHIFT));
    return 0;
}

// The resolved mapping's address space is held until the module returns. If
// pa1qscan dies after the resolve (a SIGHUP from the adb pty is the common
// one), exit_mmap() would normally free the dma-buf and the console would
// point at reused pages by the time the stub runs. mm_users is what defers
// exit_mmap(), so one reference keeps the VMA and its dma-buf alive across the
// jump. A dry run drops it on the way out; the jump never returns.
static struct mm_struct *held_mm;

// Resolve a live userspace mapping to one physical run. The scanout buffer is
// a dma-buf mmap: remap_pfn_range() makes it VM_PFNMAP, so get_user_pages()
// cannot walk it and pagemap hides the PFNs even from root when the opener is
// not capable in the init user namespace. The page tables themselves still say
// which PFN each page is, and follow_pfn() is the read-only way to ask. The
// caller names both the pid and the address; the mapping must cover the whole
// frame and be one run, because XNU's console takes a physical base, not a
// scatter-gather list.
static int resolve_fb_mapping(unsigned long pid, unsigned long va,
                              uint64_t bytes, unsigned long *pa_out)
{
    struct task_struct *task;
    struct mm_struct *mm;
    struct vm_area_struct *vma;
    unsigned long first = 0;
    unsigned long previous = 0;
    unsigned long pfn;
    uint64_t span;
    uint64_t offset;
    unsigned int runs = 0;
    int status = 0;

    *pa_out = 0;
    if (!pid || !va || !bytes || bytes > PA1Q_VIDEO_MAX_BYTES) {
        pr_err("pa1q: fb_pid=%lu fb_va=%lx: bad mapping request (%llu bytes)\n",
               pid, va, (unsigned long long)bytes);
        return -EINVAL;
    }
    // The caller's PA is the page base of the mapping; an offset inside the
    // page cannot be represented, and silently dropping it paints the wrong
    // bytes (or, worse, reports a PA the panel never shows).
    if (va & (PAGE_SIZE - 1)) {
        pr_err("pa1q: fb_va=%lx is not page aligned\n", va);
        return -EINVAL;
    }
    span = PAGE_ALIGN(bytes);
    if (span < bytes || va > ULONG_MAX - span) {
        pr_err("pa1q: fb_va=%lx+%llu wraps\n", va,
               (unsigned long long)span);
        return -EINVAL;
    }

    rcu_read_lock();
    task = find_task_by_vpid((pid_t)pid);
    if (task) {
        get_task_struct(task);
    }
    rcu_read_unlock();
    if (!task) {
        pr_err("pa1q: fb_pid=%lu: no such task\n", pid);
        return -ESRCH;
    }
    mm = get_task_mm(task);
    put_task_struct(task);
    if (!mm) {
        pr_err("pa1q: fb_pid=%lu: the task has no user mm\n", pid);
        return -EINVAL;
    }

    down_read(PA1Q_MMAP_LOCK(mm));
    vma = find_vma(mm, va);
    if (!vma || vma->vm_start > va || va + span > vma->vm_end) {
        pr_err("pa1q: fb_pid=%lu fb_va=%lx+%llu: no one mapping covers it\n",
               pid, va, (unsigned long long)span);
        status = -EINVAL;
        goto unlock;
    }
    if (!(vma->vm_flags & (VM_IO | VM_PFNMAP))) {
        // A normal mapping, not a remap_pfn_range() one. Drop our read lock
        // here: resolve_fb_pages() takes it per GUP batch, because 6.6's
        // get_user_pages_remote() expects it held on entry and may drop it
        // internally on a fault retry (reported via its locked out-param).
        up_read(PA1Q_MMAP_LOCK(mm));
        status = resolve_fb_pages(pid, mm, va, span, pa_out);
        if (status == 0) {
            held_mm = mm;
        } else {
            mmput(mm);
        }
        return status;
    }

    pr_info("pa1q: fb pid %lu va %lx: PFNMAP, walking the page tables\n",
            pid, va);
    for (offset = 0; offset < span; offset += PAGE_SIZE) {
        status = follow_pfn(vma, va + offset, &pfn);
        if (status) {
            pr_err("pa1q: fb_va=%lx+%llu: follow_pfn failed (%d)\n", va,
                   (unsigned long long)offset, status);
            goto unlock;
        }
        if (!pfn_valid(pfn)) {
            pr_err("pa1q: fb_va=%lx+%llu: pfn %lx is not System RAM\n", va,
                   (unsigned long long)offset, pfn);
            status = -EINVAL;
            goto unlock;
        }
        if (offset == 0) {
            first = pfn;
            runs = 1;
        } else if (pfn != previous + 1) {
            runs++;
        }
        previous = pfn;
    }

    if (runs != 1) {
        pr_err("pa1q: fb_va=%lx+%llu: %u physical runs, not one; XNU has no "
               "scatter-gather framebuffer\n", va, (unsigned long long)span,
               runs);
        status = -EINVAL;
        goto unlock;
    }
    *pa_out = (unsigned long)__pfn_to_phys(first);
    pr_info("pa1q: fb pid %lu va %lx: %llu bytes -> pa %lx, %llu pages, one run\n",
            pid, va, (unsigned long long)bytes, *pa_out,
            (unsigned long long)(span >> PAGE_SHIFT));

unlock:
    up_read(PA1Q_MMAP_LOCK(mm));
    if (status == 0) {
        held_mm = mm;
    } else {
        mmput(mm);
    }
    return status;
}

// Drop the address-space reference a dry run took. The jump path never
// returns, so it never calls this; the reference is the point.
static void release_fb_mm(void)
{
    if (held_mm) {
        mmput(held_mm);
        held_mm = NULL;
    }
}

// Is every page of [pa, pa + bytes) still a reservation? A reserved-memory
// child carries PG_reserved on its pages while the region is still reserved.
// The display driver is free to hand the splash back to the page allocator
// once it owns the panel, and then those pages are ordinary System RAM:
// painting the bar there corrupts whatever took them. On 2026-11-26 the bar
// wrote the tree's splash region, the module returned 0, and the phone froze
// and reset a moment later -- this is the check that must have refused it.
static int range_is_reserved(uint64_t pa, uint64_t bytes)
{
    uint64_t page;

    if (!bytes || (pa & (PA1Q_PAGE - 1)) || (bytes & (PA1Q_PAGE - 1)) ||
        pa + bytes < pa) {
        return 0;
    }
    for (page = pa; page < pa + bytes; page += PA1Q_PAGE) {
        unsigned long pfn = page >> PAGE_SHIFT;

        if (!pfn_valid(pfn) || !PageReserved(pfn_to_page(pfn))) {
            return 0;
        }
    }
    return 1;
}

// The live /memory ranges, highest first. A vendor map is not one block: this
// phone has several, and the top of the highest one is reserved by firmware,
// so the window has to be searched for rather than assumed at "end - size".
#define PA1Q_RAM_RANGES 48
// Every 2 MiB boundary in every bank. The phone has ~12 GiB of RAM, so the
// whole map is ~6144 candidates; a limit that low could run out in the last
// bank, right before the free block. Give the walk room to cross the map.
#define PA1Q_SCAN_ATTEMPTS 16384
// The reserved-memory children are memory Linux or a remote VM owns. They are
// excluded whether or not they carry "reusable": reusable means Linux may use
// the pages, not that a second OS can. The live Sun tree has dozens of them, so
// the list is allocated from the tree and the cap only catches a tree that is
// not this phone's. The gap sorter's table is the same size, so a list it would
// refuse can never be collected here first.
#define PA1Q_RESERVED_MAX PA1Q_MAX_EXCLUDE
/* At most count+1 gaps exist; a smaller cap silently hid every gap past
 * the cap from place_window's largest-gap scan (fail-safe, but a real
 * placement could be missed on a tree with many reserved ranges). */
#define PA1Q_GAP_MAX (PA1Q_MAX_EXCLUDE + 1)

static struct pa1q_ram_range {
    uint64_t start;
    uint64_t end;
} ram_ranges[PA1Q_RAM_RANGES];
// place_window()'s gap table. PA1Q_GAP_MAX gaps alone is 2064 bytes, over the
// 2048-byte stack-frame limit (see scratch_probe above), so it lives here.
// place_window() runs once, from single-threaded module init, and pa1q_gaps()
// refills the table for every bank before any of it is read; nothing it calls
// re-enters place_window().
static struct pa1q_gap place_gaps[PA1Q_GAP_MAX];
static int ram_range_count;
static struct pa1q_exclude *reserved_ranges;
static int reserved_count;
static int reserved_capacity;
static int reserve_warnings = 8;
static int describe_budget = 32;
static int cma_probes;

static uint64_t ramoops_pa;
static uint64_t ramoops_bytes;
// The node exists but names nothing usable. Distinct from "no node": an
// absent node keeps the tree's own pram pair (the host/QEMU trees name a
// real region), but a present-but-unusable one means the live tree meant
// to carry the mailbox and cannot -- falling back would leave pram
// pointing at the generated placeholder slice in the ADSP image.
static int ramoops_unusable;

// The panic mailbox sits in the region ramoops reserves for exactly this:
// AP-owned reserved RAM that survives a warm reboot and that nothing writes
// at boot (this tree configures pmsg only). Firmware allocates it from
// alloc-ranges, so its address exists only at runtime and the static tree
// carries no reg for it. The old mailbox slice inside adspslpi_region is
// the ADSP firmware image itself (its ELF load span is the whole carveout),
// and AP reads into that span abort on the fabric.
//
// The mailbox starts one page past the region base: the pmsg zone is the
// region's first zone (record/console/ftrace sizes are all zero in this
// tree), and pstore init on the next Linux boot rewrites the zone's first
// 12 bytes (sig/start/size, struct persistent_ram_buffer) when it zaps the
// zone -- which would overwrite the XNU panic header's magic at the base
// before the log is ever fetched back. One page in, the header survives
// that zap untouched. The line printed below names the mailbox slice, not
// the whole region, so run.sh peeks exactly what pram will point at.
static void resolve_ramoops(void)
{
    struct device_node *node;
    struct reserved_mem *rmem;

    ramoops_pa = 0;
    ramoops_bytes = 0;
    ramoops_unusable = 0;
    node = of_find_node_by_path("/reserved-memory/ramoops-region");
    if (!node) {
        pr_info("pa1q: ramoops none\n");
        return;
    }
    rmem = of_reserved_mem_lookup(node);
    of_node_put(node);
    if (!rmem || rmem->base == 0 || rmem->size <= PA1Q_PAGE ||
        rmem->base > ~0ull - PA1Q_PAGE) {
        ramoops_unusable = 1;
        pr_info("pa1q: ramoops node present but unusable\n");
        return;
    }
    ramoops_pa = (uint64_t)rmem->base;
    ramoops_bytes = (uint64_t)rmem->size;
    pr_info("pa1q: ramoops %llx+%llx\n",
            (unsigned long long)(ramoops_pa + PA1Q_PAGE),
            (unsigned long long)(ramoops_bytes - PA1Q_PAGE));
}

// End (exclusive, saturating as in collect_reserved()) of the DT
// reserved-memory region holding pa, or pa when none holds it, so
// dt_reserved_end(pa) <= pa means "no such region". Enumeration mirrors
// collect_reserved(): every reg tuple of a /reserved-memory child counts,
// and a child with no tuple (size/alloc-ranges, sized at boot) falls back
// to of_reserved_mem_lookup(). A no-map child is registered top-level as
// plain `reserved`, never System RAM, so page_is_ram() rejects it forever
// despite pfn_valid(); this is the other half of "is RAM". A framebuffer
// in a deliberate no-map spare is therefore accepted again, as the
// pfn_valid()-only check before page_is_ram() accepted it.
static uint64_t dt_reserved_end(uint64_t pa)
{
    struct device_node *parent;
    struct device_node *node;

    parent = of_find_node_by_name(NULL, "reserved-memory");
    if (!parent) {
        return pa;
    }
    for_each_child_of_node(parent, node) {
        struct resource resource;
        struct reserved_mem *rmem;
        int tuple;
        int fallback = 0;

        for (tuple = 0; ; tuple++) {
            uint64_t range_start;
            uint64_t range_end;

            if (of_address_to_resource(node, tuple, &resource) == 0) {
                range_start = (uint64_t)resource.start;
                // Saturating end, as in collect_reserved().
                range_end = resource.end == ~(uint64_t)0 ?
                    ~(uint64_t)0 : (uint64_t)resource.end + 1;
            } else if (tuple == 0) {
                rmem = of_reserved_mem_lookup(node);
                if (!rmem || !rmem->size) {
                    break;
                }
                fallback = 1;
                range_start = (uint64_t)rmem->base;
                range_end = (uint64_t)rmem->size >
                        ~(uint64_t)0 - range_start ?
                    ~(uint64_t)0 :
                    range_start + (uint64_t)rmem->size;
            } else {
                break;
            }
            if (pa >= range_start && pa < range_end) {
                of_node_put(node);
                of_node_put(parent);
                return range_end;
            }
            if (fallback) {
                break;
            }
        }
    }
    of_node_put(parent);
    return pa;
}

// Is every page of [pa, pa + bytes) RAM: System RAM, or a DT
// reserved-memory region (see dt_reserved_end())? A hole in the middle of
// a caller-named framebuffer would make the first/last-page test call the
// range WB and then clean a device or absent page.
static int range_is_ram(uint64_t pa, uint64_t bytes)
{
    uint64_t pfn;
    uint64_t first;
    uint64_t last;

    if (bytes == 0 || pa + bytes < pa) {
        return 0;
    }
    first = pa >> PAGE_SHIFT;
    last = (pa + bytes - 1) >> PAGE_SHIFT;
    for (pfn = first; ; pfn++) {
        if (!pfn_valid(pfn)) {
            return 0;
        }
        // pfn_valid() alone is not RAM: a valid PFN in a hole can still
        // lack an iomem System RAM resource (page_is_ram()) and any DT
        // reserved region, and stays refused. A page in a DT region is
        // accepted without one; jump to that region's end aligned DOWN
        // to a page (never past the last page, never less than a page
        // forward) instead of re-walking the tree per page -- a 64 MiB
        // no-map framebuffer is 16384 pages. Landed pages re-run
        // pfn_valid() and page_is_ram() above.
        if (!page_is_ram || !page_is_ram(pfn)) {
            uint64_t at = pfn == first ? pa : pfn << PAGE_SHIFT;
            uint64_t end = dt_reserved_end(at);
            uint64_t jump;

            if (end <= at) {
                return 0;
            }
            if (pfn == last) {
                return 1;
            }
            jump = (end & PAGE_MASK) >> PAGE_SHIFT;
            if (jump > last) {
                jump = last;
            }
            if (jump <= pfn) {
                jump = pfn + 1;
            }
            pfn = jump - 1;
            continue;
        }
        if (pfn == last) {
            return 1;
        }
    }
}

// Bytes available from pa to the end of the reserved region that holds it, or
// 0 when pa is not inside one. A caller-named framebuffer inside reserved
// memory has a known size, so one frame that does not fit is a refused request
// rather than a write past the buffer the bootloader reserved.
static uint64_t reserved_bytes_at(uint64_t pa)
{
    uint32_t index;

    for (index = 0; index < reserved_count; index++) {
        if (pa >= reserved_ranges[index].start && pa < reserved_ranges[index].end) {
            return reserved_ranges[index].end - pa;
        }
    }
    return 0;
}

static int add_ram_range(uint64_t start, uint64_t end)
{
    int index;

    // An empty range is no range, not an error; a nonzero range that
    // does not fit the table is, so the caller can refuse instead of
    // searching a silently truncated map.
    if (end <= start) {
        return 0;
    }
    if (ram_range_count == PA1Q_RAM_RANGES) {
        return -ENOSPC;
    }
    for (index = ram_range_count;
         index > 0 && ram_ranges[index - 1].end < end; index--) {
        ram_ranges[index] = ram_ranges[index - 1];
    }
    ram_ranges[index].start = start;
    ram_ranges[index].end = end;
    ram_range_count++;
    return 0;
}

// The DRAM the window must fit in. The bootloader patches the device tree's
// /memory node at boot (the DTB carried in vendor_boot has zeros), so the live
// tree is the first answer -- its ranges are the ones the firmware handed the
// kernel. iomem is only a fallback, and there the entry that contains the
// linear map's base wins: a vendor tree can keep a present-but-reserved region
// far above DRAM, and taking the highest end then picks memory that
// alloc_contig_range() can never hand out.
static uint64_t dram_bounds(uint64_t *low)
{
    struct device_node *node;
    struct resource resource;
    // ~0ull, not 0: a bank starting at 0 is a real bank, and 0 would
    // read as "unset" for every later bank and give away the low bound.
    uint64_t start = ~0ull;
    uint64_t end = 0;
    int index;

    ram_range_count = 0;
    for_each_node_by_type(node, "memory") {
        for (index = 0; of_address_to_resource(node, index, &resource) == 0;
             index++) {
            uint64_t first = (uint64_t)resource.start;
            uint64_t last = (uint64_t)resource.end + 1;

            if (last <= first) {
                // A size-0 reg lands here: of_address_to_resource() sets
                // end = start + 0 - 1, so last wraps to 0. The vendor_boot
                // tree's /memory is exactly that placeholder; the bootloader
                // fills it at runtime.
                continue;
            }
            if (add_ram_range(first, last)) {
                pr_err("pa1q: more than %d memory ranges; refusing\n",
                       PA1Q_RAM_RANGES);
                return 0;
            }
        }
        // No of_node_put here: the for_each_node_by_type increment puts this
        // node's reference when it fetches the next one.
    }
    if (ram_range_count != 0) {
        for (index = 0; index < ram_range_count; index++) {
            pr_info("pa1q: memory %llx..%llx (device tree)\n",
                    (unsigned long long)ram_ranges[index].start,
                    (unsigned long long)ram_ranges[index].end);
            if (ram_ranges[index].start < start) {
                start = ram_ranges[index].start;
            }
            if (ram_ranges[index].end > end) {
                end = ram_ranges[index].end;
            }
        }
        *low = start;
        // Largest end tracked explicitly above, not read off the list:
        // add_ram_range() sorts descending by end, so [0] is the largest
        // and the last element the smallest. Returning the last element
        // clamped every bank above the smallest end in place_window().
        return end;
    }

    pr_warn("pa1q: the device tree has no usable /memory range; reading iomem\n");
    {
        struct resource *entry;

        for (entry = iomem_resource.child; entry; entry = entry->sibling) {
            uint64_t first, last;

            if ((entry->flags & IORESOURCE_SYSTEM_RAM) != IORESOURCE_SYSTEM_RAM) {
                continue;
            }
            first = (uint64_t)entry->start;
            last = (uint64_t)entry->end + 1;
            if (last <= first) {
                continue;
            }
            pr_info("pa1q: RAM %llx..%llx (iomem)\n",
                    (unsigned long long)first, (unsigned long long)last);
            if (first <= (uint64_t)memstart_addr &&
                (uint64_t)memstart_addr < last) {
                add_ram_range(first, last);
                *low = first;
                return last;
            }
            if (last > end) {
                start = first;
                end = last;
            }
        }
    }
    if (end > start) {
        pr_warn("pa1q: no RAM entry holds %llx; using the highest (%llx..%llx)\n",
                (unsigned long long)memstart_addr, (unsigned long long)start,
                (unsigned long long)end);
        add_ram_range(start, end);
        *low = start;
        return end;
    }
    return 0;
}

// The regions inside /memory that are not RAM to us: the bootloader's splash
// carveout, the trusted-UI VM, and every reserved-memory child. Every reg
// tuple of a child counts (a multi-tuple reg is several regions), and a
// child with no tuple was sized at boot (size/alloc-ranges): the early scan
// registered its chosen base/size, so of_reserved_mem_lookup() recovers the
// address there. A child the scan never registered has neither and stays
// unexcluded here, with its pages still reserved against the allocator.
// The allocator would refuse their pages, but the *window* is what XNU will treat
// as RAM, so it must not cover them either. "reusable" is a Linux promise, not
// ours: a remote VM or the bootloader may still own those bytes, so they are
// excluded too. The list is sized from the tree; a tree with more children than
// the module tracks is refused rather than partially honoured.
static int collect_reserved(void)
{
    struct device_node *parent;
    struct device_node *node;
    struct pa1q_exclude *ranges;
    uint32_t count = 0;
    uint32_t index = 0;

    reserved_count = 0;
    parent = of_find_node_by_name(NULL, "reserved-memory");
    if (!parent) {
        return 0;
    }
    for_each_child_of_node(parent, node) {
        struct resource resource;
        struct reserved_mem *rmem;
        int tuple;

        for (tuple = 0;
             of_address_to_resource(node, tuple, &resource) == 0;
             tuple++) {
            count++;
        }
        if (tuple == 0) {
            rmem = of_reserved_mem_lookup(node);
            if (rmem && rmem->size) {
                count++;
            }
        }
    }
    // Three slots belong to the live framebuffer, the panic region and the
    // stub's stack, which are ordinary RAM and not in this list. Without
    // room for all three the search runs unexcluded and the overlap
    // guards refuse afterwards, so say so here.
    if (count > PA1Q_RESERVED_MAX - 3) {
        pr_err("pa1q: %u reserved regions, more than the %d that leave room for the framebuffer, pram and stub stack\n",
               count, PA1Q_RESERVED_MAX - 3);
        of_node_put(parent);
        return -ENOSPC;
    }
    // Three spare slots: the jump also excludes the live framebuffer, the
    // panic region and the stub's stack, which are ordinary RAM and not
    // in this list.
    ranges = kvmalloc_array(count + 3, sizeof(*ranges), GFP_KERNEL);
    if (!ranges) {
        of_node_put(parent);
        return -ENOMEM;
    }
    for_each_child_of_node(parent, node) {
        struct resource resource;
        struct reserved_mem *rmem;
        int tuple;
        int fallback = 0;

        // Same enumeration as the count pass above, so index can only
        // pass the allocation if the tree grew between the passes.
        for (tuple = 0; ; tuple++) {
            uint64_t range_start;
            uint64_t range_end;

            if (of_address_to_resource(node, tuple, &resource) == 0) {
                range_start = (uint64_t)resource.start;
                // Saturate instead of wrapping: end+1 at the top of the
                // address space would invert the range and the gap walker
                // would silently drop the exclusion entirely.
                range_end = resource.end == ~(uint64_t)0 ?
                    ~(uint64_t)0 : (uint64_t)resource.end + 1;
            } else if (tuple == 0) {
                rmem = of_reserved_mem_lookup(node);
                if (!rmem || !rmem->size) {
                    break;
                }
                fallback = 1;
                range_start = (uint64_t)rmem->base;
                // Saturating end, as for a reg tuple above.
                range_end = (uint64_t)rmem->size >
                        ~(uint64_t)0 - range_start ?
                    ~(uint64_t)0 :
                    range_start + (uint64_t)rmem->size;
            } else {
                break;
            }
            if (index >= count + 3) {
                pr_err("pa1q: reserved-memory grew during collection; refusing\n");
                of_node_put(node);
                of_node_put(parent);
                kvfree(ranges);
                return -ENOSPC;
            }
            ranges[index].start = range_start;
            ranges[index].end = range_end;
            pr_info("pa1q: reserved %llx..%llx %s\n",
                    (unsigned long long)range_start,
                    (unsigned long long)range_end,
                    node->name ? node->name : "?");
            index++;
            if (fallback) {
                break;
            }
        }
    }
    of_node_put(parent);
    reserved_ranges = ranges;
    reserved_count = index;
    reserved_capacity = (int)count + 3;
    pr_info("pa1q: %u reserved regions from the live tree\n", reserved_count);
    return 0;
}

// Some ranges the jump depends on are ordinary System RAM by the time the
// module runs: the live scanout buffer is, and so is the harness panic log, so
// neither is in the tree's reserved-memory list. Add each to the exclusion list
// before the search: the window then goes around it. If the list is full the
// search proceeds unexcluded, and the guards before the jump still refuse a
// framebuffer or panic region XNU's window would overwrite.
static int exclude_range(uint64_t pa, uint64_t bytes, const char *what)
{
    if (!pa || !bytes) {
        return 0;
    }
    if (reserved_count >= PA1Q_MAX_EXCLUDE) {
        pr_warn("pa1q: %d reserved regions already, %s is not excluded\n",
                reserved_count, what);
        return -ENOSPC;
    }
    if (!reserved_ranges) {
        // Three: the init path excludes pram, the framebuffer and the
        // stub's stack before the window search.
        reserved_ranges = kvmalloc_array(3, sizeof(*reserved_ranges), GFP_KERNEL);
        if (!reserved_ranges) {
            return -ENOMEM;
        }
        reserved_capacity = 3;
    }
    if (reserved_count >= reserved_capacity) {
        pr_warn("pa1q: the reserved list has no room for %s\n", what);
        return -ENOSPC;
    }
    reserved_ranges[reserved_count].start = pa;
    // Saturate instead of wrapping: an inverted [pa, end) range would be
    // silently dropped by the gap walker, losing the exclusion entirely.
    reserved_ranges[reserved_count].end =
        bytes > ~(uint64_t)0 - pa ? ~(uint64_t)0 : pa + bytes;
    reserved_count++;
    pr_info("pa1q: %s %lx+%llu excluded from the window search\n", what,
            (unsigned long)pa, (unsigned long long)bytes);
    return 0;
}

// Does [start, end) touch a CMA pageblock? Those are the large contiguous
// regions Android reserves, and alloc_contig_range(MIGRATE_MOVABLE) can never
// take one (has_unmovable_pages() treats a CMA page as unmovable).
static int range_overlaps_cma(uint64_t start, uint64_t end)
{
    unsigned long pfn = start >> PAGE_SHIFT;
    unsigned long last = (end + PAGE_SIZE - 1) >> PAGE_SHIFT;

    for (; pfn < last; pfn = pageblock_end_pfn(pfn)) {
        // An invalid pfn has no struct page to read migrate type from.
        // Treat it as overlapping: the wet-run CMA attempt it enables fails
        // cleanly inside alloc_contig_range(), and reserve_range() already
        // refused such a range before calling this.
        if (!pfn_valid(pfn) || is_migrate_cma_page(pfn_to_page(pfn))) {
            return 1;
        }
    }
    return 0;
}

// Is every pageblock in [start, end) CMA? Taking an all-CMA range as
// MIGRATE_CMA and giving it back leaves every pageblock marked CMA, so even a
// dry run may use it and leave the phone's memory map as it found it. On a
// long-lived boot the CMA regions are often the only contiguous space left;
// refusing them would make a rehearsal need a reboot again.
static int range_all_cma(uint64_t start, uint64_t end)
{
    unsigned long pfn = start >> PAGE_SHIFT;
    unsigned long last = (end + PAGE_SIZE - 1) >> PAGE_SHIFT;

    for (; pfn < last; pfn = pageblock_end_pfn(pfn)) {
        if (!pfn_valid(pfn) || !is_migrate_cma_page(pfn_to_page(pfn))) {
            return 0;
        }
    }
    return 1;
}

static int range_all_movable(uint64_t start, uint64_t end)
{
    unsigned long pfn = start >> PAGE_SHIFT;
    unsigned long last = (end + PAGE_SIZE - 1) >> PAGE_SHIFT;

    for (; pfn < last; pfn = pageblock_end_pfn(pfn)) {
        if (!pfn_valid(pfn) || get_pageblock_migratetype(pfn_to_page(pfn)) != MIGRATE_MOVABLE) {
            return 0;
        }
    }
    return 1;
}

// Why would has_unmovable_pages() stop in this range? The first page that is
// neither free nor movable is the one alloc_contig_range() cannot migrate, and
// its reason says which kind of pinning is in the way.
static const char *page_reason(struct page *page)
{
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 16, 0)
    // 4.14 has no folios: the page is its own folio.
    if (is_migrate_cma_page(page)) { return "cma"; }
    if (PageReserved(page)) { return "reserved"; }
    if (zid_is_virt(zone_idx(page_zone(page)))) { return "virt"; }
    if (PageHuge(page) || PageTransCompound(page)) {
        if (PageHuge(page) || PageLRU(page) || PageMovable(page)) {
            return "movable";
        }
        return "huge";
    }
#else
    struct folio *folio = page_folio(page);

    if (is_migrate_cma_page(page)) { return "cma"; }
    if (PageReserved(page)) { return "reserved"; }
    // has_unmovable_pages() assumes a virtual zone is movable once reserved
    // pages are out of the way, so a slab page there is not the blocker.
    if (zid_is_virt(zone_idx(page_zone(page)))) { return "virt"; }
    if (PageHuge(page) || PageTransCompound(page)) {
        if (PageHuge(page) || folio_test_lru(folio) || __folio_test_movable(folio)) {
            return "movable";
        }
        return "huge";
    }
#endif
    if (page_ref_count(page) == 0) { return "free"; }
    if (__PageMovable(page) || PageLRU(page)) { return "movable"; }
    if (PageSlab(page)) { return "slab"; }
    return "pinned";
}

static void describe_range(uint64_t start, uint64_t end)
{
    // alloc_contig_range() isolates whole pageblocks, so check the bytes it will
    // check, not just the requested sub-range: an unmovable page in the tail of
    // the last pageblock refuses the claim just as surely as one in the middle.
    unsigned long first_pfn = pageblock_start_pfn(start >> PAGE_SHIFT);
    unsigned long last_pfn = pageblock_align((end + PAGE_SIZE - 1) >> PAGE_SHIFT);
    unsigned long pfn;
    unsigned long first = 0;
    const char *why = "none";

    for (pfn = first_pfn; pfn < last_pfn; pfn++) {
        const char *reason;

        // The pageblock tail can run past the validated sub-range into
        // non-RAM; pfn_to_page() there names no page to interrogate.
        if (!pfn_valid(pfn)) {
            first = pfn << PAGE_SHIFT;
            why = "not-ram";
            break;
        }
        reason = page_reason(pfn_to_page(pfn));

        if (strcmp(reason, "free") == 0 || strcmp(reason, "movable") == 0 ||
            strcmp(reason, "virt") == 0) {
            continue;
        }
        first = pfn << PAGE_SHIFT;
        why = reason;
        break;
    }
    pr_info("pa1q: range %llx..%llx (pageblocks %llx..%llx): all_cma %d overlap_cma %d, first unmovable %llx %s\n",
            (unsigned long long)start, (unsigned long long)end,
            (unsigned long long)(first_pfn << PAGE_SHIFT),
            (unsigned long long)(last_pfn << PAGE_SHIFT),
            range_all_cma(start, end), range_overlaps_cma(start, end),
            (unsigned long long)first, why);
}

// A vmalloc buffer is a set of order-0 pages, so it is unmovable and can sit
// in the middle of the range the scan is asking for. Print the span it covers;
// if the first unmovable page above is inside it, the buffer is the reason.
static void describe_buffer(const char *name, const void *buffer, size_t bytes)
{
    unsigned long first = ~0ul;
    unsigned long last = 0;
    size_t offset;

    for (offset = 0; offset < bytes; offset += PAGE_SIZE) {
        struct page *page = vmalloc_to_page((const char *)buffer + offset);
        unsigned long pfn;

        if (!page) {
            continue;
        }
        pfn = page_to_pfn(page);
        if (pfn < first) { first = pfn; }
        if (pfn > last) { last = pfn; }
    }
    if (first != ~0ul) {
        pr_info("pa1q: %s %zu bytes spans %llx..%llx\n", name, bytes,
                (unsigned long long)(first << PAGE_SHIFT),
                (unsigned long long)((last + 1) << PAGE_SHIFT));
    }
}

// Take [start, end) away from the page allocator. alloc_contig_range() migrates
// movable pages out and fails on anything it cannot move -- a page table, a
// slab, a reserved hole. That failure is the point: the module is about to
// write over this memory with the MMU and its own code still live, so a range
// that still contains something in use is a reason not to jump, not a warning.
static int reserve_range(uint64_t start, uint64_t end)
{
    unsigned long first = start >> PAGE_SHIFT;
    unsigned long last = (end + PAGE_SIZE - 1) >> PAGE_SHIFT;
    unsigned long pfn;
    int status;

    for (pfn = first; pfn < last; pfn++) {
        if (!pfn_valid(pfn)) {
            pr_err("pa1q: %llx is not RAM\n", (unsigned long long)start);
            return -EINVAL;
        }
    }
    if (range_all_cma(start, end)) {
        // Every pageblock in the range is CMA, so asking for CMA is safe even
        // in a dry run: alloc_contig_range() stamps the requested type on
        // the blocks (undo_isolate_page_range on failure, free_contig_range
        // leaving it on success), and CMA is what they already are. CMA is
        // also the pool built for large contiguous allocations, and on a
        // fragmented boot it is usually the only one with a free ~20 MB run
        // left.
        cma_probes++;
        status = alloc_contig_range(first, last, MIGRATE_CMA, GFP_KERNEL);
    } else if (!go && !range_all_movable(start, end)) {
        // alloc_contig_range() stamps its migratetype on the pageblocks it
        // touches and nothing stamps it back: free_contig_range() is a
        // plain per-page free in this tree. A dry run that probed a mixed
        // range as MOVABLE would permanently convert its CMA/UNMOVABLE
        // blocks, breaking later CMA users on a phone that keeps running.
        // Probe only all-MOVABLE ranges dry; a wet run keeps the MOVABLE
        // attempt below because Linux is about to be replaced.
        return -EBUSY;
    } else {
        status = alloc_contig_range(first, last, MIGRATE_MOVABLE, GFP_KERNEL);
        if (status && go && range_overlaps_cma(start, end)) {
            // A wet run may also take a range that only touches CMA: the jump
            // is about to replace Linux, so converting the mixed pageblocks
            // does not matter. A dry run must not, or it would leave the
            // change behind on the running phone. The overlap test keeps this
            // off ordinary memory, where it would convert pageblocks to CMA
            // for nothing.
            status = alloc_contig_range(first, last, MIGRATE_CMA, GFP_KERNEL);
        }
    }
    if (status) {
        // The scan below asks the same question of many candidates; a dozen
        // refusals says what the top of RAM looks like, a thousand lines do not.
        if (reserve_warnings > 0) {
            reserve_warnings--;
            pr_warn("pa1q: cannot take %llx..%llx from the allocator (%d)\n",
                    (unsigned long long)start, (unsigned long long)end, status);
        }
        return status;
    }
    if (reservation_count == RESERVE_MAX) {
        free_contig_range(first, last - first);
        return -ENOMEM;
    }
    reservations[reservation_count].pfn = first;
    reservations[reservation_count].pages = last - first;
    reservations[reservation_count].held = 1;
    reservation_count++;
    return 0;
}

static void release_reservations(void)
{
    int index;

    for (index = 0; index < reservation_count; index++) {
        if (reservations[index].held) {
            free_contig_range(reservations[index].pfn, reservations[index].pages);
            reservations[index].held = 0;
        }
    }
    reservation_count = 0;
}

static int reserve_window(uint64_t candidate, uint64_t need)
{
    // One claim, one pageblock-aligned range. The stub page is the last page of
    // the claim, and the stack is allocated before the search and excluded
    // from it. A second range
    // below the window used to force the whole pageblock below it to be clean,
    // which rejected a bank that starts exactly at the window base.
    return reserve_range(candidate, candidate + need);
}

static uint64_t align_up_block(uint64_t value)
{
    return (value + PA1Q_BLOCK - 1) & ~(PA1Q_BLOCK - 1);
}

static uint64_t align_down_block(uint64_t value)
{
    return value & ~(PA1Q_BLOCK - 1);
}

static int place_window(uint64_t used, uint64_t max_size, uint64_t start, uint64_t end,
                        uint64_t *base, uint64_t *size)
{
    uint64_t need = pa1q_window_need(used);
    uint64_t min_window = align_up_block(used + PA1Q_BLOCK);
    int attempts = 0;
    int index;

    if (need == 0 || min_window > max_size) {
        return -ENOMEM;
    }

    if (window_force) {
        uint64_t forced = align_down_block(max_size);
        uint64_t bank_end = 0;

        // A forced base must sit in a RAM bank, and the advertised window
        // must stop at that bank's end: memremap() rejects a range that
        // spans a no-map hole between banks, and the tree's size is only
        // an upper bound. Cap the window at the end of the bank that
        // holds the base, clamped to the global bounds, before the
        // reserved regions below narrow it further.
        for (index = 0; index < ram_range_count; index++) {
            uint64_t low = ram_ranges[index].start;
            uint64_t high = ram_ranges[index].end;

            if (low < start) { low = start; }
            if (high > end) { high = end; }
            if (window_force >= low && window_force < high) {
                bank_end = high;
                break;
            }
        }
        if (!bank_end) {
            return -ENOMEM;
        }
        if (align_down_block(bank_end - window_force) < forced) {
            forced = align_down_block(bank_end - window_force);
        }

        // A forced base must still stop at the next reserved region.
        for (index = 0; index < reserved_count; index++) {
            uint64_t at = reserved_ranges[index].start;

            // A reserved range containing the base is not capped by the
            // start test below (its start is at or below the base): refuse
            // the forced window outright. Reusable regions count here --
            // their pages are allocator-owned, so alloc_contig_range()
            // would succeed over them while another owner may still hold
            // the bytes.
            if (window_force >= at && window_force < reserved_ranges[index].end) {
                return -ENOMEM;
            }
            if (at > window_force && at - window_force < forced) {
                forced = align_down_block(at - window_force);
            }
        }
        if (forced < min_window || window_force < start || window_force > end ||
            forced > end - window_force) {
            return -ENOMEM;
        }
        if (reserve_window(window_force, need) == 0) {
            *base = window_force;
            *size = forced;
            return 0;
        }
        release_reservations();
        return -EBUSY;
    }

    // Walk every bank, split it around the reserved regions, and try the
    // largest hole first. The window is as large as the hole allows, up to the
    // ADT's size: a hole below 256 MiB is still usable, and the 192 MiB bank
    // that holds the trusted-UI VM and the splash was never searched while the
    // rule was "the whole window must fit". The base starts at the hole's low
    // edge, which gives the largest window; each 2 MiB step trades 2 MiB of
    // window for another claim position, so a fragmented hole gets many tries.
    for (index = 0; index < ram_range_count; index++) {
        uint64_t low = ram_ranges[index].start;
        uint64_t high = ram_ranges[index].end;
        uint32_t gap_count;
        uint32_t left;

        if (low < start) { low = start; }
        if (high > end) { high = end; }
        if (low >= high) { continue; }
        gap_count = pa1q_gaps(low, high, reserved_ranges, (uint32_t)reserved_count,
                              place_gaps, PA1Q_GAP_MAX);
        left = gap_count;
        while (left > 0) {
            uint32_t best = PA1Q_GAP_MAX;
            uint64_t best_bytes = 0;
            uint64_t gap_start;
            uint64_t gap_end;
            uint64_t candidate;
            uint32_t gap;

            for (gap = 0; gap < gap_count; gap++) {
                uint64_t bytes = place_gaps[gap].end - place_gaps[gap].start;

                if (bytes >= min_window && bytes > best_bytes) {
                    best = gap;
                    best_bytes = bytes;
                }
            }
            if (best == PA1Q_GAP_MAX) {
                break;
            }
            gap_start = place_gaps[best].start;
            gap_end = place_gaps[best].end;
            place_gaps[best].end = place_gaps[best].start; // consume it
            left--;

            pr_info("pa1q: gap %llx..%llx (%llu bytes)%s\n",
                    (unsigned long long)gap_start, (unsigned long long)gap_end,
                    (unsigned long long)(gap_end - gap_start),
                    best_bytes > max_size ? ", the tree caps the window" : "");
            if (describe_budget > 0) {
                describe_budget--;
                describe_range(gap_start, gap_start + need);
            }

            for (candidate = gap_start; gap_end - candidate >= min_window;
                 candidate += PA1Q_BLOCK) {
                uint64_t window_size = align_down_block(gap_end - candidate);

                if (window_size > max_size) {
                    window_size = align_down_block(max_size);
                }
                if (window_size < min_window) {
                    break;
                }
                if (reserve_window(candidate, need) == 0) {
                    pr_info("pa1q: window %llx..%llx (%llu bytes) after %d probes\n",
                            (unsigned long long)candidate,
                            (unsigned long long)(candidate + window_size),
                            (unsigned long long)window_size, attempts + 1);
                    *base = candidate;
                    *size = window_size;
                    return 0;
                }
                release_reservations();
                if (++attempts >= PA1Q_SCAN_ATTEMPTS) {
                    pr_warn("pa1q: no free window after %d probes (last at %llx)\n",
                            attempts, (unsigned long long)candidate);
                    return -EBUSY;
                }
            }
        }
    }
    pr_warn("pa1q: no %llu-byte claim in %d RAM ranges (reserved %d, all-CMA probes %d)\n",
            (unsigned long long)need, ram_range_count, reserved_count, cma_probes);
    return -EBUSY;
}

// Progress breadcrumbs live in window/pa1q_screen.h: the same file the host
// test runs, so the fill and the font drawing are proven off the phone.

static void halt(void)
{
    // A wfi with an IRQ pending returns immediately, and the caller may reach
    // here before the jump masks them; stop the CPU for real.
    local_irq_disable();
    for (;;) {
        asm volatile("wfi");
    }
}

// Secondaries are powered off by the loader before this module loads
// (go.c writes sysfs online=0: device_offline -> cpu_down -> PSCI CPU_OFF,
// the machine_shutdown() path, kernel/cpu.c). All this module does about
// CPUs is refuse the jump unless exactly one is online (below), then
// cpu_hotplug_disable() at the one-way door so nothing onlines a core
// behind the branch. A spin park is not a substitute: smp_send_stop()
// leaves the core ON in cpu_park_loop executing this image's memory, and
// XNU's PSCI CPU_ON answers ALREADY_ON.

// dcache_clean_inval_poc() is an assembly alias (SYM_FUNC_ALIAS, not
// SYM_TYPED_FUNC_START) with no kCFI type preamble. Calling it through the
// kallsyms pointer makes kCFI compare the call site's type against whatever
// bytes precede the alias and panic: "CFI failure ... target:
// dcache_clean_inval_poc". The prototype itself is correct (asm/cacheflush.h);
// __nocfi drops the check for this one call. noinline keeps __nocfi attached:
// inlined into its kCFI-instrumented caller, the check comes back.
static __nocfi noinline void clean_poc_range(unsigned long start, unsigned long end)
{
    clean_poc(start, end);
}

// The screen state is shared with the host test (window/pa1q_screen.h): the
// fill, the font drawing and the bounds live there, and this file only owns
// the kernel-side clean.
static struct pa1q_screen screen;
static struct pa1q_font screen_font;

// Repaint and, for a WB mapping of System RAM, clean the frame to the point of
// coherency so the DPU reads what was written. A device mapping needs none.
static void screen_redraw_clean(void)
{
    pa1q_screen_redraw(&screen);
    if (screen.ram && screen.fb) {
        clean_poc_range((unsigned long)screen.fb,
                        (unsigned long)screen.fb +
                        screen.row_bytes * screen.height);
    }
    // The panel is in command mode: it keeps the frame it last latched, so a
    // write into DDR is not scanned again. Flush the pipes that fetch this
    // buffer and the next TE latches the new frame (injector/dpu_kick.c).
    if (kick && screen.fb) {
        pa1q_dpu_kick();
    }
}

// Append a line and repaint. Before the framebuffer is mapped the line is only
// buffered; the first screen_stage() after the map draws the whole backlog.
static void screen_log(const char *fmt, ...)
{
    va_list ap;

    va_start(ap, fmt);
    pa1q_screen_add(&screen, fmt, ap);
    va_end(ap);
    screen_redraw_clean();
}

static void screen_stage(uint32_t color, const char *fmt, ...)
{
    va_list ap;

    screen.bar = color;
    va_start(ap, fmt);
    pa1q_screen_add(&screen, fmt, ap);
    va_end(ap);
    screen_redraw_clean();
}

// Android arms the Gunyah primary-VM watchdog through gh_virt_wdt.ko
// (qcom_wdt_core.ko: bark 20000 ms, bite 23000 ms, pet every 9360 ms). Once the
// CPUs are parked and the jump is next, nothing can pet it: a kernel that hangs
// before it arms its own watchdog (GunyahWdog.c, later in boot_progress_start)
// would be reset by the hypervisor instead of staying on the screen. Disable it
// with the call the phone's own driver makes (GunyahWdog.h: CONTROL
// 0x86000005, w1 = 2). A nonzero return means unimplemented or already off, and
// leaves whatever the firmware had in place. SMC32, conduit SMC, like Android.
// The call ID is not in the Linux tree, so presence of the live watchdog node
// is the only signal that this firmware speaks it. On anything else the SMC
// traps, and after the other CPUs are parked nothing can take the fault.
static int gunyah_watchdog_described(void)
{
    struct device_node *node = of_find_node_by_name(NULL, "qcom,gh-watchdog");

    /* This firmware names the node by the binding string and gives it no
     * compatible, so the name is the primary key; a conforming tree names it
     * watchdog@... and sets the compatible. */
    if (!node) {
        node = of_find_compatible_node(NULL, NULL, "qcom,gh-watchdog");
    }

    if (!node) {
        return 0;
    }
    of_node_put(node);
    return 1;
}

static long gunyah_watchdog_disable(void)
{
    register uint64_t x0 asm("x0") = 0x86000005u;
    register uint64_t x1 asm("x1") = 2;
    register uint64_t x2 asm("x2") = 0;
    register uint64_t x3 asm("x3") = 0;

    asm volatile("smc #0"
                 : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3)
                 :
                 : "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12",
                   "x13", "x14", "x15", "x16", "x17", "memory");
    return (long)x0;
}

// The layout says "the tree disagrees"; the tree is an input file, so a loader
// mistake (a --trust or --ramdisk the tree does not name, or the reverse) is
// the common cause. Say which pair is wrong.
static void explain_layout_error(int status, const void *adt, uint64_t adt_len,
                                 uint64_t trust_len, uint64_t ramdisk_len)
{
    struct pa1q_adt declarations;

    if (status != PA1Q_ERR_ADT) {
        return;
    }
    if (pa1q_scan_adt(adt, adt_len, &declarations) != PA1Q_OK) {
        pr_err("pa1q: the device tree does not parse\n");
    } else if (declarations.has_trust != (trust_len != 0)) {
        pr_err("pa1q: trust: the tree %s one, the loader passed %llu bytes\n",
               declarations.has_trust ? "names" : "names no",
               (unsigned long long)trust_len);
    } else if (declarations.has_ramdisk != (ramdisk_len != 0)) {
        pr_err("pa1q: ramdisk: the tree %s one, the loader passed %llu bytes\n",
               declarations.has_ramdisk ? "names" : "names no",
               (unsigned long long)ramdisk_len);
    } else if (declarations.packed) {
        pr_err("pa1q: packed ramdisks are not supported\n");
    } else {
        pr_err("pa1q: the DRAM pair in the tree is incomplete, or the tree is not this phone's\n");
    }
}

/* PA1Q_LINUX_FDT_BEGIN */
// Little-endian header readers for the PA1QLIN1 blob and the arm64 Image
// header, and the big-endian FDT patcher below. The patcher is pure byte
// work (no kernel calls) so the host test extracts this marked region and
// runs it against dtc output; every refusal is a return code, the caller
// owns the pr_err.
static uint32_t pa1q_get_le32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t pa1q_get_le64(const uint8_t *p)
{
    return (uint64_t)pa1q_get_le32(p) | ((uint64_t)pa1q_get_le32(p + 4) << 32);
}

static uint32_t pa1q_get_be32(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static void pa1q_put_be32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

#define PA1Q_FDT_BEGIN_NODE 1u
#define PA1Q_FDT_END_NODE 2u
#define PA1Q_FDT_PROP 3u
#define PA1Q_FDT_NOP 4u
#define PA1Q_FDT_END 9u

struct pa1q_fdt_prop {
    const char *name;
    const uint8_t *value;
    uint32_t len;
};

static uint64_t pa1q_fdt_align4(uint64_t v)
{
    return (v + 3) & ~(uint64_t)3;
}

// NUL-terminated string inside a bounded block; returns its length without
// the NUL, or (uint64_t)-1 when no NUL lands inside.
static uint64_t pa1q_fdt_str_len(const uint8_t *block, uint64_t block_len,
                                 uint64_t off)
{
    uint64_t i;

    if (off >= block_len) {
        return (uint64_t)-1;
    }
    for (i = off; i < block_len; i++) {
        if (block[i] == 0) {
            return i - off;
        }
    }
    return (uint64_t)-1;
}

// Index of the wanted property whose name sits at strings+nameoff, or -1.
// The name was validated NUL-terminated by the walker before this call.
static int pa1q_fdt_wanted(const struct pa1q_fdt_prop *props, int nprops,
                           const uint8_t *strings, uint64_t strings_len,
                           uint64_t nameoff)
{
    uint64_t len = pa1q_fdt_str_len(strings, strings_len, nameoff);
    int i;

    for (i = 0; i < nprops; i++) {
        uint64_t want = 0;

        while (props[i].name[want] != '\0') {
            want++;
        }
        if (want == len && memcmp(strings + nameoff, props[i].name, len) == 0) {
            return i;
        }
    }
    return -1;
}

static uint64_t pa1q_fdt_emit_prop(uint8_t *dst, uint64_t wp,
                                   const struct pa1q_fdt_prop *prop,
                                   uint32_t nameoff)
{
    pa1q_put_be32(dst + wp, PA1Q_FDT_PROP);
    wp += 4;
    pa1q_put_be32(dst + wp, prop->len);
    wp += 4;
    pa1q_put_be32(dst + wp, nameoff);
    wp += 4;
    memcpy(dst + wp, prop->value, prop->len);
    wp += prop->len;
    while (wp & 3) {
        dst[wp++] = 0;
    }
    return wp;
}

// Walk the FDT structure block once. Scan mode (dst NULL) validates the
// token stream, reports the chosen node's END_NODE offset in *chosen_end
// ((uint64_t)-1 when there is no /chosen child of the root) and the byte
// count of wanted properties inside it in *removed. Copy mode (dst set)
// rewrites the block: wanted properties inside /chosen are dropped and the
// replacements (props[], nameoffs[]) are emitted just before that
// END_NODE. Every offset is bounds-checked against the block before it is
// touched; anything malformed is -EINVAL.
static int pa1q_fdt_walk(const uint8_t *s, uint64_t s_len,
                         const uint8_t *strings, uint64_t strings_len,
                         const struct pa1q_fdt_prop *props, int nprops,
                         const uint32_t *nameoffs,
                         uint8_t *dst, uint64_t *dst_len,
                         uint64_t *chosen_end, uint64_t *removed)
{
    uint64_t pos = 0;
    uint64_t wp = 0;
    int depth = 0;
    int in_chosen = 0;
    int seen_chosen = 0;

    *chosen_end = (uint64_t)-1;
    *removed = 0;
    while (pos + 4 <= s_len) {
        uint32_t token = pa1q_get_be32(s + pos);
        uint64_t token_at = pos;

        if (token == PA1Q_FDT_BEGIN_NODE) {
            uint64_t name_len = pa1q_fdt_str_len(s, s_len, pos + 4);
            uint64_t next;

            if (name_len == (uint64_t)-1) {
                return -EINVAL;
            }
            next = pos + 4 + pa1q_fdt_align4(name_len + 1);
            if (next > s_len) {
                return -EINVAL;
            }
            if (dst) {
                memcpy(dst + wp, s + pos, next - pos);
                wp += next - pos;
            }
            if (depth == 1 && name_len == 6 &&
                memcmp(s + pos + 4, "chosen", 7) == 0) {
                if (seen_chosen) {
                    return -EINVAL;
                }
                seen_chosen = 1;
                in_chosen = 1;
            }
            depth++;
            pos = next;
        } else if (token == PA1Q_FDT_PROP) {
            uint64_t plen;
            uint64_t name_len;
            uint64_t next;
            int wanted = -1;

            if (depth < 1 || pos + 12 > s_len) {
                return -EINVAL;
            }
            plen = pa1q_get_be32(s + pos + 4);
            {
                uint64_t nameoff = pa1q_get_be32(s + pos + 8);

                name_len = pa1q_fdt_str_len(strings, strings_len, nameoff);
                if (name_len == (uint64_t)-1) {
                    return -EINVAL;
                }
                // Only direct /chosen properties (depth 2: root, chosen),
                // never a subnode's.
                if (in_chosen && depth == 2) {
                    wanted = pa1q_fdt_wanted(props, nprops, strings,
                                             strings_len, nameoff);
                }
            }
            next = pa1q_fdt_align4(pos + 12 + plen);
            if (pos + 12 + plen > s_len || next > s_len) {
                return -EINVAL;
            }
            if (wanted >= 0) {
                *removed += next - pos;
            } else if (dst) {
                memcpy(dst + wp, s + pos, next - pos);
                wp += next - pos;
            }
            pos = next;
        } else if (token == PA1Q_FDT_END_NODE) {
            if (depth < 1) {
                return -EINVAL;
            }
            depth--;
            if (in_chosen && depth == 1) {
                int i;

                *chosen_end = token_at;
                in_chosen = 0;
                if (dst) {
                    for (i = 0; i < nprops; i++) {
                        wp = pa1q_fdt_emit_prop(dst, wp, &props[i], nameoffs[i]);
                    }
                }
            }
            if (dst) {
                pa1q_put_be32(dst + wp, token);
                wp += 4;
            }
            pos += 4;
        } else if (token == PA1Q_FDT_NOP) {
            if (dst) {
                pa1q_put_be32(dst + wp, token);
                wp += 4;
            }
            pos += 4;
        } else if (token == PA1Q_FDT_END) {
            uint64_t i;

            if (depth != 0) {
                return -EINVAL;
            }
            pos += 4;
            for (i = pos; i < s_len; i++) {
                if (s[i] != 0) {
                    return -EINVAL;
                }
            }
            if (dst) {
                pa1q_put_be32(dst + wp, token);
                wp += 4;
                *dst_len = wp;
            }
            return 0;
        } else {
            return -EINVAL;
        }
    }
    return -EINVAL;
}

// Rebuild the DTB with /chosen/bootargs (when bootargs is non-empty) and
// /chosen/linux,initrd-start|end (when have_initrd) set to the given
// values. Existing properties of those names inside /chosen are replaced
// wherever they sit; missing ones are appended at the end of the chosen
// node, with missing strings appended to the strings block. The result
// keeps dtc's layout (header+memreserve prefix verbatim, then structure,
// then strings) and grows by the inserted bytes only; out must hold
// dtb_len plus that growth (the caller sizes it from the cmdline length).
// Only the dtc layout is rewritten: a strings block that does not sit
// after the structure block is refused rather than mis-copied.
static int pa1q_linux_patch_dtb(const uint8_t *dtb, uint64_t dtb_len,
                                const char *bootargs,
                                int have_initrd, uint64_t initrd_start,
                                uint64_t initrd_end,
                                uint8_t *out, uint64_t out_cap,
                                uint64_t *out_len)
{
    struct pa1q_fdt_prop props[3];
    uint32_t nameoffs[3];
    uint8_t initrd_bytes[16];
    uint64_t totalsize, off_struct, off_strings;
    uint64_t size_struct, size_strings, new_struct, new_strings, total;
    uint64_t chosen_end, removed, new_struct_len, append_at, wp;
    const uint8_t *s;
    const uint8_t *strings;
    int nprops = 0;
    int i;

    if (dtb_len < 40 || pa1q_get_be32(dtb) != 0xd00dfeedu) {
        return -EINVAL;
    }
    totalsize = pa1q_get_be32(dtb + 4);
    off_struct = pa1q_get_be32(dtb + 8);
    off_strings = pa1q_get_be32(dtb + 12);
    if (pa1q_get_be32(dtb + 20) < 17) { // size_dt_* fields need FDT v17
        return -EINVAL;
    }
    size_strings = pa1q_get_be32(dtb + 32);
    size_struct = pa1q_get_be32(dtb + 36);
    if (totalsize < 40 || totalsize > dtb_len || totalsize > (2ull << 20) ||
        off_struct < 40 || off_struct > totalsize ||
        size_struct > totalsize - off_struct ||
        off_strings < off_struct + size_struct ||
        size_strings > totalsize - off_strings) {
        return -EINVAL;
    }
    s = dtb + off_struct;
    strings = dtb + off_strings;

    if (bootargs && bootargs[0] != '\0') {
        props[nprops].name = "bootargs";
        props[nprops].value = (const uint8_t *)bootargs;
        props[nprops].len = 0;
        while (bootargs[props[nprops].len] != '\0') {
            props[nprops].len++;
        }
        props[nprops].len++; // trailing NUL is part of the string value
        nprops++;
    }
    if (have_initrd) {
        pa1q_put_be32(initrd_bytes, (uint32_t)(initrd_start >> 32));
        pa1q_put_be32(initrd_bytes + 4, (uint32_t)initrd_start);
        pa1q_put_be32(initrd_bytes + 8, (uint32_t)(initrd_end >> 32));
        pa1q_put_be32(initrd_bytes + 12, (uint32_t)initrd_end);
        props[nprops].name = "linux,initrd-start";
        props[nprops].value = initrd_bytes;
        props[nprops].len = 8;
        nprops++;
        props[nprops].name = "linux,initrd-end";
        props[nprops].value = initrd_bytes + 8;
        props[nprops].len = 8;
        nprops++;
    }
    if (nprops == 0) {
        if (totalsize > out_cap) {
            return -ENOSPC;
        }
        memcpy(out, dtb, totalsize);
        *out_len = totalsize;
        return 0;
    }

    if (pa1q_fdt_walk(s, size_struct, strings, size_strings, props, nprops,
                      NULL, NULL, NULL, &chosen_end, &removed) != 0 ||
        chosen_end == (uint64_t)-1) {
        return -EINVAL; // malformed stream, or no /chosen to patch
    }

    // Resolve string offsets: reuse an existing strings-block entry when
    // the name is already there, else append it in prop order.
    append_at = size_strings;
    for (i = 0; i < nprops; i++) {
        uint64_t at = 0;
        int found = 0;

        while (at < size_strings) {
            uint64_t len = pa1q_fdt_str_len(strings, size_strings, at);

            if (len == (uint64_t)-1) {
                return -EINVAL;
            }
            if (len == strlen(props[i].name) &&
                memcmp(strings + at, props[i].name, len) == 0) {
                nameoffs[i] = (uint32_t)at;
                found = 1;
                break;
            }
            at += len + 1;
        }
        if (!found) {
            if (append_at > 0xffffffffull) {
                return -EINVAL;
            }
            nameoffs[i] = (uint32_t)append_at;
            append_at += strlen(props[i].name) + 1;
        }
    }
    new_strings = append_at;

    new_struct = size_struct - removed;
    for (i = 0; i < nprops; i++) {
        new_struct += 12 + pa1q_fdt_align4(props[i].len);
    }
    total = off_struct + new_struct + new_strings;
    if (total > out_cap) {
        return -ENOSPC;
    }

    // Header and memreserve prefix verbatim; header fields patched below.
    memcpy(out, dtb, off_struct);
    if (pa1q_fdt_walk(s, size_struct, strings, size_strings, props, nprops,
                      nameoffs, out + off_struct, &new_struct_len,
                      &chosen_end, &removed) != 0 ||
        new_struct_len != new_struct) {
        return -EINVAL;
    }
    wp = off_struct + new_struct_len;
    memcpy(out + wp, strings, size_strings);
    wp += size_strings;
    for (i = 0; i < nprops; i++) {
        if (nameoffs[i] < size_strings) {
            continue; // reused an existing entry, already copied
        }
        memcpy(out + wp, props[i].name, strlen(props[i].name) + 1);
        wp += strlen(props[i].name) + 1;
    }
    if (wp != total) {
        return -EINVAL;
    }
    pa1q_put_be32(out + 4, (uint32_t)total);
    pa1q_put_be32(out + 12, (uint32_t)(off_struct + new_struct_len));
    pa1q_put_be32(out + 32, (uint32_t)new_strings);
    pa1q_put_be32(out + 36, (uint32_t)new_struct_len);
    *out_len = total;
    return 0;
}
/* PA1Q_LINUX_FDT_END */

// Linux payload mode (linux=1): the loader hands over an arm64 Image plus
// DTB, packed (PA1QLIN1, linux/pack.py) or raw with dtb=/dtb_len=. This
// branch reuses the XNU path's claim/idmap/enter machinery and touches
// nothing else: no framebuffer paint, no DPU kick, no boot_args video
// block (the payload DTB's /chosen carries its own bootargs, patched here
// from cmdline=). The XNU path below is untouched when linux is absent.
//
// RAM layout inside the window: arm64 booting.rst places the Image
// text_offset bytes from a 2 MiB aligned base and calls it at its first
// byte (the header's code0 branch), so the image file starts at
// base + text_offset in RAM regardless of its offset inside the blob,
// and that address is the entry. The DTB and initrd sit just past
// image_span counted from the image start. The span covers the
// kernel BSS, which the file does not store (a71-mainline: span exceeds
// the file by 1.7 MiB) and which booting zeroes: a DTB packed right behind
// the file bytes would be zeroed before it is ever parsed. Sizes are
// validated before any sum is trusted, and every refusal is a pr_err.
#define PA1Q_LINUX_HDR_SIZE 128u
#define PA1Q_LINUX_DTB_MAX (2ull << 20)
// The trampoline pa1q_enter_linux branches to: `mov x1, xzr; br x7`
// (assembled encodings), copied into the stub page at this offset, above
// the 180-byte stub blob. Same identity-mapped page, so fetchable with
// the MMU off.
#define PA1Q_LINUX_TRAMP_OFF 256u
static const uint32_t pa1q_linux_trampoline[2] = { 0xaa1f03e1u, 0xd61f00e0u };

static uint64_t pa1q_linux_align8(uint64_t v)
{
    return (v + 7) & ~(uint64_t)7;
}

static int pa1q_linux_check_image(const uint8_t *img, uint64_t len,
                                  uint64_t *text_off, uint64_t *span)
{
    if (len < 64) {
        pr_err("pa1q: linux image is %llu bytes; its header needs 64\n",
               (unsigned long long)len);
        return -EINVAL;
    }
    if (pa1q_get_le32(img + 56) != 0x644d5241u) {
        pr_err("pa1q: linux image has no ARM\\x64 magic at +56\n");
        return -EINVAL;
    }
    *text_off = pa1q_get_le64(img + 8);
    *span = pa1q_get_le64(img + 16);
    if (pa1q_get_le64(img + 24) & 1) {
        pr_err("pa1q: linux image is big-endian (flags bit 0); refusing\n");
        return -EINVAL;
    }
    if ((*text_off & 0xfff) || *text_off >= (2ull << 20)) {
        pr_err("pa1q: linux image text_offset %llx is not a page-aligned offset inside 2 MiB\n",
               (unsigned long long)*text_off);
        return -EINVAL;
    }
    if (*span && *span < len) {
        pr_err("pa1q: linux image header image_size %llu is smaller than the %llu-byte file\n",
               (unsigned long long)*span, (unsigned long long)len);
        return -EINVAL;
    }
    return 0;
}

// A section range inside the packed blob, checked before any sum: offset
// 8-aligned, at/after the header, and off+size within total (compared as
// size vs total-off so a huge offset cannot wrap).
static int pa1q_linux_range(uint64_t off, uint64_t size, uint64_t total,
                            const char *what)
{
    if (!size || (off & 7) || off < PA1Q_LINUX_HDR_SIZE || off > total ||
        size > total - off) {
        pr_err("pa1q: linux payload %s range %llu+%llu is outside the %llu-byte blob\n",
               what, (unsigned long long)off, (unsigned long long)size,
               (unsigned long long)total);
        return -EINVAL;
    }
    return 0;
}

static int pa1q_linux_ranges_overlap(uint64_t a_off, uint64_t a_size,
                                     uint64_t b_off, uint64_t b_size)
{
    return a_off < b_off + b_size && b_off < a_off + a_size;
}

static int pa1q_linux_check_dtb(const uint8_t *dtb, uint64_t len,
                                uint64_t *totalsize)
{
    uint64_t off_struct, off_strings, size_struct, size_strings;

    if (len < 40) {
        pr_err("pa1q: linux DTB is %llu bytes; its header needs 40\n",
               (unsigned long long)len);
        return -EINVAL;
    }
    if (pa1q_get_be32(dtb) != 0xd00dfeedu) {
        pr_err("pa1q: linux DTB has bad FDT magic\n");
        return -EINVAL;
    }
    *totalsize = pa1q_get_be32(dtb + 4);
    if (*totalsize < 40 || *totalsize > PA1Q_LINUX_DTB_MAX ||
        *totalsize > len) {
        pr_err("pa1q: linux DTB totalsize %llu is outside the %llu-byte buffer (max %llu)\n",
               (unsigned long long)*totalsize, (unsigned long long)len,
               (unsigned long long)PA1Q_LINUX_DTB_MAX);
        return -EINVAL;
    }
    off_struct = pa1q_get_be32(dtb + 8);
    off_strings = pa1q_get_be32(dtb + 12);
    size_strings = pa1q_get_be32(dtb + 32);
    size_struct = pa1q_get_be32(dtb + 36);
    if (off_struct > *totalsize || size_struct > *totalsize - off_struct ||
        off_strings > *totalsize || size_strings > *totalsize - off_strings) {
        pr_err("pa1q: linux DTB structure/strings blocks fall outside totalsize\n");
        return -EINVAL;
    }
    return 0;
}

static int __init pa1q_linux_handoff(void)
{
    struct trans_pgd_info info = { .trans_alloc_page = idmap_alloc };
    struct pa1q_jump jump;
    phys_addr_t ttbr0 = 0;
    unsigned long t0sz = 0;
    uint8_t *blob = NULL;
    uint8_t *dtb_src = NULL;
    uint8_t *dtb_patched = NULL;
    void *window_va = NULL;
    struct page *stack_page = NULL;
    unsigned int stack_order = 0;
    uint64_t stack_pa = 0;
    uint64_t stack_top = 0;
    uint64_t base = 0;
    uint64_t size = 0;
    uint64_t claim_need = 0;
    uint64_t stub_pa = 0;
    uint64_t start = 0;
    uint64_t end = 0;
    uint64_t img_off = 0;
    uint64_t img_len = 0;
    uint64_t text_off = 0;
    uint64_t span = 0;
    uint64_t hdr_text_off = 0;
    uint64_t hdr_span = 0;
    uint64_t dtb_blob_off = 0;
    uint64_t dtb_bytes = 0;
    uint64_t initrd_blob_off = 0;
    uint64_t initrd_len = 0;
    uint64_t dtb_total = 0;
    uint64_t span_eff = 0;
    uint64_t dtb_ram_off = 0;
    uint64_t dtb_slot = 0;
    uint64_t initrd_ram_off = 0;
    uint64_t used = 0;
    uint64_t entry_pa = 0;
    uint64_t dtb_pa = 0;
    uint64_t initrd_start_pa = 0;
    uint64_t initrd_end_pa = 0;
    uint64_t patched_len = 0;
    uint64_t dtb_cap = 0;
    size_t cmdlen = cmdline ? strlen(cmdline) : 0;
    int packed = 0;
    int disable_wdt = 0;
    int hotplug_off = 0;
    long wdt_rc = 0;
    int status = -EINVAL;
    int index;

    pr_info("pa1q: linux image %lu bytes at %lx, dtb %lu bytes at %lx, go=%u\n",
            image_len, image_ptr, dtb_len, dtb_ptr, go);

    if (adt_ptr || adt_len) {
        pr_err("pa1q: linux mode takes no adt=; the DTB rides with the payload\n");
        goto out;
    }
    if (trust_ptr || trust_len || ramdisk_ptr || ramdisk_len) {
        pr_err("pa1q: linux mode takes no trust=/ramdisk=; an initrd rides in the packed blob\n");
        goto out;
    }
    if (fb_pa || fb_pid || fb_user_va || fb_row || fb_width || fb_height ||
        fb_depth || kick) {
        pr_err("pa1q: linux mode skips the framebuffer; drop fb*/kick\n");
        goto out;
    }
    if (!image_ptr || !image_len) {
        pr_err("pa1q: linux mode needs image= and image_len= (PA1QLIN1 blob or raw Image)\n");
        goto out;
    }
    if ((dtb_ptr == 0) != (dtb_len == 0)) {
        pr_err("pa1q: dtb and dtb_len must agree\n");
        goto out;
    }
    if (cmdlen > 1023) {
        pr_err("pa1q: linux cmdline is %zu bytes; the limit is 1023\n", cmdlen);
        goto out;
    }

    blob = vmalloc(image_len);
    if (!blob) {
        pr_err("pa1q: cannot allocate %lu bytes for the linux payload\n",
               image_len);
        status = -ENOMEM;
        goto out;
    }
    if (copy_from_user(blob, (void __user *)image_ptr, image_len)) {
        pr_err("pa1q: cannot copy the linux payload\n");
        status = -EFAULT;
        goto out;
    }

    packed = image_len >= 8 && memcmp(blob, "PA1QLIN1", 8) == 0;
    if (packed) {
        uint64_t total;

        if (dtb_ptr) {
            pr_err("pa1q: a packed linux payload carries its DTB; dtb= is for a raw Image\n");
            goto out;
        }
        if (image_len < PA1Q_LINUX_HDR_SIZE) {
            pr_err("pa1q: linux payload is %lu bytes; its header needs 128\n",
                   image_len);
            goto out;
        }
        if (pa1q_get_le32(blob + 8) != PA1Q_LINUX_HDR_SIZE ||
            pa1q_get_le32(blob + 12) != 1) {
            pr_err("pa1q: linux payload is not a PA1QLIN1 v1 header\n");
            goto out;
        }
        if (pa1q_get_le64(blob + 88) != 8) {
            pr_err("pa1q: linux payload align is not 8\n");
            goto out;
        }
        total = pa1q_get_le64(blob + 80);
        if (total != image_len) {
            pr_err("pa1q: linux payload total_size %llu disagrees with its %lu bytes\n",
                   (unsigned long long)total, image_len);
            goto out;
        }
        img_off = pa1q_get_le64(blob + 16);
        img_len = pa1q_get_le64(blob + 24);
        hdr_text_off = pa1q_get_le64(blob + 32);
        hdr_span = pa1q_get_le64(blob + 40);
        dtb_blob_off = pa1q_get_le64(blob + 48);
        dtb_bytes = pa1q_get_le64(blob + 56);
        initrd_blob_off = pa1q_get_le64(blob + 64);
        initrd_len = pa1q_get_le64(blob + 72);
        if (pa1q_linux_range(img_off, img_len, total, "image") ||
            pa1q_linux_range(dtb_blob_off, dtb_bytes, total, "dtb")) {
            goto out;
        }
        if ((initrd_blob_off == 0) != (initrd_len == 0) ||
            (initrd_len &&
             pa1q_linux_range(initrd_blob_off, initrd_len, total, "initrd"))) {
            pr_err("pa1q: linux payload initrd offset/length must both be 0 or name an in-blob range\n");
            goto out;
        }
        if (pa1q_linux_ranges_overlap(img_off, img_len, dtb_blob_off, dtb_bytes) ||
            (initrd_len &&
             (pa1q_linux_ranges_overlap(img_off, img_len, initrd_blob_off, initrd_len) ||
              pa1q_linux_ranges_overlap(dtb_blob_off, dtb_bytes, initrd_blob_off, initrd_len)))) {
            pr_err("pa1q: linux payload image/dtb/initrd ranges overlap\n");
            goto out;
        }
        status = pa1q_linux_check_image(blob + img_off, img_len, &text_off, &span);
        if (status) {
            goto out;
        }
        if (text_off != hdr_text_off || span != hdr_span) {
            pr_err("pa1q: linux payload header text_offset/span disagree with the stored Image\n");
            status = -EINVAL;
            goto out;
        }
        status = pa1q_linux_check_dtb(blob + dtb_blob_off, dtb_bytes, &dtb_total);
        if (status) {
            goto out;
        }
        if (dtb_total != dtb_bytes) {
            pr_err("pa1q: linux payload dtb_size %llu disagrees with the DTB totalsize %llu\n",
                   (unsigned long long)dtb_bytes, (unsigned long long)dtb_total);
            status = -EINVAL;
            goto out;
        }
    } else {
        if (!dtb_ptr) {
            pr_err("pa1q: linux mode needs dtb= for a raw Image (or a PA1QLIN1 blob as image=)\n");
            goto out;
        }
        img_off = 0;
        img_len = image_len;
        status = pa1q_linux_check_image(blob, img_len, &text_off, &span);
        if (status) {
            goto out;
        }
        dtb_bytes = dtb_len;
        dtb_src = vmalloc(dtb_bytes);
        if (!dtb_src) {
            pr_err("pa1q: cannot allocate %llu bytes for the DTB\n",
                   (unsigned long long)dtb_bytes);
            status = -ENOMEM;
            goto out;
        }
        if (copy_from_user(dtb_src, (void __user *)dtb_ptr, dtb_bytes)) {
            pr_err("pa1q: cannot copy the DTB\n");
            status = -EFAULT;
            goto out;
        }
        status = pa1q_linux_check_dtb(dtb_src, dtb_bytes, &dtb_total);
        if (status) {
            goto out;
        }
        dtb_bytes = dtb_total;
        dtb_blob_off = 0;
        initrd_blob_off = 0;
        initrd_len = 0;
    }

    // RAM layout (see the mode comment above): DTB and initrd sit past the
    // image span, never inside the file's BSS tail. The DTB slot holds the
    // patched copy, whose growth over the stored DTB is bounded by the
    // cmdline plus the inserted tokens/strings.
    span_eff = span ? span : img_len;
    if (span_eff > ~0ull - text_off - 4096) {
        pr_err("pa1q: linux image span %llu at offset %llu overflows\n",
               (unsigned long long)span_eff, (unsigned long long)text_off);
        goto out;
    }
    dtb_ram_off = pa1q_linux_align8(text_off + span_eff);
    dtb_cap = dtb_bytes + (uint64_t)cmdlen + 1024;
    if (dtb_cap < dtb_bytes) {
        pr_err("pa1q: linux DTB size overflows\n");
        goto out;
    }
    dtb_patched = vmalloc((unsigned long)dtb_cap);
    if (!dtb_patched) {
        pr_err("pa1q: cannot allocate %llu bytes for the patched DTB\n",
               (unsigned long long)dtb_cap);
        status = -ENOMEM;
        goto out;
    }
    dtb_slot = pa1q_linux_align8(dtb_cap);
    initrd_ram_off = dtb_ram_off + dtb_slot;
    if (initrd_ram_off < dtb_ram_off ||
        (initrd_len && initrd_len > ~0ull - initrd_ram_off)) {
        pr_err("pa1q: linux RAM layout overflows\n");
        goto out;
    }
    used = pa1q_linux_align8(initrd_len ? initrd_ram_off + initrd_len
                                        : dtb_ram_off + dtb_slot);

    start = (uint64_t)memstart_addr;
    end = 0;
    if (ram_end_param) {
        end = ram_end_param;
        ram_range_count = 0;
        add_ram_range(start, end);
    } else {
        end = dram_bounds(&start);
    }
    if (!end || end <= start) {
        pr_err("pa1q: no DRAM (start %llx end %llx)\n",
               (unsigned long long)start, (unsigned long long)end);
        goto out;
    }
    if (used > end - start) {
        pr_err("pa1q: linux layout %llu bytes does not fit DRAM %llx..%llx\n",
               (unsigned long long)used, (unsigned long long)start,
               (unsigned long long)end);
        goto out;
    }
    status = collect_reserved();
    if (status) {
        pr_err("pa1q: cannot read the reserved-memory list (%d)\n", status);
        goto out;
    }
    if (window_force &&
        (window_force < start || (window_force & (PA1Q_BLOCK - 1)))) {
        pr_err("pa1q: window %lx is not a 2 MiB aligned address above %llx\n",
               window_force, (unsigned long long)start);
        goto out;
    }
    // The stub's stack, allocated and excluded before the search, exactly
    // like the XNU path: a stack allocated after it could land in the
    // window tail the payload owns.
    stack_order = get_order(PA1Q_STACK_BYTES);
    stack_page = alloc_pages(GFP_KERNEL, stack_order);
    if (!stack_page) {
        pr_err("pa1q: cannot allocate the stub's stack\n");
        status = -ENOMEM;
        goto out;
    }
    stack_pa = page_to_phys(stack_page);
    stack_top = stack_pa + PA1Q_STACK_BYTES;
    (void)exclude_range(stack_pa, PA1Q_STACK_BYTES, "stub stack");
    status = place_window(used, end - start, start, end, &base, &size);
    if (status) {
        pr_err("pa1q: no claim for a %llu-byte linux window in %llx..%llx (%d)\n",
               (unsigned long long)used, (unsigned long long)start,
               (unsigned long long)end, status);
        goto out;
    }
    claim_need = pa1q_window_need(used);
    if (!claim_need || claim_need > size) {
        pr_err("pa1q: linux window claim %llu is smaller than the %llu-byte layout\n",
               (unsigned long long)claim_need, (unsigned long long)used);
        status = -EINVAL;
        goto out;
    }
    if (base & (PA1Q_BLOCK - 1)) {
        pr_err("pa1q: linux window %llx is not 2 MiB aligned; the Image needs a 2 MiB base\n",
               (unsigned long long)base);
        status = -EINVAL;
        goto out;
    }
    if (stack_pa < base + size && base < stack_pa + PA1Q_STACK_BYTES) {
        pr_err("pa1q: the stub's stack %llx landed in the window %llx+%llu\n",
               (unsigned long long)stack_pa, (unsigned long long)base,
               (unsigned long long)size);
        status = -EINVAL;
        goto out;
    }
    stub_pa = base + claim_need - PA1Q_PAGE;
    entry_pa = base + text_off;
    dtb_pa = base + dtb_ram_off;
    initrd_start_pa = base + initrd_ram_off;
    initrd_end_pa = initrd_start_pa + initrd_len;

    // Patch the DTB copy now that the initrd's physical address is fixed.
    // The stored DTB is never the one patched: blob/dtb_src keep the
    // loader's bytes, dtb_patched holds what the kernel will parse.
    status = pa1q_linux_patch_dtb(packed ? blob + dtb_blob_off : dtb_src,
                                  dtb_bytes, cmdlen ? cmdline : NULL,
                                  initrd_len ? 1 : 0,
                                  initrd_start_pa, initrd_end_pa,
                                  dtb_patched, dtb_cap, &patched_len);
    if (status) {
        pr_err("pa1q: the linux DTB could not be patched (%d); the DTB must keep the dtc layout and carry a /chosen node\n",
               status);
        goto out;
    }
    if (patched_len > dtb_slot) {
        pr_err("pa1q: patched DTB %llu bytes overruns its %llu-byte slot\n",
               (unsigned long long)patched_len, (unsigned long long)dtb_slot);
        status = -EINVAL;
        goto out;
    }
    pr_info("pa1q: linux window %llx+%llu used %llu, entry %llx, dtb %llx+%llu, initrd %llx+%llu\n",
            (unsigned long long)base, (unsigned long long)size,
            (unsigned long long)used, (unsigned long long)entry_pa,
            (unsigned long long)dtb_pa, (unsigned long long)patched_len,
            (unsigned long long)initrd_start_pa, (unsigned long long)initrd_len);

    if (!go) {
        pr_info("pa1q: linux go=0: %llu bytes were available, nothing written, no CPU parked\n",
                (unsigned long long)used);
        status = 0;
        goto out;
    }

    // On the jump, the kernel's entry may use this stack before installing
    // its own, with the caches off: zero and clean it before the CPUs stop.
    memset(page_address(stack_page), 0, PA1Q_STACK_BYTES);
    clean_poc_range((unsigned long)page_address(stack_page),
              (unsigned long)page_address(stack_page) + PA1Q_STACK_BYTES);

    window_va = memremap(base, claim_need, MEMREMAP_WB);
    if (!window_va) {
        pr_err("pa1q: cannot map the linux window\n");
        status = -ENOMEM;
        goto out;
    }
    if (is_vmalloc_addr(window_va)) {
        pr_err("pa1q: the linux window is not linearly mapped\n");
        status = -EINVAL;
        goto out;
    }
    idmap_count = 0;
    status = idmap_page(&info, &ttbr0, &t0sz,
                        (char *)window_va + claim_need - PA1Q_PAGE);
    if (status) {
        pr_err("pa1q: idmap failed (%d)\n", status);
        goto out;
    }
    for (index = 0; index < idmap_count; index++) {
        if ((idmap_pages[index] >= base && idmap_pages[index] < base + size) ||
            (idmap_pages[index] >= stack_pa &&
             idmap_pages[index] < stack_pa + PA1Q_STACK_BYTES)) {
            pr_err("pa1q: the identity map landed in the window (%llx)\n",
                   (unsigned long long)idmap_pages[index]);
            status = -EINVAL;
            goto out;
        }
    }

    memcpy((uint8_t *)window_va + text_off, blob + img_off, img_len);
    memcpy((uint8_t *)window_va + dtb_ram_off, dtb_patched,
           (size_t)patched_len);
    if (initrd_len) {
        memcpy((uint8_t *)window_va + initrd_ram_off,
               blob + initrd_blob_off, (size_t)initrd_len);
    }
    if (pa1q_get_be32((uint8_t *)window_va + dtb_ram_off) != 0xd00dfeedu ||
        pa1q_get_be32((uint8_t *)window_va + dtb_ram_off + 4) != patched_len) {
        pr_err("pa1q: the DTB copy in the window does not read back\n");
        status = -EINVAL;
        goto out;
    }

    // Decide the watchdog call here, while sleeping is still allowed.
    if (!wdt) {
        pr_info("pa1q: wdt=0: the Gunyah watchdog is left alone\n");
    } else if (!gunyah_watchdog_described()) {
        pr_warn("pa1q: wdt=1 but the live tree has no qcom,gh-watchdog; the SMC is skipped\n");
    } else {
        disable_wdt = 1;
    }
    {
        uint64_t el;

        asm volatile("mrs %0, CurrentEL" : "=r"(el));
        if ((el >> 2) != 1) {
            pr_err("pa1q: running at EL%llu, not EL1; refusing\n",
                   (unsigned long long)(el >> 2));
            status = -ENODEV;
            goto out;
        }
    }
    if (num_online_cpus() != 1) {
        pr_err("pa1q: %d CPUs online; the loader must power the others off first\n",
               num_online_cpus());
        status = -EBUSY;
        goto out;
    }
    cpu_hotplug_disable();
    hotplug_off = 1;
    if (num_online_cpus() != 1) {
        pr_err("pa1q: %d CPUs online after hotplug disable; refusing\n",
               num_online_cpus());
        status = -EBUSY;
        goto out;
    }
    pr_info("pa1q: entering the stub at %llx (stack %llx) for linux entry %llx\n",
            (unsigned long long)stub_pa, (unsigned long long)stack_top,
            (unsigned long long)entry_pa);
    local_irq_disable();
    asm volatile("msr daifset, #0xf" ::: "memory");
    asm volatile("msr icc_pmr_el1, xzr\n"
                 "msr icc_igrpen1_el1, xzr\n"
                 "msr icc_igrpen0_el1, xzr\n"
                 "isb" ::: "memory");

    // From here nothing may fail or block. The stub page carries the stub
    // blob and, at +256, the trampoline that zeroes x1 after the stub's
    // MMU-off sequence (see pa1q_enter_linux).
    memcpy((char *)window_va + claim_need - PA1Q_PAGE, stub_img, stub_img_len);
    memcpy((uint8_t *)window_va + claim_need - PA1Q_PAGE + PA1Q_LINUX_TRAMP_OFF,
           pa1q_linux_trampoline, sizeof(pa1q_linux_trampoline));
    clean_poc_range((unsigned long)window_va,
              (unsigned long)window_va + used);
    clean_poc_range((unsigned long)window_va + claim_need - PA1Q_PAGE,
              (unsigned long)window_va + claim_need);
    asm volatile("ic iallu\ndsb sy\nisb" ::: "memory");

    if (disable_wdt) {
        wdt_rc = gunyah_watchdog_disable();
        if (wdt_rc != 0) {
            pr_warn("pa1q: watchdog disable SMC returned %ld; it may still be armed\n",
                    wdt_rc);
        }
    }

    jump.args = dtb_pa;
    jump.entry = entry_pa;
    jump.window = (uint64_t)window_va;
    jump.window_bytes = 0; // the module cleaned it above
    jump.fb = 0;
    jump.fb_bytes = 0;
    jump.stack = stack_top;
    jump.stub = stub_pa;

    pa1q_enter_linux(ttbr0, t0sz, &jump);
    halt();

out:
    if (hotplug_off) {
        cpu_hotplug_enable();
    }
    if (window_va) {
        memunmap(window_va);
    }
    while (idmap_count > 0) {
        free_pages((unsigned long)__va(idmap_pages[--idmap_count]), 0);
    }
    if (stack_page) {
        __free_pages(stack_page, stack_order);
    }
    // The window claim is released here and again (a no-op) by the
    // caller's out: path; reserved_ranges itself belongs to the caller.
    release_reservations();
    vfree(dtb_patched);
    vfree(dtb_src);
    vfree(blob);
    return status;
}

static int __init pa1q_handoff_init(void)
{
    struct trans_pgd_info info = { .trans_alloc_page = idmap_alloc };
    struct pa1q_adt declarations;
    struct pa1q_window layout;
    phys_addr_t ttbr0 = 0;
    unsigned long t0sz = 0;
    void *image = NULL;
    void *adt = NULL;
    void *trust = NULL;
    void *ramdisk = NULL;
    void *scratch = NULL;
    void *window_va = NULL;
    void *fb_va = NULL;
    uint64_t start;
    uint64_t end;
    uint64_t size;
    uint64_t base = 0;
    uint64_t need = 0;
    uint64_t used = 0;
    uint64_t video[6] = {0};
    struct pa1q_video frame = {0};
    const struct font_desc *font = NULL;
    uint64_t fb_bytes = 0;
    uint64_t pram_start = 0;
    uint64_t pram_bytes = 0;
    int fb_ram = 0;
    uint64_t stub_pa;
    uint64_t stack_pa;
    uint64_t stack_top;
    struct page *stack_page = NULL;
    unsigned int stack_order = 0;
    uint64_t x4 = 0;
    // Set before the kexec shutdown: the post-shutdown path must not call into OF.
    int disable_wdt = 0;
    long wdt_rc = 0;
    // MPIDR marked running in the ADT; rechecked at the one-CPU point below
    // (see the recheck there for why that closes the migration hole). The
    // flag is separate because MPIDR 0 is a real boot core (cpu0): using
    // boot_mpidr == 0 as "unset" would skip the recheck exactly there.
    uint64_t boot_mpidr = 0;
    int boot_mpidr_set = 0;
    int hotplug_off = 0;
    uint64_t x5 = 0;
    struct pa1q_jump jump;
    int status;
    int index;

    // The first line the module prints, before anything that can block. If the
    // next boot's log has no "init" line, the hang is in the kernel's module
    // loader, not in this function.
    pr_info("pa1q: init go=%u bar=%u kick=%u image %lu bytes adt %lu bytes\n",
            go, bar, kick, image_len, adt_len);
    // Resolved on every load, before peek: run.sh reads this line to learn
    // where the panic mailbox is on this boot, and the jump path below
    // points pram at the same region.
    resolve_ramoops();

    if (peek) {
        unsigned long n = peek_bytes ? peek_bytes : 256;
        unsigned long page = peek & PAGE_MASK;
        unsigned long skip = peek - page;
        unsigned char *map;
        unsigned char *p;
        unsigned long i, j;

        // memremap() here only takes a page-aligned System RAM address: an
        // unaligned one falls through to ioremap and faults the kernel. Map
        // the page that holds the address and index into it.
        // One peek prints its bytes as hex lines; 64 KiB keeps a screen dump
        // to a few dozen module loads without flooding the kernel log.
        // A larger request is refused, never silently clamped: fetch.sh
        // chunks to 32 KiB and expects every byte it asked for, so a short
        // success would read as a short-but-good region. Compare before
        // adding: skip + n overflows for a huge peek_bytes; skip <
        // PAGE_SIZE, so 65536 - skip is safe.
        if (n > 65536 - skip) {
            pr_err("pa1q: peek of %lu bytes at %lx exceeds the %lu-byte dump limit\n",
                   n, peek, 65536 - skip);
            return -EINVAL;
        }
        // The comment above is an invariant, not a hope: every other
        // caller-named range here passes range_is_ram() before it is
        // mapped (pram, fb=). Without it a peek at MMIO or a hole falls
        // through memremap() to ioremap and the read faults the kernel
        // instead of just failing. pfn_valid() still accepts reserved
        // RAM, so the panic-region readback this exists for is unaffected.
        if (!range_is_ram(page, skip + n)) {
            pr_err("pa1q: peek %lx+%lu is not RAM\n", peek, n);
            return -EINVAL;
        }
        pr_info("pa1q: peekstage map %lx+%lu\n", peek, n);
        map = memremap(page, skip + n, MEMREMAP_WB);
        if (!map) {
            pr_err("pa1q: peek %lx: not mappable\n", peek);
            return -ENOMEM;
        }
        pr_info("pa1q: peekstage mapped %lx\n", (unsigned long)map);
        p = map + skip;
        pr_info("pa1q: peek %lx+%lu\n", peek, n);
        for (i = 0; i < n; i += 32) {
            unsigned char raw[32];
            char line[3 * 32 + 1];
            unsigned long chunk = n - i < 32 ? n - i : 32;
            unsigned long at = 0;

            // Copy through the fault-recovering accessor, never a plain
            // dereference: it turns a translation fault on this read into
            // -EFAULT instead of a kernel panic. It does not cover a
            // synchronous external abort (SError) from a fabric-refused
            // slice; no module accessor recovers that class.
            if (copy_from_kernel_nofault(raw, p + i, chunk) != 0) {
                pr_err("pa1q: peek %lx+%lu: read fault at +%lu\n",
                       peek, n, i);
                memunmap(map);
                return -EFAULT;
            }
            if (i == 0)
                pr_info("pa1q: peekstage chunk0 ok\n");
            for (j = 0; j < chunk; j++) {
                at += sprintf(line + at, "%02x", raw[j]);
            }
            line[at] = '\0';
            pr_info("pa1q: %04lx: %s\n", i, line);
        }
        memunmap(map);
        return 0;
    }

    // The jump rewrites TTBR0_EL1 and branches at EL1 with one core up, so
    // refuse a wrong EL or a second online core here, before any symbol
    // lookup, allocation or paint: after the work below the refusal would
    // unwind half-built state for the same answer. Go-only: a dry run and
    // the bar paint must stay usable on a multi-core, EL2-hosted testbed.
    // The rechecks at the stop point stay: they run under
    // cpu_hotplug_disable(), which closes the cpu_up-in-flight race this
    // early, unlocked check cannot.
    if (go) {
        uint64_t el;

        asm volatile("mrs %0, CurrentEL" : "=r"(el));
        if ((el >> 2) != 1) {
            pr_err("pa1q: running at EL%llu, not EL1; refusing\n",
                   (unsigned long long)(el >> 2));
            return -ENODEV;
        }
        if (num_online_cpus() != 1) {
            pr_err("pa1q: %d CPUs online; the loader must power the others off first\n",
                   num_online_cpus());
            return -EBUSY;
        }
    }

    // The stub is embedded at build time. One page holds it (it goes in the
    // last page of the pageblock-aligned claim, above the layout's bytes), and
    // an empty blob would leave the caller jumping into whatever was there.
    if (stub_img_len == 0 || stub_img_len > PA1Q_PAGE) {
        pr_err("pa1q: the embedded stub is %u bytes, not 1..%u\n",
               (unsigned)stub_img_len, (unsigned)PA1Q_PAGE);
        return -EINVAL;
    }
    if (bar && go) {
        pr_err("pa1q: bar=1 and go=1 are exclusive\n");
        return -EINVAL;
    }
    if (bar && linux_mode) {
        pr_err("pa1q: bar=1 and linux=1 are exclusive\n");
        return -EINVAL;
    }
    // A replay is both addresses or none: one typo used to fall back to
    // the kprobe silently, which is the text-patching path the replay exists
    // to avoid. A 4.14 kernel exports kallsyms_lookup_name and its "idmap" is
    // module text that is gone by the next load, so a replay there is refused
    // outright; the normal path already needs no kprobe.
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 16, 0)
    if (kln_idmap || kln_clean) {
        pr_err("pa1q: --kln-* replay is only for a kernel that hides kallsyms\n");
        return -EINVAL;
    }
#endif
    if ((kln_idmap || kln_clean || kln_font) &&
        !(kln_idmap && kln_clean)) {
        // A font on its own is not a replay: without the pair the kprobe
        // path below would silently overwrite it with its own lookup.
        pr_err("pa1q: incomplete --kln-* replay; pass idmap and clean\n");
        return -EINVAL;
    }
    if (kln_idmap && kln_clean) {
        // pa1qgo read the runtime addresses from /proc/kallsyms. Use them and
        // skip the kprobe: registering one patches kernel text through
        // stop_machine(), which is exactly the kind of thing that must not
        // happen on the way to the jump.
        idmap_page = (int (*)(struct trans_pgd_info *, phys_addr_t *,
                              unsigned long *, void *))kln_idmap;
        clean_poc = (void (*)(unsigned long, unsigned long))kln_clean;
        font = (const struct font_desc *)kln_font;
        pr_info("pa1q: symbols passed in, no kprobe\n");
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 16, 0)
        // The 4.14 block below still needs the lookup for its extra symbols;
        // the passed-in path never set it, so a replay would call NULL.
        kln = (kln_t)kallsyms_lookup_name;
#endif
    } else {
#if IS_ENABLED(CONFIG_KPROBES)
        struct kprobe kp = { .symbol_name = "kallsyms_lookup_name" };

        pr_info("pa1q: registering the kallsyms kprobe\n");
        if (register_kprobe(&kp) < 0) {
            pr_err("pa1q: kprobe registration failed\n");
            return -EINVAL;
        }
        kln = (kln_t)kp.addr;
        unregister_kprobe(&kp);
        pr_info("pa1q: kallsyms kprobe resolved\n");
#else
        // 4.14 still exports kallsyms_lookup_name, and the A715F testbed
        // kernel has CONFIG_KPROBES off, so the kprobe path cannot build.
        kln = (kln_t)kallsyms_lookup_name;
        pr_info("pa1q: using the exported kallsyms_lookup_name\n");
#endif
        if (!kln) {
            pr_err("pa1q: no kallsyms_lookup_name resolved\n");
            return -EINVAL;
        }
        idmap_page = (int (*)(struct trans_pgd_info *, phys_addr_t *, unsigned long *, void *))
            kln("trans_pgd_idmap_page");
        if (!idmap_page) {
            // 4.14 has no transitional tables; the module's own table is the
            // same one page and needs no symbol.
            idmap_page = idmap_page_builtin;
            pr_info("pa1q: no trans_pgd_idmap_page, using the built-in table\n");
        }
        clean_poc = (void (*)(unsigned long, unsigned long))kln("dcache_clean_inval_poc");
        if (!clean_poc) {
            // 4.14 names the same routine after the area it cleans, and takes a
            // size rather than an end address.
            clean_area = (void (*)(unsigned long, unsigned long))
                kln("__clean_dcache_area_poc");
            clean_poc = clean_area ? clean_poc_area : NULL;
        }
        // The on-screen log uses the kernel's 8x16 font. It is optional: a
        // kernel without it still gets the colour, just no text.
        font = (const struct font_desc *)kln("font_vga_8x16");
    }
    if (!idmap_page || !clean_poc) {
        pr_err("pa1q: missing kernel symbols (idmap %px clean %px)\n",
               (void *)idmap_page, (void *)clean_poc);
        return -EINVAL;
    }
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 16, 0)
    pa1q_pfnblock_flags = (unsigned long (*)(struct page *, unsigned long,
                                             unsigned long, unsigned long))
        kln("get_pfnblock_flags_mask");
    pa1q_find_task = (struct task_struct *(*)(pid_t))kln("find_task_by_vpid");
    pa1q_alloc_contig = (int (*)(unsigned long, unsigned long, unsigned int,
                                 gfp_t))kln("alloc_contig_range");
    pa1q_free_contig = (void (*)(unsigned long, unsigned long))
        kln("free_contig_range");
    if (!pa1q_pfnblock_flags || !pa1q_find_task || !pa1q_alloc_contig ||
        !pa1q_free_contig) {
        pr_err("pa1q: missing 4.14 symbols (pfnblock %px task %px alloc %px free %px)\n",
               (void *)pa1q_pfnblock_flags, (void *)pa1q_find_task,
               (void *)pa1q_alloc_contig, (void *)pa1q_free_contig);
        return -EINVAL;
    }
#endif
    // The renderer indexes one byte per glyph row and puts eight columns on
    // one byte, so a wider font would be read at the wrong stride. Refuse it
    // rather than paint garbled text; the colour still shows.
    if (font && font->width == 8 && font->height && font->data) {
        screen_font.present = 1;
        screen_font.width = font->width;
        screen_font.height = font->height;
        screen_font.data = font->data;
    } else if (font && font->data) {
        pr_warn("pa1q: font is %ux%u, not 8-wide; the log stays textless\n",
                font->width, font->height);
    }
    // Print the addresses the module will use. KASLR is per boot, so a dry run
    // and the armed run in the same boot can pass these back as --kln-*; the
    // armed run then skips register_kprobe() and its stop_machine().
    // The kprobe/exported path has kln by now; the passed-in path left it zero
    // but supplied the address. Either way this must happen before the log so
    // a dry run prints the value a replay needs.
    if (!kln_random && kln != 0) {
        kln_random = kln("get_random_bytes");
    }
    pr_info("pa1q: symbols idmap %px clean %px font %px random %px%s\n",
            (void *)idmap_page, (void *)clean_poc,
            (void *)font, (void *)kln_random,
            idmap_page == idmap_page_builtin ? " (built-in idmap, not replayable)" : "");

    // Linux mode diverges here, after the symbols it needs are resolved
    // and before the XNU image/adt requirements below: its payload is
    // image= (packed blob or raw Image) plus dtb=, never an ADT. The
    // branch cleans up after itself; the out: path then only frees the
    // (still empty) XNU locals and the reserved-range list.
    if (linux_mode) {
        status = pa1q_linux_handoff();
        goto out;
    }
    if (!image_ptr || !image_len || !adt_ptr || !adt_len) {
        pr_err("pa1q: image and adt are required\n");
        return -EINVAL;
    }
    if ((trust_ptr == 0) != (trust_len == 0) ||
        (ramdisk_ptr == 0) != (ramdisk_len == 0)) {
        pr_err("pa1q: a pointer and its length must agree\n");
        return -EINVAL;
    }
    // (The embedded stub's size was already refused above if it is empty
    // or larger than the page it is copied into.)

    // Only the tree is needed to size the window. The image, the ramdisk and
    // the trust cache are copied after the window is claimed: they are
    // unmovable pages, and taking them first scatters them through the free
    // block the claim needs.
    adt = vmalloc(adt_len);
    if (!adt) {
        pr_err("pa1q: cannot allocate %lu bytes for the device tree\n",
               adt_len);
        status = -ENOMEM;
        goto out;
    }
    if (copy_from_user(adt, (void __user *)adt_ptr, adt_len)) {
        pr_err("pa1q: cannot copy the device tree\n");
        status = -EFAULT;
        goto out;
    }
    describe_buffer("adt", adt, adt_len);

    if (pa1q_scan_adt(adt, adt_len, &declarations) != PA1Q_OK) {
        pr_err("pa1q: the device tree does not scan\n");
        status = -EINVAL;
        goto out;
    }
    // XNU writes its panic through pram.reg[0] without a null check, so a tree
    // that does not name a usable region is not a tree this payload can boot.
    if (pa1q_adt_pram(adt, adt_len, &pram_start, &pram_bytes) != PA1Q_OK) {
        pr_err("pa1q: the tree has no usable pram.reg\n");
        status = -EINVAL;
        goto out;
    }
    if ((pram_start & (PA1Q_PAGE - 1)) || pram_bytes < PA1Q_PAGE) {
        pr_err("pa1q: pram %llx+%llx is not a page-aligned region\n",
               (unsigned long long)pram_start,
               (unsigned long long)pram_bytes);
        status = -EINVAL;
        goto out;
    }
    // XNU writes there without checking what the region is mapped as, so a
    // tree that names MMIO or a hole must not reach the jump; pfn_valid()
    // accepts reserved RAM (the probe's spare window is reserved) and rejects
    // everything the kernel does not have a struct page for.
    if (!range_is_ram(pram_start, pram_bytes)) {
        pr_err("pa1q: pram %llx+%llx is not RAM\n",
               (unsigned long long)pram_start,
               (unsigned long long)pram_bytes);
        status = -EINVAL;
        goto out;
    }
    // The generated tree's pram pair names the host placeholder slice; the
    // phone's mailbox is the ramoops region resolved above, one page in
    // (see resolve_ramoops). Rewrite the pair in the tree XNU gets, then
    // read it back: a patch that does not read back as the region checked
    // here never reaches the jump. A ramoops with no room for the tree's
    // panic size past that first page is refused, not clamped:
    // chosen/embedded-panic-log-size still names the tree's size, and XNU
    // (pe_init.c) maps no panic base at all when reg[1] is smaller than
    // it, which would read back as a silent empty region after the jump.
    if (ramoops_unusable) {
        pr_err("pa1q: the live tree names a ramoops region that cannot be "
               "used; refusing instead of leaving pram at the placeholder\n");
        status = -EINVAL;
        goto out;
    }
    if (ramoops_pa) {
        uint64_t mailbox = ramoops_pa + PA1Q_PAGE;
        uint64_t bytes = pram_bytes;

        if (bytes < PA1Q_PAGE || mailbox < ramoops_pa ||
            bytes > ramoops_bytes - PA1Q_PAGE ||
            pa1q_adt_set_pram(adt, adt_len, mailbox, bytes) != PA1Q_OK ||
            pa1q_adt_pram(adt, adt_len, &pram_start, &pram_bytes) != PA1Q_OK ||
            pram_start != mailbox || pram_bytes != bytes ||
            !range_is_ram(pram_start, pram_bytes)) {
            pr_err("pa1q: cannot point pram at ramoops %llx+%llx (slice %llx)\n",
                   (unsigned long long)ramoops_pa,
                   (unsigned long long)ramoops_bytes,
                   (unsigned long long)bytes);
            status = -EINVAL;
            goto out;
        }
        pr_info("pa1q: pram in ramoops %llx+%llx\n",
                (unsigned long long)pram_start,
                (unsigned long long)pram_bytes);
    }
    // pe_init maps the panic base only when embedded-panic-log-size covers
    // the 169-byte panic header and fits inside the final pram.reg[1]
    // (post-rewrite above); past either bound it maps nothing and the
    // panic save spins on a null base until the watchdog resets the phone.
    // The generated tree sets both halves from one size, so this refuses
    // only a hand-built tree whose pair disagree -- here, where the refusal
    // is readable, not after the jump.
    {
        uint64_t panic_embedded = 0;

        if (pa1q_adt_panic_embedded(adt, adt_len, &panic_embedded) != PA1Q_OK) {
            pr_err("pa1q: cannot read embedded-panic-log-size\n");
            status = -EINVAL;
            goto out;
        }
        if (panic_embedded < 169 || panic_embedded > pram_bytes) {
            pr_err("pa1q: embedded-panic-log-size %llx does not fit pram %llx+%llx\n",
                   (unsigned long long)panic_embedded,
                   (unsigned long long)pram_start,
                   (unsigned long long)pram_bytes);
            status = -EINVAL;
            goto out;
        }
    }
    // A tree generated on the host carries the host's GIC, counter and PSCI
    // conduit. The firmware's own tree is the only authority for this machine,
    // so rewrite those properties before anything reads them.
    {
        struct pa1q_adt_live_soc live_soc;
        uint8_t seed[64];
        void (*random_bytes)(void *, unsigned long) =
            (void (*)(void *, unsigned long))kln_random;
        int have_gic = live_soc_from_dt(&live_soc) == 0;
        int have_seed = 0;

        // With hidden kallsyms addresses the kprobe path resolved kln_random
        // before the symbol line, so it is already set here.
        // XNU draws early_random() from this property. The tree was generated
        // on the host with a fixture seed, so replace it with bytes from the
        // running kernel before the jump.
        if (random_bytes != 0) {
            random_bytes(seed, sizeof(seed));
            live_soc.seed = seed;
            have_seed = 1;
        } else {
            // XNU draws early_random() from this property. Keeping the host
            // fixture would make every boot of this image identical, so a
            // missing source refuses the jump instead of quietly shipping it.
            pr_err("pa1q: no get_random_bytes; pass --kln-random for a fresh seed\n");
            status = -EINVAL;
            goto out;
        }
        if (live_soc.gic_present && !have_gic) {
            // The firmware's node exists but does not describe two clean
            // windows. Falling back would boot on the host fixture's GIC.
            pr_err("pa1q: the live GIC node is unusable; refusing the jump\n");
            status = -EINVAL;
            goto out;
        }
        if (pa1q_adt_set_live_soc(adt, adt_len, &live_soc) != PA1Q_OK) {
            // Pass 1 validates before pass 2 writes, so a failure here means
            // the tree disagrees with the live device (or a supplied field has
            // nowhere to go). A half-patched tree is not a fallback.
            pr_err("pa1q: the generated tree could not be patched\n");
            status = -EINVAL;
            goto out;
        } else {
            if (have_seed) {
                pr_info("pa1q: fresh random seed from the kernel\n");
            }
            if (have_gic) {
                pr_info("pa1q: gic %llx+%llx redist %llx+%llx stride %llx from the live tree\n",
                        (unsigned long long)live_soc.gic_base,
                        (unsigned long long)live_soc.gic_size,
                        (unsigned long long)live_soc.gicr_base,
                        (unsigned long long)live_soc.gicr_size,
                        (unsigned long long)live_soc.gicr_stride);
            } else {
                pr_warn("pa1q: no usable GIC pair in the live tree; the tree keeps its arm-io and intc\n");
            }
            // The counter and the conduit are independent of the GIC pair:
            // report only the fields that were actually read.
            if (live_soc.timebase != 0) {
                pr_info("pa1q: timebase %u Hz\n", live_soc.timebase);
            }
            if (live_soc.psci_hvc >= 0) {
                pr_info("pa1q: psci conduit %s\n",
                        live_soc.psci_hvc > 0 ? "hvc" : "smc");
            }
        }
    }
    // XNU's CPU topology comes from these nodes and is matched against
    // MPIDR_EL1. A tree generated on the host names core 0, but this module can
    // run on any core, and ml_get_cpu_number_local() asserts when the core it
    // runs on is not in the list. The live tree has the real ids for every
    // core; copy them first, then mark the core that is running as the boot
    // CPU. A tree that is not the firmware's keeps its own ids with a warning.
    {
        uint32_t regs[64];
        uint32_t count = live_cpu_regs(regs, 64);
        uint64_t mpidr;
        int boot_cpu;
        int nodes = pa1q_adt_cpu_count(adt, adt_len);

        // A short live list would patch the first nodes and leave the rest
        // naming cores that are not there; a long one cannot be represented.
        // Either hands XNU a topology PSCI cannot start, so refuse the jump.
        if (nodes < 0 || (uint32_t)nodes != count) {
            pr_err("pa1q: the tree names %d cpus and the live tree has %u\n",
                   nodes, count);
            status = -EINVAL;
            goto out;
        }
        if (pa1q_adt_set_cpu_regs(adt, adt_len, regs, count) != PA1Q_OK) {
            pr_err("pa1q: the live cpu ids do not fit the tree\n");
            status = -EINVAL;
            goto out;
        }
        pr_info("pa1q: %u cpu ids from the live tree\n", count);
        __asm__ volatile("mrs %0, mpidr_el1" : "=r"(mpidr));
        boot_cpu = pa1q_adt_set_boot_cpu(adt, adt_len, mpidr);
        boot_mpidr = mpidr;
        boot_mpidr_set = 1;
        if (boot_cpu < 0) {
            pr_err("pa1q: the device tree names no cpu\n");
            status = -EINVAL;
            goto out;
        }
        pr_info("pa1q: boot cpu %d for MPIDR %llx\n", boot_cpu,
                (unsigned long long)mpidr);
    }

    size = declarations.has_window_size ? declarations.window_size : PA1Q_DEFAULT_WINDOW;
    start = (uint64_t)memstart_addr;
    end = 0;
    if (ram_end_param) {
        // The search walks ram_ranges, which dram_bounds() normally fills
        // from the live tree. With a caller-named end that call never runs,
        // so seed the one bank here; without it every unforced search
        // refused for want of a claim it never looked for.
        end = ram_end_param;
        ram_range_count = 0;
        add_ram_range(start, end);
    } else {
        end = dram_bounds(&start);
    }
    if (!end || end <= start) {
        pr_err("pa1q: no DRAM (start %llx end %llx)\n",
               (unsigned long long)start, (unsigned long long)end);
        status = -EINVAL;
        goto out;
    }
    // The live /memory is not the whole story: the trusted-UI VM, the
    // bootloader's splash and the other reserved-memory children sit inside it
    // and are not ours. Splitting each bank around them is what makes a bank
    // smaller than the tree's window usable at all.
    status = collect_reserved();
    if (status) {
        pr_err("pa1q: cannot read the reserved-memory list (%d)\n", status);
        goto out;
    }
    {
        struct pa1q_video_request request = {0};
        int named_geometry = 0;

        request.address = fb_pa;
        request.row_bytes = fb_row;
        request.width = fb_width;
        request.height = fb_height;
        request.depth = fb_depth;
        // A framebuffer inside a reserved region has a known size, so a frame
        // that does not fit is refused below instead of written past it. The
        // live scanout (a dma-buf) is not reserved and has no entry here; its
        // size comes from the mapping the caller pinned.
        if (fb_pa) {
            request.region_bytes = reserved_bytes_at(fb_pa);
        }
        if (fb_pid || fb_user_va) {
            struct pa1q_video probe = {0};

            if (!fb_pid || !fb_user_va) {
                pr_err("pa1q: fb_pid and fb_va must be given together\n");
                status = -EINVAL;
                goto out;
            }
            if (fb_pa) {
                pr_err("pa1q: fb= and fb_pid/fb_va are exclusive\n");
                status = -EINVAL;
                goto out;
            }
            // The geometry is already in the request; a nonzero placeholder
            // makes pa1q_video_setup() compute the frame's byte count without
            // claiming an address.
            request.address = 1;
            if (pa1q_video_setup(&request, &probe) != PA1Q_VIDEO_OK) {
                pr_err("pa1q: the framebuffer geometry is inconsistent\n");
                status = -EINVAL;
                goto out;
            }
            status = resolve_fb_mapping(fb_pid, fb_user_va, probe.bytes, &fb_pa);
            if (status) {
                goto out;
            }
            request.address = fb_pa;
            request.region_bytes = reserved_bytes_at(fb_pa);
            if (request.region_bytes && probe.bytes > request.region_bytes) {
                pr_err("pa1q: fb %lx+%llu overruns its reserved region\n",
                       (unsigned long)fb_pa, (unsigned long long)probe.bytes);
                status = -EINVAL;
                goto out;
            }
        }
        if (!fb_pa) {
            uint64_t splash = 0;
            uint64_t splash_size = 0;

            // Reported, never written. Android's display driver owns the
            // panel by the time a module loads, and the splash region the
            // bootloader left may already have been given back to the page
            // allocator. Painting it froze this phone on 2026-11-26. A
            // framebuffer is used only when the caller names one (fb=ADDR),
            // which is how the live scanout buffer is passed.
            if (find_splash(&splash, &splash_size) == 0) {
                pr_info("pa1q: splash region %lx+%llu from the tree: %s\n",
                        (unsigned long) splash, (unsigned long long)splash_size,
                        range_is_reserved(splash, splash_size) ?
                            "still reserved, not written" :
                            "not reserved any more, the display driver owns it");
            }
        }
        fb_pa = 0;
        fb_bytes = 0;
        // From the request, not fb_*: the setup below overwrites those with
        // the defaulted frame values, which would always look "named".
        named_geometry = request.row_bytes && request.width && request.height;
        switch (pa1q_video_setup(&request, &frame)) {
        case PA1Q_VIDEO_OK:
            fb_pa = frame.base;
            fb_row = frame.row_bytes;
            fb_width = frame.width;
            fb_height = frame.height;
            fb_depth = frame.depth;
            fb_bytes = frame.bytes;
            break;
        case PA1Q_VIDEO_NONE:
            break;
        case PA1Q_VIDEO_TOO_SMALL:
            // The caller named a framebuffer inside a region whose size is
            // known; one frame does not fit. Painting it would run past the
            // buffer, so this is a refused request, not a headless run.
            pr_err("pa1q: the named framebuffer is smaller than one frame\n");
            status = -EINVAL;
            goto out;
        case PA1Q_VIDEO_BAD_GEOMETRY:
            pr_err("pa1q: framebuffer geometry is inconsistent\n");
            status = -EINVAL;
            goto out;
        }
        pa1q_video_boot_args(&frame, video);
        if (fb_pa) {
            // pa1q_screen fills 32-bit pixels; any other depth would tell XNU a
            // format the fill does not write.
            if (fb_depth != 32) {
                pr_err("pa1q: fb_depth=%lu is not the 32 the renderer writes\n",
                       fb_depth);
                status = -EINVAL;
                goto out;
            }
            // BootProgress (the early XNU screen console) refuses geometry
            // outside its own limits (the PA1Q_BP_* limits in
            // pa1q_video.h: max dimension/pitch/frame, cell minimums).
            // Outside them BootProgress unbinds and its panic path writes
            // the HEADLESS log instead -- which a painted run never reads
            // back, so the panic text is lost on the next jump. Refuse
            // here only on the jump, where operator can fix geometry or
            // rerun --headless; jumping anyway silently strands evidence.
            // A bar/dry run writes no boot_args and never jumps, so the
            // limits do not apply: warn and let the paint test run (the
            // setup bounds above still refuse unsafe painting geometry,
            // and pa1q_video_boot_args zeroes this geometry for the
            // jump path regardless).
            if (fb_width > PA1Q_BP_MAX_DIM || fb_height > PA1Q_BP_MAX_DIM ||
                fb_row > PA1Q_BP_MAX_ROW || fb_bytes > PA1Q_BP_MAX_BYTES ||
                fb_width < PA1Q_BP_MIN_WIDTH || fb_height < PA1Q_BP_MIN_HEIGHT) {
                if (go) {
                    pr_err("pa1q: fb %lux%lux%lu (%llu bytes) is outside the "
                            "BootProgress geometry limits; refusing the jump "
                            "(painted runs never read the headless log this "
                            "geometry switches panic output to)\n",
                            fb_width, fb_height, fb_row,
                            (unsigned long long)fb_bytes);
                    status = -EINVAL;
                    goto out;
                }
                pr_warn("pa1q: fb %lux%lux%lu (%llu bytes) is outside the "
                        "BootProgress geometry limits; a jump would refuse, "
                        "this %s run paints anyway\n",
                        fb_width, fb_height, fb_row,
                        (unsigned long long)fb_bytes, bar ? "bar" : "dry");
            }
            // The mapping is page based, so an offset inside a page cannot be
            // represented; refusing beats painting the wrong bytes.
            if (fb_pa & (PA1Q_PAGE - 1)) {
                pr_err("pa1q: fb %lx is not page aligned\n", (unsigned long)fb_pa);
                status = -EINVAL;
                goto out;
            }
            if (!named_geometry) {
                pr_warn("pa1q: fb geometry defaulted to %lux%lux%lu; pass fb_row, fb_width, fb_height\n",
                        (unsigned long)fb_row, (unsigned long)fb_width,
                        (unsigned long)fb_height);
            }
        }
        screen_log("pa1q handoff");
        screen_log("fb %lx +%llu", (unsigned long)fb_pa,
                   (unsigned long long)fb_bytes);
    }

    // The scanout test: paint the fb= region and return before any window
    // work, so the phone keeps running Linux and the user does not have to
    // reroot. If the panel turns blue, the DPU is scanning that buffer, and
    // XNU's console would be visible there. With no fb= there is nothing safe
    // to paint -- the tree's splash region is not written any more -- so this
    // reports and returns.
    if (bar) {
        if (!fb_pa || !fb_bytes) {
            pr_info("pa1q: bar=1: no framebuffer named, nothing painted (pass fb=ADDR)\n");
            status = 0;
            goto out;
        }
        // fb=ADDR is taken on trust as an address, but a framebuffer the DPU
        // can scan is always RAM: a stray address in MMIO or a hole is not a
        // driver buffer, and painting it is a bus error or corruption. The
        // live scanout is a dma-buf, i.e. still normal RAM.
        if (!range_is_ram(fb_pa, fb_bytes)) {
            pr_err("pa1q: fb %lx+%llu is not RAM\n", (unsigned long)fb_pa,
                   (unsigned long long)fb_bytes);
            status = -EINVAL;
            goto out;
        }
        fb_va = memremap(fb_pa, fb_bytes, MEMREMAP_WB);
        if (!fb_va) {
            pr_err("pa1q: framebuffer %lx is not mappable\n", (unsigned long)fb_pa);
            status = -ENOMEM;
            goto out;
        }
        // Draw exactly what the go path draws first: the whole frame in the
        // first stage colour, with the log over it. This is the only way to
        // prove the renderer on the panel without parking a CPU or jumping, so
        // an armed run that turns the panel red is not the first time the
        // fill and the font have run on this phone.
        if (kick && pa1q_dpu_open() != 0) {
            pr_warn("pa1q: dpu kick could not open; the bar will not be scanned\n");
        }
        // ram=1: the redraw cleans the frame before the kick, so the DPU never
        // latches pixels still sitting in a cache.
        pa1q_screen_begin(&screen, fb_va, fb_row, fb_height, 1, &screen_font);
        screen_stage(PA1Q_STAGE_FB, "[bar] fb %lx +%llu", (unsigned long)fb_pa,
                     (unsigned long long)fb_bytes);
        screen.fb = NULL;
        memunmap(fb_va);
        fb_va = NULL;
        // A kick that did not take the commit means the panel never re-fetched;
        // the memory write alone is not a successful scanout test.
        if (kick) {
            int kicked = pa1q_dpu_kick();

            if (kicked != 0) {
                pr_err("pa1q: the DPU did not take the bar commit (%d)\n", kicked);
                status = -EINVAL;
                goto out;
            }
        } else {
            pr_info("pa1q: bar=1: kick=0, the panel was not asked to re-fetch\n");
        }
        pr_info("pa1q: bar=1: painted %lx+%llu, nothing else written, no CPU parked\n",
                (unsigned long)fb_pa, (unsigned long long)fb_bytes);
        status = 0;
        goto out;
    }

    if (window_force) {
        base = window_force;
        if (base < start || (base & (PA1Q_BLOCK - 1))) {
            pr_err("pa1q: window %lx is not a 2 MiB aligned address above %llx\n",
                   window_force, (unsigned long long)start);
            status = -EINVAL;
            goto out;
        }
    } else {
        // Only a provisional base: layout_prepare() needs one to measure the
        // bytes the layout writes, and `used` does not depend on which 2 MiB
        // block the window starts in. place_window() picks the real one from
        // the largest hole the reserved regions leave.
        base = (start + PA1Q_BLOCK - 1) & ~(PA1Q_BLOCK - 1);
    }

    // Size the window from the Mach-O header alone, and claim it before the
    // image and the layout scratch are copied into the kernel. Those buffers
    // are unmovable order-0 pages: allocated first, they scatter through the
    // largest free blocks, and on a long-lived boot that alone makes every
    // ~20 MB candidate fail with -EBUSY. The header is all
    // pa1q_layout_check() needs to know how many bytes the layout will write.
    {
        uint8_t header[32];
        uint64_t header_len;
        void *commands;

        if (copy_from_user(header, (void __user *)image_ptr, sizeof(header))) {
            pr_err("pa1q: cannot read the kernel header\n");
            status = -EFAULT;
            goto out;
        }
        header_len = 32 + ((uint64_t)header[20] | ((uint64_t)header[21] << 8) |
                           ((uint64_t)header[22] << 16) | ((uint64_t)header[23] << 24));
        if (header_len > image_len || header_len > (1u << 20)) {
            pr_err("pa1q: %llu bytes of load commands cannot be sized\n",
                   (unsigned long long)header_len);
            status = -EINVAL;
            goto out;
        }
        commands = vmalloc(header_len);
        if (!commands) {
            pr_err("pa1q: cannot allocate %llu bytes for the load commands\n",
                   (unsigned long long)header_len);
            status = -ENOMEM;
            goto out;
        }
        if (copy_from_user(commands, (void __user *)image_ptr, header_len)) {
            pr_err("pa1q: cannot read the kernel load commands\n");
            vfree(commands);
            status = -EFAULT;
            goto out;
        }
        status = pa1q_layout_check(commands, image_len, adt, adt_len,
                                   ramdisk_len, trust_len, size, base,
                                   &used, NULL);
        vfree(commands);
        if (status != PA1Q_OK) {
            pr_err("pa1q: layout rejected the inputs (%d)\n", status);
            explain_layout_error(status, adt, adt_len, trust_len, ramdisk_len);
            goto out;
        }
        need = pa1q_window_need(used);
        if (need == 0) {
            pr_err("pa1q: the layout size %llu does not round to a claim\n",
                   (unsigned long long)used);
            status = -EINVAL;
            goto out;
        }
        pr_info("pa1q: layout used %llu need %llu, tree window up to %llu, DRAM %llx..%llx\n",
                (unsigned long long)used, (unsigned long long)need,
                (unsigned long long)size,
                (unsigned long long)start, (unsigned long long)end);
        // Keep XNU off the panel buffer. This is only a placement hint: the
        // guard after the layout still refuses to hand XNU a frame that
        // overlaps the window.
        // The panic region is in reserved memory on the phone, but on a
        // harness it is plain RAM: keep XNU's window off it either way.
        (void)exclude_range(pram_start, pram_bytes, "pram");
        (void)exclude_range(fb_pa, fb_bytes, "framebuffer");
        // Allocate the stub's stack before the search and exclude it too:
        // only [base, base + need) is reserved from Linux, the advertised
        // tail stays allocatable, and a stack allocated after the search
        // could land there and be overwritten by XNU's first stack use
        // (refusing then made dry runs flaky on placement luck alone).
        // The guard after the layout stays as the backstop for a full
        // exclusion list.
        stack_order = get_order(PA1Q_STACK_BYTES);
        stack_page = alloc_pages(GFP_KERNEL, stack_order);
        if (!stack_page) {
            pr_err("pa1q: cannot allocate the stub's stack\n");
            status = -ENOMEM;
            goto out;
        }
        stack_pa = page_to_phys(stack_page);
        stack_top = stack_pa + PA1Q_STACK_BYTES;
        (void)exclude_range(stack_pa, PA1Q_STACK_BYTES, "stub stack");
        status = place_window(used, size, start, end, &base, &size);
        if (status) {
            pr_err("pa1q: no %llu-byte claim for a %llu-byte window in %llx..%llx (%d)\n",
                   (unsigned long long)need, (unsigned long long)used,
                   (unsigned long long)start, (unsigned long long)end, status);
            goto out;
        }
        // XNU writes its panic through pram.reg without a check. The exclusion
        // above is a placement hint only; if the list was full, refuse here
        // rather than let XNU's image trample the region it panics into.
        if (pram_start < base + size && base < pram_start + pram_bytes) {
            pr_err("pa1q: pram %llx+%llx overlaps the window %llx+%llu\n",
                   (unsigned long long)pram_start,
                   (unsigned long long)pram_bytes,
                   (unsigned long long)base, (unsigned long long)size);
            status = -EINVAL;
            goto out;
        }
        screen_log("window %llx +%llu", (unsigned long long)base,
                   (unsigned long long)size);
    }

    // The stub's stack was allocated before the window search above and
    // excluded from it. The stub never touches SP and XNU installs its own
    // early stack, so alloc_pages() is enough, and the window claim stays
    // one pageblock-aligned range. This guard is the backstop for a full
    // exclusion list: refuse rather than hand XNU a window over its stack.
    if (stack_pa < base + size && base < stack_pa + PA1Q_STACK_BYTES) {
        pr_err("pa1q: the stub's stack %llx landed in the window %llx+%llu\n",
               (unsigned long long)stack_pa, (unsigned long long)base,
               (unsigned long long)size);
        status = -EINVAL;
        goto out;
    }
    // The bar is painted through its own mapping; a framebuffer region that
    // overlaps the window would be painted into the payload instead of the
    // panel, and XNU's console would overwrite it. The placement excludes it,
    // so an overlap here means the claim could not respect it: refuse the jump
    // rather than branch into a console that cannot work. Checked here,
    // before the image copies: the claim is final now, so nothing below
    // can move the window out of the framebuffer.
    if (pa1q_video_overlaps(&frame, base, size, 0)) {
        pr_err("pa1q: the framebuffer %lx+%llu overlaps the window; refusing the jump\n",
               (unsigned long)frame.base, (unsigned long long)frame.bytes);
        status = -EINVAL;
        goto out;
    }

    // The window is out of the allocator now, so the buffers below cannot
    // fragment it. Copy them in, then lay the whole thing out once in scratch:
    // every remaining rejection happens before the CPUs are parked, so a bad
    // image never leaves the phone frozen.
    image = vmalloc(image_len);
    trust = trust_len ? vmalloc(trust_len) : NULL;
    ramdisk = ramdisk_len ? vmalloc(ramdisk_len) : NULL;
    if (!image || (trust_len && !trust) || (ramdisk_len && !ramdisk)) {
        pr_err("pa1q: cannot allocate the loader buffers (image %llu trust %llu ramdisk %llu)\n",
               (unsigned long long)image_len, (unsigned long long)trust_len,
               (unsigned long long)ramdisk_len);
        status = -ENOMEM;
        goto out;
    }
    if (copy_from_user(image, (void __user *)image_ptr, image_len) ||
        (trust_len && copy_from_user(trust, (void __user *)trust_ptr, trust_len)) ||
        (ramdisk_len && copy_from_user(ramdisk, (void __user *)ramdisk_ptr, ramdisk_len))) {
        pr_err("pa1q: cannot copy the loader's buffers\n");
        status = -EFAULT;
        goto out;
    }
    describe_buffer("image", image, image_len);

    // The scratch only has to hold the bytes pa1q_layout() writes (segments,
    // boot_args, ADT, ramdisk, trust), not the whole window.
    {
        uint64_t scratch_size;

        status = pa1q_parse_kernel(image, image_len, &scratch_probe);
        if (status != PA1Q_OK) {
            pr_err("pa1q: the kernel image does not parse (%d)\n", status);
            goto out;
        }
        // Saturate instead of summing blind: a crafted span near 2^64 wraps
        // the total to a small vmalloc(), and the layout below would then
        // write its validated `used` bytes past that undersized scratch.
        // Every term over the window alone already forces a rejection in
        // pa1q_layout(), so capping at the window loses nothing.
        {
            uint64_t span = scratch_probe.end - scratch_probe.base;

            if (span > size || adt_len > size || ramdisk_len > size ||
                trust_len > size) {
                scratch_size = size;
            } else {
                scratch_size = span + 2 * PA1Q_BLOCK + adt_len +
                               ramdisk_len + trust_len + 4 * PA1Q_PAGE;
                if (scratch_size > size) {
                    scratch_size = size;
                }
            }
        }
        scratch = vmalloc(scratch_size);
        if (scratch) {
            describe_buffer("scratch", scratch, scratch_size);
        }
    }
    if (!scratch) {
        pr_err("pa1q: cannot allocate the layout scratch\n");
        status = -ENOMEM;
        goto out;
    }
    status = pa1q_layout(image, image_len, adt, adt_len, ramdisk, ramdisk_len,
                         trust, trust_len, base, size, video, cmdline, scratch, &layout);
    if (status != PA1Q_OK) {
        pr_err("pa1q: layout rejected the inputs (%d)\n", status);
        explain_layout_error(status, adt, adt_len, trust_len, ramdisk_len);
        goto out;
    }
    if (base != layout.physical_base) {
        pr_err("pa1q: layout moved the window from %llx to %llx\n",
               (unsigned long long)base, (unsigned long long)layout.physical_base);
        status = -EINVAL;
        goto out;
    }
    screen_log("entry %llx", (unsigned long long)layout.entry);

    pr_info("pa1q: kernel image %llu bytes, entry %llx\n",
            (unsigned long long)image_len, (unsigned long long)layout.entry);
    pr_info("pa1q: window %llx+%llu, kernel phys %llx, args %llx, tree %llx+%llu, used %llu\n",
            (unsigned long long)layout.physical_base, (unsigned long long)layout.window_size,
            (unsigned long long)layout.phys_base,
            (unsigned long long)layout.args, (unsigned long long)layout.tree,
            (unsigned long long)layout.tree_size, (unsigned long long)layout.used);
    pr_info("pa1q: handoff entry %llx, device tree %llx, trust %llx+%llu, fb %lx\n",
            (unsigned long long)layout.entry, (unsigned long long)layout.device_tree,
            (unsigned long long)layout.trust, (unsigned long long)layout.trust_size, fb_pa);

    if (!go) {
        release_reservations();
        pr_info("pa1q: go=0: %llu bytes were available, nothing written, no CPU parked\n",
                (unsigned long long)layout.used);
        status = 0;
        goto out;
    }

    // Map the panel first and paint it red before any other go-path work: if
    // the panel never turns red, the hang is in this mapping and not in the
    // window, the identity map or the second layout below. The colour is the
    // stage marker; the text is the log.
    if (fb_pa) {
        // A dma-buf framebuffer is System RAM: MEMREMAP_WC would alias normal
        // memory with a different attribute. Use WB and clean the frame, exactly
        // like the bar path. A real device framebuffer keeps WC and needs no
        // clean.
        fb_ram = range_is_ram(fb_pa, fb_bytes);
        pr_info("pa1q: mapping the framebuffer %lx+%llu (%s)\n",
                (unsigned long)fb_pa, (unsigned long long)fb_bytes,
                fb_ram ? "WB" : "WC");
        fb_va = memremap(fb_pa, fb_bytes, fb_ram ? MEMREMAP_WB : MEMREMAP_WC);
        if (!fb_va) {
            // Jumping without a console would leave the panel as the tool
            // painted it, with no way to tell where the jump stopped. Stay in
            // Linux instead, with interrupts on, so dmesg explains it.
            pr_err("pa1q: framebuffer %lx is not mappable: halted before the jump\n",
                   (unsigned long)fb_pa);
            status = -ENOMEM;
            goto out;
        }
        pa1q_screen_begin(&screen, fb_va, fb_row, fb_height, fb_ram,
                          &screen_font);
        // Learn the DPU pipes before the stage paints start: the open may
        // sleep, and after the kexec shutdown nothing may. A failure leaves the
        // colours invisible, not the jump broken.
        if (kick && pa1q_dpu_open() != 0) {
            pr_warn("pa1q: dpu kick could not open; the stages will not be scanned\n");
        }
        // Red: the framebuffer is mapped. Everything before this (the resolve,
        // the window claim, the first layout) leaves the scanout as the tool
        // painted it.
        screen_stage(PA1Q_STAGE_FB, "[1] fb %lx +%llu", (unsigned long)fb_pa,
                     (unsigned long long)fb_bytes);
        // The MDSS may be runtime-suspended, and after the shutdown nothing can
        // wake it. If the first commit does not land while the kernel is still
        // alive, spend no further MMIO on the block and let the colours go
        // unseen instead of hanging on a suspended interconnect.
        if (kick && pa1q_dpu_kick() != 0) {
            pr_warn("pa1q: the DPU refused the first stage; no kick after the stop\n");
            kick = 0;
        }
        pr_info("pa1q: framebuffer mapped at %px\n", fb_va);
    }

    // The dry run never reaches the stub, so it must not touch the stack page:
    // the dry-run path is the one build that has passed on the phone, and it
    // stays byte-for-byte what that run executed. On the jump, XNU's entry may
    // use this stack before it installs its own, with the caches off, so a
    // dirty line the page's previous owner left could be evicted over it once
    // the caches come back on. Zero and clean it here, before the CPUs stop.
    memset(page_address(stack_page), 0, PA1Q_STACK_BYTES);
    clean_poc_range((unsigned long)page_address(stack_page),
              (unsigned long)page_address(stack_page) + PA1Q_STACK_BYTES);

    pr_info("pa1q: mapping the window %llx+%llu\n",
            (unsigned long long)base, (unsigned long long)size);
    window_va = memremap(base, size, MEMREMAP_WB);
    if (!window_va) {
        pr_err("pa1q: cannot map the window\n");
        status = -ENOMEM;
        goto out;
    }
    if (is_vmalloc_addr(window_va)) {
        // trans_pgd_idmap_page() translates a linear address; a vmalloc window
        // here would mean the range is not System RAM, which is not a window.
        pr_err("pa1q: the window is not linearly mapped\n");
        status = -EINVAL;
        goto out;
    }
    pr_info("pa1q: window mapped at %px\n", window_va);
    // The stub is the last page of the claim, above the bytes the layout
    // writes. The stack was allocated separately and needs no window address.
    stub_pa = base + need - PA1Q_PAGE;

    idmap_count = 0;
    pr_info("pa1q: building the identity map for %llx\n",
            (unsigned long long)stub_pa);
    status = idmap_page(&info, &ttbr0, &t0sz,
                        (char *)window_va + need - PA1Q_PAGE);
    if (status) {
        pr_err("pa1q: idmap failed (%d)\n", status);
        goto out;
    }
    for (index = 0; index < idmap_count; index++) {
        // The identity map's own tables must survive the write. They are
        // allocated after the window was reserved, so this cannot happen; if
        // it ever does, the module must not jump.
        // The whole advertised window, not only the claimed prefix: XNU owns
        // [base, base + size) and may touch any of it before the branch. The
        // tail is handed over unreserved because the jump never returns, but
        // the tables this branch uses must not sit in it.
        if ((idmap_pages[index] >= base && idmap_pages[index] < base + size) ||
            (idmap_pages[index] >= stack_pa &&
             idmap_pages[index] < stack_pa + PA1Q_STACK_BYTES)) {
            pr_err("pa1q: the identity map landed in the window (%llx)\n",
                   (unsigned long long)idmap_pages[index]);
            status = -EINVAL;
            goto out;
        }
    }
    pr_info("pa1q: identity map built (%d pages)\n", idmap_count);

    // Lay the window out before the other CPUs are parked. The first layout
    // above proved the inputs; this one writes the same bytes into the window,
    // which is reserved and mapped, and it can still allocate or take a lock.
    // After the kexec shutdown the path must not, because a lock another CPU held when
    // it stopped would never be released.
    if (pa1q_layout(image, image_len, adt, adt_len, ramdisk, ramdisk_len,
                    trust, trust_len, base, size, video, cmdline, window_va,
                    &layout) != PA1Q_OK) {
        pr_err("pa1q: the second layout failed\n");
        status = -EINVAL;
        goto out;
    }
    // need and stub_pa were sized from the first layout's used. The inputs are
    // the same bytes, so a different answer means they were not, and the stub
    // would sit outside the space the window was sized for.
    if (layout.used != used) {
        pr_err("pa1q: the second layout used %llu, not %llu\n",
               (unsigned long long)layout.used, (unsigned long long)used);
        status = -EINVAL;
        goto out;
    }
    pr_info("pa1q: second layout done\n");
    // Orange: the payload, boot_args, ADT and stub contract are in the window.
    screen_stage(PA1Q_STAGE_LAYOUT, "[2] window laid out");

    // of_find_node_by_name() may sleep, so decide here, while the kernel is
    // still whole; the post-stop path may only store registers.
    if (!wdt) {
        pr_info("pa1q: wdt=0: the Gunyah watchdog is left alone\n");
    } else if (!gunyah_watchdog_described()) {
        pr_warn("pa1q: wdt=1 but the live tree has no qcom,gh-watchdog; the SMC is skipped\n");
    } else {
        disable_wdt = 1;
    }
    // Forked kexec entry (kernel/kexec_core.c:1270 calls machine_shutdown()
    // then machine_kexec()). The phone kernel has CONFIG_KEXEC=n, so no
    // syscall exists; shutdown is the loader's sysfs writes above, checked
    // here. EL1 only,
    // like the reference loader's DarwinEnter: above EL1 the TTBR0_EL1 swap
    // in enter.S would not be the translation regime executing this code, so
    // refuse here, while refusing is still possible. (el >> 2) == 2 caught
    // EL2 only; EL3 would have walked past the same trap.
    {
        uint64_t el;

        asm volatile("mrs %0, CurrentEL" : "=r"(el));
        if ((el >> 2) != 1) {
            pr_err("pa1q: running at EL%llu, not EL1; refusing\n",
                   (unsigned long long)(el >> 2));
            status = -ENODEV;
            goto out;
        }
    }
    // The DMA masters the stub's contract names are not reset here: the
    // display only reads the splash region (reserved in the ADT, outside
    // the window), and an in-flight UFS/GPU write targets a Linux buffer,
    // which the window is not, because it was free System RAM when it was
    // claimed. Resetting those controllers from a module would take locks
    // the machinery below may need; the XNU drivers reset them instead.
    if (num_online_cpus() != 1) {
        pr_err("pa1q: %d CPUs online; the loader must power the others off first\n",
               num_online_cpus());
        status = -EBUSY;
        goto out;
    }
    // One-way door, taken while IRQs are still on: cpu_hotplug_disable()
    // takes cpu_maps_update_lock (a mutex), and close it now so nothing
    // onlines a core between the check above and the branch. Reversed in
    // out: if the jump is refused below; the loader then puts the cores
    // back through sysfs, which cpu_up() refuses while this is held.
    cpu_hotplug_disable();
    hotplug_off = 1;
    // Recheck under the lock: a cpu_up already in flight when the check
    // above ran could complete between it and the disable taking effect.
    // IRQs are still on and out: re-enables hotplug, so refusing is safe.
    if (num_online_cpus() != 1) {
        pr_err("pa1q: %d CPUs online after hotplug disable; refusing\n",
               num_online_cpus());
        status = -EBUSY;
        goto out;
    }
    // The ADT marks the CPU that was running at mark time, and sleepable
    // work followed: with several CPUs online this thread could have
    // migrated, leaving a different sole survivor than the marked one --
    // XNU would find no running node for the jumping core and assert.
    // Recheck here, while refusing still unwinds: exactly one CPU online
    // and hotplug disabled means no migration target exists from here to
    // the branch, so a match now is a match at the jump.
    {
        uint64_t now;

        __asm__ volatile("mrs %0, mpidr_el1" : "=r"(now));
        if (boot_mpidr_set && now != boot_mpidr) {
            pr_err("pa1q: boot cpu moved since the ADT was marked (marked %llx, running %llx); refusing\n",
                   (unsigned long long)boot_mpidr, (unsigned long long)now);
            status = -EBUSY;
            goto out;
        }
    }
    // Past every refusal that can still unwind: this must stay the last
    // "about to jump" line in dmesg, never a promise the checks below the
    // old position (EL, CPUs, migration) then broke.
    pr_info("pa1q: entering the stub at %llx (stack %llx)\n",
            (unsigned long long)stub_pa, (unsigned long long)stack_top);
    local_irq_disable();
    // From here an IRQ, FIQ or SError has no CPU that can handle it: the
    // vectors live in the Linux image this jump is about to replace, and the
    // other cores are off. Mask all three (local_irq_disable() masks IRQ
    // only) before the first post-shutdown MMIO, so a DPU bus error halts
    // here instead of entering a kernel that can no longer run.
    asm volatile("msr daifset, #0xf" ::: "memory");
    // machine_kexec_mask_interrupts() (machine_kexec.c:221) walks every irq
    // desc and masks it at the chip. The GICv3 fork that fits this module's
    // no-MMIO rule (safety/check.sh) is the CPU-interface half: PMR and both
    // IGRPENs to zero on the boot CPU, whose interface is the only live one.
    // The distributor is left alone -- a pending SPI cannot be delivered to
    // a masked interface or a powered-off core, the other cores' interfaces
    // reset on CPU_OFF/CPU_ON, and XNU's ArmCpu::enableGic reprograms the
    // distributor (`dist | 0x12`) at bring-up.
    asm volatile("msr icc_pmr_el1, xzr\n"
                 "msr icc_igrpen1_el1, xzr\n"
                 "msr icc_igrpen0_el1, xzr\n"
                 "isb" ::: "memory");
    // Yellow: the other CPUs are off. A hang before this leaves orange.
    screen_stage(PA1Q_STAGE_STOP, "[3] cpus off (kexec)");

    // From here on the phone is XNU's. Nothing may fail and nothing may block:
    // every input is already in the window.
    memcpy((char *)window_va + need - PA1Q_PAGE, stub_img, stub_img_len);
    // Leave x4/x5 at the painted frame so the stub writes its own marker over
    // the first 1/16: a unique value no module stage uses, which proves on the
    // next boot that the branch was taken and the stub executed. A non-RAM
    // (device/WC) framebuffer cannot take cache maintenance by VA, and the
    // module's own stage paint is its breadcrumb there, so pass x4 = 0.
    x4 = fb_ram ? (uint64_t)fb_va : 0;
    x5 = fb_ram ? fb_bytes : 0;
    // Green: the stub is in the window.
    screen_stage(PA1Q_STAGE_STUB, "[4] stub copied");

    // The D-cache holds the payload, the args and the stub; the panel and the
    // I-cache must not. Clean to the point of coherency and drop every fetched
    // instruction, then the stub only has to keep the MMU on long enough to
    // branch.
    clean_poc_range((unsigned long)window_va, (unsigned long)window_va + layout.used);
    clean_poc_range((unsigned long)window_va + need - PA1Q_PAGE,
              (unsigned long)window_va + need);
    // Cyan: the window and the stub are clean to the point of coherency.
    screen_stage(PA1Q_STAGE_CLEAN, "[5] cache clean");
    asm volatile("ic iallu\ndsb sy\nisb" ::: "memory");

    // Linux is about to cease to exist; the hypervisor's watchdog is the last
    // thing that can still reset the phone. Disable it now, after every
    // fallible step, so an XNU that hangs before it can arm its own watchdog
    // stays on the screen instead of rebooting 23 s later. wdt=0 skips the
    // SMC: a platform without Gunyah traps it as an undefined instruction, so
    // the QEMU go harness cannot call it.
    if (disable_wdt) {
        wdt_rc = gunyah_watchdog_disable();
        if (wdt_rc != 0) {
            pr_warn("pa1q: watchdog disable SMC returned %ld; it may still be armed\n",
                    wdt_rc);
        }
    }
    // Blue: the branch is next. If the panel stays blue, the module reached
    // the stub and the hang is in the stub or XNU. Name the watchdog state
    // as known, not as hoped: a nonzero SMC or a skipped call leaves it
    // armed, and "[6] watchdog off" would claim the opposite on the panel.
    if (!disable_wdt) {
        screen_stage(PA1Q_STAGE_JUMP, "[6] jumping (watchdog left armed)");
    } else if (wdt_rc == 0) {
        screen_stage(PA1Q_STAGE_JUMP, "[6] watchdog off, jumping");
    } else {
        screen_stage(PA1Q_STAGE_JUMP, "[6] watchdog rc=%ld, jumping", wdt_rc);
    }

    jump.args = layout.args;
    jump.entry = layout.entry;
    jump.window = (uint64_t)window_va;
    jump.window_bytes = 0; // the module cleaned it above
    jump.fb = x4;
    jump.fb_bytes = x5;
    jump.stack = stack_top;
    jump.stub = stub_pa;

    pa1q_enter(ttbr0, t0sz, &jump);
    halt();

out:
    if (hotplug_off) {
        cpu_hotplug_enable();
    }
    pa1q_dpu_close();
    // Every error exit before the branch must put back what it mapped or
    // allocated; the go path only reaches here when the jump is refused.
    if (fb_va) {
        memunmap(fb_va);
        fb_va = NULL;
    }
    if (window_va) {
        memunmap(window_va);
        window_va = NULL;
    }
    while (idmap_count > 0) {
        free_pages((unsigned long)__va(idmap_pages[--idmap_count]), 0);
    }
    release_fb_mm();
    release_reservations();
    if (stack_page) {
        __free_pages(stack_page, stack_order);
    }
    kvfree(reserved_ranges);
    reserved_ranges = NULL;
    reserved_count = 0;
    reserved_capacity = 0;
    vfree(scratch);
    vfree(ramdisk);
    vfree(trust);
    vfree(adt);
    vfree(image);
    return status;
}

static void __exit pa1q_handoff_exit(void)
{
    // A dry run has already dropped it; this is for a load that failed after
    // the resolve and still returned to userspace.
    pa1q_dpu_close();
    release_fb_mm();
    pr_info("pa1q: handoff module unloaded\n");
}

module_init(pa1q_handoff_init);
module_exit(pa1q_handoff_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("pa1q late-load handoff");
