#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_world_axes_icon {
    int32_t axis_length;
    int32_t label_radius;
} rasm_rhino_world_axes_icon;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISIBILITY]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_visible_objects_read(uint32_t view, const rasm_rhino_region* _Nullable region, rasm_rhino_rows ids);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_screen_hits_read(uint32_t view, const rasm_rhino_screen_point* points, rasm_rhino_object_component* hits, size_t count);

// --- [CAMERAS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_perspective_match(uint32_t view, const rasm_rhino_point* world, const rasm_rhino_screen_point* screen, size_t count, void* viewport);

// --- [TILES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_print_tile_draw(const void* print_info, const rasm_rhino_uuid* _Nullable mode, rasm_rhino_region tile, rasm_rhino_rows pixels);

// --- [INDICATORS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_surface_indicators_set(const bool* _Nullable shown, bool* prior);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_world_axes_icon_read(rasm_rhino_world_axes_icon* icon);

// --- [CONTENT]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
