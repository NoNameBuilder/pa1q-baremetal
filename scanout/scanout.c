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
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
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

#define MAX_IDS 32

/*
 * The id arrays from GETRESOURCES, in one place. The second call must start
 * from a zeroed struct: the kernel reuses count_* as the capacity, and a
 * stale value with a NULL pointer is the EFAULT the connector code already
 * had to learn about.
 */
static int get_ids(int fd, uint32_t *connectors, uint32_t *crtcs,
                   uint32_t *connector_count, uint32_t *crtc_count)
{
    struct drm_mode_card_res res;

    if (get_resources(fd, &res) < 0) {
        return -1;
    }
    if (res.count_connectors > MAX_IDS || res.count_crtcs > MAX_IDS) {
        errno = E2BIG;
        return -1;
    }
    memset(&res, 0, sizeof res);
    res.connector_id_ptr = (uint64_t)(uintptr_t)connectors;
    res.count_connectors = MAX_IDS;
    res.crtc_id_ptr = (uint64_t)(uintptr_t)crtcs;
    res.count_crtcs = MAX_IDS;
    if (ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) < 0) {
        return -1;
    }
    // The kernel sets count_* to the actual total even when the copy was
    // truncated to the capacity given (drm_mode_config.c), so a count that
    // grew between the two calls -- or a driver that disagrees with itself --
    // reports more ids than the caller's MAX_IDS array holds. The first
    // call's check alone does not bound this response.
    if (res.count_connectors > MAX_IDS || res.count_crtcs > MAX_IDS) {
        errno = E2BIG;
        return -1;
    }
    *connector_count = res.count_connectors;
    *crtc_count = res.count_crtcs;
    return 0;
}

static int get_connector(int fd, uint32_t id, struct connector *out)
{
    struct drm_mode_get_connector conn;
    struct drm_mode_modeinfo *modes;
    uint32_t *encoders;
    uint32_t total_modes;
    uint32_t total_encoders;

    memset(&conn, 0, sizeof conn);
    conn.connector_id = id;
    conn.count_modes = 0;
    if (ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) < 0) {
        return -1;
    }
    total_modes = conn.count_modes;
    total_encoders = conn.count_encoders;
    /*
     * The kernel copies modes and encoders only when the capacity handed
     * to the second call covers the total (drm_connector.c): a fixed
     * 8-entry buffer handed a connector with 9 modes got no copy at all,
     * leaving a zeroed mode behind a nonzero count. Size the second call
     * from the first call's totals instead; struct connector still keeps
     * at most 8 encoder ids.
     */
    if (total_modes > 1024 || total_encoders > 1024) {
        errno = E2BIG;
        return -1;
    }
    modes = calloc(total_modes ? total_modes : 1, sizeof *modes);
    encoders = calloc(total_encoders ? total_encoders : 1, sizeof *encoders);
    if (!modes || !encoders) {
        free(modes);
        free(encoders);
        errno = ENOMEM;
        return -1;
    }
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
    conn.count_modes = total_modes;
    conn.encoders_ptr = (uint64_t)(uintptr_t)encoders;
    conn.count_encoders = total_encoders;
    if (ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) < 0) {
        free(modes);
        free(encoders);
        return -1;
    }
    memset(out, 0, sizeof *out);
    out->id = conn.connector_id;
    out->type = conn.connector_type;
    out->type_id = conn.connector_type_id;
    out->connection = conn.connection;
    out->encoder_id = conn.encoder_id;
    if (conn.count_encoders <= total_encoders) {
        out->count_encoders = conn.count_encoders;
        if (out->count_encoders > 8) {
            out->count_encoders = 8;
        }
        memcpy(out->encoders, encoders,
               sizeof(uint32_t) * out->count_encoders);
    }
    if (conn.count_modes && conn.count_modes <= total_modes) {
        out->count_modes = conn.count_modes;
        out->mode = modes[0];
    }
    free(modes);
    free(encoders);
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
 * recoverable without guessing -- with one caveat: on DPU the mask is
 * all-ones (every CRTC listed as possible), so the first set bit names
 * nothing in particular. Collect the mask bits that index real CRTCs and
 * probe each with GETCRTC, taking the first that is actually scanning;
 * the first mask bit is only the fallback when none is valid.
 */
static uint32_t connector_crtc(int fd, const struct connector *conn,
                               const uint32_t *crtc_ids, uint32_t crtc_count)
{
    uint32_t crtc = 0;
    uint32_t index;
    uint32_t mask = 0;
    uint32_t first_bit = 0;
    int have_bit = 0;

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
                if (!have_bit) {
                    first_bit = bit;
                    have_bit = 1;
                }
                mask |= 1u << bit;
            }
        }
    }
    for (index = 0; index < crtc_count && index < 32; index++) {
        struct drm_mode_crtc state;

        if (!(mask & (1u << index))) {
            continue;
        }
        if (get_crtc(fd, crtc_ids[index], &state) == 0 && state.mode_valid) {
            return crtc_ids[index];
        }
    }
    return have_bit ? crtc_ids[first_bit] : 0;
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
    // Bounded by the field: a mode from a plan file is hex-decoded bytes and
    // need not contain a NUL inside name[32] at all.
    size_t index;

    for (index = 0; index < 32 && name[index]; index++) {
        char c = name[index];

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
        printf(" (%.32s)", mode->name);
    }
}

/*
 * SETCRTC runs drm_plane_check_pixel_format() on the CRTC's primary plane:
 * the pixel format has to be in the plane's format list, and the modifier has
 * to be accepted by the driver. Both are visible to userspace -- the format
 * list through GETPLANE, the modifier table through the plane's IN_FORMATS
 * blob -- so the answer is known before the ioctl instead of inferred from a
 * failed modeset.
 */
enum format_state {
    FORMAT_OK = 0,
    FORMAT_NOT_LISTED = 1,
    FORMAT_NO_MODIFIER = 2,
    FORMAT_UNKNOWN = 3
};

struct plane_check {
    uint32_t plane_id;
    enum format_state state;
    char detail[96];
};

static const char *format_state_name(enum format_state state)
{
    switch (state) {
    case FORMAT_OK: return "ok";
    case FORMAT_NOT_LISTED: return "XRGB8888 not listed";
    case FORMAT_NO_MODIFIER: return "linear modifier not listed";
    default: return "unknown";
    }
}

static int get_plane_ids(int fd, uint32_t *ids, uint32_t capacity,
                         uint32_t *count)
{
    struct drm_mode_get_plane_res res;

    memset(&res, 0, sizeof res);
    if (ioctl(fd, DRM_IOCTL_MODE_GETPLANERESOURCES, &res) < 0) {
        return -1;
    }
    if (res.count_planes > capacity) {
        errno = E2BIG;
        return -1;
    }
    memset(&res, 0, sizeof res);
    res.plane_id_ptr = (uint64_t)(uintptr_t)ids;
    res.count_planes = capacity;
    if (ioctl(fd, DRM_IOCTL_MODE_GETPLANERESOURCES, &res) < 0) {
        return -1;
    }
    // Same kernel semantics as GETRESOURCES: count_planes is the actual
    // total even when the copy truncated to capacity (drm_plane.c), so the
    // filling call's reply needs the same bound as the counting call's.
    if (res.count_planes > capacity) {
        errno = E2BIG;
        return -1;
    }
    *count = res.count_planes;
    return 0;
}

static int property_name(int fd, uint32_t id, char *name, size_t size)
{
    struct drm_mode_get_property prop;
    size_t length;

    memset(&prop, 0, sizeof prop);
    prop.prop_id = id;
    if (ioctl(fd, DRM_IOCTL_MODE_GETPROPERTY, &prop) < 0) {
        return -1;
    }
    length = strnlen(prop.name, sizeof prop.name);
    if (length >= size) {
        length = size - 1;
    }
    memcpy(name, prop.name, length);
    name[length] = 0;
    return 0;
}

static const char *plane_type_name(uint32_t type)
{
    switch (type) {
    case DRM_PLANE_TYPE_PRIMARY: return "primary";
    case 2: return "cursor";
    case 0: return "overlay"; /* enum drm_plane_type: OVERLAY=0, PRIMARY=1, CURSOR=2 */
    default: return "?";
    }
}

/*
 * Read-only: every plane, the CRTC mask the kernel reports, and the two
 * properties the primary-plane check reads. The phone answered "no primary
 * plane for crtc 203", so the next step is the raw list, not a guess about
 * SDE's plane layout. Nothing here sets a property or a CRTC.
 */
static int list_planes(int fd)
{
    uint32_t planes[64];
    uint32_t crtcs[MAX_IDS];
    uint32_t connectors[MAX_IDS];
    uint32_t plane_count = 0;
    uint32_t crtc_count = 0;
    uint32_t connector_count = 0;
    uint32_t index;

    if (get_ids(fd, connectors, crtcs, &connector_count, &crtc_count) < 0) {
        fprintf(stderr, "pa1qscan: GETRESOURCES: %s\n", strerror(errno));
        return 1;
    }
    if (get_plane_ids(fd, planes, 64, &plane_count) < 0) {
        fprintf(stderr, "pa1qscan: GETPLANERESOURCES: %s\n", strerror(errno));
        return 1;
    }
    printf("pa1qscan: %u planes, %u crtcs\n", plane_count, crtc_count);
    printf("pa1qscan: crtc ids:");
    for (index = 0; index < crtc_count; index++) {
        printf(" %u", crtcs[index]);
    }
    printf("\n");
    for (index = 0; index < crtc_count; index++) {
        struct drm_mode_crtc crtc;

        if (get_crtc(fd, crtcs[index], &crtc) < 0) {
            printf("pa1qscan: crtc[%u] %u: GETCRTC: %s\n", index,
                   crtcs[index], strerror(errno));
            continue;
        }
        printf("pa1qscan: crtc[%u] %u: fb %u, mode %s", index, crtcs[index],
               crtc.fb_id, crtc.mode_valid ? "" : "invalid");
        if (crtc.mode_valid) {
            print_mode(&crtc.mode);
        }
        printf("\n");
    }
    for (index = 0; index < connector_count; index++) {
        struct connector conn;
        uint32_t enc;

        if (get_connector(fd, connectors[index], &conn) < 0) {
            printf("pa1qscan: connector %u: GETCONNECTOR: %s\n",
                   connectors[index], strerror(errno));
            continue;
        }
        printf("pa1qscan: connector %u: %s-%u, encoder %u, %u possible encoders\n",
               conn.id, connector_type_name(conn.type), conn.type_id,
               conn.encoder_id, conn.count_encoders);
        for (enc = 0; enc < conn.count_encoders; enc++) {
            struct drm_mode_get_encoder e;

            if (!conn.encoders[enc]) {
                continue;
            }
            memset(&e, 0, sizeof e);
            e.encoder_id = conn.encoders[enc];
            if (ioctl(fd, DRM_IOCTL_MODE_GETENCODER, &e) < 0) {
                printf("pa1qscan:   encoder %u: GETENCODER: %s\n",
                       conn.encoders[enc], strerror(errno));
                continue;
            }
            printf("pa1qscan:   encoder %u: crtc %u, possible_crtcs %#x, possible_clones %#x\n",
                   e.encoder_id, e.crtc_id, e.possible_crtcs,
                   e.possible_clones);
        }
    }

    for (index = 0; index < plane_count; index++) {
        struct drm_mode_get_plane plane;
        struct drm_mode_obj_get_properties props;
        uint32_t ids[64];
        uint64_t values[64];
        uint32_t *formats;
        uint32_t total_formats;
        uint32_t type = 0;
        uint32_t in_formats = 0;
        uint32_t prop;
        int named = 1;

        memset(&plane, 0, sizeof plane);
        plane.plane_id = planes[index];
        if (ioctl(fd, DRM_IOCTL_MODE_GETPLANE, &plane) < 0) {
            printf("pa1qscan: plane %u: GETPLANE: %s\n", planes[index],
                   strerror(errno));
            continue;
        }
        printf("pa1qscan: plane %u: possible_crtcs %#x, crtc %u, fb %u, %u formats\n",
               planes[index], plane.possible_crtcs, plane.crtc_id,
               plane.fb_id, plane.count_format_types);
        total_formats = plane.count_format_types;
        if (plane.possible_crtcs) {
            uint32_t bit;

            printf("pa1qscan: plane %u: possible crtc ids", planes[index]);
            for (bit = 0; bit < crtc_count && bit < 32; bit++) {
                if (plane.possible_crtcs & (1u << bit)) {
                    printf(" %u", crtcs[bit]);
                }
            }
            printf("\n");
        }

        memset(&props, 0, sizeof props);
        props.obj_id = planes[index];
        props.obj_type = DRM_MODE_OBJECT_PLANE;
        if (ioctl(fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &props) < 0) {
            printf("pa1qscan: plane %u: GETPROPERTIES: %s\n", planes[index],
                   strerror(errno));
            continue;
        }
        if (props.count_props > 64) {
            printf("pa1qscan: plane %u: %u properties (cap 64)\n",
                   planes[index], props.count_props);
            continue;
        }
        memset(&props, 0, sizeof props);
        props.props_ptr = (uint64_t)(uintptr_t)ids;
        props.prop_values_ptr = (uint64_t)(uintptr_t)values;
        props.count_props = 64;
        props.obj_id = planes[index];
        props.obj_type = DRM_MODE_OBJECT_PLANE;
        if (ioctl(fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &props) < 0) {
            printf("pa1qscan: plane %u: GETPROPERTIES values: %s\n",
                   planes[index], strerror(errno));
            continue;
        }
        for (prop = 0; prop < props.count_props && prop < 64; prop++) {
            char name[DRM_PROP_NAME_LEN];

            if (property_name(fd, ids[prop], name, sizeof name) < 0) {
                named = 0;
                continue;
            }
            if (!strcmp(name, "type")) {
                type = (uint32_t)values[prop];
            } else if (!strcmp(name, "IN_FORMATS")) {
                in_formats = (uint32_t)values[prop];
            }
        }
        printf("pa1qscan: plane %u: type %u (%s), IN_FORMATS %u%s\n",
               planes[index], type, plane_type_name(type), in_formats,
               named ? "" : ", a property name was unreadable");

        /*
         * GETPLANE copies the format list only when the capacity handed to
         * the second call covers the first call's total (drm_plane.c), so
         * size the buffer from that total (capped) instead of a fixed 64:
         * a 65-format plane handed 64 got no copy at all and printed zeros
         * with an ellipsis implying a real list.
         */
        if (total_formats > 1024) {
            printf("pa1qscan: plane %u: %u formats (over the 1024 cap)\n",
                   planes[index], total_formats);
            continue;
        }
        formats = calloc(total_formats ? total_formats : 1, sizeof *formats);
        if (!formats) {
            printf("pa1qscan: plane %u: out of memory\n", planes[index]);
            continue;
        }
        memset(&plane, 0, sizeof plane);
        plane.plane_id = planes[index];
        plane.format_type_ptr = (uint64_t)(uintptr_t)formats;
        plane.count_format_types = total_formats;
        if (ioctl(fd, DRM_IOCTL_MODE_GETPLANE, &plane) < 0) {
            printf("pa1qscan: plane %u: GETPLANE formats: %s\n", planes[index],
                   strerror(errno));
            free(formats);
            continue;
        }
        if (plane.count_format_types) {
            uint32_t shown = plane.count_format_types < total_formats
                                 ? plane.count_format_types
                                 : total_formats;

            printf("pa1qscan: plane %u: formats", planes[index]);
            for (prop = 0; prop < shown; prop++) {
                printf(" %08x", formats[prop]);
            }
            printf("%s\n", plane.count_format_types > total_formats ? " ..." : "");
        }
        free(formats);
    }
    return 0;
}

/* 1 supported, 0 not, -1 the blob is not one we understand. */
static int blob_supports(const uint8_t *data, size_t length, uint32_t format,
                         uint64_t modifier)
{
    struct drm_format_modifier_blob head;
    const struct drm_format_modifier *mods;
    const uint32_t *formats;
    uint32_t index;
    uint32_t i;

    if (length < sizeof head) {
        return -1;
    }
    memcpy(&head, data, sizeof head);
    if (head.version != FORMAT_BLOB_CURRENT) {
        return -1;
    }
    if (head.formats_offset > length ||
        head.count_formats >
            (length - head.formats_offset) / sizeof(uint32_t)) {
        return -1;
    }
    if (head.modifiers_offset > length ||
        head.count_modifiers >
            (length - head.modifiers_offset) / sizeof *mods) {
        return -1;
    }
    formats = (const uint32_t *)(const void *)(data + head.formats_offset);
    for (index = 0; index < head.count_formats; index++) {
        if (formats[index] == format) {
            break;
        }
    }
    if (index == head.count_formats) {
        return 0;
    }
    mods = (const struct drm_format_modifier *)(const void *)(
        data + head.modifiers_offset);
    for (i = 0; i < head.count_modifiers; i++) {
        uint32_t bit;

        if (mods[i].modifier != modifier || index < mods[i].offset) {
            continue;
        }
        bit = index - mods[i].offset;
        if (bit < 64 && (mods[i].formats & (1ull << bit))) {
            return 1;
        }
    }
    return 0;
}

static void check_primary_format(int fd, uint32_t crtc_id, uint32_t crtc_index,
                                 struct plane_check *out)
{
    uint32_t planes[64];
    uint32_t count = 0;
    uint32_t index;
    uint32_t primary_plane = 0;
    uint32_t primary_blob = 0;
    uint32_t primary_formats = 0;
    uint32_t bound_plane = 0;
    uint32_t bound_blob = 0;
    uint32_t bound_formats = 0;
    uint32_t chosen_blob;
    uint32_t chosen_formats;
    int chosen_primary = 0;
    uint32_t prop;

    memset(out, 0, sizeof *out);
    out->state = FORMAT_UNKNOWN;
    snprintf(out->detail, sizeof out->detail,
             "crtc %u: no plane is marked primary and none is bound", crtc_id);

    if (get_plane_ids(fd, planes, 64, &count) < 0) {
        snprintf(out->detail, sizeof out->detail, "GETPLANERESOURCES: %s",
                 strerror(errno));
        return;
    }
    for (index = 0; index < count; index++) {
        struct drm_mode_get_plane plane;
        struct drm_mode_obj_get_properties props;
        uint32_t ids[64];
        uint64_t values[64];
        uint32_t type = 0;
        uint32_t in_formats = 0;

        memset(&plane, 0, sizeof plane);
        plane.plane_id = planes[index];
        if (ioctl(fd, DRM_IOCTL_MODE_GETPLANE, &plane) < 0) {
            continue;
        }
        if (!(plane.possible_crtcs & (1u << crtc_index))) {
            continue;
        }
        memset(&props, 0, sizeof props);
        props.obj_id = planes[index];
        props.obj_type = DRM_MODE_OBJECT_PLANE;
        if (ioctl(fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &props) < 0 ||
            props.count_props > 64) {
            continue;
        }
        memset(&props, 0, sizeof props);
        props.props_ptr = (uint64_t)(uintptr_t)ids;
        props.prop_values_ptr = (uint64_t)(uintptr_t)values;
        props.count_props = 64;
        props.obj_id = planes[index];
        props.obj_type = DRM_MODE_OBJECT_PLANE;
        if (ioctl(fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &props) < 0) {
            continue;
        }
        for (prop = 0; prop < props.count_props && prop < 64; prop++) {
            char name[DRM_PROP_NAME_LEN];

            if (property_name(fd, ids[prop], name, sizeof name) < 0) {
                continue;
            }
            if (!strcmp(name, "type")) {
                type = (uint32_t)values[prop];
            } else if (!strcmp(name, "IN_FORMATS")) {
                in_formats = (uint32_t)values[prop];
            }
        }
        /*
         * Upstream drivers mark the scanout plane DRM_PLANE_TYPE_PRIMARY.
         * SDE does not: on the phone every plane reports type 0 (overlay),
         * so the type alone finds nothing. The plane the composer bound to
         * this CRTC is the one scanning the panel, and its table is the one
         * drm_plane_check_pixel_format() will consult. That binding is a
         * recorded fact (GETPLANE.crtc_id), not a guess about plane order.
         */
        if (type == DRM_PLANE_TYPE_PRIMARY && !primary_plane) {
            primary_plane = planes[index];
            primary_blob = in_formats;
            primary_formats = plane.count_format_types;
        }
        if (crtc_id && plane.crtc_id == crtc_id && !bound_plane) {
            bound_plane = planes[index];
            bound_blob = in_formats;
            bound_formats = plane.count_format_types;
        }
    }
    if (primary_plane) {
        out->plane_id = primary_plane;
        chosen_blob = primary_blob;
        chosen_formats = primary_formats;
        chosen_primary = 1;
    } else if (bound_plane) {
        out->plane_id = bound_plane;
        chosen_blob = bound_blob;
        chosen_formats = bound_formats;
    } else {
        return;
    }

    {
        struct drm_mode_get_plane plane;
        uint32_t *formats;
        int found = 0;

        /*
         * GETPLANE copies only when the second call's capacity covers the
         * first call's total, so allocate exactly that total (capped)
         * instead of a fixed 64. A list that grew past the allocation
         * copied nothing and is unknown, not a refusal.
         */
        if (chosen_formats > 1024) {
            out->state = FORMAT_UNKNOWN;
            snprintf(out->detail, sizeof out->detail,
                     "plane %u lists %u formats; cannot check",
                     out->plane_id, chosen_formats);
            return;
        }
        formats = calloc(chosen_formats ? chosen_formats : 1, sizeof *formats);
        if (!formats) {
            out->state = FORMAT_UNKNOWN;
            snprintf(out->detail, sizeof out->detail, "out of memory");
            return;
        }
        memset(&plane, 0, sizeof plane);
        plane.plane_id = out->plane_id;
        plane.format_type_ptr = (uint64_t)(uintptr_t)formats;
        plane.count_format_types = chosen_formats;
        if (ioctl(fd, DRM_IOCTL_MODE_GETPLANE, &plane) < 0) {
            snprintf(out->detail, sizeof out->detail, "GETPLANE formats: %s",
                     strerror(errno));
            free(formats);
            return;
        }
        if (plane.count_format_types > chosen_formats) {
            out->state = FORMAT_UNKNOWN;
            snprintf(out->detail, sizeof out->detail,
                     "plane %u format list grew to %u; cannot check",
                     out->plane_id, plane.count_format_types);
            free(formats);
            return;
        }
        for (prop = 0; prop < plane.count_format_types; prop++) {
            if (formats[prop] == DRM_FORMAT_XRGB8888) {
                found = 1;
                break;
            }
        }
        free(formats);
        if (!found) {
            /*
             * Only a plane the driver marks primary can refuse: that is
             * the plane drm_plane_check_pixel_format() consults for the
             * CRTC. A bound overlay found by fallback is advisory --
             * downgrade its refusal to unknown so a working modeset is
             * not blocked on a guess about which plane scans out.
             */
            if (chosen_primary) {
                out->state = FORMAT_NOT_LISTED;
                snprintf(out->detail, sizeof out->detail,
                         "plane %u does not list XRGB8888", out->plane_id);
            } else {
                out->state = FORMAT_UNKNOWN;
                snprintf(out->detail, sizeof out->detail,
                         "plane %u does not list XRGB8888 (bound plane, "
                         "not primary-typed; advisory only)",
                         out->plane_id);
            }
            return;
        }
    }
    if (!chosen_blob) {
        out->state = FORMAT_UNKNOWN;
        snprintf(out->detail, sizeof out->detail,
                 "plane %u has no IN_FORMATS", out->plane_id);
        return;
    }
    {
        struct drm_mode_get_blob blob;
        uint8_t *data;
        int length;

        memset(&blob, 0, sizeof blob);
        blob.blob_id = chosen_blob;
        if (ioctl(fd, DRM_IOCTL_MODE_GETPROPBLOB, &blob) < 0) {
            snprintf(out->detail, sizeof out->detail,
                     "GETPROPBLOB: %s", strerror(errno));
            return;
        }
        length = (int)blob.length;
        if (length <= 0 || length > 65536) {
            snprintf(out->detail, sizeof out->detail,
                     "IN_FORMATS blob is %d bytes", length);
            return;
        }
        // Zeroed, not mallocced: the second reply's length is the kernel's
        // word for how much it copied, and a reply shorter than the first
        // call promised must not let blob_supports parse uninitialised heap
        // as a format table.
        data = calloc(1, (size_t)length);
        if (!data) {
            snprintf(out->detail, sizeof out->detail, "out of memory");
            return;
        }
        memset(&blob, 0, sizeof blob);
        blob.blob_id = chosen_blob;
        blob.length = (uint32_t)length;
        blob.data = (uint64_t)(uintptr_t)data;
        if (ioctl(fd, DRM_IOCTL_MODE_GETPROPBLOB, &blob) < 0) {
            snprintf(out->detail, sizeof out->detail,
                     "GETPROPBLOB data: %s", strerror(errno));
            free(data);
            return;
        }
        if (blob.length < (uint32_t)length) {
            snprintf(out->detail, sizeof out->detail,
                     "GETPROPBLOB data came back %u of %d bytes",
                     blob.length, length);
            free(data);
            return;
        }
        switch (blob_supports(data, (size_t)length, DRM_FORMAT_XRGB8888,
                              DRM_FORMAT_MOD_LINEAR)) {
        case 1:
            out->state = FORMAT_OK;
            snprintf(out->detail, sizeof out->detail,
                     "plane %u: XRGB8888 linear", out->plane_id);
            break;
        case 0:
            if (chosen_primary) {
                out->state = FORMAT_NO_MODIFIER;
                snprintf(out->detail, sizeof out->detail,
                         "plane %u does not list XRGB8888 linear",
                         out->plane_id);
            } else {
                out->state = FORMAT_UNKNOWN;
                snprintf(out->detail, sizeof out->detail,
                         "plane %u does not list XRGB8888 linear (bound "
                         "plane, not primary-typed; advisory only)",
                         out->plane_id);
            }
            break;
        default:
            out->state = FORMAT_UNKNOWN;
            snprintf(out->detail, sizeof out->detail,
                     "plane %u IN_FORMATS is unreadable", out->plane_id);
            break;
        }
        free(data);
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

/*
 * The plan records what the display is doing while it is still running: the
 * CRTC, the connector, the exact mode struct GETCRTC returned, and whether the
 * primary plane's own format table accepts the buffer. --plan-file replays it
 * after the composer is stopped, so the modeset uses recorded values and
 * nothing is derived from a mask or guessed.
 */
#define PLAN_HEADER "pa1qscan plan 1"

static int hex_digit(char c)
{
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    return -1;
}

static int hex_to_mode(const char *hex, struct drm_mode_modeinfo *mode)
{
    unsigned char decoded[sizeof *mode];
    size_t index;

    if (strlen(hex) != sizeof *mode * 2) {
        return -1;
    }
    // Decode aside first: writing into *mode as we go left a hybrid mode
    // when a valid mode line was followed by a corrupt one of the same
    // length -- the prefix was overwritten, the rest kept, and the earlier
    // mode=1 still accepted the plan.
    for (index = 0; index < sizeof decoded; index++) {
        int hi = hex_digit(hex[index * 2]);
        int lo = hex_digit(hex[index * 2 + 1]);

        if (hi < 0 || lo < 0) {
            return -1;
        }
        decoded[index] = (unsigned char)((hi << 4) | lo);
    }
    memcpy(mode, decoded, sizeof decoded);
    return 0;
}

static int plan_write(const char *path, const struct panel *panel,
                      const struct plane_check *format)
{
    FILE *file;
    size_t index;
    int status = 0;

    if (panel->connector_id == 0) {
        /* A connectorless panel's plan can never replay: plan_read
         * refuses connector 0 as malformed. Say so, write nothing. */
        fprintf(stderr, "pa1qscan: %s: no connector bound, nothing to record\n", path);
        return -1;
    }
    file = fopen(path, "w");
    if (!file) {
        fprintf(stderr, "pa1qscan: %s: %s\n", path, strerror(errno));
        return -1;
    }
    fprintf(file, "%s\n", PLAN_HEADER);
    fprintf(file, "crtc %u\n", panel->crtc_id);
    fprintf(file, "connector %u\n", panel->connector_id);
    fprintf(file, "plane %u\n", format->plane_id);
    fprintf(file, "format %d\n", (int)format->state);
    fprintf(file, "detail %s\n", format->detail);
    fprintf(file, "mode ");
    for (index = 0; index < sizeof panel->crtc.mode; index++) {
        fprintf(file, "%02x",
                ((const unsigned char *)&panel->crtc.mode)[index]);
    }
    fprintf(file, "\n");
    // Always close, even after a failed write: || would skip fclose, and a
    // buffered error can still surface only at close.
    if (ferror(file)) {
        status = -1;
    }
    if (fclose(file) != 0) {
        status = -1;
    }
    if (status) {
        fprintf(stderr, "pa1qscan: %s: write failed\n", path);
        return -1;
    }
    return 0;
}

/* Strict like arg_u32: strtoul alone wraps past UINT_MAX into a valid id
 * and stops at junk, so a corrupted plan would replay as another CRTC. */
static int plan_u32(const char *text, uint32_t *out)
{
    char *end = NULL;
    unsigned long value;

    errno = 0;
    value = strtoul(text, &end, 0);
    if (text[0] == '\0' || text[0] == '-' || text[0] == '+' ||
        isspace((unsigned char)text[0]) ||
        (text[0] == '0' && text[1] != '\0' && text[1] != 'x' && text[1] != 'X') ||
        end == text || *end != '\0' ||
        errno == ERANGE || value > UINT_MAX) {
        return -1;
    }
    *out = (uint32_t)value;
    return 0;
}

static int plan_read(const char *path, struct panel *panel,
                     struct plane_check *format)
{
    FILE *file;
    char line[512];
    int header = 0;
    int mode = 0;
    int bad_mode = 0;
    int bad_line = 0;

    memset(panel, 0, sizeof *panel);
    memset(format, 0, sizeof *format);
    format->state = FORMAT_UNKNOWN;
    snprintf(format->detail, sizeof format->detail, "no detail recorded");

    file = fopen(path, "r");
    if (!file) {
        fprintf(stderr, "pa1qscan: %s: %s\n", path, strerror(errno));
        return -1;
    }
    while (fgets(line, sizeof line, file)) {
        line[strcspn(line, "\r\n")] = 0;
        if (!strcmp(line, PLAN_HEADER)) {
            header = 1;
        } else if (!strncmp(line, "crtc ", 5)) {
            if (plan_u32(line + 5, &panel->crtc_id) < 0) {
                panel->crtc_id = 0;
                bad_line = 1;
            }
        } else if (!strncmp(line, "connector ", 10)) {
            if (plan_u32(line + 10, &panel->connector_id) < 0) {
                panel->connector_id = 0;
                bad_line = 1;
            }
        } else if (!strncmp(line, "plane ", 6)) {
            if (plan_u32(line + 6, &format->plane_id) < 0) {
                format->plane_id = 0;
                bad_line = 1;
            }
        } else if (!strncmp(line, "format ", 7)) {
            // Garbage must not map to FORMAT_OK (0): that is the one state
            // that asserts the modeset can work. Anything unparseable is
            // UNKNOWN, like an out-of-range value below. plan_u32, not
            // strtol: "-0" used to negate to the OK value 0.
            uint32_t value;

            if (plan_u32(line + 7, &value) < 0 || value > FORMAT_UNKNOWN) {
                format->state = FORMAT_UNKNOWN;
            } else {
                format->state = (enum format_state)value;
            }
        } else if (!strncmp(line, "detail ", 7)) {
            size_t length = strlen(line + 7);

            if (length >= sizeof format->detail) {
                length = sizeof format->detail - 1;
            }
            memcpy(format->detail, line + 7, length);
            format->detail[length] = 0;
        } else if (!strncmp(line, "mode ", 5)) {
            if (hex_to_mode(line + 5, &panel->crtc.mode) == 0) {
                mode = 1;
            } else {
                // A corrupt mode line poisons the plan even after a valid
                // one: keeping the earlier bytes would replay a recording
                // the file no longer describes.
                mode = 0;
                bad_mode = 1;
            }
        } else {
            // An unrecognized line is corruption, not commentary:
            // plan_write emits exactly the lines above, so anything
            // else means the file no longer describes its recording.
            bad_line = 1;
        }
    }
    // A read error is not EOF: a plan truncated by a dying medium must not
    // pass on the fields read so far. plan_write checks ferror the same way.
    if (ferror(file)) {
        fprintf(stderr, "pa1qscan: %s: read failed (%s)\n", path, strerror(errno));
        fclose(file);
        return -1;
    }
    fclose(file);
    if (!header || !panel->crtc_id || !panel->connector_id || !mode ||
        bad_mode || bad_line) {
        fprintf(stderr,
                "pa1qscan: %s: not a plan file (write one with --plan)\n",
                path);
        return -1;
    }
    if (format->state < FORMAT_OK || format->state > FORMAT_UNKNOWN) {
        format->state = FORMAT_UNKNOWN;
    }
    panel->crtc.mode_valid = 1;
    return 0;
}

static int cmd_query(int fd, const char *plan_path)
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
    // As in get_ids(): the second response's counts are the kernel's actual
    // totals, not bounded by the capacity just given.
    if (res.count_connectors > 32 || res.count_crtcs > 32) {
        fprintf(stderr, "pa1qscan: too many resources\n");
        return 1;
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

    if (plan_path) {
        struct plane_check format;
        uint32_t crtc_index = 0;
        int found = 0;

        for (index = 0; index < (int)crtc_count; index++) {
            if (crtc_ids[index] == panel.crtc_id) {
                crtc_index = (uint32_t)index;
                found = 1;
            }
        }
        if (!found) {
            fprintf(stderr, "pa1qscan: crtc %u is not in the resource list\n",
                    panel.crtc_id);
            return 1;
        }
        check_primary_format(fd, panel.crtc_id, crtc_index, &format);
        printf("pa1qscan: primary plane %u: %s (%s)\n", format.plane_id,
               format_state_name(format.state), format.detail);
        if (plan_write(plan_path, &panel, &format) < 0) {
            return 1;
        }
        printf("pa1qscan: plan written to %s\n", plan_path);
        if (format.state != FORMAT_OK && format.state != FORMAT_UNKNOWN) {
            printf("pa1qscan: the modeset would be refused: %s\n",
                   format.detail);
        }
    }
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
    unsigned long total = 0;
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

        total++;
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
        /* pfn is a 55-bit field; past 2^52 the byte address wraps and a
         * wrapped first page would suggest a --fb base that names nothing.
         * Count such a page not visible: contiguity stays unproven. */
        if (pfn > UINT64_MAX / PAGE_BYTES) {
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
    /* A skipped leading page shifts `first` onto the wrong page, and skipped
     * trailing pages shorten the proven run: either way the suggested --fb
     * base would name memory that is not this buffer. Unproven is not
     * contiguous, whatever the visible pages look like. */
    if (visible != total) {
        printf("pa1qscan: pages %lu of %lu readable; contiguity not proven\n",
               visible, total);
        return PAGES_SCATTERED;
    }
    printf("pa1qscan: pages %lu of %lu, first %#llx last %#llx, %lu run%s%s\n",
           visible, total,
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

    // A mode is a kernel claim, not a fact to size allocations by blind:
    // width*4 and pitch*height below wrap in 32 bits on an absurd mode.
    if (mode->hdisplay == 0 || mode->vdisplay == 0 ||
        mode->hdisplay > 16384 || mode->vdisplay > 16384) {
        fprintf(stderr, "pa1qscan: implausible mode %ux%u\n",
                mode->hdisplay, mode->vdisplay);
        return -1;
    }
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
    uint32_t width;
    uint32_t height = mode->vdisplay;
    uint32_t pitch;

    if (mode->hdisplay == 0 || mode->vdisplay == 0 ||
        mode->hdisplay > 16384 || mode->vdisplay > 16384) {
        fprintf(stderr, "pa1qscan: implausible mode %ux%u\n",
                mode->hdisplay, mode->vdisplay);
        return -1;
    }
    width = align_up(mode->hdisplay, 64);
    pitch = align_up(width * 4, 256);
    int heap_fd;

    {
        int written = snprintf(path, sizeof path, "%s/%s", heap_dir(), heap);

        /* A truncated heap name could open a different (or directory) path
         * than the caller named; refuse instead of aiming at a prefix. */
        if (written < 0 || (size_t)written >= sizeof path) {
            fprintf(stderr, "pa1qscan: heap path too long\n");
            return -1;
        }
    }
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
    /* Only the alloc result is kept: its fd holds the dma-buf on its own
     * (kernel dma_buf_fd), so the heap chardev fd is done with. Every error
     * path above already closes it; leaving it open leaked it for the
     * process's life, --hold included. */
    close(heap_fd);
    printf("pa1qscan: %s: %u bytes, %ux%u pitch %u\n", path,
           (unsigned)alloc.len, width, height, pitch);
    return 0;
}

/* SET_MASTER with the busy-master advice. Returns 0 when this fd holds
 * master, -1 (already reported) when it does not. */
static int take_master(int fd, uint32_t color, int hold)
{
    if (ioctl(fd, DRM_IOCTL_SET_MASTER, 0) < 0) {
        int error = errno;

        fprintf(stderr, "pa1qscan: SET_MASTER: %s\n", strerror(error));
        if (error == EBUSY) {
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
        return -1;
    }
    return 0;
}

static int cmd_paint(int fd, uint32_t color, int hold, unsigned seconds,
                     const char *heap, uint32_t crtc_arg,
                     const char *plan_file)
{
    struct drm_mode_card_res res;
    uint32_t connector_ids[32];
    uint32_t crtc_ids[32];
    struct connector conns[32];
    struct panel panel;
    struct plane_check format;
    struct drm_mode_modeinfo mode;
    struct surface surface;
    uint32_t crtc_index = 0;
    uint32_t *words;
    size_t index;
    int have_master = 0;

    memset(&surface, 0, sizeof surface);
    memset(&panel, 0, sizeof panel);
    memset(&format, 0, sizeof format);
    format.state = FORMAT_UNKNOWN;

    if (plan_file) {
        /*
         * Recorded while the composer was still running, so the CRTC, the
         * connector and the mode are facts, not a derivation.
         */
        if (plan_read(plan_file, &panel, &format) < 0) {
            return 1;
        }
        printf("pa1qscan: plan %s: crtc %u, connector %u, mode ", plan_file,
               panel.crtc_id, panel.connector_id);
        print_mode(&panel.crtc.mode);
        printf("\n");
        {
            uint32_t conn_count = 0;
            uint32_t crtc_count = 0;
            int found_crtc = 0;
            int found_connector = 0;

            /*
             * The plan was recorded against an earlier display state. If the
             * driver reloaded, the ids can be gone; say so instead of letting
             * SETCRTC fail with ENOENT and no explanation.
             */
            if (get_ids(fd, connector_ids, crtc_ids, &conn_count,
                        &crtc_count) < 0) {
                fprintf(stderr, "pa1qscan: GETRESOURCES: %s\n",
                        strerror(errno));
                return 1;
            }
            for (index = 0; index < crtc_count; index++) {
                if (crtc_ids[index] == panel.crtc_id) {
                    found_crtc = 1;
                }
            }
            for (index = 0; index < conn_count; index++) {
                if (connector_ids[index] == panel.connector_id) {
                    found_connector = 1;
                }
            }
            if (!found_crtc || !found_connector) {
                fprintf(stderr,
                        "pa1qscan: plan %s names crtc %u, connector %u; the "
                        "card no longer has %s. Record a new plan with "
                        "--plan\n",
                        plan_file, panel.crtc_id, panel.connector_id,
                        !found_crtc ? "that CRTC" : "that connector");
                return 1;
            }
        }
        if (format.state != FORMAT_OK && format.state != FORMAT_UNKNOWN) {
            fprintf(stderr,
                    "pa1qscan: the plan says this modeset cannot work: %s\n",
                    format.detail);
            return 1;
        }
        mode = panel.crtc.mode;
    } else {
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
        if (res.count_connectors > 32 || res.count_crtcs > 32) {
            fprintf(stderr, "pa1qscan: too many connectors or crtcs\n");
            return 1;
        }
        /*
         * Take master before probing connectors: the kernel fills a
         * connector's mode list (fill_modes) only for the current master,
         * so probing first can report a panel with no modes at all and
         * pick_panel then finds no DSI connector to attach. The query
         * path stays read-only and does not do this.
         */
        if (take_master(fd, color, hold) < 0) {
            return 2;
        }
        have_master = 1;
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
        // SETCRTC must not change the timing under the panel. With the
        // composer stopped the CRTC is off, so the panel's mode is the only
        // one there is.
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
             * drm_mode_setcrtc() rejects a mode with no connector, so there
             * is nothing to program: say that instead of letting it look
             * like a plane-format problem.
             */
            fprintf(stderr, "pa1qscan: no connector to attach; refusing to "
                            "set a mode without one\n");
            return 1;
        }
        {
            int found_crtc = 0;

            for (index = 0; index < res.count_crtcs; index++) {
                if (crtc_ids[index] == panel.crtc_id) {
                    crtc_index = (uint32_t)index;
                    found_crtc = 1;
                    break;
                }
            }
            if (!found_crtc) {
                // Without this the mask check below silently tested CRTC
                // index 0, a different CRTC than the one being programmed.
                fprintf(stderr, "pa1qscan: crtc %u is not in the resource "
                                "list; refusing\n", panel.crtc_id);
                return 1;
            }
        }
        check_primary_format(fd, panel.crtc_id, crtc_index, &format);
        printf("pa1qscan: primary plane %u: %s (%s)\n", format.plane_id,
               format_state_name(format.state), format.detail);
        if (format.state == FORMAT_NOT_LISTED ||
            format.state == FORMAT_NO_MODIFIER) {
            fprintf(stderr, "pa1qscan: refusing the modeset: %s\n",
                    format.detail);
            return 1;
        }
    }

    if (!have_master && take_master(fd, color, hold) < 0) {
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
    printf("pa1qscan: live mapping pid %d va %#lx; resolve it with "
           "--fb-pid %d --fb-va %#lx --fb-row %u --fb-width %u "
           "--fb-height %u\n",
           (int)getpid(), (unsigned long)(uintptr_t)surface.pixels,
           (int)getpid(), (unsigned long)(uintptr_t)surface.pixels,
           surface.pitch, surface.width, surface.height);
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
        if (fflush(stdout) != 0) {
            // Holding invisibly is worse than not holding: the jump lines
            // never reached the operator, but the buffer stays pinned.
            fprintf(stderr, "pa1qscan: cannot flush the jump instructions "
                            "(%s); not holding\n", strerror(errno));
            return 1;
        }
        for (;;) {
            pause();
        }
    }
    printf("pa1qscan: showing for %u s\n", seconds);
    if (fflush(stdout) != 0) {
        // Same rule as --hold above: an operator who never saw the output
        // must not leave the tool sleeping on a pinned CRTC, exiting 0.
        fprintf(stderr, "pa1qscan: cannot flush the output (%s); "
                        "not holding\n", strerror(errno));
        return 1;
    }
    sleep(seconds);
    printf("pa1qscan: done; the CRTC is released with this process.\n"
           "  setprop ctl.start vendor.qti.hardware.display.composer\n"
           "  setprop ctl.start surfaceflinger\n");
    return 0;
}

/* Every heap the kernel exposes, so the next run can name a contiguous one.
 * Returns 1 when the directory cannot be read: an empty-looking list from a
 * failed opendir/readdir must not pass as "no heaps". */
static int list_heaps(void)
{
    DIR *dir = opendir(heap_dir());
    struct dirent *entry;
    unsigned count = 0;

    if (!dir) {
        fprintf(stderr, "pa1qscan: %s: %s\n", heap_dir(), strerror(errno));
        return 1;
    }
    printf("pa1qscan: dma-buf heaps:");
    errno = 0;
    while ((entry = readdir(dir)) != NULL) {
        if (entry->d_name[0] == '.') {
            continue;
        }
        printf(" %s", entry->d_name);
        count++;
    }
    if (errno != 0) {
        fprintf(stderr, "pa1qscan: %s: %s\n", heap_dir(), strerror(errno));
        closedir(dir);
        return 1;
    }
    printf("%s\n", count ? "" : " (none)");
    closedir(dir);
    return 0;
}

/*
 * Strict unsigned parse for the numeric options. Plain strtoul turned
 * garbage into 0 silently (--paint blue painted black, --seconds x held
 * for 0 s) and truncated --seconds past UINT_MAX in the cast.
 */
static uint32_t arg_u32(const char *opt, const char *text, int base)
{
    char *end = NULL;
    unsigned long value;

    errno = 0;
    value = strtoul(text, &end, base);
    if (text[0] == '\0' || text[0] == '-' || text[0] == '+' ||
        isspace((unsigned char)text[0]) ||
        (base == 0 && text[0] == '0' && text[1] != '\0' && text[1] != 'x' &&
         text[1] != 'X') ||
        end == text || *end != '\0' ||
        errno == ERANGE || value > UINT_MAX) {
        fprintf(stderr, "pa1qscan: %s takes an unsigned number: %s\n",
                opt, text);
        exit(2);
    }
    return (uint32_t)value;
}

int main(int argc, char **argv)
{
    const char *card = "/dev/dri/card0";
    const char *paint = NULL;
    const char *heap = NULL;
    const char *plan_path = NULL;
    const char *plan_file = NULL;
    uint32_t crtc_arg = 0;
    int list_only = 0;
    int planes_only = 0;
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
            crtc_arg = arg_u32("--crtc", argv[++index], 0);
        } else if (!strcmp(argv[index], "--plan") && index + 1 < argc) {
            plan_path = argv[++index];
        } else if (!strcmp(argv[index], "--plan-file") && index + 1 < argc) {
            plan_file = argv[++index];
        } else if (!strcmp(argv[index], "--list-heaps")) {
            list_only = 1;
        } else if (!strcmp(argv[index], "--planes")) {
            planes_only = 1;
        } else if (!strcmp(argv[index], "--hold")) {
            hold = 1;
        } else if (!strcmp(argv[index], "--seconds") && index + 1 < argc) {
            seconds = arg_u32("--seconds", argv[++index], 10);
        } else if (!strcmp(argv[index], "--query")) {
            paint = NULL;
        } else {
            fprintf(stderr, "pa1qscan: unknown argument %s\n", argv[index]);
            return 2;
        }
    }

    if (list_only) {
        return list_heaps();
    }
    if (paint && plan_path) {
        fprintf(stderr, "pa1qscan: --plan records a plan; it is not used with "
                        "--paint (use --plan-file to replay one)\n");
        return 2;
    }
    if (!paint && plan_file) {
        fprintf(stderr, "pa1qscan: --plan-file replays a plan; it needs "
                        "--paint\n");
        return 2;
    }
    {
        uint32_t color = paint ? arg_u32("--paint", paint, 16) : 0;

        fd = open(card, O_RDWR | O_CLOEXEC);
        if (fd < 0) {
            die(card);
        }
        /*
         * Advertise universal planes before listing any: without the cap
         * the kernel's GETPLANERESOURCES hides every non-overlay plane,
         * primary included, so the format check would report no primary
         * plane on hardware that has one. Best-effort: a driver that
         * refuses the cap still gets probed, just with the prop fallback.
         */
        {
            struct drm_set_client_cap cap;

            memset(&cap, 0, sizeof cap);
            cap.capability = DRM_CLIENT_CAP_UNIVERSAL_PLANES;
            cap.value = 1;
            if (ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, &cap) < 0) {
                fprintf(stderr, "pa1qscan: SET_CLIENT_CAP (universal planes): %s\n",
                        strerror(errno));
            }
        }

        if (planes_only) {
            return list_planes(fd);
        }

        if (!paint) {
            int status = cmd_query(fd, plan_path);
            (void)list_heaps(); // advisory after the query; its failure is on stderr
            return status;
        }
        return cmd_paint(fd, color, hold, seconds, heap, crtc_arg, plan_file);
    }
}
