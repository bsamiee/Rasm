#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/frames.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_world_axes_icon {
    int32_t axis_length;
    int32_t label_radius;
} rhino_world_axes_icon;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISIBILITY]

[[gnu::nothrow]] rhino_status rhino_visible_objects_read(uint32_t view, const rhino_region* _Nullable region, rhino_rows ids);

[[gnu::nothrow]] rhino_status rhino_screen_hits_read(uint32_t view, const rhino_screen_point* points, rhino_object_component* hits, size_t count);

// --- [CAMERAS]

[[gnu::nothrow]] rhino_status rhino_perspective_match(uint32_t view, const rhino_point* world, const rhino_screen_point* screen, size_t count, void* viewport);

[[gnu::nothrow]] rhino_status rhino_viewport_camera_set(uint32_t document, rhino_uuid viewport, const void* projection, bool record);

[[gnu::nothrow]] rhino_status rhino_viewport_state_restore(void* viewport, const void* snapshot);

// --- [CONSTRUCTION PLANES]

[[gnu::nothrow]] rhino_status rhino_construction_z_axis_set(void* viewport, bool visible);

// --- [CAPTURES]

[[gnu::nothrow]] rhino_status rhino_viewport_capture(uint32_t document, rhino_uuid viewport, const void* projection, rhino_uuid mode, rhino_rows pixels);

[[gnu::nothrow]] rhino_status rhino_viewport_capture_draft(uint32_t document, rhino_uuid viewport, const void* projection, rhino_uuid mode, const void* draft, rhino_rows pixels);

[[gnu::nothrow]] rhino_status rhino_viewport_capture_image(
    uint32_t document, rhino_uuid viewport, const void* projection, rhino_uuid mode, const void* _Nullable draft, const rhino_frame_mask* _Nullable mask, rhino_rows pixels);

// --- [TILES]

[[gnu::nothrow]] rhino_status rhino_print_tile_draw(const void* print_info, const rhino_uuid* _Nullable mode, rhino_region tile, rhino_rows pixels);

// --- [INDICATORS]

[[gnu::nothrow]] rhino_status rhino_surface_indicators_set(const bool* _Nullable shown, bool* prior);

[[gnu::nothrow]] rhino_status rhino_world_axes_icon_read(rhino_world_axes_icon* icon);

// --- [CONTENT]

[[gnu::nothrow]] rhino_status rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
