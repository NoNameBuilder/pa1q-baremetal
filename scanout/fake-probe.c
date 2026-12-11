/* SPDX-License-Identifier: MIT */
/*
 * fake-probe -- pin fake-drm's refusals against real DRM/dma-buf behaviour.
 *
 * pa1qscan only ever sends well-formed requests, so the harness cannot
 * tell a fake that refuses bogus input from one that accepts anything.
 * This probe sends the bogus input on purpose: a second master's
 * SETCRTC, a bogus fb, an overflowing dumb buffer, a NULL heap ALLOC,
 * stale reply fields, a multi-entry pagemap read, a mapping that
 * outlives its munmap. Every check prints ok/FAIL; exit 1 if any fail.
 *
 * Run under the fake (see scanout/test.sh):
 *   LD_PRELOAD=fake-drm.so FAKE_DRM_MODE=dsi ./fake-probe
 *   LD_PRELOAD=fake-drm.so FAKE_DRM_MODE=crtc-off FAKE_PROBE_OFF=1 ./fake-probe
 * FAKE_PROBE_OFF=1 selects the GETCRTC-off expectations.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include "drm-uapi.h"

static int failures;

#define CHECK(cond, name) do { \
    if (cond) { \
        printf("probe: ok %s\n", name); \
    } else { \
        printf("probe: FAIL %s (errno=%d)\n", name, errno); \
        failures++; \
    } \
} while (0)

static int xioctl(int fd, unsigned long req, void *arg)
{
    return ioctl(fd, req, arg);
}

int main(void)
{
    int off = getenv("FAKE_PROBE_OFF") != NULL;
    int fd1 = open("/dev/dri/card0", O_RDWR | O_CLOEXEC);
    int fd2;
    struct drm_mode_crtc crtc;
    uint32_t conn_ok[1] = {68};
    uint32_t conn_bad[1] = {9999};

    CHECK(fd1 >= 0, "open card");
    if (fd1 < 0) {
        return 1;
    }
    fd2 = open("/dev/dri/card0", O_RDWR);
    CHECK(fd2 >= 0 && fd2 != fd1, "open second card fd");

    /* Master is owned by one fd: the second SET_MASTER is EBUSY and its
     * SETCRTC is EACCES even though master is taken (by fd1). */
    CHECK(xioctl(fd1, DRM_IOCTL_SET_MASTER, NULL) == 0, "fd1 SET_MASTER");
    errno = 0;
    CHECK(xioctl(fd2, DRM_IOCTL_SET_MASTER, NULL) < 0 && errno == EBUSY,
          "fd2 SET_MASTER EBUSY while fd1 holds master");
    CHECK(xioctl(fd1, DRM_IOCTL_SET_MASTER, NULL) == 0,
          "fd1 re-SET_MASTER as owner");

    /* GETCRTC supplies the exact mode bytes SETCRTC must echo back. */
    memset(&crtc, 0, sizeof crtc);
    crtc.crtc_id = 203;
    crtc.mode_valid = 77;
    crtc.fb_id = 77;
    CHECK(xioctl(fd1, DRM_IOCTL_MODE_GETCRTC, &crtc) == 0, "GETCRTC");
    if (off) {
        CHECK(crtc.mode_valid == 0 && crtc.fb_id == 0,
              "GETCRTC off writes mode_valid=0 fb=0 over stale reply");
    } else {
        CHECK(crtc.mode_valid == 1 && crtc.fb_id == 394,
              "GETCRTC live writes mode_valid=1 fb=394");
    }
    if (!off) {
        struct drm_mode_crtc try = crtc;

        try.set_connectors_ptr = (uint64_t)(uintptr_t)conn_ok;
        try.count_connectors = 1;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_SETCRTC, &try) < 0 && errno == EACCES,
              "non-owner SETCRTC EACCES");
        try = crtc;
        try.fb_id = 9999;
        try.set_connectors_ptr = (uint64_t)(uintptr_t)conn_ok;
        try.count_connectors = 1;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_SETCRTC, &try) < 0,
              "non-owner SETCRTC still refused first");
        CHECK(xioctl(fd1, DRM_IOCTL_MODE_SETCRTC, &try) < 0 && errno == ENOENT,
              "bogus fb SETCRTC ENOENT");
        try = crtc;
        try.set_connectors_ptr = (uint64_t)(uintptr_t)conn_bad;
        try.count_connectors = 1;
        errno = 0;
        CHECK(xioctl(fd1, DRM_IOCTL_MODE_SETCRTC, &try) < 0 && errno == EINVAL,
              "bogus connector SETCRTC EINVAL");
        /* Round-10: an unknown crtc id refuses ENOENT, isolated from
         * the fb/connector checks by keeping both well-formed. */
        try = crtc;
        try.crtc_id = 999;
        try.set_connectors_ptr = (uint64_t)(uintptr_t)conn_ok;
        try.count_connectors = 1;
        errno = 0;
        CHECK(xioctl(fd1, DRM_IOCTL_MODE_SETCRTC, &try) < 0 && errno == ENOENT,
              "SETCRTC unknown crtc ENOENT");
        try = crtc;
        try.set_connectors_ptr = (uint64_t)(uintptr_t)conn_ok;
        try.count_connectors = 1;
        CHECK(xioctl(fd1, DRM_IOCTL_MODE_SETCRTC, &try) == 0,
              "well-formed SETCRTC succeeds");
        /* DROP_MASTER by the non-owner refuses; close releases master. */
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_DROP_MASTER, NULL) < 0 && errno == EINVAL,
              "non-owner DROP_MASTER EINVAL");
    }
    close(fd1);
    errno = 0;
    CHECK(xioctl(fd2, DRM_IOCTL_SET_MASTER, NULL) == 0,
          "SET_MASTER after owner close");
    CHECK(xioctl(fd2, DRM_IOCTL_DROP_MASTER, NULL) == 0,
          "owner DROP_MASTER");

    /* Dumb buffers: overflow and empty refuse; unknown handles refuse. */
    {
        struct drm_mode_create_dumb dumb;
        struct drm_mode_map_dumb map;
        struct drm_mode_fb_cmd fb;
        struct drm_mode_fb_cmd2 fb2;

        memset(&dumb, 0, sizeof dumb);
        dumb.width = 1u << 30;
        dumb.height = 10;
        dumb.bpp = 32;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_CREATE_DUMB, &dumb) < 0 &&
              errno == EINVAL, "overflowing CREATE_DUMB EINVAL");
        memset(&dumb, 0, sizeof dumb);
        dumb.width = 1080;
        dumb.height = 2340;
        dumb.bpp = 32;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_CREATE_DUMB, &dumb) == 0 &&
              dumb.handle == 1 && dumb.pitch == 4352u,
              "well-formed CREATE_DUMB (pitch aligned 4320 -> 4352)");
        /* Round-10: bpp 64 is the accepted boundary, not refused. */
        memset(&dumb, 0, sizeof dumb);
        dumb.width = 1080;
        dumb.height = 2340;
        dumb.bpp = 64;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_CREATE_DUMB, &dumb) == 0 &&
              dumb.handle == 1 && dumb.pitch == 8704u,
              "CREATE_DUMB bpp 64 accepted (boundary)");
        memset(&dumb, 0, sizeof dumb);
        dumb.width = 1080;
        dumb.height = 2340;
        dumb.bpp = 32;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_CREATE_DUMB, &dumb) == 0 &&
              dumb.handle == 1 && dumb.pitch == 4352u,
              "CREATE_DUMB bpp 32 restored for the fb checks");
        memset(&map, 0, sizeof map);
        map.handle = 99;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_MAP_DUMB, &map) < 0,
              "MAP_DUMB unknown handle refused");
        map.handle = 1;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_MAP_DUMB, &map) == 0 &&
              map.offset == 0, "MAP_DUMB known handle");
        memset(&fb, 0, sizeof fb);
        fb.width = 1080;
        fb.height = 2340;
        fb.pitch = dumb.pitch;
        fb.bpp = 32;
        fb.depth = 24;
        fb.handle = 2;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB, &fb) < 0,
              "ADDFB wrong handle refused");
        fb.handle = 1;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB, &fb) == 0 &&
              fb.fb_id == 500, "ADDFB dumb handle");
        fb.depth = 0;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB, &fb) < 0,
              "ADDFB depth 0 refused");
        fb.depth = 24;
        fb.pitch = 1080u * 4u;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB, &fb) < 0,
              "ADDFB pitch != dumb pitch refused");
        fb.pitch = dumb.pitch;
        fb.bpp = 24;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB, &fb) < 0,
              "ADDFB bpp 24 refused");
        fb.bpp = 32;
        memset(&fb2, 0, sizeof fb2);
        fb2.width = 1088;
        fb2.height = 2340;
        fb2.pixel_format = 0x34325258u;
        fb2.handles[0] = 99;
        /* Isolate the handle: every other field well-formed, so only
         * the unknown handle can refuse this. */
        fb2.pitches[0] = 4352;
        fb2.flags = 2; /* DRM_MODE_FB_MODIFIERS */
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) < 0,
              "ADDFB2 unknown buffer handle refused");
        /* Field-by-field: format, flags, modifier, offset, pitch. */
        fb2.handles[0] = 2;
        fb2.pitches[0] = 4352;
        fb2.flags = 2; /* DRM_MODE_FB_MODIFIERS */
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) == 0 &&
              fb2.fb_id == 501, "ADDFB2 well-formed heap handle");
        fb2.handles[0] = 1;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) == 0 &&
              fb2.fb_id == 501, "ADDFB2 dumb handle 1 accepted");
        /* Round-10: width not a multiple of 64 refuses, with the
         * pitch kept at the correct 4352 for 1080 so only the width
         * alignment can refuse it. */
        fb2.handles[0] = 2;
        fb2.width = 1080;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) < 0 &&
              errno == EINVAL, "ADDFB2 width not aligned to 64 refused");
        fb2.width = 1088;
        fb2.handles[0] = 2;
        fb2.pixel_format = 0x34325241u; /* ARGB8888 */
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) < 0,
              "ADDFB2 ARGB8888 refused");
        fb2.pixel_format = 0x34325258u;
        fb2.flags = 0;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) < 0,
              "ADDFB2 without modifiers flag refused");
        fb2.flags = 2;
        fb2.modifier[0] = 0x0500000000000001ull;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) < 0,
              "ADDFB2 nonlinear modifier refused");
        fb2.modifier[0] = 0;
        fb2.offsets[0] = 4096;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) < 0,
              "ADDFB2 offset 4096 refused");
        fb2.offsets[0] = 0;
        fb2.pitches[0] = 1080u * 4u;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_ADDFB2, &fb2) < 0,
              "ADDFB2 unaligned pitch refused");
    }

    /* Replies are fully written: no stale fields survive a reused struct. */
    {
        struct drm_mode_get_encoder enc;
        struct drm_mode_get_plane plane;
        struct drm_mode_obj_get_properties props;
        uint32_t ids[2] = {0, 0};

        memset(&enc, 0, sizeof enc);
        enc.encoder_id = 66;
        enc.possible_clones = 0xffffffffu;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_GETENCODER, &enc) == 0 &&
              enc.possible_clones == 0 && enc.encoder_type == 3,
              "GETENCODER writes possible_clones, DSI type 3");
        memset(&plane, 0, sizeof plane);
        plane.plane_id = 138;
        plane.crtc_id = 777;
        plane.fb_id = 888;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_GETPLANE, &plane) == 0, "GETPLANE");
        if (off) {
            CHECK(plane.crtc_id == 0 && plane.fb_id == 0,
                  "GETPLANE off primary writes crtc/fb 0");
        } else {
            CHECK(plane.crtc_id == 203 && plane.fb_id == 394,
                  "GETPLANE live primary writes crtc/fb");
        }
        memset(&props, 0, sizeof props);
        props.obj_id = 138;
        props.obj_type = DRM_MODE_OBJECT_PLANE;
        props.props_ptr = (uint64_t)(uintptr_t)ids;
        props.count_props = 2;
        props.prop_values_ptr = 0;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &props) < 0 &&
              errno == EFAULT, "OBJ_GETPROPERTIES NULL values EFAULT");
    }

    /* The IN_FORMATS blob lists both formats under the linear modifier. */
    {
        static volatile struct {
            struct drm_format_modifier_blob head;
            uint32_t formats[2];
            uint32_t pad;
            struct drm_format_modifier mod;
        } bb;
        struct drm_mode_get_blob gb;

        memset((void *)&bb, 0, sizeof bb);
        memset(&gb, 0, sizeof gb);
        gb.blob_id = 300;
        gb.length = sizeof bb;
        gb.data = (uint64_t)(uintptr_t)&bb;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_GETPROPBLOB, &gb) == 0 &&
              bb.mod.formats == 0x3 && bb.mod.modifier == 0,
              "IN_FORMATS blob 300 mask 0x3 linear");
    }

    /* Counting calls report totals; short buffers get the copied prefix. */
    {
        struct drm_mode_get_connector conn;
        struct drm_mode_card_res res;
        uint32_t one[1] = {0xdeadbeefu};

        memset(&conn, 0, sizeof conn);
        conn.connector_id = 68;
        conn.encoders_ptr = 0;
        conn.count_encoders = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_GETCONNECTOR, &conn) == 0 &&
              conn.count_encoders == 1 && conn.count_props == 33 &&
              conn.mm_width == 71 && conn.mm_height == 154,
              "GETCONNECTOR counting call reports 1 encoder, 33 props, 71x154mm");
        memset(&res, 0, sizeof res);
        res.connector_id_ptr = (uint64_t)(uintptr_t)one;
        res.count_connectors = 1;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_GETRESOURCES, &res) == 0 &&
              res.count_connectors == 2 && one[0] == 68,
              "GETRESOURCES short buffer copies prefix, reports total");
        memset(&res, 0, sizeof res);
        res.count_connectors = 4;
        res.connector_id_ptr = 0;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0 &&
              errno == EFAULT,
              "GETRESOURCES count with NULL buffer EFAULT");
        /* Round-10: the crtc count with a NULL buffer refuses too,
         * isolated by leaving the connector count at zero. */
        memset(&res, 0, sizeof res);
        res.count_crtcs = 4;
        res.crtc_id_ptr = 0;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0 &&
              errno == EFAULT,
              "GETRESOURCES crtc count with NULL buffer EFAULT");
    }

    /* Heap ALLOC: NULL refuses, fd_flags honoured, PRIME needs a heap fd. */
    {
        const char *dir = getenv("PA1Q_HEAP_DIR");
        char path[512];
        struct dma_heap_allocation_data alloc;
        struct drm_prime_handle prime;
        int heapfd;
        int nullfd;

        CHECK(dir != NULL, "PA1Q_HEAP_DIR set");
        if (!dir) {
            return failures != 0;
        }
        snprintf(path, sizeof path, "%s/system", dir);
        heapfd = open(path, O_RDONLY | O_CLOEXEC);
        CHECK(heapfd >= 0, "open heap dir node");
        errno = 0;
        CHECK(xioctl(heapfd, DMA_HEAP_IOCTL_ALLOC, NULL) < 0 &&
              errno == EFAULT, "heap ALLOC NULL EFAULT (no crash)");
        memset(&alloc, 0, sizeof alloc);
        alloc.len = 4096;
        alloc.fd_flags = 0x100000u;
        errno = 0;
        CHECK(xioctl(heapfd, DMA_HEAP_IOCTL_ALLOC, &alloc) < 0 &&
              errno == EINVAL, "heap ALLOC bogus fd_flags EINVAL");
        memset(&alloc, 0, sizeof alloc);
        alloc.len = 8192;
        alloc.fd_flags = O_CLOEXEC;
        CHECK(xioctl(heapfd, DMA_HEAP_IOCTL_ALLOC, &alloc) == 0 &&
              (int)alloc.fd >= 0, "heap ALLOC");
        CHECK((fcntl((int)alloc.fd, F_GETFD) & FD_CLOEXEC) != 0,
              "heap ALLOC honours O_CLOEXEC");
        memset(&prime, 0, sizeof prime);
        prime.fd = (int32_t)alloc.fd;
        CHECK(xioctl(fd2, DRM_IOCTL_PRIME_FD_TO_HANDLE, &prime) == 0 &&
              prime.handle == 2, "PRIME heapbuf fd");
        nullfd = open("/dev/null", O_RDONLY);
        memset(&prime, 0, sizeof prime);
        prime.fd = nullfd;
        errno = 0;
        CHECK(xioctl(fd2, DRM_IOCTL_PRIME_FD_TO_HANDLE, &prime) < 0,
              "PRIME foreign fd refused");
        close(nullfd);
        close((int)alloc.fd);
        close(heapfd);
    }

    /* Pagemap: multi-entry reads stay in the fake, munmap drops the map. */
    {
        int pm = open("/proc/self/pagemap", O_RDONLY);
        void *map = mmap(NULL, 8192, PROT_READ, MAP_SHARED, fd2, 0);
        uint64_t entries[2] = {0, 0};
        uint64_t one = 0xaaaaaaaaaaaaaaaaull;
        off_t at;

        CHECK(pm >= 0, "open pagemap");
        CHECK(map != MAP_FAILED, "mmap card fd");
        CHECK(mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd2, 4096) ==
                  MAP_FAILED,
              "mmap card fd offset != 0 refused");
        if (pm >= 0 && map != MAP_FAILED) {
            at = (off_t)((uintptr_t)map / 4096u) * 8;
            CHECK(pread(pm, entries, sizeof entries, at) ==
                  (ssize_t)sizeof entries &&
                  (entries[0] & (1ull << 63)) != 0 &&
                  (entries[1] & (1ull << 63)) != 0,
                  "pagemap multi-entry read served by fake");
            /* Scattered: page 1 drifts one page past the run (0x90002). */
            if (getenv("FAKE_DRM_PAGES") &&
                strcmp(getenv("FAKE_DRM_PAGES"), "scattered") == 0) {
                CHECK(entries[1] == ((1ull << 63) | 0x90002ull),
                      "scattered drift starts at half");
            }
            CHECK(munmap(map, 8192) == 0, "munmap");
            CHECK(pread(pm, &one, sizeof one, at) == (ssize_t)sizeof one &&
                  one == 0, "pagemap entry gone after munmap");
        }
        if (pm >= 0) {
            close(pm);
        }
    }

    close(fd2);
    printf("probe: %s (%d failures)\n", failures ? "FAIL" : "pass", failures);
    return failures != 0;
}
