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

typedef struct rasm_rhino_depth_object {
    const void* geometry;
    const rasm_rhino_mesh_parameters* _Nullable mesh_parameters;
    uint32_t id;
    uint32_t reserved;
} rasm_rhino_depth_object;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_depth_scene rasm_rhino_depth_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_depth_read(
    void* pipeline, int32_t frame_height, rasm_rhino_region region, float* pixels, size_t count, float* _Nullable nearest, float* _Nullable farthest);

// --- [SCENES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_depth_scene_create(const void* projection,
    uint32_t width,
    uint32_t height,
    const rasm_rhino_depth_object* _Nullable objects,
    size_t object_count,
    const rasm_rhino_plane* _Nullable clipping,
    size_t clipping_count,
    rasm_rhino_depth_scene* _Nullable* _Nonnull scene);

[[gnu::nothrow]] void rasm_rhino_depth_scene_destroy(rasm_rhino_depth_scene* _Nullable scene);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_depth_scene_render(const rasm_rhino_depth_scene* scene, uint32_t top, uint32_t rows, double* depths, uint32_t* ids, size_t pixel_count);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
