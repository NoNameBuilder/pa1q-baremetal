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
// 4.14 has no folios, no zid_is_virt() and no pageblock_*() pfn helpers.
// zid_is_virt is log-only and its 4.14 answer matches every zone id the
// 4.14 enum can produce (MOVABLE true, DEVICE false both ways); the
// pageblock helpers are functional (range sampling) and must match the
// upstream ALIGN/ALIGN_DOWN spellings exactly.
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

// ALIGN(pfn + 1, nr) as upstream, in this file's mask style: the old
// (pfn + nr) spelling overshoots for unaligned pfn, skipping the tail
// block when callers iterate pfn = pageblock_end_pfn(pfn).
#define pageblock_end_pfn(pfn) \
    (((pfn) + pageblock_nr_pages) & ~((unsigned long)pageblock_nr_pages - 1))

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 0, 0)
#include <linux/string.h>
// of_node_name_eq() arrived in 5.0. Match its semantics (basename of
// full_name stripped at '@'), not np->name: on 4.14 np->name is the DTB
// "name" property or "<NULL>", while full_name always carries the path.
static inline bool of_node_name_eq(const struct device_node *node,
                                   const char *name)
{
    const char *node_name, *at;
    size_t len;

    if (!node || !node->full_name)
        return false;
    node_name = kbasename(node->full_name);
    at = strchr(node_name, '@');
    len = at ? (size_t)(at - node_name) : strlen(node_name);
    return strlen(name) == len && strncmp(node_name, name, len) == 0;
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
