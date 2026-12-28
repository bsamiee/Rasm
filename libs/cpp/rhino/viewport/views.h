#pragma once

#include <stddef.h>
#include <stdint.h>

#include "frames.h"
#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/render/overlays.h"
#include "rhino/sdk.h"
#include "rhino/views.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_world_axes_icon {
    int32_t axis_length;
    int32_t label_radius;
} rhino_world_axes_icon;

typedef enum rhino_view_layer : uint32_t { rhino_view_layer_picture, rhino_view_layer_light, rhino_view_layer_mask, rhino_view_layer_lines, rhino_view_layer_depth } rhino_view_layer;

typedef struct rhino_view_capture {
    rhino_render_view view;
    const DisplayAttrsMgrListDesc* _Nullable draft;
    rhino_frame_mask mask;
    rhino_uuid viewport;
    rhino_uuid mode;
    uint32_t document;
    int32_t samples;
    rhino_overlay_features_flags features;
    rhino_view_layer layer;
    bool conduits;
    uint8_t reserved[7];
} rhino_view_capture;

typedef struct rhino_view_image {
    rhino_pixels pixels;
    const float* _Nullable distances;
    double gamma;
    int32_t samples;
    bool post_processed;
    uint8_t reserved[3];
} rhino_view_image;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_visible_objects_read(uint32_t view, const rhino_region* _Nullable region, rhino_rows ids);

[[gnu::nothrow]] rhino_status rhino_screen_hits_read(uint32_t view, const rhino_screen_point* points, rhino_object_component* hits, size_t count);

[[gnu::nothrow]] rhino_status rhino_perspective_match(uint32_t view, const rhino_point* world, const rhino_screen_point* screen, size_t count, ON_Viewport* viewport);

[[gnu::nothrow]] rhino_status rhino_viewport_camera_set(uint32_t document, rhino_uuid viewport, const ON_Viewport* projection, bool record);

[[gnu::nothrow]] rhino_status rhino_viewport_state_restore(CRhinoViewport* viewport, const CRhinoViewport* snapshot);

[[gnu::nothrow]] rhino_status rhino_construction_z_axis_set(CRhinoViewport* viewport, bool visible);

[[gnu::nothrow]] rhino_status rhino_view_capture_read(const rhino_view_capture* capture, rhino_rows images);

[[gnu::nothrow]] rhino_status rhino_print_tile_read(const CRhinoPrintInfo* print_info, const rhino_uuid* _Nullable mode, rhino_region tile, rhino_rows pixels);

[[gnu::nothrow]] rhino_status rhino_uv_indicators_set(const bool* _Nullable shown, bool* prior);

[[gnu::nothrow]] rhino_status rhino_world_axes_icon_read(rhino_world_axes_icon* icon);

[[gnu::nothrow]] rhino_status rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
