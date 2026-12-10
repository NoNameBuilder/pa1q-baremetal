// Host harness: the injector's gap search against the live Sun map.
//
//   check-map
//
// The `/memory` banks and the reserved ranges are the ones the phone printed in
// the 2026-11-26 dry run (the build that logs all 57 children). This is the map
// the module actually searched, not a synthetic shape, so a change to
// pa1q_gaps() that loses the 241 MiB window or the 76 MiB fallback fails here
// before it is a failed dry run.
//
// The 57-entry order is the tree order the module walks, so the first 32 are
// exactly what the old cap saw. That makes the last two checks a regression
// test: with 32 entries the 192 MiB bank looks free, and the module would hand
// XNU the trusted-UI VM and the bootloader splash.
//
// Nothing here touches a phone: it is the same arithmetic on the same numbers.
#include "pa1q_window.h"

#include <stdio.h>

#define CHECK(condition, message) do { \
        if (!(condition)) { \
            printf("FAIL: %s\n", message); \
            return 1; \
        } \
    } while (0)

// The live /memory ranges, in the order `pa1q: memory` printed them.
static const struct pa1q_exclude memory[] = {
    {0x980000000ull, 0xb00000000ull},
    {0x8c0000000ull, 0x980000000ull},
    {0x8b73c0000ull, 0x8b91c0000ull},
    {0x8b0000000ull, 0x8b71c0000ull},
    {0x880b01000ull, 0x8af900000ull},
    {0x880900000ull, 0x880b00000ull},
    {0x880200000ull, 0x880400000ull},
    {0x880000000ull, 0x8801fe000ull},
    {0xf3800000ull, 0xff800000ull},
    {0xe2c60000ull, 0xf37ff000ull},
    {0xd7002000ull, 0xd8000000ull},
    {0xd5100000ull, 0xd7000000ull},
    {0xb81c0000ull, 0xd4e23000ull},
    {0xa8000000ull, 0xb8000000ull},
    {0xa4a00000ull, 0xa7d00000ull},
    {0x89d80000ull, 0x8ba00000ull},
    {0x82800000ull, 0x84a00000ull},
    {0x82460000ull, 0x824a0000ull},
    {0x81cf4000ull, 0x81d00000ull},
    {0x81a40000ull, 0x81c00000ull},
    {0x81960000ull, 0x81a00000ull},
};

// The live reserved-memory children, in the tree order the module logs. The
// first 32 are the old PA1Q_RESERVED_MAX; everything after them is what the cap
// used to drop.
static const struct pa1q_exclude reserved[] = {
    {0xb01ff000ull, 0xb0200000ull}, // kaslr_region
    {0xb1000000ull, 0xb4600000ull}, // uh_guest_region
    {0xb0200000ull, 0xb0244000ull}, // uh_heap_region
    {0x80000000ull, 0x81200000ull}, // gunyah_hyp_region
    {0x81200000ull, 0x81400000ull}, // cpucp_pdp_region
    {0x81a00000ull, 0x81a40000ull}, // xbl_dtlog_region
    {0x81c00000ull, 0x81c60000ull}, // aop_image_region
    {0x81c60000ull, 0x81c80000ull}, // aop_cmd_db_region
    {0x81c80000ull, 0x81cf4000ull}, // aop_tme_uefi_merged_region
    {0x81d00000ull, 0x81f00000ull}, // smem_region
    {0x81f00000ull, 0x82000000ull}, // pdp_ns_shared_region
    {0x82000000ull, 0x82380000ull}, // cpucp_scandump_region
    {0x82380000ull, 0x823a0000ull}, // adsp_mhi_region
    {0x823a0000ull, 0x823e0000ull}, // soccp_sdi_region
    {0x823e0000ull, 0x82460000ull}, // pmic_minii_dump_region
    {0x824a0000ull, 0x825a0000ull}, // pvm_fw_region
    {0x82600000ull, 0x82700000ull}, // global_sync_region
    {0x82700000ull, 0x82800000ull}, // tz_stat_region
    {0x82800000ull, 0x84800000ull}, // qdss_apps_region
    {0x84a00000ull, 0x89300000ull}, // dsm_partition_1_region
    {0x89300000ull, 0x89d80000ull}, // dsm_partition_2_region
    {0x8ba00000ull, 0x9b000000ull}, // mpss_region
    {0x9b000000ull, 0x9b080000ull}, // q6_mpss_dtb_region
    {0x9b080000ull, 0x9b090000ull}, // ipa_fw_region
    {0x9b090000ull, 0x9b09a000ull}, // ipa_gsi_region
    {0x9b09a000ull, 0x9b09c000ull}, // gpu_microcode_region
    {0x9b09c000ull, 0x9b0a0000ull}, // lost_reg_mem
    {0x9b0a0000ull, 0x9b280000ull}, // spss_region_region
    {0x9b280000ull, 0x9b2c0000ull}, // spu_secure_shared_memory_region
    {0x9b2c0000ull, 0x9b300000ull}, // spu_secure_shared_memory_region
    {0x9b300000ull, 0x9bb00000ull}, // camera_region
    {0x9bb00000ull, 0x9c300000ull}, // camera_2_region
    {0x9c300000ull, 0x9cb00000ull}, // video_region
    {0x9cb00000ull, 0x9d200000ull}, // cvp_region
    {0x9d200000ull, 0x9eb00000ull}, // cdsp_region
    {0x9eb00000ull, 0x9eb80000ull}, // q6_cdsp_dtb_region
    {0x9eb80000ull, 0x9ec00000ull}, // lost_reg_mem2
    {0x9ec00000ull, 0x9ed80000ull}, // soccp_region
    {0x9ed80000ull, 0x9ee00000ull}, // q6_adsp_dtb_region
    {0x9ee00000ull, 0xa4a00000ull}, // adspslpi_region
    {0xb8000000ull, 0xb81c0000ull}, // xbl_ramdump_region
    {0xd7000000ull, 0xd7002000ull}, // reg_dump_region
    {0xd4e23000ull, 0xd5100000ull}, // hwfence-shmem
    {0xd8000000ull, 0xd8600000ull}, // tz_merged_region
    {0xf37ff000ull, 0xf3800000ull}, // trust_ui_vm_dump
    {0xf3800000ull, 0xf7c00000ull}, // trust_ui_vm_region
    {0xff800000ull, 0x100000000ull}, // llcc_lpi_region
    {0x880b00000ull, 0x880b01000ull}, // hdm_region
    {0xfc800000ull, 0xff300000ull}, // splash_region
    {0x8801fd000ull, 0x8801fe000ull}, // sec_debug_region_pool
    {0x8801fe000ull, 0x8801ff000ull}, // google_debug_kinfo_region
    {0x8801ff000ull, 0x880200000ull}, // sec_rst_ex_info_region
    {0x880200000ull, 0x880400000ull}, // sec_log_buf_region
    {0x880400000ull, 0x880900000ull}, // sec_debug_bl_region
    {0x880900000ull, 0x880b00000ull}, // sec_pmsg_region
    {0x880c00000ull, 0x88b900000ull}, // sec_rdx_bootdev_region
    {0xa7d00000ull, 0xa8000000ull}, // sec_xbl_ramdump
};

static uint32_t gaps_for(uint64_t low, uint64_t high, uint32_t count,
                         struct pa1q_gap *gaps) {
    return pa1q_gaps(low, high, reserved, count, gaps, PA1Q_MAX_EXCLUDE);
}

static int overlaps(uint64_t low, uint64_t high, const struct pa1q_exclude *range) {
    return range->start < high && range->end > low;
}

// FNV-1a over every start/end word, in fixture order. The asserted banks
// below only exercise the ranges overlapping them; this pin is what makes
// an address edit anywhere else in the snapshot fail instead of passing
// silently. Recompute only when the live map is re-measured.
static uint64_t fixture_sum(const struct pa1q_exclude *ranges, uint32_t count) {
    uint64_t hash = 14695981039346656037ull;

    for (uint32_t index = 0; index < count; index++) {
        uint64_t words[2] = {ranges[index].start, ranges[index].end};

        for (uint32_t word = 0; word < 2; word++) {
            for (uint32_t byte = 0; byte < 8; byte++) {
                hash ^= (words[word] >> (8 * byte)) & 0xffull;
                hash *= 1099511628211ull;
            }
        }
    }
    return hash;
}

static int has_bank(uint64_t low, uint64_t high) {
    for (uint32_t index = 0; index < sizeof(memory) / sizeof(memory[0]); index++) {
        if (memory[index].start == low && memory[index].end == high) {
            return 1;
        }
    }
    return 0;
}

int main(void) {
    struct pa1q_gap gaps[PA1Q_MAX_EXCLUDE];
    const uint32_t all = sizeof(reserved) / sizeof(reserved[0]);
    const uint32_t capped = 32;
    uint64_t need = pa1q_window_need(19988480);
    uint32_t count;
    uint64_t hole_low;
    uint64_t hole_high;
    uint64_t largest = 0;
    uint64_t largest_low = 0;
    uint64_t largest_high = 0;

    CHECK(all == 57, "the live tree has 57 reserved children");
    CHECK(all <= PA1Q_MAX_EXCLUDE, "the live tree fits the exclusion table");
    CHECK(sizeof(memory) / sizeof(memory[0]) == 21, "the live map has 21 banks");
    CHECK(fixture_sum(memory, sizeof(memory) / sizeof(memory[0])) ==
          0xb550bd2c287d61a4ull, "every bank address matches the measured map");
    CHECK(fixture_sum(reserved, all) == 0x8041a0e11cfd28e2ull,
          "every reserved address matches the measured map");
    CHECK(need == 0x1400000ull, "the measured layout claims ten pageblocks");
    CHECK(has_bank(0xe2c60000ull, 0xf37ff000ull),
          "the live map still has the e2c60000 bank");
    CHECK(has_bank(0xf3800000ull, 0xff800000ull),
          "the live map still has the 192 MiB bank");

    // The bank the dry run used. Every firmware child in it is outside the
    // aligned span, so the whole 264 MiB hole is available.
    count = gaps_for(0xe2c60000ull, 0xf37ff000ull, all, gaps);
    CHECK(count == 1, "the e2c60000 bank is one hole after the exclusions");
    CHECK(gaps[0].start == 0xe2e00000ull && gaps[0].end == 0xf3600000ull,
          "the hole is e2e00000..f3600000");
    hole_low = gaps[0].start;
    hole_high = gaps[0].end;
    CHECK(gaps[0].end - gaps[0].start == 0x10800000ull, "the hole is 264 MiB");

    // The dry run stepped the claim inside that hole to e5000000 because the
    // first pageblocks were CMA. The window it reported must still be inside
    // the hole and clear of every reserved child.
    CHECK(0xe5000000ull >= gaps[0].start && 0xe5000000ull + need <= gaps[0].end,
          "the reported window (start plus claim) is inside the hole");
    for (uint32_t index = 0; index < all; index++) {
        CHECK(!overlaps(0xe5000000ull, 0xe5000000ull + need, &reserved[index]),
              "no reserved child covers the reported window");
    }

    // The 192 MiB bank is split by the trusted-UI VM and the splash. With the
    // full list the largest fallback is the 76 MiB hole between them.
    count = gaps_for(0xf3800000ull, 0xff800000ull, all, gaps);
    CHECK(count == 2, "the 192 MiB bank has two holes after the exclusions");
    for (uint32_t index = 0; index < count; index++) {
        uint64_t bytes = gaps[index].end - gaps[index].start;

        if (bytes > largest) {
            largest = bytes;
            largest_low = gaps[index].start;
            largest_high = gaps[index].end;
        }
    }
    CHECK(largest_low == 0xf7c00000ull && largest_high == 0xfc800000ull,
          "the largest fallback is between trust_ui_vm and the splash");
    CHECK(largest == 0x4c00000ull, "the fallback hole is 76 MiB");
    CHECK(gaps[0].start == 0xf7c00000ull && gaps[0].end == 0xfc800000ull &&
          gaps[1].start == 0xff400000ull && gaps[1].end == 0xff800000ull,
          "both fallback holes are exact, not only the largest");

    // Regression: the old 32-entry cap saw none of the children in this bank,
    // so it would have called the whole 192 MiB free -- trusted-UI VM, splash
    // and all. The full list must never produce that hole again.
    count = gaps_for(0xf3800000ull, 0xff800000ull, capped, gaps);
    CHECK(count == 1, "the capped list sees the bank as one hole");
    CHECK(gaps[0].start == 0xf3800000ull && gaps[0].end == 0xff800000ull,
          "the capped list calls the whole 192 MiB bank free");
    CHECK(gaps[0].end - gaps[0].start == 0xc000000ull, "the capped hole is 192 MiB");

    printf("window: map PASS (57 children, %llx..%llx %llu bytes, "
           "fallback %llx..%llx %llu bytes)\n",
           (unsigned long long)hole_low, (unsigned long long)hole_high,
           (unsigned long long)(hole_high - hole_low),
           (unsigned long long)largest_low, (unsigned long long)largest_high,
           (unsigned long long)largest);
    return 0;
}
