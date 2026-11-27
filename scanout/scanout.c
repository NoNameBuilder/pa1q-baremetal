/* SPDX-License-Identifier: MIT */
/*
 * pa1qscan -- put a linear buffer on the phone's panel, and report the
 * physical address XNU needs to paint it.
 *
 * Why this exists: the panel is driven by the DRM/SDE driver, and every
 * SurfaceFlinger buffer it scans is UBWC-compressed (modifier
 * 0x0500000000000001 in /sys/kernel/debug/dri/0/framebuffer). XNU's text
 * console writes linear pixels, so the only way to see its output is to give
 * the display a linear buffer of our own, and it has to be one physically
 * contiguous run because XNU paints base + stride.
 *
 *   pa1qscan                     connectors, modes, the live CRTC, the heaps
 *   pa1qscan --paint 0000ff      own the CRTC and show that colour
 *   pa1qscan --paint 0000ff --heap cma   ... from a contiguous dma-buf heap
 *   pa1qscan --paint 0000ff --hold       ... and stay alive, for the jump
 *   pa1qscan --paint 0000ff --crtc 203   ... on this CRTC, without asking
 *   pa1qscan --list-heaps        what /dev/dma_heap offers
 *
 * --paint needs DRM master. On this phone that is the composer HAL, not
 * SurfaceFlinger (check /sys/kernel/debug/dri/0/clients), and stopping it
 * turns the display off. That is fine: the panel keeps its mode, and the
 * SETCRTC below programs it again.
 *
 *   setprop ctl.stop surfaceflinger
 *   setprop ctl.stop vendor.qti.hardware.display.composer
 *   pa1qscan --paint 0000ff --heap <cma heap>
 *   setprop ctl.start vendor.qti.hardware.display.composer
 *   setprop ctl.start surfaceflinger
 *
 * Nothing is written outside the buffer this tool allocates. If the modeset
 * fails the screen keeps its last frame; if it succeeds the screen shows the
 * colour until the tool exits (or until the jump, with --hold).
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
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

#define PAGE_BYTES 4096u

struct connector {
    uint32_t id;
    uint32_t type;
    uint32_t type_id;
    uint32_t connection;
    uint32_t encoder_id;
    uint32_t count_encoders;
    uint32_t encoders[8]; /* every encoder that can drive this connector */
    uint32_t count_modes;
    struct drm_mode_modeinfo mode; /* the first mode */
};

static void die(const char *what)
{
    fprintf(stderr, "pa1qscan: %s: %s\n", what, strerror(errno));
    exit(1);
}

static const char *connector_type_name(uint32_t type)
{
    switch (type) {
    case 1: return "VGA";
    case 7: return "LVDS";
    case 10: return "DP";
    case 11: return "HDMI-A";
    case 12: return "HDMI-B";
    case 14: return "eDP";
    case 15: return "Virtual";
    case 16: return "DSI";
    case 18: return "Writeback";
    case 19: return "SPI";
    case 20: return "USB";
    default: return "?";
    }
}

static const char *connection_name(uint32_t connection)
{
    switch (connection) {
    case 1: return "connected";
    case 2: return "disconnected";
    default: return "unknown";
    }
}

static int get_resources(int fd, struct drm_mode_card_res *res)
{
    memset(res, 0, sizeof *res);
    if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, res) < 0) {
        return -1;
    }
    return 0;
}

static int get_connector(int fd, uint32_t id, struct connector *out)
{
    struct drm_mode_get_connector conn;
    struct drm_mode_modeinfo modes[8];
    uint32_t encoders[8];

    memset(&conn, 0, sizeof conn);
    conn.connector_id = id;
    conn.count_modes = 0;
    if (ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) < 0) {
        return -1;
    }
    memset(modes, 0, sizeof modes);
    memset(encoders, 0, sizeof encoders);
    /*
     * Start the second call from a clean struct. The first call returns the
     * real count_props, and drm_mode_object_get_properties() writes that many
     * entries to props_ptr whenever the count is non-zero. Reusing the struct
     * with props_ptr still NULL makes the ioctl fail with EFAULT before it
     * ever gets to the modes (this is what the phone showed as "Bad address").
     */
    memset(&conn, 0, sizeof conn);
    conn.connector_id = id;
    conn.modes_ptr = (uint64_t)(uintptr_t)modes;
    conn.count_modes = 8;
    conn.encoders_ptr = (uint64_t)(uintptr_t)encoders;
    conn.count_encoders = 8;
    if (ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) < 0) {
        return -1;
    }
    memset(out, 0, sizeof *out);
    out->id = conn.connector_id;
    out->type = conn.connector_type;
    out->type_id = conn.connector_type_id;
    out->connection = conn.connection;
    out->encoder_id = conn.encoder_id;
    out->count_encoders = conn.count_encoders;
    if (conn.count_encoders > 8) {
        out->count_encoders = 8;
    }
    memcpy(out->encoders, encoders, sizeof(uint32_t) * out->count_encoders);
    out->count_modes = conn.count_modes;
    if (conn.count_modes) {
        out->mode = modes[0];
    }
    return 0;
}

static int get_crtc(int fd, uint32_t id, struct drm_mode_crtc *crtc)
{
    memset(crtc, 0, sizeof *crtc);
    crtc->crtc_id = id;
    return ioctl(fd, DRM_IOCTL_MODE_GETCRTC, crtc);
}

static int get_encoder_crtc(int fd, uint32_t encoder_id, uint32_t *crtc_id)
{
    struct drm_mode_get_encoder enc;

    memset(&enc, 0, sizeof enc);
    enc.encoder_id = encoder_id;
    if (ioctl(fd, DRM_IOCTL_MODE_GETENCODER, &enc) < 0) {
        return -1;
    }
    *crtc_id = enc.crtc_id;
    return 0;
}

/*
 * What the tool needs is the CRTC that is actually scanning, not a connector
 * record. The connector is the preferred way to find it, but it can be
 * unhelpful: without DRM master its status reads unknown, a panel that the
 * composer drives with atomic commits may not be bound to an encoder at all,
 * and with the composer stopped the CRTC is off and reports no mode. In that
 * last case the panel's own mode list still has the timing, so the CRTC is
 * programmed with it -- that is the whole point of taking the display over.
 * Taking a CRTC without a connector is legal; SETCRTC then leaves the
 * connector list alone.
 */
struct panel {
    uint32_t connector_id; /* 0 when the CRTC was taken without a connector */
    uint32_t crtc_id;
    int mode_from_connector; /* the CRTC was off; the panel's mode was used */
    struct drm_mode_crtc crtc;
};

/*
 * The CRTC a connector can be driven by. When the composer stops, the
 * connector is unbound: encoder_id is 0 and its CRTC is off. The list of
 * encoders that can drive it is static, and each encoder's possible_crtcs
 * mask indexes the CRTC id array from GETRESOURCES, so the CRTC is still
 * recoverable without guessing.
 */
static uint32_t connector_crtc(int fd, const struct connector *conn,
                               const uint32_t *crtc_ids, uint32_t crtc_count)
{
    uint32_t crtc = 0;
    uint32_t index;

    if (conn->encoder_id &&
        get_encoder_crtc(fd, conn->encoder_id, &crtc) == 0 && crtc) {
        return crtc;
    }
    for (index = 0; index < conn->count_encoders; index++) {
        struct drm_mode_get_encoder enc;
        uint32_t bit;

        memset(&enc, 0, sizeof enc);
        enc.encoder_id = conn->encoders[index];
        if (ioctl(fd, DRM_IOCTL_MODE_GETENCODER, &enc) < 0) {
            continue;
        }
        if (enc.crtc_id) {
            return enc.crtc_id;
        }
        for (bit = 0; bit < crtc_count && bit < 32; bit++) {
            if (enc.possible_crtcs & (1u << bit)) {
                return crtc_ids[bit];
            }
        }
    }
    return 0;
}

static int pick_panel(int fd, const struct connector *conns, int count,
                      const uint32_t *crtc_ids, uint32_t crtc_count,
                      uint32_t prefer_crtc, struct panel *out)
{
    const struct connector *dsi = NULL;
    int index;
    int best = -1;
    uint32_t crtc;

    memset(out, 0, sizeof *out);

    /* The panel connector that has a mode, even if it is not bound. */
    for (index = 0; index < count; index++) {
        if (conns[index].type == DRM_MODE_CONNECTOR_DSI &&
            conns[index].connection != 2 && conns[index].count_modes) {
            dsi = &conns[index];
            break;
        }
    }

    crtc = prefer_crtc;
    if (!crtc && dsi) {
        crtc = connector_crtc(fd, dsi, crtc_ids, crtc_count);
    }
    if (crtc) {
        if (get_crtc(fd, crtc, &out->crtc) < 0) {
            return -1;
        }
        if (!out->crtc.mode_valid) {
            if (!dsi) {
                return -1;
            }
            out->crtc.mode = dsi->mode;
            out->mode_from_connector = 1;
        }
        out->crtc_id = crtc;
        out->connector_id = dsi ? dsi->id : 0;
        return 0;
    }

    for (index = 0; index < (int)crtc_count; index++) {
        struct drm_mode_crtc crtc_state;

        if (get_crtc(fd, crtc_ids[index], &crtc_state) < 0 ||
            !crtc_state.mode_valid) {
            continue;
        }
        if (best < 0) {
            best = index;
        }
        if (crtc_state.fb_id) {
            best = index;
            break;
        }
    }
    if (best < 0) {
        return -1;
    }
    if (get_crtc(fd, crtc_ids[best], &out->crtc) < 0) {
        return -1;
    }
    out->crtc_id = crtc_ids[best];
    /*
     * The CRTC is already scanning. Attach the panel if it is there, so the
     * modeset carries a connector: the kernel rejects a mode with none.
     */
    if (dsi) {
        out->connector_id = dsi->id;
    }
    return 0;
}

/*
 * A mode name is only worth printing when it says something the numbers do
 * not: the phone's DSI mode is "1080x2340x120xcmdHS", where "cmdHS" is the
 * interesting part. A name made only of digits and separators is noise.
 */
static int name_adds_info(const char *name)
{
    for (; *name; name++) {
        char c = *name;

        if (!((c >= '0' && c <= '9') || c == 'x' || c == '@' || c == '.')) {
            return 1;
        }
    }
    return 0;
}

static void print_mode(const struct drm_mode_modeinfo *mode)
{
    printf("%ux%u@%u", mode->hdisplay, mode->vdisplay, mode->vrefresh);
    if (mode->name[0] && name_adds_info(mode->name)) {
        printf(" (%s)", mode->name);
    }
}

static void report_connectors(const struct connector *conns, int count)
{
    int index;

    for (index = 0; index < count; index++) {
        printf("pa1qscan: connector %u %s-%u %s", conns[index].id,
               connector_type_name(conns[index].type), conns[index].type_id,
               connection_name(conns[index].connection));
        if (conns[index].count_modes) {
            printf(" mode ");
            print_mode(&conns[index].mode);
            if (conns[index].count_modes > 1) {
                printf(" (+%u)", conns[index].count_modes - 1);
            }
        }
        printf("\n");
    }
}

static int cmd_query(int fd)
{
    struct drm_mode_card_res res;
    uint32_t connector_ids[32];
    uint32_t crtc_ids[32];
    struct connector conns[32];
    struct panel panel;
    int count;
    uint32_t crtc_count;
    int index;

    if (get_resources(fd, &res) < 0) {
        die("GETRESOURCES");
    }
    printf("pa1qscan: %u crtcs, %u connectors, %u encoders, %ux%u..%ux%u\n",
           res.count_crtcs, res.count_connectors, res.count_encoders,
           res.min_width, res.min_height, res.max_width, res.max_height);
    if (res.count_connectors > 32 || res.count_crtcs > 32) {
        fprintf(stderr, "pa1qscan: too many resources\n");
        return 1;
    }

    memset(&res, 0, sizeof res);
    res.connector_id_ptr = (uint64_t)(uintptr_t)connector_ids;
    res.count_connectors = 32;
    res.crtc_id_ptr = (uint64_t)(uintptr_t)crtc_ids;
    res.count_crtcs = 32;
    if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
        die("GETRESOURCES ids");
    }

    count = (int)res.count_connectors;
    crtc_count = res.count_crtcs;
    printf("pa1qscan: connector ids:");
    for (index = 0; index < count; index++) {
        printf(" %u", connector_ids[index]);
    }
    printf("%s\n", count ? "" : " (none)");
    for (index = 0; index < count; index++) {
        if (get_connector(fd, connector_ids[index], &conns[index]) < 0) {
            printf("pa1qscan: connector %u: %s\n", connector_ids[index],
                   strerror(errno));
            memset(&conns[index], 0, sizeof conns[index]);
            conns[index].id = connector_ids[index];
        }
    }
    report_connectors(conns, count);

    if (pick_panel(fd, conns, count, crtc_ids, crtc_count, 0, &panel) < 0) {
        printf("pa1qscan: no CRTC with a valid mode\n");
        return 1;
    }
    if (panel.connector_id) {
        printf("pa1qscan: panel connector %u on crtc %u, fb %u, mode ",
               panel.connector_id, panel.crtc_id, panel.crtc.fb_id);
    } else {
        printf("pa1qscan: no connector bound; crtc %u, fb %u, mode ",
               panel.crtc_id, panel.crtc.fb_id);
    }
    print_mode(&panel.crtc.mode);
    printf("%s\n", panel.mode_from_connector
                       ? " (crtc off; the panel's mode would be programmed)"
                       : "");
    return 0;
}

/*
 * Read the PFNs of the mapping back through /proc/self/pagemap. Root with
 * CAP_SYS_ADMIN sees them; without it every entry is zero and the tool says
 * so rather than inventing an address. A contiguous result is what XNU needs:
 * its console paints one base + stride, not a scatter list.
 */
enum page_report {
    PAGES_CONTIGUOUS = 0,
    PAGES_SCATTERED = 1,
    PAGES_HIDDEN = 2
};

static enum page_report report_pages(void *base, size_t bytes, uint64_t *pa_out)
{
    int fd = open("/proc/self/pagemap", O_RDONLY | O_CLOEXEC);
    uint64_t first = 0;
    uint64_t previous = 0;
    unsigned long runs = 0;
    unsigned long visible = 0;
    size_t offset;

    *pa_out = 0;
    if (fd < 0) {
        printf("pa1qscan: pagemap: %s\n", strerror(errno));
        return PAGES_HIDDEN;
    }
    for (offset = 0; offset < bytes; offset += PAGE_BYTES) {
        uint64_t entry = 0;
        uint64_t pfn;
        uint64_t pa;
        off_t at = (off_t)(((uintptr_t)base + offset) / PAGE_BYTES) * 8;

        if (pread(fd, &entry, sizeof entry, at) != (ssize_t)sizeof entry) {
            continue;
        }
        if (!(entry & (1ull << 63))) {
            continue;
        }
        pfn = entry & ((1ull << 55) - 1);
        if (!pfn) {
            continue;
        }
        pa = pfn * PAGE_BYTES;
        visible++;
        if (!first) {
            first = pa;
            previous = pa;
            runs = 1;
        } else {
            if (pa != previous + PAGE_BYTES) {
                runs++;
            }
            previous = pa;
        }
    }
    close(fd);
    if (!visible) {
        printf("pa1qscan: pagemap: PFNs hidden (need CAP_SYS_ADMIN)\n");
        return PAGES_HIDDEN;
    }
    printf("pa1qscan: pages %lu of %lu, first %#llx last %#llx, %lu run%s%s\n",
           visible, (unsigned long)(bytes / PAGE_BYTES),
           (unsigned long long)first, (unsigned long long)previous, runs,
           runs == 1 ? "" : "s",
           runs == 1 ? " (contiguous)" : " (NOT contiguous)");
    if (runs != 1) {
        return PAGES_SCATTERED;
    }
    *pa_out = first;
    return PAGES_CONTIGUOUS;
}

/*
 * A surface the CRTC can scan. The dumb buffer is what the DRM core hands out
 * (shmem pages, usually scattered); the heap buffer is what XNU needs, because
 * a dma-buf heap can return one physically contiguous run.
 */
struct surface {
    void *pixels;
    size_t bytes;
    uint32_t width;
    uint32_t height;
    uint32_t pitch;
    uint32_t fb_id;
    int heap_fd; /* -1 for a dumb buffer */
};

static uint32_t align_up(uint32_t value, uint32_t to)
{
    return (value + to - 1) & ~(to - 1);
}

static int surface_dumb(int fd, const struct drm_mode_modeinfo *mode,
                        struct surface *out)
{
    struct drm_mode_create_dumb dumb;
    struct drm_mode_map_dumb map;
    struct drm_mode_fb_cmd fb;

    memset(&dumb, 0, sizeof dumb);
    dumb.width = mode->hdisplay;
    dumb.height = mode->vdisplay;
    dumb.bpp = 32;
    if (ioctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &dumb) < 0) {
        fprintf(stderr, "pa1qscan: CREATE_DUMB: %s\n", strerror(errno));
        return -1;
    }
    memset(&map, 0, sizeof map);
    map.handle = dumb.handle;
    if (ioctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &map) < 0) {
        fprintf(stderr, "pa1qscan: MAP_DUMB: %s\n", strerror(errno));
        return -1;
    }
    out->pixels = mmap(NULL, dumb.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd,
                       (off_t)map.offset);
    if (out->pixels == MAP_FAILED) {
        fprintf(stderr, "pa1qscan: mmap: %s\n", strerror(errno));
        return -1;
    }
    memset(&fb, 0, sizeof fb);
    fb.width = dumb.width;
    fb.height = dumb.height;
    fb.pitch = dumb.pitch;
    fb.bpp = 32;
    fb.depth = 24;
    fb.handle = dumb.handle;
    if (ioctl(fd, DRM_IOCTL_MODE_ADDFB, &fb) < 0) {
        fprintf(stderr, "pa1qscan: ADDFB: %s\n", strerror(errno));
        return -1;
    }
    out->bytes = dumb.size;
    out->width = dumb.width;
    out->height = dumb.height;
    out->pitch = dumb.pitch;
    out->fb_id = fb.fb_id;
    out->heap_fd = -1;
    return 0;
}

/*
 * Where the dma-buf heaps live. Overridable so scanout/test.sh can point the
 * tool at a fake tree; on the phone it is always /dev/dma_heap.
 */
static const char *heap_dir(void)
{
    const char *dir = getenv("PA1Q_HEAP_DIR");

    return (dir && *dir) ? dir : "/dev/dma_heap";
}

/*
 * The heap path. A dma-buf heap gives pages the kernel can hand out as one
 * run; the geometry matches what the composer uses (width rounded to 64 px,
 * pitch to 256 bytes), so the DPU accepts the same shape it scans now.
 */
static int surface_heap(int fd, const char *heap, const struct drm_mode_modeinfo *mode,
                        struct surface *out)
{
    char path[256];
    struct dma_heap_allocation_data alloc;
    struct drm_prime_handle prime;
    struct drm_mode_fb_cmd2 fb;
    uint32_t width = align_up(mode->hdisplay, 64);
    uint32_t height = mode->vdisplay;
    uint32_t pitch = align_up(width * 4, 256);
    int heap_fd;

    snprintf(path, sizeof path, "%s/%s", heap_dir(), heap);
    heap_fd = open(path, O_RDONLY | O_CLOEXEC);
    if (heap_fd < 0) {
        fprintf(stderr, "pa1qscan: %s: %s\n", path, strerror(errno));
        return -1;
    }
    memset(&alloc, 0, sizeof alloc);
    alloc.len = (uint64_t)pitch * height;
    alloc.fd_flags = O_RDWR | O_CLOEXEC;
    if (ioctl(heap_fd, DMA_HEAP_IOCTL_ALLOC, &alloc) < 0) {
        fprintf(stderr, "pa1qscan: %s: alloc %llu: %s\n", path,
                (unsigned long long)alloc.len, strerror(errno));
        close(heap_fd);
        return -1;
    }
    out->pixels = mmap(NULL, alloc.len, PROT_READ | PROT_WRITE, MAP_SHARED,
                       (int)alloc.fd, 0);
    if (out->pixels == MAP_FAILED) {
        fprintf(stderr, "pa1qscan: mmap heap: %s\n", strerror(errno));
        close((int)alloc.fd);
        close(heap_fd);
        return -1;
    }
    memset(&prime, 0, sizeof prime);
    prime.fd = (int32_t)alloc.fd;
    if (ioctl(fd, DRM_IOCTL_PRIME_FD_TO_HANDLE, &prime) < 0) {
        fprintf(stderr, "pa1qscan: PRIME_FD_TO_HANDLE: %s\n", strerror(errno));
        close((int)alloc.fd);
        close(heap_fd);
        return -1;
    }
    memset(&fb, 0, sizeof fb);
    fb.width = width;
    fb.height = height;
    fb.pixel_format = DRM_FORMAT_XRGB8888;
    fb.flags = DRM_MODE_FB_MODIFIERS;
    fb.handles[0] = prime.handle;
    fb.pitches[0] = pitch;
    fb.offsets[0] = 0;
    fb.modifier[0] = DRM_FORMAT_MOD_LINEAR;
    if (ioctl(fd, DRM_IOCTL_MODE_ADDFB2, &fb) < 0) {
        fprintf(stderr, "pa1qscan: ADDFB2: %s\n", strerror(errno));
        close((int)alloc.fd);
        close(heap_fd);
        return -1;
    }
    out->bytes = alloc.len;
    out->width = width;
    out->height = height;
    out->pitch = pitch;
    out->fb_id = fb.fb_id;
    out->heap_fd = (int)alloc.fd;
    printf("pa1qscan: %s: %u bytes, %ux%u pitch %u\n", path,
           (unsigned)alloc.len, width, height, pitch);
    return 0;
}

static int cmd_paint(int fd, uint32_t color, int hold, unsigned seconds,
                     const char *heap, uint32_t crtc_arg)
{
    struct drm_mode_card_res res;
    uint32_t connector_ids[32];
    uint32_t crtc_ids[32];
    struct connector conns[32];
    struct panel panel;
    struct drm_mode_modeinfo mode;
    struct surface surface;
    uint32_t *words;
    size_t index;

    memset(&surface, 0, sizeof surface);

    if (get_resources(fd, &res) < 0) {
        die("GETRESOURCES");
    }
    if (res.count_connectors > 32 || res.count_crtcs > 32) {
        fprintf(stderr, "pa1qscan: too many connectors or crtcs\n");
        return 1;
    }
    memset(&res, 0, sizeof res);
    res.connector_id_ptr = (uint64_t)(uintptr_t)connector_ids;
    res.count_connectors = 32;
    res.crtc_id_ptr = (uint64_t)(uintptr_t)crtc_ids;
    res.count_crtcs = 32;
    if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
        die("GETRESOURCES ids");
    }
    for (index = 0; index < res.count_connectors; index++) {
        if (get_connector(fd, connector_ids[index], &conns[index]) < 0) {
            memset(&conns[index], 0, sizeof conns[index]);
            conns[index].id = connector_ids[index];
        }
    }
    if (pick_panel(fd, conns, (int)res.count_connectors, crtc_ids,
                   res.count_crtcs, crtc_arg, &panel) < 0) {
        if (crtc_arg) {
            fprintf(stderr, "pa1qscan: asked for crtc %u\n", crtc_arg);
        }
        fprintf(stderr, "pa1qscan: no CRTC with a valid mode\n");
        report_connectors(conns, (int)res.count_connectors);
        return 1;
    }
    if (!panel.crtc.mode.hdisplay || !panel.crtc.mode.vdisplay) {
        fprintf(stderr, "pa1qscan: crtc %u has no mode\n", panel.crtc_id);
        report_connectors(conns, (int)res.count_connectors);
        return 1;
    }
    // The live mode, not the connector's first mode: they can differ, and
    // SETCRTC must not change the timing under the panel. With the composer
    // stopped the CRTC is off, so the panel's mode is the only one there is.
    mode = panel.crtc.mode;
    if (panel.mode_from_connector) {
        printf("pa1qscan: crtc %u is off; programming the panel's mode ",
               panel.crtc_id);
        print_mode(&mode);
        printf("\n");
    }
    if (crtc_arg) {
        printf("pa1qscan: using crtc %u as asked\n", panel.crtc_id);
    }
    if (!panel.connector_id) {
        /*
         * drm_mode_setcrtc() rejects a mode with no connector, so there is
         * nothing to program: say that instead of letting it look like a
         * plane-format problem.
         */
        fprintf(stderr, "pa1qscan: no connector to attach; refusing to set a "
                        "mode without one\n");
        return 1;
    }

    if (ioctl(fd, DRM_IOCTL_SET_MASTER, 0) < 0) {
        fprintf(stderr, "pa1qscan: SET_MASTER: %s\n", strerror(errno));
        if (errno == EBUSY) {
            /*
             * On this phone SurfaceFlinger is not the master: the composer
             * HAL is, and it keeps it while SurfaceFlinger is stopped. The
             * clients file names whoever holds it.
             */
            fprintf(stderr,
                    "pa1qscan: another process holds DRM master.\n"
                    "  cat /sys/kernel/debug/dri/0/clients\n"
                    "  setprop ctl.stop surfaceflinger\n"
                    "  setprop ctl.stop vendor.qti.hardware.display.composer\n"
                    "  pa1qscan --paint %06x%s\n"
                    "  setprop ctl.start vendor.qti.hardware.display.composer\n"
                    "  setprop ctl.start surfaceflinger\n",
                    color, hold ? " --hold" : "");
        }
        return 2;
    }

    if (heap) {
        if (surface_heap(fd, heap, &mode, &surface) < 0) {
            return 1;
        }
    } else if (surface_dumb(fd, &mode, &surface) < 0) {
        return 1;
    }

    words = surface.pixels;
    for (index = 0; index < surface.bytes / 4; index++) {
        words[index] = color;
    }

    memset(&panel.crtc, 0, sizeof panel.crtc);
    panel.crtc.crtc_id = panel.crtc_id;
    panel.crtc.fb_id = surface.fb_id;
    if (panel.connector_id) {
        panel.crtc.set_connectors_ptr = (uint64_t)(uintptr_t)&panel.connector_id;
        panel.crtc.count_connectors = 1;
    }
    panel.crtc.mode_valid = 1;
    panel.crtc.mode = mode;
    if (ioctl(fd, DRM_IOCTL_MODE_SETCRTC, &panel.crtc) < 0) {
        int error = errno;

        fprintf(stderr, "pa1qscan: SETCRTC: %s\n", strerror(error));
        fprintf(stderr, "pa1qscan: crtc %u, fb %u, %ux%u pitch %u, "
                        "XRGB8888 linear\n",
                panel.crtc_id, surface.fb_id, surface.width, surface.height,
                surface.pitch);
        if (error == EINVAL) {
            fprintf(stderr, "pa1qscan: the CRTC refused a linear primary "
                            "plane at this mode; the screen was not changed\n");
        }
        return 1;
    }

    printf("pa1qscan: painted %06x into fb %u, %ux%u pitch %u size %zu\n",
           color, surface.fb_id, surface.width, surface.height, surface.pitch,
           surface.bytes);
    {
        uint64_t pa = 0;

        switch (report_pages(surface.pixels, surface.bytes, &pa)) {
        case PAGES_CONTIGUOUS:
            printf("pa1qscan: jump with --fb %#llx --fb-row %u --fb-width %u "
                   "--fb-height %u\n",
                   (unsigned long long)pa, surface.pitch, surface.width,
                   surface.height);
            break;
        case PAGES_SCATTERED:
            printf("pa1qscan: the buffer is not one physical run, so XNU "
                   "cannot use it. Try a CMA heap:\n"
                   "  pa1qscan --list-heaps\n"
                   "  pa1qscan --paint 0000ff --heap <name>\n");
            break;
        default:
            printf("pa1qscan: cannot read the physical address; run as root "
                   "with CAP_SYS_ADMIN\n");
            break;
        }
    }

    if (hold) {
        printf("pa1qscan: holding the scanout; run the jump now\n");
        fflush(stdout);
        for (;;) {
            pause();
        }
    }
    printf("pa1qscan: showing for %u s\n", seconds);
    fflush(stdout);
    sleep(seconds);
    printf("pa1qscan: done; the CRTC is released with this process.\n"
           "  setprop ctl.start vendor.qti.hardware.display.composer\n"
           "  setprop ctl.start surfaceflinger\n");
    return 0;
}

/* Every heap the kernel exposes, so the next run can name a contiguous one. */
static void list_heaps(void)
{
    DIR *dir = opendir(heap_dir());
    struct dirent *entry;
    unsigned count = 0;

    if (!dir) {
        printf("pa1qscan: %s: %s\n", heap_dir(), strerror(errno));
        return;
    }
    printf("pa1qscan: dma-buf heaps:");
    while ((entry = readdir(dir)) != NULL) {
        if (entry->d_name[0] == '.') {
            continue;
        }
        printf(" %s", entry->d_name);
        count++;
    }
    printf("%s\n", count ? "" : " (none)");
    closedir(dir);
}

int main(int argc, char **argv)
{
    const char *card = "/dev/dri/card0";
    const char *paint = NULL;
    const char *heap = NULL;
    uint32_t crtc_arg = 0;
    int list_only = 0;
    int hold = 0;
    unsigned seconds = 8;
    int fd;
    int index;

    for (index = 1; index < argc; index++) {
        if (!strcmp(argv[index], "--card") && index + 1 < argc) {
            card = argv[++index];
        } else if (!strcmp(argv[index], "--paint")) {
            paint = index + 1 < argc ? argv[++index] : "0000ff";
        } else if (!strcmp(argv[index], "--heap") && index + 1 < argc) {
            heap = argv[++index];
        } else if (!strcmp(argv[index], "--crtc") && index + 1 < argc) {
            crtc_arg = (uint32_t)strtoul(argv[++index], NULL, 0);
        } else if (!strcmp(argv[index], "--list-heaps")) {
            list_only = 1;
        } else if (!strcmp(argv[index], "--hold")) {
            hold = 1;
        } else if (!strcmp(argv[index], "--seconds") && index + 1 < argc) {
            seconds = (unsigned)strtoul(argv[++index], NULL, 10);
        } else if (!strcmp(argv[index], "--query")) {
            paint = NULL;
        } else {
            fprintf(stderr, "pa1qscan: unknown argument %s\n", argv[index]);
            return 2;
        }
    }

    if (list_only) {
        list_heaps();
        return 0;
    }

    fd = open(card, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        die(card);
    }

    if (!paint) {
        int status = cmd_query(fd);
        list_heaps();
        return status;
    }
    return cmd_paint(fd, (uint32_t)strtoul(paint, NULL, 16), hold, seconds,
                     heap, crtc_arg);
}
