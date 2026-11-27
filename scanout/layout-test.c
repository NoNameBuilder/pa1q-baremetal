/* SPDX-License-Identifier: MIT */
/*
 * Host check of scanout/drm-uapi.h. The tool carries its own copy of the DRM
 * UAPI because the phone has no libdrm; a wrong size or ioctl number would
 * only fail on the phone, after SurfaceFlinger had already been stopped. The
 * sizes and request values below are the published ones from
 * include/uapi/drm/drm.h and drm_mode.h, so this runs on the host in a second.
 */
#include <stddef.h>
#include <stdio.h>

#include "drm-uapi.h"

#define CHECK_SIZE(type, want)                                                 \
    _Static_assert(sizeof(type) == (want), #type " size")
#define CHECK_IOCTL(name, want)                                                \
    _Static_assert(name == (want), #name " number")

CHECK_SIZE(struct drm_mode_modeinfo, 68);
CHECK_SIZE(struct drm_mode_card_res, 64);
CHECK_SIZE(struct drm_mode_get_connector, 80);
CHECK_SIZE(struct drm_mode_get_encoder, 20);
CHECK_SIZE(struct drm_mode_crtc, 104);
CHECK_SIZE(struct drm_mode_create_dumb, 32);
CHECK_SIZE(struct drm_mode_map_dumb, 16);
CHECK_SIZE(struct drm_mode_fb_cmd, 28);
CHECK_SIZE(struct drm_mode_fb_cmd2, 104);
CHECK_SIZE(struct drm_prime_handle, 12);
CHECK_SIZE(struct drm_mode_get_plane, 32);
CHECK_SIZE(struct drm_mode_get_plane_res, 16);
CHECK_SIZE(struct drm_mode_get_property, 64);
CHECK_SIZE(struct drm_mode_get_blob, 16);
CHECK_SIZE(struct drm_mode_obj_get_properties, 32);
CHECK_SIZE(struct drm_format_modifier_blob, 24);
CHECK_SIZE(struct drm_format_modifier, 24);
CHECK_SIZE(struct dma_heap_allocation_data, 24);

CHECK_IOCTL(DRM_IOCTL_SET_MASTER, 0x641e);
CHECK_IOCTL(DRM_IOCTL_DROP_MASTER, 0x641f);
CHECK_IOCTL(DRM_IOCTL_PRIME_FD_TO_HANDLE, 0xC00C642E);
CHECK_IOCTL(DRM_IOCTL_MODE_GETRESOURCES, 0xC04064A0);
CHECK_IOCTL(DRM_IOCTL_MODE_GETCRTC, 0xC06864A1);
CHECK_IOCTL(DRM_IOCTL_MODE_SETCRTC, 0xC06864A2);
CHECK_IOCTL(DRM_IOCTL_MODE_GETENCODER, 0xC01464A6);
CHECK_IOCTL(DRM_IOCTL_MODE_GETCONNECTOR, 0xC05064A7);
CHECK_IOCTL(DRM_IOCTL_MODE_GETPROPERTY, 0xC04064AA);
CHECK_IOCTL(DRM_IOCTL_MODE_GETPROPBLOB, 0xC01064AC);
CHECK_IOCTL(DRM_IOCTL_MODE_ADDFB, 0xC01C64AE);
CHECK_IOCTL(DRM_IOCTL_MODE_CREATE_DUMB, 0xC02064B2);
CHECK_IOCTL(DRM_IOCTL_MODE_MAP_DUMB, 0xC01064B3);
CHECK_IOCTL(DRM_IOCTL_MODE_GETPLANERESOURCES, 0xC01064B5);
CHECK_IOCTL(DRM_IOCTL_MODE_GETPLANE, 0xC02064B6);
CHECK_IOCTL(DRM_IOCTL_MODE_ADDFB2, 0xC06864B8);
CHECK_IOCTL(DRM_IOCTL_MODE_OBJ_GETPROPERTIES, 0xC02064B9);
CHECK_IOCTL(DMA_HEAP_IOCTL_ALLOC, 0xC0184800);

_Static_assert(DRM_FORMAT_XRGB8888 == 0x34325258u, "XRGB8888");
_Static_assert(DRM_FORMAT_ARGB8888 == 0x34325241u, "ARGB8888");
_Static_assert(DRM_MODE_CONNECTOR_DSI == 16, "DSI type");
_Static_assert(DRM_FORMAT_MOD_LINEAR == 0, "linear modifier");
_Static_assert(DRM_MODE_FB_MODIFIERS == 2, "fb modifiers flag");
_Static_assert(DRM_MODE_OBJECT_PLANE == 0xeeeeeeeeu, "plane object type");

int main(void)
{
    printf("scanout layout: pass (sizes and ioctl numbers match the DRM UAPI)\n");
    return 0;
}
