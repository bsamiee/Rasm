#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_depth_scene rhino_depth_scene;

typedef struct rhino_depth_object {
    const ON_Geometry* geometry;
    const ON_MeshParameters* _Nullable mesh_parameters;
    uint32_t id;
    uint32_t reserved;
} rhino_depth_object;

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

typedef struct rhino_depth_request {
    rhino_region area;
    rhino_depth_comparison comparison;
    rhino_depth_facing facing;
    double* depths;
    uint32_t* _Nullable ids;
    uint32_t* _Nullable triangles;
    size_t count;
    rhino_cancellation cancellation;
    uint32_t workers;
    uint32_t bands_per_worker;
} rhino_depth_request;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_depth_scene_create(const ON_Viewport* projection,
    uint32_t width,
    uint32_t height,
    const rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rhino_depth_region* _Nullable clipping,
    size_t clipping_count,
    rhino_depth_scene* _Nullable* _Nonnull scene);

[[gnu::nothrow]] void rhino_depth_scene_destroy(rhino_depth_scene* _Nullable scene);

[[gnu::nothrow]] rhino_status rhino_depth_scene_sample(const rhino_depth_scene* scene, const rhino_depth_request* request);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
