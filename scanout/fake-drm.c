/* SPDX-License-Identifier: MIT */
/*
 * fake-drm.so -- a DRM card, dma-buf heaps and a pagemap, without a kernel.
 *
 * scanout/scanout.c talks to four kernel interfaces: the DRM ioctls, the
 * dma-buf heap ioctls, mmap of a dma-buf, and /proc/self/pagemap. This shim
 * replaces all four with a table, so scanout/test.sh can drive every branch of
 * the tool on the host: enumeration, a modeset, a contiguous run, a scattered
 * run, hidden PFNs, a busy master and a rejected CRTC.
 *
 * It is a test double, not an ABI check: the ioctl numbers it dispatches on
 * come from the same drm-uapi.h the tool uses. scanout/layout-test.c is what
 * pins those numbers against the published UAPI.
 *
 * Knobs, all optional:
 *
 *   FAKE_DRM_MODE   dsi (default) | sde | sde-unbound | none | nodsi |
 *                   nomaster | nomode | noenc | unknown | crtc-off |
 *                   unbound | setcrtc-fail | nofmt | nomod | noblob |
 *                   manyids | manyplanes | threemodes | badcrtc |
 *                   badconn | badprop | manyprops | manyenc |
 *                   virtfirst | virtfirst2 | noenc2 | primaryfirst |
 *                   wrongmask | manyfmts | fmt64 | blobargb |
 *                   blobnonlinear | blobbadver | blobbadoff |
 *                   blobshort | blobbig | blobshrink | hiddenprimary |
 *                   capfail | ninemodes | allmask | mastermodes |
 *                   dumboff | connorphan | boundrefuse
 *   FAKE_FAIL_CREATE_DUMB / FAKE_FAIL_MAP_DUMB / FAKE_FAIL_ADDFB /
 *   FAKE_FAIL_ADDFB2 / FAKE_FAIL_PRIME /
 *   FAKE_FAIL_HEAP_ALLOC / FAKE_FAIL_PAGEMAP_OPEN
 *                   =1 makes that call fail EINVAL (EACCES for pagemap)
 *   FAKE_DRM_PAGES  contiguous (default) | scattered | hidden | partial |
 *                   hugefirst
 *   FAKE_DRM_PA     base physical address of a buffer (default 0x90000000)
 *   FAKE_DRM_REFRESH  120 (default) | 60, the panel's recorded LTPS refresh snapshots
 *   PA1Q_HEAP_DIR   the directory the tool reads heaps from
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#include "drm-uapi.h"

/* SET_CLIENT_CAP lives in <drm/drm.h>, which drm-uapi.h does not carry. */
struct drm_set_client_cap {
    uint64_t capability;
    uint64_t value;
};

#define DRM_CLIENT_CAP_UNIVERSAL_PLANES 2
#define DRM_IOCTL_SET_CLIENT_CAP _IOW('d', 0x0d, struct drm_set_client_cap)

#define MAX_FDS 1024
#define MAX_MAPS 64
#define PAGE_BYTES 4096u

/* The one connector/crtc pair the fake card exposes. */
#define DSI_CONNECTOR 68u
#define DP_CONNECTOR 39u
#define DSI_ENCODER 66u
#define DSI_CRTC 203u
#define IDLE_CRTC 70u
#define LIVE_FB 394u
#define DUMB_FB 500u
/* The nonzero MAP_DUMB offset the dumboff mode hands out, as a GEM
 * implementation with an occupied first page of its offset space would. */
#define DUMB_MAP_OFFSET 8192u
#define HEAP_FB 501u
#define PANEL_WIDTH 1080u
#define PANEL_HEIGHT 2340u
/* How many properties the panel's connector has on the phone. */
#define CONNECTOR_PROPS 33u

/* The planes the fake card exposes, and the properties the tool asks about. */
#define PRIMARY_PLANE 138u
#define OVERLAY_PLANE 139u
#define PLANE_TYPE_PROP 200u
#define PLANE_IN_FORMATS_PROP 201u
#define IN_FORMATS_BLOB 300u
#define FORMATS_OFFSET 24u
#define MODIFIERS_OFFSET 40u

/*
 * The phone's own display topology, recorded with --planes on 2026-11-27.
 * SDE exposes eight CRTCs and twelve planes, and every plane reports type 0
 * (DRM_PLANE_TYPE_OVERLAY): no plane carries DRM_PLANE_TYPE_PRIMARY. Planes
 * 154 and 158 are bound to CRTC 203 with fb 399, which is what is scanning
 * the panel even though GETCRTC reports fb 0.
 */
#define SDE_CRTC_COUNT 8
#define SDE_PLANE_COUNT 12
#define SDE_LIVE_FB 399u
#define SDE_CONNECTOR_VIRTUAL1 33u
#define SDE_CONNECTOR_VIRTUAL2 65u
#define SDE_CONNECTOR_DP 86u
#define SDE_ENCODER_VIRTUAL1 32u
#define SDE_ENCODER_VIRTUAL2 64u
#define SDE_ENCODER_DSI 67u
#define SDE_ENCODER_DP 83u
static const uint32_t sde_crtcs[SDE_CRTC_COUNT] = {
    203, 281, 294, 307, 320, 333, 346, 359
};
static const uint32_t sde_crtc_fb[SDE_CRTC_COUNT] = {
    0, 0, 0, 0, 396, 396, 400, 400
};
static const uint32_t sde_planes[SDE_PLANE_COUNT] = {
    154, 158, 162, 167, 171, 175, 179, 183, 187, 191, 195, 199
};
static const uint32_t sde_plane_fb[SDE_PLANE_COUNT] = {
    SDE_LIVE_FB, SDE_LIVE_FB, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
};
/* The 40 formats plane 154 listed, in the order the phone printed them. */
static const uint32_t sde_formats[] = {
    0x34325241, 0x34324241, 0x34324152, 0x34324241, 0x34324142,
    0x34325258, 0x34325852, 0x34325842, 0x34324258, 0x34324752,
    0x34324742, 0x36314752, 0x36314742, 0x35315241, 0x35314241,
    0x35314152, 0x35314142, 0x35315258, 0x35314258, 0x35315852,
    0x35315842, 0x32315241, 0x32314241, 0x32314152, 0x32314142,
    0x32315258, 0x32314258, 0x32315852, 0x32315842, 0x30334142,
    0x30335842, 0x30334152, 0x30335852, 0x30334241, 0x30334258,
    0x30335241, 0x30335258, 0x48345241, 0x48344241, 0x34324241
};

enum kind { K_NONE, K_CARD, K_HEAP, K_HEAPBUF, K_PAGEMAP };

static enum kind kinds[MAX_FDS];
static char heap_of[MAX_FDS][64];

struct mapping {
    uintptr_t addr;
    size_t len;
};

static struct mapping maps[MAX_MAPS];
static int map_count;
/* The fd that took DRM master, or -1. Master is per-open-file in the real
 * kernel: a global bool let a second fd SETCRTC after another took master,
 * a second SET_MASTER succeed instead of EBUSY, and a reopened card
 * SETCRTC with no SET_MASTER once its predecessor closed. */
static int master_fd = -1;
/* Per-fd universal-planes capability (SET_CLIENT_CAP), as in the kernel:
 * GETPLANERESOURCES hides non-overlay planes until it is set. */
static int universal_planes[MAX_FDS];

static int (*real_open)(const char *, int, ...);
static int (*real_open64)(const char *, int, ...);
static int (*real_ioctl)(int, unsigned long, ...);
static void *(*real_mmap)(void *, size_t, int, int, int, off_t);
static void *(*real_mmap64)(void *, size_t, int, int, int, off_t);
static ssize_t (*real_pread)(int, void *, size_t, off_t);
static ssize_t (*real_pread64)(int, void *, size_t, off_t);
static int (*real_munmap)(void *, size_t);

static void resolve(void)
{
    if (!real_open) {
        *(void **)(&real_open) = dlsym(RTLD_NEXT, "open");
        *(void **)(&real_open64) = dlsym(RTLD_NEXT, "open64");
        *(void **)(&real_ioctl) = dlsym(RTLD_NEXT, "ioctl");
        *(void **)(&real_mmap) = dlsym(RTLD_NEXT, "mmap");
        *(void **)(&real_mmap64) = dlsym(RTLD_NEXT, "mmap64");
        *(void **)(&real_pread) = dlsym(RTLD_NEXT, "pread");
        *(void **)(&real_pread64) = dlsym(RTLD_NEXT, "pread64");
        *(void **)(&real_munmap) = dlsym(RTLD_NEXT, "munmap");
        if (!real_open || !real_ioctl || !real_mmap || !real_pread ||
            !real_munmap) {
            fprintf(stderr, "fake-drm: cannot resolve libc\n");
            _exit(97);
        }
        if (!real_open64) {
            real_open64 = real_open;
        }
        if (!real_mmap64) {
            real_mmap64 = real_mmap;
        }
        if (!real_pread64) {
            real_pread64 = real_pread;
        }
    }
}

static const char *mode_name(void)
{
    static const char *const modes[] = {
        "dsi", "sde", "none", "nodsi", "nomaster", "nomode", "noenc",
        "unknown", "crtc-off", "unbound", "setcrtc-fail", "nofmt", "nomod",
        "noblob", "manyids", "manyplanes", "sde-unbound", "threemodes",
        "twomodes",
        "badcrtc", "badconn", "badprop", "manyprops", "manyenc",
        "virtfirst", "virtfirst2", "noenc2", "primaryfirst", "wrongmask",
        "manyfmts", "fmt64", "blobargb", "blobnonlinear", "blobbadver",
        "blobbadoff", "blobshort", "blobbig", "blobshrink",
        "exact32", "enczero", "twodsi", "crtcoffnodsi", "twofb",
        "ghostcrtc", "prop32", "cursorplane", "blobheadonly", "blob63",
        "props64", "twoprimary", "blob65536", "fbzero",
        "plane64", "encmaskoff", "fbswap", "atname", "dotname", "firstbig",
        "badpropfirst", "nine", "blobmodoff", "zerodisp", "firstbigc",
        "firstbigconn", "blobmodcount", "firstplanes", "setcrtc-eacces",
        "noconn", "blobwrap", "encfailfirst", "encfailoff", "enczeroentry", "bloboff1",
        "blob64x", "blobemptyhead", "blobexact65536", "connvga",
        "setmaster-eacces", "bloblen0", "prop32name", "getplanefmtfail",
        "blobdatafail", "manyidsc2", "type3plane", "zerodispv", "planezero",
        "connhdmi", "ghostlist", "twovalid0", "blobloopx", "maskswap",
        "manyidsc3", "connlvds", "crtcsecondfail", "encboundlist0",
        "hiddenprimary", "capfail", "ninemodes", "allmask", "mastermodes",
        "dumboff", "connorphan", "boundrefuse",
    };
    const char *value = getenv("FAKE_DRM_MODE");
    size_t index;

    if (!value || !*value) {
        return "dsi";
    }
    // An unknown mode used to fall through every strcmp and run as dsi, so a
    // typo'd test proved the default instead of the branch it named.
    for (index = 0; index < sizeof modes / sizeof modes[0]; index++) {
        if (strcmp(value, modes[index]) == 0) {
            return value;
        }
    }
    fprintf(stderr, "fake-drm: FAKE_DRM_MODE is not a known mode: %s\n", value);
    _exit(97);
}

static int fail_knob(const char *name)
{
    const char *value = getenv(name);

    return value && strcmp(value, "1") == 0;
}

static int is_sde(void)
{
    /* sde-unbound is the SDE topology with no plane bound to the CRTC. */
    return strcmp(mode_name(), "sde") == 0 ||
           strcmp(mode_name(), "sde-unbound") == 0;
}

static const char *pages_name(void)
{
    static const char *const pages[] = {"contiguous", "scattered", "hidden",
                                  "partial", "hugefirst", "swapfirst"};
    const char *value = getenv("FAKE_DRM_PAGES");
    size_t index;

    if (!value || !*value) {
        return "contiguous";
    }
    for (index = 0; index < sizeof pages / sizeof pages[0]; index++) {
        if (strcmp(value, pages[index]) == 0) {
            return value;
        }
    }
    fprintf(stderr, "fake-drm: FAKE_DRM_PAGES is not a known layout: %s\n", value);
    _exit(97);
}

static uint64_t base_pa(void)
{
    const char *value = getenv("FAKE_DRM_PA");
    char *end = NULL;
    uint64_t parsed;

    if (!value || !*value) {
        return 0x90000000ull;
    }
    // Garbage used to become a partial address (or 0) and the test then
    // proved a run nobody asked for. Refuse like resolve() refuses, and
    // refuse a leading zero too: base 0 would read 010000000 as octal.
    errno = 0;
    parsed = strtoull(value, &end, 0);
    if (value[0] == '-' || value[0] == '+' || isspace((unsigned char)value[0]) ||
        (value[0] == '0' && value[1] != '\0' && value[1] != 'x' &&
         value[1] != 'X') ||
        end == value || *end != '\0' || errno != 0) {
        fprintf(stderr, "fake-drm: FAKE_DRM_PA is not a number: %s\n", value);
        _exit(97);
    }
    return parsed;
}

static const char *heap_dir(void)
{
    const char *dir = getenv("PA1Q_HEAP_DIR");

    return (dir && *dir) ? dir : "/dev/dma_heap";
}

static void remember(int fd, enum kind kind, const char *heap)
{
    if (fd < 0 || fd >= MAX_FDS) {
        return;
    }
    kinds[fd] = kind;
    if (kind == K_CARD) {
        universal_planes[fd] = 0;
    }
    if (heap) {
        snprintf(heap_of[fd], sizeof heap_of[fd], "%s", heap);
    }
}

static void forget(int fd)
{
    if (fd >= 0 && fd < MAX_FDS) {
        kinds[fd] = K_NONE;
        universal_planes[fd] = 0;
        heap_of[fd][0] = '\0';
    }
}

/* ---------------------------------------------------------------- open --- */

static int fake_open(const char *path, int flags, mode_t mode, int use64)
{
    size_t prefix = strlen(heap_dir());
    int (*do_open)(const char *, int, ...) = use64 ? real_open64 : real_open;

    if (!strcmp(path, "/dev/dri/card0")) {
        /* Keep the caller's access mode and close-on-exec: forcing
         * O_RDWR handed back a writable, inheritable fd to an
         * O_RDONLY|O_CLOEXEC caller. */
        int fd = real_open("/dev/zero",
                           (flags & (O_ACCMODE | O_CLOEXEC)));

        if (fd < 0) {
            return -1;
        }
        remember(fd, K_CARD, NULL);
        return fd;
    }
    if (!strcmp(path, "/proc/self/pagemap")) {
        int fd;

        if (fail_knob("FAKE_FAIL_PAGEMAP_OPEN")) {
            errno = EACCES;
            return -1;
        }
        fd = do_open(path, flags, mode);

        if (fd < 0) {
            return -1;
        }
        remember(fd, K_PAGEMAP, NULL);
        return fd;
    }
    if (strncmp(path, heap_dir(), prefix) == 0 && path[prefix] == '/') {
        int fd = do_open(path, flags & (O_ACCMODE | O_CLOEXEC), 0);

        if (fd < 0) {
            return -1;
        }
        remember(fd, K_HEAP, path + prefix + 1);
        return fd;
    }
    return do_open(path, flags, mode);
}

int open(const char *path, int flags, ...)
{
    mode_t mode = 0;
    va_list ap;

    resolve();
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return fake_open(path, flags, mode, 0);
}

int open64(const char *path, int flags, ...)
{
    mode_t mode = 0;
    va_list ap;

    resolve();
    if (flags & (O_CREAT | O_TMPFILE)) {
        va_start(ap, flags);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    return fake_open(path, flags, mode, 1);
}

/* -------------------------------------------------------------- ioctl --- */

static void put_ids(uint64_t ptr, uint32_t capacity, const uint32_t *ids,
                    uint32_t count, uint32_t *out_count)
{
    /* The kernel copies the capacity-sized prefix and reports the total
     * (drm_mode.c copy_to_user of min(capacity, count)); copying nothing
     * when capacity < count left the caller's buffer stale while the
     * reported total invited it to walk ids that were never copied. */
    if (ptr) {
        uint32_t n = capacity < count ? capacity : count;

        memcpy((void *)(uintptr_t)ptr, ids, n * sizeof(uint32_t));
    }
    *out_count = count;
}

static int fake_refresh(void)
{
    const char *value = getenv("FAKE_DRM_REFRESH");

    if (!value || strcmp(value, "120") == 0) {
        return 120;
    }
    if (strcmp(value, "60") == 0) {
        return 60;
    }
    fprintf(stderr, "fake-drm: FAKE_DRM_REFRESH is not 60 or 120: %s\n", value);
    _exit(97);
}

/*
 * Two modes recorded from the phone on 2026-11-27. The panel is LTPS, and the
 * refresh rate the phone programs is not fixed: the same panel was seen at
 * 120 Hz (clock 336349, vtotal 2408, vfp 12, type 8) and later at 60 Hz
 * (clock 168314, vtotal 2410, vfp 14, type 0). A plan is a snapshot, so both
 * are replayable; FAKE_DRM_REFRESH picks which one GETCRTC reports.
 */
static void fill_mode_refresh(struct drm_mode_modeinfo *mode, int refresh)
{
    memset(mode, 0, sizeof *mode);
    mode->hdisplay = PANEL_WIDTH;
    mode->hsync_start = PANEL_WIDTH + 28;
    mode->hsync_end = PANEL_WIDTH + 56;
    mode->htotal = PANEL_WIDTH + 84;
    mode->vdisplay = PANEL_HEIGHT;
    if (refresh == 60) {
        mode->vsync_start = PANEL_HEIGHT + 14;
        mode->vsync_end = PANEL_HEIGHT + 42;
        mode->vtotal = PANEL_HEIGHT + 70;
        mode->clock = 168314; /* 1164 x 2410 x 60 Hz, in kHz */
        mode->vrefresh = 60;
        mode->type = 0; /* the recorded 60 Hz mode carries no type bits */
        snprintf(mode->name, sizeof mode->name, "1080x2340x60xcmdHS");
    } else {
        mode->vsync_start = PANEL_HEIGHT + 12;
        mode->vsync_end = PANEL_HEIGHT + 40;
        mode->vtotal = PANEL_HEIGHT + 68;
        mode->clock = 336349; /* 1164 x 2408 x 120 Hz, in kHz */
        mode->vrefresh = 120;
        mode->type = 8; /* DRM_MODE_TYPE_DRIVER, as GETCRTC reported it */
        snprintf(mode->name, sizeof mode->name, "1080x2340x120xcmdHS");
    }
    /* atname: a mode name that only restates the numbers (digits, x, @, .),
     * so name_adds_info must refuse to print it in parentheses. */
    if (strcmp(mode_name(), "atname") == 0) {
        snprintf(mode->name, sizeof mode->name, "1080x2340@120");
    }
    /* dotname: same, with the trailing dot the name charset must include. */
    if (strcmp(mode_name(), "dotname") == 0) {
        snprintf(mode->name, sizeof mode->name, "1080x2340@120.");
    }
    /* nine: numeric-only name containing a 9, so the digit range in
     * name_adds_info is exercised at its top. */
    if (strcmp(mode_name(), "nine") == 0) {
        snprintf(mode->name, sizeof mode->name, "1080x2340@129");
    }
    /* zerodisp: a valid mode whose width is zero. */
    if (strcmp(mode_name(), "zerodisp") == 0) {
        mode->hdisplay = 0;
    }
    /* zerodispv: a valid mode whose height is zero. */
    if (strcmp(mode_name(), "zerodispv") == 0) {
        mode->vdisplay = 0;
    }
}

static void fill_mode(struct drm_mode_modeinfo *mode)
{
    fill_mode_refresh(mode, fake_refresh());
}

static int card_resources(struct drm_mode_card_res *res)
{
    /* A filling call with a count and no buffer is EFAULT, like the real
     * copy_to_user: a caller that forgets to clear count_* on the second
     * call (or to set the pointer) must fail here, not read stale ids. */
    if ((res->count_connectors && !res->connector_id_ptr) ||
        (res->count_crtcs && !res->crtc_id_ptr)) {
        errno = EFAULT;
        return -1;
    }
    /* firstbig: the counting call reports 40/40, the filling call the
     * normal 2/2 -- the tool must refuse at the first call instead of
     * trusting the second call's smaller totals. */
    if (!res->connector_id_ptr &&
        (strcmp(mode_name(), "firstbig") == 0 ||
         strcmp(mode_name(), "firstbigc") == 0 ||
         strcmp(mode_name(), "firstbigconn") == 0)) {
        res->count_connectors =
            strcmp(mode_name(), "firstbigc") == 0 ? 2 : 40;
        res->count_crtcs =
            strcmp(mode_name(), "firstbigconn") == 0 ? 2 : 40;
        res->count_encoders = 1;
        res->count_fbs = 0;
        res->min_width = 0;
        res->min_height = 0;
        res->max_width = 20480;
        res->max_height = 8640;
        return 0;
    }
    /* manyids: the counting call reports 2/2, the filling call reports
     * 40/40 -- the real kernel's behaviour when the totals grew between the
     * calls (count_* is the actual total; the copy truncates to capacity).
     * The tool must refuse instead of walking past its 32-entry arrays. */
    if (!strcmp(mode_name(), "manyids") && res->connector_id_ptr) {
        uint32_t index;
        uint32_t *conn = (void *)(uintptr_t)res->connector_id_ptr;
        uint32_t *crtc = (void *)(uintptr_t)res->crtc_id_ptr;

        for (index = 0; conn && index < res->count_connectors && index < 40; index++) {
            conn[index] = 1000 + index;
        }
        for (index = 0; crtc && index < res->count_crtcs && index < 40; index++) {
            crtc[index] = 2000 + index;
        }
        res->count_connectors = 40;
        res->count_crtcs = 40;
        res->count_encoders = 1;
        res->count_fbs = 0;
        res->min_width = 0;
        res->min_height = 0;
        res->max_width = 20480;
        res->max_height = 8640;
        return 0;
    }
    /* manyidsc2: as manyids, but the filling call reports 2 connectors
     * and 40 crtcs -- the crtc totals grew between the calls. */
    if (!strcmp(mode_name(), "manyidsc2") && res->connector_id_ptr) {
        uint32_t index;
        uint32_t *conn = (void *)(uintptr_t)res->connector_id_ptr;
        uint32_t *crtc = (void *)(uintptr_t)res->crtc_id_ptr;

        for (index = 0; conn && index < res->count_connectors && index < 40; index++) {
            conn[index] = 1000 + index;
        }
        for (index = 0; crtc && index < res->count_crtcs && index < 40; index++) {
            crtc[index] = 2000 + index;
        }
        res->count_connectors = 2;
        res->count_crtcs = 40;
        res->count_encoders = 1;
        res->count_fbs = 0;
        res->min_width = 0;
        res->min_height = 0;
        res->max_width = 20480;
        res->max_height = 8640;
        return 0;
    }

    /* manyidsc3: as manyidsc2 mirrored -- the filling call reports
     * 40 connectors and 2 crtcs. */
    if (!strcmp(mode_name(), "manyidsc3") && res->connector_id_ptr) {
        uint32_t index;
        uint32_t *conn = (void *)(uintptr_t)res->connector_id_ptr;
        uint32_t *crtc = (void *)(uintptr_t)res->crtc_id_ptr;

        for (index = 0; conn && index < res->count_connectors && index < 40; index++) {
            conn[index] = 1000 + index;
        }
        for (index = 0; crtc && index < res->count_crtcs && index < 40; index++) {
            crtc[index] = 2000 + index;
        }
        res->count_connectors = 40;
        res->count_crtcs = 2;
        res->count_encoders = 1;
        res->count_fbs = 0;
        res->min_width = 0;
        res->min_height = 0;
        res->max_width = 20480;
        res->max_height = 8640;
        return 0;
    }

    /* exact32: exactly MAX_IDS ids, the panel pair first. */
    if (!strcmp(mode_name(), "exact32")) {
        if (res->connector_id_ptr) {
            uint32_t *conn = (void *)(uintptr_t)res->connector_id_ptr;
            uint32_t *crtc = (void *)(uintptr_t)res->crtc_id_ptr;
            uint32_t index;

            for (index = 0; index < res->count_connectors && index < 32; index++) {
                conn[index] = index == 0 ? DSI_CONNECTOR :
                              index == 1 ? DP_CONNECTOR : 1000 + index;
            }
            for (index = 0; crtc && index < res->count_crtcs && index < 32; index++) {
                crtc[index] = index == 0 ? DSI_CRTC :
                              index == 1 ? IDLE_CRTC : 2000 + index;
            }
        }
        res->count_connectors = 32;
        res->count_crtcs = 32;
        res->count_encoders = 1;
        res->count_fbs = 0;
        res->min_width = 0;
        res->min_height = 0;
        res->max_width = 20480;
        res->max_height = 8640;
        return 0;
    }

    static const uint32_t connectors[] = {DSI_CONNECTOR, DP_CONNECTOR};
    static const uint32_t twodsi_connectors[] = {DSI_CONNECTOR, 69, DP_CONNECTOR};
    static const uint32_t crtcs[] = {DSI_CRTC, IDLE_CRTC};
    static const uint32_t encoders[] = {DSI_ENCODER};
    /* virtfirst: a Virtual connector listed first; noenc2/badcrtc/badconn
     * reorder or corrupt the id lists (see the mode table at the top). */
    static const uint32_t virt_connectors[] = {33, DSI_CONNECTOR, DP_CONNECTOR};
    static const uint32_t swapped_crtcs[] = {IDLE_CRTC, DSI_CRTC};
    static const uint32_t bad_crtcs[] = {DSI_CRTC, IDLE_CRTC, 999};
    static const uint32_t bad_connectors[] = {DSI_CONNECTOR, DP_CONNECTOR, 999};
    const char *m = mode_name();
    const uint32_t *conn_ids = connectors;
    uint32_t conn_n = 2;
    const uint32_t *res_crtcs = crtcs;
    uint32_t crtc_n = 2;

    if (strcmp(m, "virtfirst") == 0 || strcmp(m, "virtfirst2") == 0) {
        conn_ids = virt_connectors;
        conn_n = 3;
        res_crtcs = swapped_crtcs;
    } else if (strcmp(m, "twodsi") == 0) {
        conn_ids = twodsi_connectors;
        conn_n = 3;
    } else if (strcmp(m, "twofb") == 0 || strcmp(m, "fbswap") == 0 ||
               strcmp(m, "allmask") == 0 || strcmp(m, "maskswap") == 0) {
        res_crtcs = swapped_crtcs;
    } else if (strcmp(m, "noenc2") == 0) {
        res_crtcs = swapped_crtcs;
    } else if (strcmp(m, "badcrtc") == 0) {
        res_crtcs = bad_crtcs;
        crtc_n = 3;
    } else if (strcmp(m, "badconn") == 0) {
        conn_ids = bad_connectors;
        conn_n = 3;
    } else if (strcmp(m, "noconn") == 0) {
        conn_n = 0;
    }

    if (is_sde()) {
        static const uint32_t sde_connectors[] = {
            SDE_CONNECTOR_VIRTUAL1, SDE_CONNECTOR_VIRTUAL2, DSI_CONNECTOR,
            SDE_CONNECTOR_DP
        };
        static const uint32_t sde_encoders[] = {
            SDE_ENCODER_VIRTUAL1, SDE_ENCODER_VIRTUAL2, SDE_ENCODER_DSI,
            SDE_ENCODER_DP
        };

        put_ids(res->connector_id_ptr, res->count_connectors, sde_connectors,
                4, &res->count_connectors);
        put_ids(res->crtc_id_ptr, res->count_crtcs, sde_crtcs, SDE_CRTC_COUNT,
                &res->count_crtcs);
        put_ids(res->encoder_id_ptr, res->count_encoders, sde_encoders, 4,
                &res->count_encoders);
        res->count_fbs = 0;
        res->min_width = 0;
        res->min_height = 0;
        res->max_width = 20480;
        res->max_height = 8640;
        return 0;
    }

    put_ids(res->connector_id_ptr, res->count_connectors, conn_ids, conn_n,
            &res->count_connectors);
    put_ids(res->crtc_id_ptr, res->count_crtcs, res_crtcs, crtc_n,
            &res->count_crtcs);
    put_ids(res->encoder_id_ptr, res->count_encoders, encoders, 1,
            &res->count_encoders);
    res->count_fbs = 0;
    res->min_width = 0;
    res->min_height = 0;
    res->max_width = 20480;
    res->max_height = 8640;
    return 0;
}

static int card_connector(int fd, struct drm_mode_get_connector *conn)
{
    const char *mode = mode_name();
    int connection = DRM_MODE_CONNECTED;
    int no_encoder = strcmp(mode, "noenc") == 0 ||
                     strcmp(mode, "noenc2") == 0 ||
                     strcmp(mode, "enczero") == 0 ||
                     strcmp(mode, "crtcoffnodsi") == 0 ||
                     strcmp(mode, "fbzero") == 0 ||
                     strcmp(mode, "fbswap") == 0 ||
                     strcmp(mode, "crtcsecondfail") == 0 ||
                     strcmp(mode, "twofb") == 0;
    int unbound = strcmp(mode, "unbound") == 0 || strcmp(mode, "allmask") == 0;
    int virt = strcmp(mode, "virtfirst") == 0 ||
               strcmp(mode, "virtfirst2") == 0;

    if (strcmp(mode, "none") == 0 || strcmp(mode, "nodsi") == 0) {
        connection = 2; /* disconnected */
    } else if (strcmp(mode, "unknown") == 0) {
        connection = 0; /* DRM_MODE_UNKNOWNCONNECTION */
    }

    /*
     * The kernel writes one property entry per count_props it reported, to
     * props_ptr. A caller that reuses the reply struct without clearing
     * count_props hands it a NULL pointer and gets EFAULT before the modes are
     * copied -- the failure the phone showed as "Bad address". Reproduce that
     * here so the harness cannot miss it again.
     */
    if (conn->count_props && !conn->props_ptr) {
        errno = EFAULT;
        return -1;
    }
    if (conn->count_props >= CONNECTOR_PROPS && conn->props_ptr &&
        !conn->prop_values_ptr) {
        errno = EFAULT;
        return -1;
    }
    if (conn->count_props >= CONNECTOR_PROPS && conn->props_ptr) {
        uint32_t ids[CONNECTOR_PROPS] = {0};
        uint64_t values[CONNECTOR_PROPS] = {0};

        memcpy((void *)(uintptr_t)conn->props_ptr, ids, sizeof ids);
        memcpy((void *)(uintptr_t)conn->prop_values_ptr, values, sizeof values);
    }

    if (is_sde()) {
        uint32_t encoder;
        uint32_t encoders[1];

        switch (conn->connector_id) {
        case SDE_CONNECTOR_VIRTUAL1:
            conn->connector_type = 15; /* DRM_MODE_CONNECTOR_Virtual */
            conn->connector_type_id = 1;
            conn->connection = 1;
            encoder = SDE_ENCODER_VIRTUAL1;
            break;
        case SDE_CONNECTOR_VIRTUAL2:
            conn->connector_type = 15;
            conn->connector_type_id = 2;
            conn->connection = 1;
            encoder = SDE_ENCODER_VIRTUAL2;
            break;
        case DSI_CONNECTOR:
            conn->connector_type = DRM_MODE_CONNECTOR_DSI;
            conn->connector_type_id = 1;
            conn->connection = 1;
            encoder = SDE_ENCODER_DSI;
            break;
        case SDE_CONNECTOR_DP:
            conn->connector_type = 10;
            conn->connector_type_id = 1;
            conn->connection = 2; /* disconnected */
            encoder = SDE_ENCODER_DP;
            break;
        default:
            errno = ENOENT;
            return -1;
        }
        /* Only the panel's encoder is attached; DP-1 has none. */
        conn->encoder_id = conn->connection == 1 ? encoder : 0;
        conn->count_props = CONNECTOR_PROPS;
        encoders[0] = encoder;
        put_ids(conn->encoders_ptr, conn->count_encoders, encoders, 1,
                &conn->count_encoders);
        if (conn->connector_id == DSI_CONNECTOR) {
            if (conn->modes_ptr && conn->count_modes >= 1) {
                struct drm_mode_modeinfo info;

                fill_mode(&info);
                memcpy((void *)(uintptr_t)conn->modes_ptr, &info,
                       sizeof info);
            }
            conn->count_modes = 1;
        } else {
            conn->count_modes = 0;
        }
        return 0;
    }

    /* virtfirst lists a connected Virtual connector before the panel. */
    if (conn->connector_id == 33 && virt) {
        conn->connector_type = 15; /* DRM_MODE_CONNECTOR_Virtual */
        conn->connector_type_id = 1;
        conn->connection = 1;
        conn->encoder_id = 0;
        conn->count_encoders = 0;
        conn->count_props = CONNECTOR_PROPS;
        if (conn->modes_ptr && conn->count_modes >= 1) {
            struct drm_mode_modeinfo info;

            fill_mode(&info);
            memcpy((void *)(uintptr_t)conn->modes_ptr, &info, sizeof info);
        }
        conn->count_modes = 1;
        return 0;
    }
    if (conn->connector_id == DP_CONNECTOR) {
        conn->connector_type = strcmp(mode, "connhdmi") == 0
                                   ? 12 /* DRM_MODE_CONNECTOR_HDMIB */
                                   : 10; /* DRM_MODE_CONNECTOR_DP */
        conn->connector_type_id = 1;
        conn->connection = 2; /* disconnected */
        conn->encoder_id = 0;
        conn->count_modes = 0;
        /* The kernel writes the actual possible count (0 here); leaving the
         * caller's input in place printed the input value as fact. */
        conn->count_encoders = 0;
        conn->count_props = CONNECTOR_PROPS;
        return 0;
    }
    /* twodsi: a second DSI connector behind the panel's own. */
    if (conn->connector_id == 69 && strcmp(mode, "twodsi") == 0) {
        conn->connector_type = DRM_MODE_CONNECTOR_DSI;
        conn->connector_type_id = 2;
        conn->connection = 1;
        conn->encoder_id = 0;
        conn->count_encoders = 0;
        conn->count_props = CONNECTOR_PROPS;
        if (conn->modes_ptr && conn->count_modes >= 1) {
            struct drm_mode_modeinfo info;

            fill_mode(&info);
            memcpy((void *)(uintptr_t)conn->modes_ptr, &info, sizeof info);
        }
        conn->count_modes = 1;
        return 0;
    }
    if (conn->connector_id != DSI_CONNECTOR) {
        errno = ENOENT;
        return -1;
    }
    conn->connector_type = strcmp(mode, "connvga") == 0
                               ? 1 /* DRM_MODE_CONNECTOR_VGA */
                               : strcmp(mode, "connlvds") == 0
                                     ? 7 /* DRM_MODE_CONNECTOR_LVDS */
                                     : strcmp(mode, "connhdmi") == 0
                                           ? 11 /* DRM_MODE_CONNECTOR_HDMIA */
                                           : DRM_MODE_CONNECTOR_DSI;
    conn->connector_type_id = 1;
    conn->connection = connection;
    conn->encoder_id = (connection != 2 && !no_encoder && !unbound && !virt &&
                        strcmp(mode, "encfailfirst") != 0 &&
                        strcmp(mode, "twovalid0") != 0 &&
                        strcmp(mode, "encfailoff") != 0)
                           ? DSI_ENCODER
                           : 0;
    conn->mm_width = 71;
    conn->mm_height = 154;
    conn->count_props = strcmp(mode, "prop32") == 0 ? 32 : CONNECTOR_PROPS;
    /*
     * The encoders that can drive this connector. The counting call
     * (encoders_ptr NULL or capacity 0) must still report the total that
     * can drive it -- reporting 0 there made two-call callers believe no
     * encoder exists and skip encoder discovery entirely. "noenc" has
     * none, which is what makes the tool fall back to a CRTC directly;
     * "unbound" has the encoder listed but not attached, which is the
     * composer-stopped case.
     */
    if (strcmp(mode, "manyenc") == 0) {
        /* Report 12 encoders; copy only the capacity-sized prefix (8, the
         * caller's array size). A caller that trusts 12 overruns it. */
        if (conn->encoders_ptr && conn->count_encoders >= 1) {
            static const uint32_t ids[8] = {66, 67, 68, 69, 70, 71, 72, 73};
            uint32_t n = conn->count_encoders < 8 ? conn->count_encoders : 8;

            memcpy((void *)(uintptr_t)conn->encoders_ptr, ids,
                   n * sizeof(uint32_t));
        }
        conn->count_encoders = 12;
    } else if (strcmp(mode, "encboundlist0") == 0) {
        /* Bound encoder_id set, but the possible-encoders list is
         * empty: only the fast path can resolve the CRTC. */
        conn->count_encoders = 0;
    } else if (strcmp(mode, "encfailfirst") == 0 ||
               strcmp(mode, "encfailoff") == 0 ||
               strcmp(mode, "enczeroentry") == 0) {
        /* First possible encoder is unusable (999: ENOENT, or 0: no
         * entry); the panel's encoder is second. */
        if (conn->encoders_ptr && conn->count_encoders >= 1) {
            uint32_t ids[2] = {(strcmp(mode, "enczeroentry") == 0 ? 0u : 999u),
                               DSI_ENCODER};
            uint32_t n = conn->count_encoders < 2 ? conn->count_encoders : 2;

            memcpy((void *)(uintptr_t)conn->encoders_ptr, ids,
                   n * sizeof(uint32_t));
        }
        conn->count_encoders = 2;
    } else {
        if (!no_encoder && conn->encoders_ptr && conn->count_encoders >= 1) {
            uint32_t ids[1] = {DSI_ENCODER};

            memcpy((void *)(uintptr_t)conn->encoders_ptr, ids, sizeof ids);
        }
        conn->count_encoders = no_encoder ? 0 : 1;
    }
    if (strcmp(mode, "nomode") == 0) {
        conn->count_modes = 0;
        return 0;
    }
    /*
     * mastermodes: the kernel fills the mode list (fill_modes) only for
     * the current master, so a non-master probe sees zero modes. The
     * query path never takes master and reports the panel modeless; the
     * paint path takes master first and finds the mode.
     */
    if (strcmp(mode, "mastermodes") == 0 && master_fd != fd) {
        conn->count_modes = 0;
        return 0;
    }
    /*
     * ninemodes: nine modes under the kernel's copy rule -- the second
     * call copies only when its capacity covers the total, so an 8-entry
     * buffer gets no copy at all (and no zeroed first mode behind a
     * nonzero count pretending to be a mode).
     */
    if (strcmp(mode, "ninemodes") == 0) {
        if (conn->modes_ptr && conn->count_modes >= 9) {
            struct drm_mode_modeinfo infos[9];
            uint32_t index;

            for (index = 0; index < 9; index++) {
                fill_mode(&infos[index]);
                infos[index].vrefresh = 120 - (int)index;
                snprintf(infos[index].name, sizeof infos[index].name,
                         "1080x2340@%u", 120 - index);
            }
            memcpy((void *)(uintptr_t)conn->modes_ptr, infos, sizeof infos);
        }
        conn->count_modes = 9;
        return 0;
    }
    if (conn->modes_ptr && conn->count_modes >= 1) {
        struct drm_mode_modeinfo info;

        fill_mode(&info);
        memcpy((void *)(uintptr_t)conn->modes_ptr, &info, sizeof info);
    }
    conn->count_modes = strcmp(mode, "threemodes") == 0 ? 3 :
                        strcmp(mode, "twomodes") == 0 ? 2 : 1;
    return 0;
}

static int card_encoder(struct drm_mode_get_encoder *enc)
{
    if (is_sde()) {
        uint64_t clones;

        switch (enc->encoder_id) {
        case SDE_ENCODER_VIRTUAL1:
            enc->encoder_type = 15;
            enc->crtc_id = 0;
            clones = 0x3d;
            break;
        case SDE_ENCODER_VIRTUAL2:
            enc->encoder_type = 15;
            enc->crtc_id = 0;
            clones = 0x3e;
            break;
        case SDE_ENCODER_DSI:
            enc->encoder_type = 3; /* DRM_MODE_ENCODER_DSI */
            enc->crtc_id = DSI_CRTC;
            clones = 0x7;
            break;
        case SDE_ENCODER_DP:
            enc->encoder_type = 10;
            enc->crtc_id = 0;
            clones = 0xb;
            break;
        default:
            errno = ENOENT;
            return -1;
        }
        enc->possible_crtcs = 0xff;
        enc->possible_clones = (uint32_t)clones;
        return 0;
    }
    if (enc->encoder_id != DSI_ENCODER &&
        !(strcmp(mode_name(), "manyenc") == 0 &&
          enc->encoder_id >= 66 && enc->encoder_id <= 73)) {
        errno = ENOENT;
        return -1;
    }
    enc->encoder_type = 3; /* DRM_MODE_ENCODER_DSI */
    /* Unbound after the composer stopped: no CRTC, but the mask remains. */
    enc->crtc_id = strcmp(mode_name(), "unbound") == 0 ||
                     strcmp(mode_name(), "encmaskoff") == 0 ? 0 : DSI_CRTC;
    enc->possible_crtcs = 1u << 0;
    /* virtfirst: encoder bound, mask empty. virtfirst2: unbound, mask bit 1
     * (CRTC 203 in that mode's swapped list). Both must resolve to 203. */
    if (strcmp(mode_name(), "virtfirst") == 0) {
        enc->crtc_id = DSI_CRTC;
        enc->possible_crtcs = 0;
    } else if (strcmp(mode_name(), "virtfirst2") == 0) {
        enc->crtc_id = 0;
        enc->possible_crtcs = 1u << 1;
    } else if (strcmp(mode_name(), "allmask") == 0) {
        /* Unbound encoder whose mask names every CRTC (the DPU shape):
         * the first set bit is index 0 -- the idle CRTC in this mode's
         * swapped list -- so only GETCRTC probing finds the live one. */
        enc->crtc_id = 0;
        enc->possible_crtcs = 0xff;
    } else if (strcmp(mode_name(), "ghostcrtc") == 0 ||
               strcmp(mode_name(), "ghostlist") == 0) {
        /* An encoder bound to a CRTC the resource list does not carry. */
        enc->crtc_id = 999;
    }
    /* The kernel fills every reply field; leaving possible_clones stale
     * let a reused reply struct carry the previous encoder's value. */
    enc->possible_clones = 0;
    return 0;
}

static int card_plane_res(int fd, struct drm_mode_get_plane_res *res)
{
    /* firstplanes: counting call already reports 80 planes; the tool
     * must refuse at the first call. */
    if (!strcmp(mode_name(), "firstplanes") && !res->plane_id_ptr) {
        res->count_planes = 80;
        return 0;
    }

    /* manyplanes: counting call says 2, filling call copies capacity ids
     * and reports the actual total, 80 -- the real kernel's behaviour when
     * the total grew between the calls. */
    if (!strcmp(mode_name(), "manyplanes") && res->plane_id_ptr) {
        uint32_t index;
        uint32_t *ids = (void *)(uintptr_t)res->plane_id_ptr;

        for (index = 0; index < res->count_planes && index < 80; index++) {
            ids[index] = 3000 + index;
        }
        res->count_planes = 80;
        return 0;
    }

    /*
     * hiddenprimary: until this fd sets the universal-planes capability,
     * the kernel's plane list hides the primary-typed plane (only
     * overlays are advertised), exactly as drm_mode_getplane_resources
     * does without the cap. The bound overlay stays visible either way.
     */
    /* boundrefuse: only the bound overlay exists -- no primary-typed
     * plane at all, and its list refuses XRGB8888. The fallback must
     * downgrade that refusal to advisory, not block the modeset. */
    if (strcmp(mode_name(), "boundrefuse") == 0) {
        static const uint32_t overlay_only[] = {OVERLAY_PLANE};

        put_ids(res->plane_id_ptr, res->count_planes, overlay_only, 1,
                &res->count_planes);
        return 0;
    }
    if (strcmp(mode_name(), "hiddenprimary") == 0 &&
        !(fd >= 0 && fd < MAX_FDS && universal_planes[fd])) {
        static const uint32_t overlay_only[] = {OVERLAY_PLANE};

        put_ids(res->plane_id_ptr, res->count_planes, overlay_only, 1,
                &res->count_planes);
        return 0;
    }
    static const uint32_t planes[] = {PRIMARY_PLANE, OVERLAY_PLANE};
    static const uint32_t cursor_planes[] = {137, PRIMARY_PLANE, OVERLAY_PLANE};
    static const uint32_t twoprimary_planes[] = {PRIMARY_PLANE, 140, OVERLAY_PLANE};

    if (is_sde()) {
        put_ids(res->plane_id_ptr, res->count_planes, sde_planes,
                SDE_PLANE_COUNT, &res->count_planes);
        return 0;
    }
    if (strcmp(mode_name(), "cursorplane") == 0) {
        put_ids(res->plane_id_ptr, res->count_planes, cursor_planes, 3,
                &res->count_planes);
        return 0;
    }
    if (strcmp(mode_name(), "twoprimary") == 0) {
        put_ids(res->plane_id_ptr, res->count_planes, twoprimary_planes, 3,
                &res->count_planes);
        return 0;
    }
    if (strcmp(mode_name(), "plane64") == 0) {
        uint32_t ids[64];
        uint32_t i;

        ids[0] = PRIMARY_PLANE;
        for (i = 1; i < 64; i++) {
            ids[i] = 4000 + i;
        }
        put_ids(res->plane_id_ptr, res->count_planes, ids, 64,
                &res->count_planes);
        return 0;
    }
    put_ids(res->plane_id_ptr, res->count_planes, planes, 2,
            &res->count_planes);
    return 0;
}

static int card_plane(struct drm_mode_get_plane *plane)
{
    static const uint32_t both[] = {DRM_FORMAT_XRGB8888, DRM_FORMAT_ARGB8888};
    static const uint32_t argb[] = {DRM_FORMAT_ARGB8888};
    uint32_t index;

    if (is_sde()) {
        for (index = 0; index < SDE_PLANE_COUNT; index++) {
            if (plane->plane_id == sde_planes[index]) {
                plane->possible_crtcs = 0xff;
                if (strcmp(mode_name(), "sde-unbound") == 0) {
                    plane->crtc_id = 0;
                    plane->fb_id = 0;
                } else {
                    plane->crtc_id = sde_plane_fb[index] ? DSI_CRTC : 0;
                    plane->fb_id = sde_plane_fb[index];
                }
                plane->gamma_size = 0;
                put_ids(plane->format_type_ptr, plane->count_format_types,
                        sde_formats,
                        (uint32_t)(sizeof sde_formats / sizeof sde_formats[0]),
                        &plane->count_format_types);
                return 0;
            }
        }
        errno = ENOENT;
        return -1;
    }

    if (strcmp(mode_name(), "plane64") == 0 &&
        plane->plane_id >= 4001 && plane->plane_id <= 4063) {
        plane->possible_crtcs = 1u << 0;
        plane->crtc_id = 0;
        plane->fb_id = 0;
        plane->gamma_size = 0;
        put_ids(plane->format_type_ptr, plane->count_format_types, both, 2,
                &plane->count_format_types);
        return 0;
    }
    if (plane->plane_id != PRIMARY_PLANE && plane->plane_id != OVERLAY_PLANE &&
        !(strcmp(mode_name(), "cursorplane") == 0 && plane->plane_id == 137) &&
        !(strcmp(mode_name(), "twoprimary") == 0 && plane->plane_id == 140)) {
        errno = ENOENT;
        return -1;
    }
    if (strcmp(mode_name(), "getplanefmtfail") == 0 &&
        plane->plane_id == PRIMARY_PLANE && plane->format_type_ptr != 0) {
        errno = EIO;
        return -1;
    }
    /* wrongmask/maskswap: both planes possible only on CRTC index 1.
     * allmask: possible on every CRTC, as DPU reports. */
    plane->possible_crtcs = strcmp(mode_name(), "allmask") == 0
                                ? 0xffu
                                : strcmp(mode_name(), "wrongmask") == 0 ||
                                          strcmp(mode_name(), "maskswap") == 0
                                      ? (1u << 1)
                                      : (1u << 0);
    /* planezero: the overlay plane is possible on no CRTC. */
    if (strcmp(mode_name(), "planezero") == 0 &&
        plane->plane_id == OVERLAY_PLANE) {
        plane->possible_crtcs = 0;
    }
    plane->gamma_size = 0;
    if (plane->plane_id == 137 && strcmp(mode_name(), "cursorplane") == 0) {
        plane->crtc_id = 0;
        plane->fb_id = 0;
        put_ids(plane->format_type_ptr, plane->count_format_types, argb, 1,
                &plane->count_format_types);
        return 0;
    }
    if (plane->plane_id == 140 && strcmp(mode_name(), "twoprimary") == 0) {
        /* A second primary, bound and format-ok: the first must win. */
        plane->crtc_id = DSI_CRTC;
        plane->fb_id = LIVE_FB;
        put_ids(plane->format_type_ptr, plane->count_format_types, both, 2,
                &plane->count_format_types);
        return 0;
    }
    if (plane->plane_id == OVERLAY_PLANE) {
        if (strcmp(mode_name(), "hiddenprimary") == 0 ||
            strcmp(mode_name(), "boundrefuse") == 0) {
            /* Bound to the panel CRTC but lists no XRGB8888: the fallback
             * a caller without the universal-planes cap would land on. */
            plane->crtc_id = DSI_CRTC;
            plane->fb_id = LIVE_FB;
            put_ids(plane->format_type_ptr, plane->count_format_types, argb, 1,
                    &plane->count_format_types);
        } else if (strcmp(mode_name(), "primaryfirst") == 0) {
            /* Bound and format-ok: the primary must still win over this. */
            plane->crtc_id = DSI_CRTC;
            plane->fb_id = LIVE_FB;
            put_ids(plane->format_type_ptr, plane->count_format_types, both,
                    2, &plane->count_format_types);
        } else {
            plane->crtc_id = 0;
            plane->fb_id = 0;
            put_ids(plane->format_type_ptr, plane->count_format_types, argb, 1,
                    &plane->count_format_types);
        }
        return 0;
    }
    /*
     * "nofmt" takes XRGB8888 out of the primary plane's list, which is the
     * exact condition drm_plane_check_pixel_format() rejects before SETCRTC
     * ever reaches the driver.
     */
    {
        /* Mirror GETCRTC's live state: a primary plane bound to the panel
         * CRTC with the live fb, or unbound at 0/0 when the CRTC is off.
         * Leaving both stale made a reused reply struct report the
         * previous plane's binding as this plane's. */
        const char *mode = mode_name();
        int off = strcmp(mode, "nomode") == 0 || strcmp(mode, "none") == 0 ||
                  strcmp(mode, "crtc-off") == 0 || strcmp(mode, "unbound") == 0 ||
                  strcmp(mode, "encmaskoff") == 0 ||
                  strcmp(mode, "primaryfirst") == 0;

        plane->crtc_id = off ? 0 : DSI_CRTC;
        plane->fb_id = off ? 0 : LIVE_FB;
    }
    if (strcmp(mode_name(), "fmt64") == 0) {
        /* Exactly 64 formats, XRGB8888 absent: a definite refusal. */
        uint32_t fmts[64];
        uint32_t i;

        for (i = 0; i < 64; i++) {
            fmts[i] = DRM_FORMAT_ARGB8888;
        }
        put_ids(plane->format_type_ptr, plane->count_format_types, fmts, 64,
                &plane->count_format_types);
    } else if (strcmp(mode_name(), "manyfmts") == 0) {
        /* 65 formats, XRGB8888 last, under the kernel's copy rule: the
         * list is copied only when the caller's capacity covers all 65,
         * so a fixed 64-entry buffer receives no copy at all. */
        uint32_t fmts[65];
        uint32_t i;

        for (i = 0; i < 64; i++) {
            fmts[i] = DRM_FORMAT_ARGB8888;
        }
        fmts[64] = DRM_FORMAT_XRGB8888;
        if (plane->format_type_ptr && plane->count_format_types >= 65) {
            memcpy((void *)(uintptr_t)plane->format_type_ptr, fmts,
                   sizeof fmts);
        }
        plane->count_format_types = 65;
    } else if (strcmp(mode_name(), "nofmt") == 0) {
        put_ids(plane->format_type_ptr, plane->count_format_types, argb, 1,
                &plane->count_format_types);
    } else {
        put_ids(plane->format_type_ptr, plane->count_format_types, both, 2,
                &plane->count_format_types);
    }
    return 0;
}

static int card_obj_props(struct drm_mode_obj_get_properties *props)
{
    uint32_t ids[3] = {PLANE_TYPE_PROP, PLANE_IN_FORMATS_PROP, 9999};
    uint64_t values[3] = {DRM_PLANE_TYPE_PRIMARY, IN_FORMATS_BLOB, 0};
    uint32_t count = 2;

    /* badpropfirst: the unreadable id comes first, so a reader that
     * stops at it never reaches the type/in-formats properties. */
    if (strcmp(mode_name(), "badpropfirst") == 0) {
        ids[0] = 9999;
        ids[1] = PLANE_TYPE_PROP;
        ids[2] = PLANE_IN_FORMATS_PROP;
        values[0] = 0;
        values[1] = DRM_PLANE_TYPE_PRIMARY;
        values[2] = IN_FORMATS_BLOB;
    }

    if (props->obj_type != DRM_MODE_OBJECT_PLANE) {
        errno = EINVAL;
        return -1;
    }
    /* manyprops: the counting call reports 65 properties, past the cap. */
    if (!is_sde() && strcmp(mode_name(), "manyprops") == 0 &&
        !props->props_ptr) {
        props->count_props = 65;
        return 0;
    }
    /* props64: exactly at the cap -- accepted, not skipped. */
    if (!is_sde() && strcmp(mode_name(), "props64") == 0 &&
        !props->props_ptr) {
        props->count_props = 64;
        return 0;
    }
    if (is_sde()) {
        uint32_t index;

        for (index = 0; index < SDE_PLANE_COUNT; index++) {
            if (props->obj_id == sde_planes[index]) {
                break;
            }
        }
        if (index == SDE_PLANE_COUNT) {
            errno = ENOENT;
            return -1;
        }
        /* Every SDE plane reports type 0 (overlay); the blob is id + 1. */
        values[0] = 0;
        values[1] = props->obj_id + 1;
        if (props->props_ptr && props->count_props >= 1 &&
            !props->prop_values_ptr) {
            errno = EFAULT;
            return -1;
        }
        if (props->props_ptr) {
            /* The kernel copies the capacity-sized prefix of each array
             * and reports the total; copying nothing when capacity fell
             * short left stale ids/values behind a believable count. */
            uint32_t n = props->count_props < count ? props->count_props : count;

            memcpy((void *)(uintptr_t)props->props_ptr, ids,
                   n * sizeof(uint32_t));
            if (props->prop_values_ptr) {
                memcpy((void *)(uintptr_t)props->prop_values_ptr, values,
                       n * sizeof(uint64_t));
            }
        }
        props->count_props = count;
        return 0;
    }
    if (props->obj_id == 137 && strcmp(mode_name(), "cursorplane") == 0) {
        values[0] = 2; /* DRM_PLANE_TYPE_CURSOR */
        count = 1;
    } else if (props->obj_id == OVERLAY_PLANE) {
        if (strcmp(mode_name(), "primaryfirst") == 0) {
            /* Bound overlay with a good table (blob 301): must lose to the
             * primary-typed plane 138 even though that table refuses. */
            values[0] = 0; /* DRM_PLANE_TYPE_OVERLAY */
            values[1] = 301;
            count = 2;
        } else if (strcmp(mode_name(), "type3plane") == 0) {
            /* A type value outside the enum: the "?" fallback names it. */
            values[0] = 3;
            count = 1;
        } else {
            /* No IN_FORMATS: the tool has to skip this plane on type alone. */
            values[0] = 0; /* DRM_PLANE_TYPE_OVERLAY */
            count = 1;
        }
    } else if (strcmp(mode_name(), "plane64") == 0 &&
               props->obj_id >= 4001 && props->obj_id <= 4063) {
        values[0] = 0; /* DRM_PLANE_TYPE_OVERLAY */
        count = 1;
    } else if (props->obj_id == PRIMARY_PLANE ||
               (props->obj_id == 140 && strcmp(mode_name(), "twoprimary") == 0)) {
        /* "noblob" is a plane whose format list has no modifier table. */
        if (strcmp(mode_name(), "noblob") == 0) {
            count = 1;
        }
    } else {
        errno = ENOENT;
        return -1;
    }
    /* badprop: a third property id the card cannot name (GETPROPERTY ENOENT). */
    if (strcmp(mode_name(), "badprop") == 0 ||
        strcmp(mode_name(), "badpropfirst") == 0) {
        count = 3;
    }
    if (props->props_ptr && props->count_props >= 1 && !props->prop_values_ptr) {
        /* Same EFAULT the SDE branch above raises: copying values to a
         * NULL array segfaulted the harness instead of refusing. */
        errno = EFAULT;
        return -1;
    }
    if (props->props_ptr) {
        uint32_t n = props->count_props < count ? props->count_props : count;

        memcpy((void *)(uintptr_t)props->props_ptr, ids,
               n * sizeof(uint32_t));
        if (props->prop_values_ptr) {
            memcpy((void *)(uintptr_t)props->prop_values_ptr, values,
                   n * sizeof(uint64_t));
        }
    }
    props->count_props = count;
    return 0;
}

static int card_property(struct drm_mode_get_property *prop)
{
    if (prop->prop_id == PLANE_TYPE_PROP) {
        if (strcmp(mode_name(), "prop32name") == 0) {
            /* Thirty-two name bytes with no NUL inside the field. */
            memset(prop->name, 'A', sizeof(prop->name));
        } else {
            snprintf(prop->name, sizeof prop->name, "type");
        }
    } else if (prop->prop_id == PLANE_IN_FORMATS_PROP) {
        snprintf(prop->name, sizeof prop->name, "IN_FORMATS");
    } else {
        errno = ENOENT;
        return -1;
    }
    prop->flags = 0;
    prop->count_values = 0;
    prop->count_enum_blobs = 0;
    return 0;
}

static int card_blob(struct drm_mode_get_blob *blob)
{
    static struct {
        struct drm_format_modifier_blob head;
        uint32_t formats[2];
        uint32_t pad;
        struct drm_format_modifier mod;
    } data;
    uint32_t count_modifiers;
    uint32_t length;

    if (strcmp(mode_name(), "bloblen0") == 0) {
        /* A zero-length blob on every call. */
        blob->length = 0;
        return 0;
    }
    if (strcmp(mode_name(), "blobdatafail") == 0 && blob->data != 0) {
        /* The length query succeeds; the fill fails. */
        errno = EIO;
        return -1;
    }
    if (is_sde()) {
        static struct {
            struct drm_format_modifier_blob head;
            uint32_t formats[sizeof sde_formats / sizeof sde_formats[0]];
            struct drm_format_modifier mod;
        } wide;
        uint32_t count =
            (uint32_t)(sizeof sde_formats / sizeof sde_formats[0]);
        uint32_t index;
        int found = 0;

        for (index = 0; index < SDE_PLANE_COUNT; index++) {
            if (blob->blob_id == sde_planes[index] + 1) {
                found = 1;
                break;
            }
        }
        if (!found) {
            errno = ENOENT;
            return -1;
        }
        /*
         * The phone's table lists all 40 formats with the linear modifier.
         * The blob has to say the same thing the format list does, so the
         * check is against the recorded table, not a two-entry stand-in.
         */
        memset(&wide, 0, sizeof wide);
        wide.head.version = FORMAT_BLOB_CURRENT;
        wide.head.count_formats = count;
        wide.head.formats_offset = FORMATS_OFFSET;
        wide.head.count_modifiers = 1;
        wide.head.modifiers_offset = FORMATS_OFFSET + count * sizeof(uint32_t);
        memcpy(wide.formats, sde_formats, sizeof sde_formats);
        wide.mod.formats = count >= 64 ? ~0ull : ((1ull << count) - 1);
        wide.mod.offset = 0;
        wide.mod.modifier = DRM_FORMAT_MOD_LINEAR;
        length = wide.head.modifiers_offset + (uint32_t)sizeof wide.mod;
        /* The kernel copies only on an exact length match
         * (drm_mode_getblob_ioctl): a short buffer gets no copy, just
         * the total length in the reply. */
        if (blob->data && blob->length == length) {
            memcpy((void *)(uintptr_t)blob->data, &wide, length);
        }
        blob->length = length;
        return 0;
    }
    if (strcmp(mode_name(), "blobemptyhead") == 0) {
        /* In-bounds empty table: head only, both offsets at the end. */
        struct drm_format_modifier_blob head;

        memset(&head, 0, sizeof head);
        head.version = FORMAT_BLOB_CURRENT;
        head.count_formats = 0;
        head.formats_offset = FORMATS_OFFSET;
        head.count_modifiers = 0;
        head.modifiers_offset = FORMATS_OFFSET;
        if (blob->data && blob->length == (uint32_t)sizeof head) {
            memcpy((void *)(uintptr_t)blob->data, &head, sizeof head);
        }
        blob->length = (uint32_t)sizeof head;
        return 0;
    }
    if (strcmp(mode_name(), "blobexact65536") == 0) {
        /* A valid blob padded to exactly the 65536-byte cap. */
        static struct {
            struct drm_format_modifier_blob head;
            uint32_t formats[2];
            struct drm_format_modifier mod;
        } exact;

        memset(&exact, 0, sizeof exact);
        exact.head.version = FORMAT_BLOB_CURRENT;
        exact.head.count_formats = 2;
        exact.head.formats_offset = FORMATS_OFFSET;
        exact.head.count_modifiers = 1;
        exact.head.modifiers_offset =
            FORMATS_OFFSET + 2 * sizeof(uint32_t);
        exact.formats[0] = DRM_FORMAT_ARGB8888;
        exact.formats[1] = DRM_FORMAT_XRGB8888;
        exact.mod.formats = 2; /* bit 1: XRGB8888 at index 1 */
        exact.mod.offset = 0;
        exact.mod.modifier = DRM_FORMAT_MOD_LINEAR;
        if (blob->data && blob->length == 65536) {
            memcpy((void *)(uintptr_t)blob->data, &exact, sizeof exact);
        }
        blob->length = 65536;
        return 0;
    }
    if (strcmp(mode_name(), "blob64x") == 0) {
        /* XRGB8888 at format index 64, outside the u64 mask window. */
        static struct {
            struct drm_format_modifier_blob head;
            uint32_t formats[65];
            struct drm_format_modifier mod;
        } wide64x;
        uint32_t index;
        uint32_t total;

        memset(&wide64x, 0, sizeof wide64x);
        wide64x.head.version = FORMAT_BLOB_CURRENT;
        wide64x.head.count_formats = 65;
        wide64x.head.formats_offset = FORMATS_OFFSET;
        wide64x.head.count_modifiers = 1;
        wide64x.head.modifiers_offset =
            FORMATS_OFFSET + 65 * sizeof(uint32_t);
        for (index = 0; index < 65; index++) {
            wide64x.formats[index] = DRM_FORMAT_ARGB8888;
        }
        wide64x.formats[64] = DRM_FORMAT_XRGB8888;
        wide64x.mod.formats = ~0ull;
        wide64x.mod.offset = 0;
        wide64x.mod.modifier = DRM_FORMAT_MOD_LINEAR;
        total = wide64x.head.modifiers_offset +
                (uint32_t)sizeof wide64x.mod;
        if (blob->data && blob->length == total) {
            memcpy((void *)(uintptr_t)blob->data, &wide64x, total);
        }
        blob->length = total;
        return 0;
    }
    if (strcmp(mode_name(), "blob63") == 0) {
        /* XRGB8888 at format index 63, linear bit 63 set. */
        static struct {
            struct drm_format_modifier_blob head;
            uint32_t formats[64];
            struct drm_format_modifier mod;
        } wide63;
        uint32_t index;
        uint32_t total;

        memset(&wide63, 0, sizeof wide63);
        wide63.head.version = FORMAT_BLOB_CURRENT;
        wide63.head.count_formats = 64;
        wide63.head.formats_offset = FORMATS_OFFSET;
        wide63.head.count_modifiers = 1;
        wide63.head.modifiers_offset = FORMATS_OFFSET + 64 * sizeof(uint32_t);
        for (index = 0; index < 64; index++) {
            wide63.formats[index] = DRM_FORMAT_ARGB8888;
        }
        wide63.formats[63] = DRM_FORMAT_XRGB8888;
        wide63.mod.formats = 1ull << 63;
        wide63.mod.offset = 0;
        wide63.mod.modifier = DRM_FORMAT_MOD_LINEAR;
        total = wide63.head.modifiers_offset + (uint32_t)sizeof wide63.mod;
        if (blob->data && blob->length == total) {
            memcpy((void *)(uintptr_t)blob->data, &wide63, total);
        }
        blob->length = total;
        return 0;
    }
    {
        const char *m = mode_name();
        int ok301 = blob->blob_id == 301 && strcmp(m, "primaryfirst") == 0;

        if (blob->blob_id != IN_FORMATS_BLOB && !ok301) {
            errno = ENOENT;
            return -1;
        }
        /* "nomod" (and primaryfirst's plane-138 blob) list the format but
         * not the linear modifier. */
        count_modifiers =
            strcmp(m, "blobmodcount") == 0
                ? 100
                : (strcmp(m, "nomod") == 0 ||
                   (strcmp(m, "primaryfirst") == 0 &&
                    blob->blob_id == IN_FORMATS_BLOB))
                      ? 0
                      : 1;
        memset(&data, 0, sizeof data);
        data.head.version = strcmp(m, "blobbadver") == 0
                                ? 99u
                                : FORMAT_BLOB_CURRENT;
        data.head.count_formats = strcmp(m, "blobheadonly") == 0 ? 65 :
                                  strcmp(m, "blob65536") == 0 ? 65536 : 2;
        data.head.formats_offset = strcmp(m, "blobbadoff") == 0
                                       ? 0xfffffff0u
                                       : FORMATS_OFFSET;
        data.head.count_modifiers = count_modifiers;
        data.head.modifiers_offset = strcmp(m, "blobmodoff") == 0
                                         ? 0xfffffff0u
                                         : MODIFIERS_OFFSET;
        data.formats[0] = DRM_FORMAT_XRGB8888;
        data.formats[1] = DRM_FORMAT_ARGB8888;
        if (strcmp(m, "blobargb") == 0 || strcmp(m, "blobloopx") == 0) {
            data.formats[0] = DRM_FORMAT_ARGB8888;
        }
        data.mod.formats = strcmp(m, "blobloopx") == 0 ? 0x8 :
                           strcmp(m, "blobwrap") == 0 ? (1ull << 16) : 0x3;
        data.mod.offset = strcmp(m, "blobwrap") == 0 ? 0xfffffff0u : 0;
        data.mod.modifier = strcmp(m, "blobnonlinear") == 0
                                ? 0x0500000000000001ull
                                : DRM_FORMAT_MOD_LINEAR;
        if (strcmp(m, "bloboff1") == 0) {
            /* XRGB at format index 1, modifier window offset 1 with
             * only bit 0 set: bit = index - offset must be used. */
            data.formats[0] = DRM_FORMAT_ARGB8888;
            data.formats[1] = DRM_FORMAT_XRGB8888;
            data.mod.offset = 1;
            data.mod.formats = 1;
        }
        length = MODIFIERS_OFFSET +
                 (count_modifiers ? (uint32_t)sizeof data.mod : 0u);
        if (strcmp(m, "blobshort") == 0) {
            length = 10;
        }
        if (strcmp(m, "blobheadonly") == 0) {
            /* Header only: the claimed 65 formats are not in the blob. */
            length = FORMATS_OFFSET;
        }
        if (blob->data && blob->length == length) {
            memcpy((void *)(uintptr_t)blob->data, &data, length);
        }
        if (strcmp(m, "blobbig") == 0) {
            length = 70000;
        } else if (strcmp(m, "blobshrink") == 0 && blob->data) {
            /* Second reply promises less than the first: the caller must
             * refuse instead of parsing the stale tail. */
            length = 40;
        }
        blob->length = length;
        return 0;
    }
}

static int card_crtc(struct drm_mode_crtc *crtc)
{
    const char *mode = mode_name();
    uint32_t index;

    if (is_sde()) {
        for (index = 0; index < SDE_CRTC_COUNT; index++) {
            if (crtc->crtc_id != sde_crtcs[index]) {
                continue;
            }
            crtc->gamma_size = 0;
            crtc->fb_id = sde_crtc_fb[index];
            if (crtc->crtc_id == DSI_CRTC) {
                crtc->mode_valid = 1;
                fill_mode(&crtc->mode);
            } else {
                /* The kernel writes mode_valid on every GETCRTC; leaving
                 * it stale reported the previous CRTC's mode as this
                 * one's. The fake models no mode for these, so off. */
                crtc->mode_valid = 0;
            }
            return 0;
        }
        errno = ENOENT;
        return -1;
    }

    if (crtc->crtc_id == IDLE_CRTC) {
        /* Advertised in resources: a real idle CRTC answers GETCRTC with
         * mode_valid=0, fb 0 -- not ENOENT. */
        crtc->gamma_size = 0;
        crtc->mode_valid = 0;
        crtc->fb_id = 0;
        /* twofb: this CRTC is valid but frameless; the panel CRTC after
         * it carries the live fb, so the fallback scan must pass it. */
        if (strcmp(mode, "twofb") == 0 || strcmp(mode, "twovalid0") == 0) {
            crtc->mode_valid = 1;
            fill_mode(&crtc->mode);
        }
        if (strcmp(mode, "fbswap") == 0) {
            /* Valid and frameless-no: fb 396, so the fallback scan must
             * stop here and never reach the panel CRTC behind it. */
            crtc->mode_valid = 1;
            fill_mode(&crtc->mode);
            crtc->fb_id = 396;
        }
        return 0;
    }
    /* ghostlist: crtc 999 answers GETCRTC like a live panel CRTC even
     * though the resource list (203, 70) never carries it. */
    if (strcmp(mode, "ghostlist") == 0 && crtc->crtc_id == 999) {
        crtc->gamma_size = 0;
        crtc->mode_valid = 1;
        fill_mode(&crtc->mode);
        crtc->fb_id = LIVE_FB;
        return 0;
    }
    /* crtcsecondfail: GETCRTC on the panel CRTC succeeds once (the
     * fallback scan), then fails: the re-read must refuse. */
    if (strcmp(mode, "crtcsecondfail") == 0 && crtc->crtc_id == DSI_CRTC) {
        static int seen203;

        if (seen203) {
            errno = EIO;
            return -1;
        }
        seen203 = 1;
    }
    if (crtc->crtc_id != DSI_CRTC) {
        errno = ENOENT;
        return -1;
    }
    crtc->gamma_size = 0;
    /*
     * "nomode" and "none" leave the CRTC off with nothing to program;
     * "crtc-off" and "unbound" are the composer-stopped case: the CRTC is off
     * but the panel still advertises its mode.
     */
    if (strcmp(mode, "nomode") == 0 || strcmp(mode, "none") == 0 ||
        strcmp(mode, "crtc-off") == 0 || strcmp(mode, "unbound") == 0 ||
        strcmp(mode, "encboundlist0") == 0 ||
        strcmp(mode, "encmaskoff") == 0 || strcmp(mode, "encfailoff") == 0 ||
        strcmp(mode, "crtcoffnodsi") == 0 ||
        strcmp(mode, "virtfirst") == 0 || strcmp(mode, "virtfirst2") == 0) {
        /* Off CRTC: the kernel still writes the reply fields, so a reused
         * struct must not keep reporting the last live mode/fb. */
        crtc->mode_valid = 0;
        crtc->fb_id = 0;
        return 0;
    }
    crtc->mode_valid = 1;
    fill_mode(&crtc->mode);
    crtc->fb_id = LIVE_FB;
    /* fbzero: valid mode but no fb bound -- the fallback scan's first
     * valid CRTC is taken even without an fb preference hit. */
    if (strcmp(mode, "fbzero") == 0 || strcmp(mode, "twovalid0") == 0) {
        crtc->fb_id = 0;
    }
    return 0;
}

static int known_fb(uint32_t fb_id)
{
    static const uint32_t fbs[] = {LIVE_FB, DUMB_FB, HEAP_FB, SDE_LIVE_FB,
                                   396, 400};
    uint32_t index;

    for (index = 0; index < sizeof fbs / sizeof fbs[0]; index++) {
        if (fb_id == fbs[index]) {
            return 1;
        }
    }
    return 0;
}

static int known_connector(uint32_t connector_id)
{
    static const uint32_t connectors[] = {
        DSI_CONNECTOR, DP_CONNECTOR, SDE_CONNECTOR_VIRTUAL1,
        SDE_CONNECTOR_VIRTUAL2, SDE_CONNECTOR_DP
    };
    uint32_t index;

    for (index = 0; index < sizeof connectors / sizeof connectors[0]; index++) {
        if (connector_id == connectors[index]) {
            return 1;
        }
    }
    return 0;
}

static int card_setcrtc(int fd, struct drm_mode_crtc *crtc)
{
    /* Real SETCRTC needs DRM master held by this fd; without it the
     * kernel returns EACCES. Another fd holding master is not enough. */
    if (master_fd != fd) {
        errno = EACCES;
        return -1;
    }
    if (crtc->crtc_id != DSI_CRTC) {
        /* drm_mode_setcrtc() looks the CRTC up first; a stale id is ENOENT. */
        errno = ENOENT;
        return -1;
    }
    if (strcmp(mode_name(), "setcrtc-fail") == 0) {
        errno = EINVAL;
        return -1;
    }
    if (strcmp(mode_name(), "setcrtc-eacces") == 0) {
        errno = EACCES;
        return -1;
    }
    /*
     * drm_mode_setcrtc()'s consistency rules: a mode with no connector
     * is EINVAL, connectors with no mode/fb is EINVAL, and the disable
     * form (mode_valid 0, no connectors) is a successful modeset that
     * turns the CRTC off -- the fb and mode bytes are not consulted.
     */
    if ((crtc->mode_valid && !crtc->count_connectors) ||
        (!crtc->mode_valid && crtc->count_connectors)) {
        errno = EINVAL;
        return -1;
    }
    if (!crtc->mode_valid) {
        fprintf(stderr, "fake-drm: SETCRTC disabled crtc %u fb %u\n",
                crtc->crtc_id, crtc->fb_id);
        return 0;
    }
    /* The kernel looks the fb up before the driver sees the modeset: a
     * bogus fb_id is ENOENT, not a successful commit. Connectors named
     * in the modeset must likewise exist and carry a pointer when a
     * count is given. */
    if (!known_fb(crtc->fb_id)) {
        errno = ENOENT;
        return -1;
    }
    if (crtc->count_connectors) {
        const uint32_t *connectors =
            (const void *)(uintptr_t)crtc->set_connectors_ptr;
        uint32_t index;

        if (!connectors) {
            errno = EFAULT;
            return -1;
        }
        for (index = 0; index < crtc->count_connectors; index++) {
            if (!known_connector(connectors[index])) {
                /*
                 * The kernel's connector lookup failure here is ENOENT
                 * (drm_mode_setcrtc); the connorphan mode carries that
                 * errno. The default keeps EINVAL, which the frozen
                 * fake-probe.c pins for its bogus-connector check.
                 */
                errno = strcmp(mode_name(), "connorphan") == 0 ? ENOENT : EINVAL;
                return -1;
            }
        }
    }
    {
        /*
         * The tool must hand SETCRTC the mode it read back, byte for byte:
         * a plan is a recording, not a starting point. A rebuilt or rounded
         * mode would be a timing change under the panel, and that is the one
         * thing this path must never do.
         */
        struct drm_mode_modeinfo expected;

        fill_mode(&expected);
        if (memcmp(&crtc->mode, &expected, sizeof expected) != 0) {
            errno = EINVAL;
            return -1;
        }
    }
    /* Logged so a test can pin the exact SETCRTC arguments (fb, connector,
     * count): accepting any known fb silently passed a wrong fb/conn. */
    {
        uint32_t conn0 = 0;

        if (crtc->count_connectors) {
            const uint32_t *connectors =
                (const void *)(uintptr_t)crtc->set_connectors_ptr;

            conn0 = connectors[0];
        }
        fprintf(stderr, "fake-drm: SETCRTC fb %u conn %u conn_count %u\n",
                crtc->fb_id, conn0, crtc->count_connectors);
    }
    return 0;
}

/* The pitch the last CREATE_DUMB handed out; ADDFB must echo it. */
static uint32_t last_dumb_pitch;

static int card_dumb(struct drm_mode_create_dumb *dumb)
{
    /* The msm rule (align_pitch in msm_drv.h): the width is aligned to
     * 32 pixels, then scaled by bytes per pixel. 1080x32bpp is 4320 raw,
     * 4352 aligned -- the same answer the old 256-byte alignment gave at
     * this width, but a different one at widths that are not multiples
     * of 64. A caller that recomputes width*4 instead of trusting
     * dumb.pitch must fail ADDFB against this. */
    uint64_t padded = (((uint64_t)dumb->bpp + 7) / 8) *
                      (((uint64_t)dumb->width + 31) & ~31ull);

    /* The kernel refuses empty and overflowing dumb buffers; computing
     * pitch in 32 bits wrapped width=1<<30,bpp=32 to pitch 0 and handed
     * back handle 1 for a zero-size buffer. */
    if (!dumb->width || !dumb->height || !dumb->bpp || dumb->bpp > 64 ||
        padded > 0xffffffffull || padded > SIZE_MAX / dumb->height) {
        errno = EINVAL;
        return -1;
    }
    dumb->pitch = (uint32_t)padded;
    dumb->size = padded * dumb->height;
    dumb->handle = 1;
    last_dumb_pitch = (uint32_t)padded;
    return 0;
}

static int card_ioctl(int fd, unsigned long req, void *arg)
{
    /* SET_MASTER and DROP_MASTER take no argument. Master belongs to the
     * fd that took it: a second fd's SET_MASTER is EBUSY, DROP_MASTER by
     * a non-owner does not succeed, and close() releases it. */
    switch (req) {
    case DRM_IOCTL_SET_MASTER:
        if (strcmp(mode_name(), "setmaster-eacces") == 0) {
            errno = EACCES;
            return -1;
        }
        if (master_fd == fd) {
            return 0;
        }
        if (master_fd != -1 || strcmp(mode_name(), "nomaster") == 0) {
            errno = EBUSY;
            return -1;
        }
        /* Logged so a test can prove a path did (or did not) take master:
         * a silent success made the --planes "no master" check vacuous. */
        fprintf(stderr, "fake-drm: SET_MASTER taken\n");
        master_fd = fd;
        return 0;
    case DRM_IOCTL_DROP_MASTER:
        if (master_fd != fd) {
            errno = EINVAL;
            return -1;
        }
        master_fd = -1;
        return 0;
    default:
        break;
    }
    if (!arg) {
        errno = EFAULT;
        return -1;
    }
    switch (req) {
    case DRM_IOCTL_SET_CLIENT_CAP: {
        struct drm_set_client_cap *cap = arg;

        /* capfail models a driver that refuses the cap outright; the
         * tool must proceed best-effort instead of dying on it. */
        if (strcmp(mode_name(), "capfail") == 0) {
            errno = EINVAL;
            return -1;
        }
        if (cap->capability != DRM_CLIENT_CAP_UNIVERSAL_PLANES &&
            cap->capability != 3 /* DRM_CLIENT_CAP_ATOMIC */) {
            errno = EINVAL;
            return -1;
        }
        if (cap->value > 1) {
            errno = EINVAL;
            return -1;
        }
        if (fd >= 0 && fd < MAX_FDS) {
            universal_planes[fd] = (int)cap->value;
        }
        return 0;
    }
    case DRM_IOCTL_MODE_GETRESOURCES:
        return card_resources(arg);
    case DRM_IOCTL_MODE_GETCONNECTOR:
        return card_connector(fd, arg);
    case DRM_IOCTL_MODE_GETENCODER:
        return card_encoder(arg);
    case DRM_IOCTL_MODE_GETCRTC:
        return card_crtc(arg);
    case DRM_IOCTL_MODE_SETCRTC:
        return card_setcrtc(fd, arg);
    case DRM_IOCTL_MODE_GETPLANERESOURCES:
        return card_plane_res(fd, arg);
    case DRM_IOCTL_MODE_GETPLANE:
        return card_plane(arg);
    case DRM_IOCTL_MODE_OBJ_GETPROPERTIES:
        return card_obj_props(arg);
    case DRM_IOCTL_MODE_GETPROPERTY:
        return card_property(arg);
    case DRM_IOCTL_MODE_GETPROPBLOB:
        return card_blob(arg);
    case DRM_IOCTL_MODE_CREATE_DUMB:
        if (fail_knob("FAKE_FAIL_CREATE_DUMB")) {
            errno = EINVAL;
            return -1;
        }
        return card_dumb(arg);
    case DRM_IOCTL_MODE_MAP_DUMB: {
        struct drm_mode_map_dumb *map = arg;

        if (fail_knob("FAKE_FAIL_MAP_DUMB")) {
            errno = EINVAL;
            return -1;
        }
        if (map->handle != 1) {
            errno = EINVAL;
            return -1;
        }
        /* dumboff models a card whose dumb offset space does not start
         * at 0 (the frozen fake-probe.c pins the default 0); fake_mmap
         * serves exactly this offset for the card fd. */
        map->offset = strcmp(mode_name(), "dumboff") == 0 ? DUMB_MAP_OFFSET : 0;
        return 0;
    }
    case DRM_IOCTL_MODE_ADDFB: {
        struct drm_mode_fb_cmd *fb = arg;

        if (fail_knob("FAKE_FAIL_ADDFB")) {
            errno = EINVAL;
            return -1;
        }
        /* The dumb pitch the card handed out, 32bpp/24depth, handle 1:
         * a caller recomputing pitch or depth must fail here. */
        if (!fb->width || !fb->height || fb->bpp != 32 || fb->depth != 24 ||
            fb->pitch != last_dumb_pitch || fb->handle != 1) {
            errno = EINVAL;
            return -1;
        }
        fb->fb_id = DUMB_FB;
        return 0;
    }
    case DRM_IOCTL_MODE_ADDFB2: {
        struct drm_mode_fb_cmd2 *fb = arg;
        uint64_t want_pitch = (((uint64_t)fb->width * 4) + 255) & ~255ull;

        if (fail_knob("FAKE_FAIL_ADDFB2")) {
            errno = EINVAL;
            return -1;
        }
        /* XRGB8888 + modifiers flag + linear modifier, offset 0, width
         * aligned to 64 (the composer surface width, 1088 not the mode's
         * 1080), and pitch width*4 aligned to 256: anything else is a
         * modeset the phone's driver would refuse. */
        if (!fb->width || !fb->height || fb->width % 64 ||
            fb->pixel_format != DRM_FORMAT_XRGB8888 ||
            fb->flags != DRM_MODE_FB_MODIFIERS ||
            fb->modifier[0] != DRM_FORMAT_MOD_LINEAR || fb->offsets[0] != 0 ||
            (fb->handles[0] != 1 && fb->handles[0] != 2) ||
            fb->pitches[0] != want_pitch) {
            errno = EINVAL;
            return -1;
        }
        fb->fb_id = HEAP_FB;
        return 0;
    }
    case DRM_IOCTL_PRIME_FD_TO_HANDLE: {
        struct drm_prime_handle *prime = arg;

        if (fail_knob("FAKE_FAIL_PRIME")) {
            errno = EINVAL;
            return -1;
        }
        /* Only a dma-buf fd this card handed out (a heap ALLOC fd) can be
         * imported; any other fd, and flags past DRM_CLOEXEC, refuse. */
        if (prime->flags & ~1u || prime->fd < 0 || prime->fd >= MAX_FDS ||
            kinds[prime->fd] != K_HEAPBUF) {
            errno = EINVAL;
            return -1;
        }
        prime->handle = 2;
        return 0;
    }
    default:
        errno = ENOTTY;
        return -1;
    }
}

static int heap_ioctl(int heap_fd, unsigned long req, void *arg)
{
    struct dma_heap_allocation_data *alloc = arg;
    int fd;

    if (req != DMA_HEAP_IOCTL_ALLOC) {
        errno = ENOTTY;
        return -1;
    }
    if (!alloc) {
        errno = EFAULT;
        return -1;
    }
    if (fail_knob("FAKE_FAIL_HEAP_ALLOC")) {
        errno = EINVAL;
        return -1;
    }
    /* dma-buf heap fd_flags carry only access mode and O_CLOEXEC; the
     * memfd honours the close-on-exec bit instead of dropping fd_flags. */
    if (alloc->fd_flags & ~(O_ACCMODE | O_CLOEXEC)) {
        errno = EINVAL;
        return -1;
    }
    {
        /* FAKE_HEAP_BACKING_DIR: back the buffer with a named file instead
         * of a memfd, so a test can read the painted pixels back through
         * the file (a sibling process cannot read /proc/<pid>/mem under
         * ptrace_scope=1; MAP_SHARED makes the file see the same writes). */
        const char *backing = getenv("FAKE_HEAP_BACKING_DIR");

        if (backing && *backing) {
            char path[512];

            snprintf(path, sizeof path, "%s/heapbuf-%ld.bin", backing,
                     (long)getpid());
            fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
        } else {
            fd = memfd_create("fake-heap",
                              (alloc->fd_flags & O_CLOEXEC) ? MFD_CLOEXEC : 0);
        }
    }
    if (fd < 0) {
        return -1;
    }
    if (ftruncate(fd, (off_t)alloc->len) < 0) {
        close(fd);
        return -1;
    }
    /* The tool mmaps this fd; mark it so the pagemap knows the buffer. */
    {
        char name[64];

        snprintf(name, sizeof name, "%s", heap_of[heap_fd]);
        remember(fd, K_HEAPBUF, name);
    }
    alloc->fd = (uint32_t)fd;
    return 0;
}

int ioctl(int fd, unsigned long req, ...)
{
    va_list ap;
    void *arg = NULL;

    resolve();
    va_start(ap, req);
    arg = va_arg(ap, void *);
    va_end(ap);
    if (fd >= 0 && fd < MAX_FDS) {
        switch (kinds[fd]) {
        case K_CARD:
            return card_ioctl(fd, req, arg);
        case K_HEAP:
            return heap_ioctl(fd, req, arg);
        default:
            break;
        }
    }
    return real_ioctl(fd, req, arg);
}

/* --------------------------------------------------------------- mmap --- */

static void remember_map(void *addr, size_t len)
{
    if (addr == MAP_FAILED) {
        return;
    }
    if (map_count == MAX_MAPS) {
        memmove(&maps[0], &maps[1], sizeof maps[0] * (MAX_MAPS - 1));
        map_count--;
    }
    maps[map_count].addr = (uintptr_t)addr;
    maps[map_count].len = len;
    map_count++;
}

static void *fake_mmap(void *addr, size_t len, int prot, int flags, int fd,
                       off_t offset, int use64)
{
    void *result;

    resolve();
    /* Card and heap buffers are shared memories (dumb buffers and
     * dma-buf heaps alike): a private mapping would not be scanned
     * out, and the real kernel interfaces expect MAP_SHARED. */
    if (fd >= 0 && fd < MAX_FDS && !(flags & MAP_SHARED) &&
        (kinds[fd] == K_CARD || kinds[fd] == K_HEAPBUF)) {
        errno = EINVAL;
        return MAP_FAILED;
    }
    /* The card/heapbuf surfaces are single mappings at the offset the
     * card handed out (0 by default, DUMB_MAP_OFFSET under dumboff; the
     * dma-buf at 0): any other offset is a caller bug the real mmap would
     * still serve from /dev/zero, hiding a wrong map.offset. Refuse it. */
    if (fd >= 0 && fd < MAX_FDS && offset != 0 &&
        (kinds[fd] == K_CARD || kinds[fd] == K_HEAPBUF) &&
        !(strcmp(mode_name(), "dumboff") == 0 && kinds[fd] == K_CARD &&
          offset == (off_t)DUMB_MAP_OFFSET)) {
        errno = EINVAL;
        return MAP_FAILED;
    }
    if (fd >= 0 && fd < MAX_FDS && kinds[fd] == K_CARD &&
        strcmp(mode_name(), "dumboff") == 0 &&
        offset == (off_t)DUMB_MAP_OFFSET) {
        /* The card fd is backed by /dev/zero, whose nonzero-offset
         * mappings fault beyond the first page on this kernel; serve
         * the dumb surface from an anonymous shared mapping instead.
         * The fake never reads the pixels back through the fd. */
        if (use64) {
            result = real_mmap64(addr, len, prot, flags | MAP_ANONYMOUS, -1, 0);
        } else {
            result = real_mmap(addr, len, prot, flags | MAP_ANONYMOUS, -1, 0);
        }
    } else if (use64) {
        result = real_mmap64(addr, len, prot, flags, fd, offset);
    } else {
        result = real_mmap(addr, len, prot, flags, fd, offset);
    }
    if (fd >= 0 && fd < MAX_FDS &&
        (kinds[fd] == K_CARD || kinds[fd] == K_HEAPBUF)) {
        remember_map(result, len);
    }
    return result;
}

void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    return fake_mmap(addr, len, prot, flags, fd, offset, 0);
}

void *mmap64(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    return fake_mmap(addr, len, prot, flags, fd, offset, 1);
}

/* Without this a munmapped VA kept answering pagemap entries for the dead
 * mapping, and after VA reuse the stale first match won the lookup. */
int munmap(void *addr, size_t len)
{
    int index;
    int result;

    resolve();
    result = real_munmap(addr, len);
    if (result == 0) {
        uintptr_t start = (uintptr_t)addr;
        uintptr_t end = start + len;

        for (index = 0; index < map_count; index++) {
            uintptr_t base = maps[index].addr;
            uintptr_t map_end = base + maps[index].len;

            if (base < end && start < map_end) {
                memmove(&maps[index], &maps[index + 1],
                        sizeof maps[0] * (size_t)(map_count - index - 1));
                map_count--;
                index--;
            }
        }
    }
    return result;
}

/* ------------------------------------------------------------- pagemap --- */

static int pagemap_entry(uint64_t va, uint64_t *out)
{
    int index;

    for (index = 0; index < map_count; index++) {
        uintptr_t base = maps[index].addr;
        size_t pages = maps[index].len / PAGE_BYTES;

        if (va < base || va >= base + maps[index].len) {
            continue;
        }
        if (strcmp(pages_name(), "hidden") == 0) {
            *out = 1ull << 63; /* present, PFN zero */
            return 1;
        }
        if (strcmp(pages_name(), "partial") == 0 &&
            (va - base) / PAGE_BYTES < (maps[index].len / PAGE_BYTES) / 2) {
            /* First half hidden, second half visible: visible != total. */
            *out = 1ull << 63; /* present, PFN zero */
            return 1;
        }
        {
            size_t page = (va - base) / PAGE_BYTES;
            uint64_t pa = base_pa() + page * PAGE_BYTES;

            /* One page of drift in the second half: two runs, not one. */
            if (strcmp(pages_name(), "scattered") == 0 && page >= pages / 2) {
                pa += PAGE_BYTES;
            }
            if (strcmp(pages_name(), "swapfirst") == 0 && page == 0) {
                /* A swapped-out first page: bit 62 set, present bit
                 * clear. The caller must not count it readable. */
                *out = (1ull << 62) | (pa / PAGE_BYTES);
            } else if (strcmp(pages_name(), "hugefirst") == 0 && page == 0) {
                /* First page's PFN is past the byte-addressable range;
                 * the rest are normal and contiguous. The caller must
                 * count the first page not visible, not wrap it. */
                *out = (1ull << 63) | (1ull << 53);
            } else {
                *out = (1ull << 63) | (pa / PAGE_BYTES);
            }
        }
        return 1;
    }
    *out = 0; /* not present */
    return 1;
}

static ssize_t fake_pread(int fd, void *buf, size_t count, off_t offset,
                          int use64)
{
    resolve();
    if (fd >= 0 && fd < MAX_FDS && kinds[fd] == K_PAGEMAP &&
        count > 0 && count % sizeof(uint64_t) == 0 &&
        offset >= 0 && offset % 8 == 0) {
        /* Any whole-entry count, not just one entry: a multi-entry read
         * used to fall through to the host pagemap and report host PFNs
         * for a buffer that only exists in this fake. */
        size_t done;

        for (done = 0; done < count; done += sizeof(uint64_t)) {
            uint64_t va = (uint64_t)((offset + (off_t)done) / 8) * PAGE_BYTES;
            uint64_t entry = 0;

            pagemap_entry(va, &entry);
            memcpy((char *)buf + done, &entry, sizeof entry);
        }
        return (ssize_t)count;
    }
    if (use64) {
        return real_pread64(fd, buf, count, offset);
    }
    return real_pread(fd, buf, count, offset);
}

ssize_t pread(int fd, void *buf, size_t count, off_t offset)
{
    return fake_pread(fd, buf, count, offset, 0);
}

ssize_t pread64(int fd, void *buf, size_t count, off_t offset)
{
    return fake_pread(fd, buf, count, offset, 1);
}

/* --------------------------------------------------------------- close --- */

int close(int fd)
{
    static int (*real_close)(int);

    resolve();
    if (master_fd == fd) {
        master_fd = -1;
    }
    forget(fd);
    if (!real_close) {
        *(void **)(&real_close) = dlsym(RTLD_NEXT, "close");
    }
    return real_close(fd);
}
