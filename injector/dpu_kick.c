// SPDX-License-Identifier: GPL-2.0
/*
 * One DPU commit from Linux, before the handoff: the panel is in DSI command
 * mode, so the display processor keeps re-sending the frame it last latched
 * and never re-reads DDR. Writing the framebuffer from Linux or from XNU is
 * therefore invisible (the blue bar test: pa1qscan's SETCRTC latched the
 * colour, the module's later paint into the same buffer did not show).
 *
 * A commit is the same three writes the kernel's command-mode encoder makes
 * for every frame (dpu_hw_ctl.c): CTL_PREPARE, then CTL_FLUSH with the pipes
 * that fetch the scanout, then CTL_START. After that the DPU re-fetches the
 * plane's buffers over the display SMMU and the DSI interface sends the new
 * frame, so the paint becomes what the panel shows.
 *
 * Every address and block offset comes from the live device tree (the
 * "qcom,sde-kms" node: reg, qcom,sde-ctl-off, qcom,sde-intf-off/-type,
 * qcom,sde-sspp-off/-type), never from a constant in this file. The offsets
 * inside a CTL block and the flush/fetch bits are DPU 12.0 hardware facts
 * (dpu_hw_ctl.c: register defs, update_pending_flush_sspp, fetch_tbl, and the
 * vendor msm_drm.ko tables); they are keyed by the block the tree names.
 */
#include <linux/io.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/ioport.h>
#include <linux/delay.h>
#include <linux/string.h>
#include <linux/bitops.h>

#include "dpu_kick.h"

#define PA1Q_MAX_CTL   8
#define PA1Q_MAX_INTF  8
#define PA1Q_MAX_SSPP  16

/* Offsets inside a block, from dpu_hw_ctl.c. */
#define CTL_TOP                 0x014
#define CTL_START               0x01c
#define CTL_FLUSH               0x018
#define CTL_PREPARE             0x0d0
#define CTL_INTF_ACTIVE         0x0f4
#define CTL_FETCH_PIPE_ACTIVE   0x0fc

/* The bit the driver ORs into CTL_FLUSH with every mixer flush
 * (dpu_hw_ctl.c: CTL_FLUSH_MASK_CTL; the vendor msm_drm.ko sets 0x20000 too). */
#define CTL_FLUSH_MASK_CTL      17

/* The flush and fetch bit of each pipe, by position in its type list
 * (dpu_hw_ctl.c: SSPP_VIG0..3 and SSPP_DMA0..5; the vendor msm_drm.ko's
 * sde_hw_ctl_update_bitmask_sspp table holds the same values). */
static const u32 vig_flush[4] = {0, 1, 2, 18};
static const u32 vig_fetch[4] = {16, 17, 18, 19};
static const u32 dma_flush[6] = {11, 12, 24, 25, 13, 14};
static const u32 dma_fetch[6] = {0, 1, 2, 3, 4, 5};

/* The LM flush bit of each layer mixer. The kernel tree's dpu_hw_ctl.c
 * confirms LM0..5 = 6,7,8,9,10,20; LM6/LM7 = 21,27 come from the vendor
 * msm_drm.ko's mixer_tbl (DPU 12.0), which this tree does not carry. A primary
 * mixer past the table is reported, not guessed. */
#define PA1Q_MAX_LM  8
static const u32 lm_flush[PA1Q_MAX_LM] = {6, 7, 8, 9, 10, 20, 21, 27};

static void __iomem *mdss;
static resource_size_t mdss_bytes;
static u32 ctl_offs[PA1Q_MAX_CTL];
static int ctl_count;
static u32 dsi_intfs;
static struct {
    u32 fetch;
    u32 flush;
} pipes[PA1Q_MAX_SSPP];
static int pipe_count;
static u32 all_flush;
static u32 primary_ctls;
static u32 mixer_flush;

/* What the last pick saw; rebuilt by every kick, since the kernel's own
 * atomic_begin rewrites CTL_INTF_ACTIVE and CTL_FETCH_PIPE_ACTIVE. */
static u32 live_ctl_off;
static u32 live_flush;
static bool live;
/* CTL_TOP bit 17: a command-mode CTL needs the kickoff, a video-mode one
 * keeps scanning the buffer on its own. */
static bool live_cmd;

/* Drop everything a failed open or a close derived, so a second open starts
 * from the tree again instead of appending a second copy of the pipes. */
static void forget(void)
{
    ctl_count = 0;
    pipe_count = 0;
    all_flush = 0;
    dsi_intfs = 0;
    primary_ctls = 0;
    mixer_flush = 0;
    live_ctl_off = 0;
    live_flush = 0;
    live = false;
    live_cmd = false;
}

static int read_u32_list(struct device_node *np, const char *name, u32 *out,
                         int max)
{
    int count = of_property_count_elems_of_size(np, name, sizeof(u32));

    if (count <= 0) {
        return -ENOENT;
    }
    // A truncated list silently drops blocks: the CTL or pipe that is missing
    // is the one that would have been flushed, and the frame never latches.
    if (count > max) {
        pr_info("pa1q: dpu kick: %s names %d entries, more than %d\n",
                name, count, max);
        return -E2BIG;
    }
    if (of_property_read_u32_array(np, name, out, count)) {
        return -EINVAL;
    }
    return count;
}

/*
 * Does this CTL show a live DSI interface? A powered-collapsed MDSS returns
 * all ones, which contains every DSI bit; treating that as live writes into a
 * gated block and reports a kick that never happened.
 */
static bool intf_live(u32 off)
{
    u32 active = readl(mdss + off + CTL_INTF_ACTIVE);

    return active != 0xffffffffu && (active & dsi_intfs) != 0;
}

/*
 * Find the CTL that drives a DSI interface and the pipes it fetches now.
 * Reads only, so it is also called from pa1q_dpu_kick() after the other CPUs
 * are parked, where no lock and no printk may be used.
 */
static int pick(void)
{
    u32 fetch;
    int index;
    int chosen = -1;

    /*
     * The CTL the tree marks primary and that drives a DSI interface; the
     * panel is the primary display. If no primary CTL shows one, fall back to
     * any CTL that does. With no DSI interface live there is no frame to
     * latch, so the open refuses instead of writing a collapsed block.
     */
    for (index = 0; index < ctl_count && chosen < 0; index++) {
        if ((primary_ctls & BIT(index)) && intf_live(ctl_offs[index])) {
            chosen = index;
        }
    }
    for (index = 0; index < ctl_count && chosen < 0; index++) {
        if (intf_live(ctl_offs[index])) {
            chosen = index;
        }
    }
    if (chosen < 0) {
        return -ENODEV;
    }
    live_ctl_off = ctl_offs[chosen];

    fetch = readl(mdss + live_ctl_off + CTL_FETCH_PIPE_ACTIVE);
    live_flush = 0;
    for (index = 0; index < pipe_count; index++) {
        if (fetch & pipes[index].fetch) {
            live_flush |= pipes[index].flush;
        }
    }
    /*
     * A flush of a pipe that is not fetching is ignored by the DPU, so when
     * the fetch register reads as zero, flush every pipe the tree describes:
     * a kick that flushes too much still latches the frame, one that flushes
     * nothing does not. The vendor driver reads this register too
     * (sde_hw_ctl_get_active_fetch_pipes), so the read is a real status.
     */
    if (!live_flush) {
        live_flush = all_flush;
    }
    /* The layer mixers the tree marks primary, plus the mask bit the driver
     * sets with every mixer flush: a full commit flushes the pipes, the
     * mixers and the CTL itself. The driver sets the CTL mask bit
     * unconditionally with the flush, so it rides along even when the tree
     * marks no primary mixer; the guard below excludes it alone, since a
     * mask of only BIT(17) is not a flush. */
    live_flush |= mixer_flush | BIT(CTL_FLUSH_MASK_CTL);
    /* Mode rides with the CTL pick, not the open: a panel dark at open (no
     * live flush then) can come up later, and a stale video assumption would
     * make pa1q_dpu_kick() report success without ever committing. */
    live_cmd = (readl(mdss + live_ctl_off + CTL_TOP) & BIT(17)) != 0;
    return (live_flush & ~BIT(CTL_FLUSH_MASK_CTL)) ? 0 : -ENODEV;
}

int pa1q_dpu_open(void)
{
    struct device_node *np;
    struct resource res;
    u32 intf_off[PA1Q_MAX_INTF];
    u32 sspp_off[PA1Q_MAX_SSPP];
    const char *type;
    int intf_count, sspp_count;
    int index;

    if (live) {
        return 0;
    }
    np = of_find_compatible_node(NULL, NULL, "qcom,sde-kms");
    if (!np) {
        pr_info("pa1q: dpu kick: no qcom,sde-kms node\n");
        return -ENODEV;
    }
    if (of_address_to_resource(np, 0, &res)) {
        pr_info("pa1q: dpu kick: the sde node has no reg\n");
        goto fail;
    }
    mdss_bytes = resource_size(&res);
    mdss = ioremap(res.start, mdss_bytes);
    if (!mdss) {
        pr_info("pa1q: dpu kick: cannot map %pa\n", &res.start);
        goto fail;
    }

    ctl_count = read_u32_list(np, "qcom,sde-ctl-off", ctl_offs, PA1Q_MAX_CTL);
    intf_count = read_u32_list(np, "qcom,sde-intf-off", intf_off, PA1Q_MAX_INTF);
    sspp_count = read_u32_list(np, "qcom,sde-sspp-off", sspp_off,
                               PA1Q_MAX_SSPP);
    if (ctl_count <= 0 || intf_count <= 0 || sspp_count <= 0) {
        pr_info("pa1q: dpu kick: the tree does not describe the blocks\n");
        goto fail;
    }
    /* Every write is a CTL block access; a bad offset must not run past the
     * mapping the resource describes, and an unaligned one faults after the
     * other CPUs are parked. Skip it rather than trust the tree. */
    for (index = 0; index < ctl_count; index++) {
        if (mdss_bytes < 0x1000 || ctl_offs[index] > mdss_bytes - 0x1000 ||
            (ctl_offs[index] & 3)) {
            pr_info("pa1q: dpu kick: ctl offset %x is outside or unaligned in %pa\n",
                    ctl_offs[index], &mdss_bytes);
            goto fail;
        }
    }

    /* The interfaces the tree calls DSI: those are the panel's candidates. */
    for (index = 0; index < intf_count; index++) {
        if (of_property_read_string_index(np, "qcom,sde-intf-type", index,
                                          &type)) {
            goto fail;
        }
        if (!strcmp(type, "dsi")) {
            dsi_intfs |= BIT(index);
        }
    }
    if (!dsi_intfs) {
        pr_info("pa1q: dpu kick: the tree names no DSI interface\n");
        goto fail;
    }

    /* The CTLs and the layer mixers the tree marks primary: the panel's. */
    for (index = 0; index < ctl_count; index++) {
        if (of_property_read_string_index(np, "qcom,sde-ctl-display-pref",
                                          index, &type)) {
            break;
        }
        if (!strcmp(type, "primary")) {
            primary_ctls |= BIT(index);
        }
    }
    {
        int mixers = of_property_count_strings(np,
                                               "qcom,sde-mixer-display-pref");

        for (index = 0; index < mixers; index++) {
            if (of_property_read_string_index(np,
                                              "qcom,sde-mixer-display-pref",
                                              index, &type)) {
                break;
            }
            if (strcmp(type, "primary")) {
                continue;
            }
            if (index >= PA1Q_MAX_LM) {
                // A primary mixer with no bit in the table would otherwise be
                // dropped silently, and the frame it feeds would not latch.
                pr_info("pa1q: dpu kick: primary mixer %d is past the %d-bit table\n",
                        index, PA1Q_MAX_LM);
                goto fail;
            }
            mixer_flush |= BIT(lm_flush[index]);
        }
    }

    /* Every pipe the tree describes, as its fetch bit and its flush bit. */
    {
        unsigned int vig = 0, dma = 0;

        for (index = 0; index < sspp_count; index++) {
            if (of_property_read_string_index(np, "qcom,sde-sspp-type",
                                              index, &type)) {
                goto fail;
            }
            if (!strcmp(type, "vig")) {
                if (vig >= 4) {
                    pr_info("pa1q: dpu kick: fifth VIG pipe is past the flush table\n");
                    goto fail;
                }
                if (pipe_count < PA1Q_MAX_SSPP) {
                    pipes[pipe_count].fetch = BIT(vig_fetch[vig]);
                    pipes[pipe_count].flush = BIT(vig_flush[vig]);
                    all_flush |= BIT(vig_flush[vig]);
                    pipe_count++;
                }
                vig++;
            } else if (!strcmp(type, "dma")) {
                if (dma >= 6) {
                    pr_info("pa1q: dpu kick: seventh DMA pipe is past the flush table\n");
                    goto fail;
                }
                if (pipe_count < PA1Q_MAX_SSPP) {
                    pipes[pipe_count].fetch = BIT(dma_fetch[dma]);
                    pipes[pipe_count].flush = BIT(dma_flush[dma]);
                    all_flush |= BIT(dma_flush[dma]);
                    pipe_count++;
                }
                dma++;
            }
        }
    }
    if (!pipe_count) {
        pr_info("pa1q: dpu kick: the tree describes no pipe to flush\n");
        goto fail;
    }

    /*
     * A panel that is off or autorefreshing right now has no live DSI
     * interface, but that is not permanent. Keep the mapping and let each
     * kick's pick() decide again instead of latching "no kick" for the run.
     */
    if (!mixer_flush) {
        pr_info("pa1q: dpu kick: the tree marks no primary mixer; flushing pipes only\n");
    }
    if (pick()) {
        pr_info("pa1q: dpu kick: no CTL drives a DSI interface yet\n");
    }
    live = true;
    if (live_flush) {
        // pick() already read the mode bit for the CTL it chose.
        pr_info("pa1q: dpu kick: base %pa+%pa, ctl off %x, flush 0x%x, %s mode\n",
                &res.start, &mdss_bytes, live_ctl_off, live_flush,
                live_cmd ? "cmd" : "video");
    } else {
        pr_info("pa1q: dpu kick: base %pa+%pa, ctl off %x, flush 0x%x\n",
                &res.start, &mdss_bytes, live_ctl_off, live_flush);
    }
    of_node_put(np);
    return 0;

fail:
    if (mdss) {
        iounmap(mdss);
        mdss = NULL;
    }
    forget();
    of_node_put(np);
    return -ENODEV;
}

/*
 * Commit the frame the caller just wrote and cleaned: the three CTL writes a
 * command-mode kickoff makes, then a bounded wait for the fetch. Only register
 * accesses and udelay: safe after the other CPUs are parked, so no printk and
 * no lock. A video-mode CTL is already scanning the buffer and the kernel's own
 * kickoff writes no CTL_PREPARE for it, so that case takes no commit at all.
 */
int pa1q_dpu_kick(void)
{
    unsigned int polls = 0;

    // pick() runs even when the open found no live CTL (live_flush == 0):
    // the panel may have come up since, and latching that open-time answer
    // is what the open comment above promises not to do. pick() recomputes
    // live_flush and live_cmd for the CTL it chooses, and refuses when none
    // drives a DSI interface.
    if (!live || pick()) {
        return -ENODEV;
    }
    if (!live_cmd) {
        return 0;
    }
    writel(1, mdss + live_ctl_off + CTL_PREPARE);
    // The framebuffer stores must be visible to the DPU before the flush that
    // makes it fetch them. A WB mapping was cleaned with its own DSB, but a
    // write-combined one is only ordered by this barrier. XNU's own flip path
    // (NativeMobileDisplay, writeFlip) issues dsb sy in exactly this place.
    wmb();
    writel(live_flush, mdss + live_ctl_off + CTL_FLUSH);
    writel(1, mdss + live_ctl_off + CTL_START);
    wmb();
    /* The latch lands within about one TE (5.4 ms measured on the same
     * generation); 50 ms without it is a failure, so stop waiting. */
    while ((readl(mdss + live_ctl_off + CTL_FLUSH) & live_flush) &&
           polls++ < 1000) {
        udelay(50);
    }
    // A flush that never clears means the DPU did not take the commit; say so
    // instead of letting a caller report a frame that never reached the panel.
    return (readl(mdss + live_ctl_off + CTL_FLUSH) & live_flush) ?
           -ETIMEDOUT : 0;
}

void pa1q_dpu_close(void)
{
    if (!live) {
        return;
    }
    // Clear the guard before the unmap so no path can read through mdss once
    // the mapping is gone.
    live = false;
    iounmap(mdss);
    mdss = NULL;
    forget();
}
