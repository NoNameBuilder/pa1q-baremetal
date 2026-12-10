// SPDX-License-Identifier: GPL-2.0
/*
 * Version shims for kernels older than the phone's 6.6.
 *
 * The A715F testbed runs 4.14: mmap_sem instead of mmap_lock, an extra task
 * argument to get_user_pages_remote(), no kCFI (so no __nocfi), no kprobes
 * configured, and kallsyms_lookup_name still exported. Everything here is a
 * compile-time choice; nothing changes on the 6.6 build.
 */
#ifndef PA1Q_COMPAT_H
#define PA1Q_COMPAT_H

#include <linux/version.h>
#include <linux/mm.h>
#include <linux/sched.h>

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 8, 0)
#define PA1Q_MMAP_LOCK(mm) (&(mm)->mmap_sem)
#else
#define PA1Q_MMAP_LOCK(mm) (&(mm)->mmap_lock)
#endif

#ifndef __nocfi
#define __nocfi
#endif

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 16, 0)
// 4.14 has no folios, no zid_is_virt() and no pageblock_*() pfn helpers. The
// callers use these for log lines only, so the old spelling is enough.
static inline int zid_is_virt(int zid)
{
    return zid == ZONE_MOVABLE;
}

static inline unsigned long pageblock_start_pfn(unsigned long pfn)
{
    return pfn & ~((unsigned long)pageblock_nr_pages - 1);
}

static inline unsigned long pageblock_align(unsigned long pfn)
{
    return (pfn + pageblock_nr_pages - 1) &
           ~((unsigned long)pageblock_nr_pages - 1);
}

#define pageblock_end_pfn(pfn) ((pfn) + pageblock_nr_pages)

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 0, 0)
// of_node_name_eq() arrived in 5.0; the node's own name is what the caller
// compares against on 4.14.
static inline bool of_node_name_eq(const struct device_node *node,
                                   const char *name)
{
    return node && node->name && strcmp(node->name, name) == 0;
}
#endif
#endif

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 8, 0)
static inline long pa1q_gup_remote(struct mm_struct *mm, unsigned long start,
                                   unsigned long nr_pages, unsigned int flags,
                                   struct page **pages, int *locked)
{
    long status;

    // 4.14's get_user_pages_remote() expects mmap_sem held, exactly as 6.6's
    // does: the caller holds PA1Q_MMAP_LOCK(mm) across this call and reads
    // *locked afterwards to learn whether GUP dropped it on a fault retry.
    status = get_user_pages_remote(current, mm, start, nr_pages, flags, pages,
                                   NULL, locked);
    return status;
}
#else
#define pa1q_gup_remote(mm, start, nr, flags, pages, locked) \
    get_user_pages_remote(mm, start, nr, flags, pages, locked)
#endif

// phys_to_ttbr() only exists once LPA2 support arrives; on older kernels the
// TTBR is the bare table address.
#ifndef phys_to_ttbr
#define phys_to_ttbr(addr) (phys_addr_t)(addr)
#endif

#endif
