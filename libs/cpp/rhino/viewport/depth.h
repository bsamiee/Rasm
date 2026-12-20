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

typedef struct rhino_depth_view {
    const rhino_region* _Nullable region;
    int32_t width;
    int32_t height;
    bool color;
    bool crops_color;
    uint8_t reserved[6];
} rhino_depth_view;

typedef struct rhino_depth_object {
    const void* geometry;
    const rhino_mesh_parameters* _Nullable mesh_parameters;
    uint32_t id;
    uint32_t reserved;
} rhino_depth_object;

typedef struct rhino_depth_frame {
    rhino_xform pixel_to_world;
    rhino_region area;
    int32_t frame_width;
    int32_t frame_height;
    const float* bottom_up;
    const rhino_pixels* _Nullable color;
} rhino_depth_frame;

typedef struct rhino_depth_snapshot {
    rhino_depth_frame samples;
    rhino_frame_pass pass;
    uint32_t serial;
    uint32_t document;
} rhino_depth_snapshot;

typedef struct rhino_depth_region {
    const rhino_plane* planes;
    size_t plane_count;
} rhino_depth_region;

typedef enum rhino_depth_comparison : uint32_t {
    rhino_depth_comparison_nearer,
    rhino_depth_comparison_nearer_or_equal,
    rhino_depth_comparison_farther,
    rhino_depth_comparison_farther_or_equal,
    rhino_depth_comparison_always
} rhino_depth_comparison;

typedef enum rhino_depth_facing : uint32_t { rhino_depth_facing_both, rhino_depth_facing_front, rhino_depth_facing_back } rhino_depth_facing;

typedef struct rhino_depth_band {
    rhino_region area;
    rhino_depth_comparison comparison;
    rhino_depth_facing facing;
    double* depths;
    uint32_t* _Nullable ids;
    size_t count;
    rhino_cancellation cancellation;
} rhino_depth_band;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rhino_depth_scene rhino_depth_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

[[gnu::nothrow]] rhino_status rhino_depth_read(void* pipeline, int32_t frame_height, rhino_region region, float* pixels, size_t count, float* _Nullable nearest, float* _Nullable farthest);

// The sample array has area.width * area.height elements and is borrowed during delivery
[[gnu::nothrow]] rhino_status rhino_depth_view_read(uint32_t document, rhino_uuid viewport, const rhino_region* _Nullable region, bool color, rhino_rows frames);

[[gnu::nothrow]] rhino_status rhino_depth_view_sample(uint32_t document, rhino_uuid viewport, const rhino_depth_view* request, rhino_rows snapshots);

[[gnu::nothrow]] rhino_status rhino_depth_client_read(void* viewport, rhino_screen_point client, float* depth);

[[gnu::nothrow]] rhino_status rhino_depth_seen(void* pipeline, rhino_point place, bool* visible);

// --- [SCENES]

[[gnu::nothrow]] rhino_status rhino_depth_scene_create(const void* projection,
    uint32_t width,
    uint32_t height,
    const rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rhino_depth_region* _Nullable clipping,
    size_t clipping_count,
    rhino_depth_scene* _Nullable* _Nonnull scene);

[[gnu::nothrow]] void rhino_depth_scene_destroy(rhino_depth_scene* _Nullable scene);

[[gnu::nothrow]] rhino_status rhino_depth_scene_render(const rhino_depth_scene* scene, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count);

[[gnu::nothrow]] rhino_status rhino_depth_scene_render_interruptible(
    const rhino_depth_scene* scene, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count, rhino_cancellation cancellation);

[[gnu::nothrow]] rhino_status rhino_depth_scene_sample(const rhino_depth_scene* scene, const rhino_depth_band* band);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
