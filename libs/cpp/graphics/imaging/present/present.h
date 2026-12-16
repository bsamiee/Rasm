#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Present_half_plane {
    packed_float2 start;
    packed_float2 end;
} Present_half_plane;

typedef struct Present_uniforms {
    float opacity;
    uint32_t flipped;
    uint32_t software_linear;
    Present_half_plane half_plane;
    packed_float4 clip;
} Present_uniforms;

typedef struct Present_projected_uniforms {
    metal_packed_float4x4 world_to_clip;
    metal_camera_parameters camera;
    float opacity;
    float sheet_depth;
    float silhouette_threshold;
    uint32_t columns;
    uint32_t rows;
    uint32_t worn;
    uint32_t flipped;
    uint32_t software_linear;
} Present_projected_uniforms;

static_assert(sizeof(Present_half_plane) == 16U && alignof(Present_half_plane) == 4U);
static_assert(sizeof(Present_uniforms) == 44U && alignof(Present_uniforms) == 4U);
static_assert(sizeof(Present_projected_uniforms) == 248U && alignof(Present_projected_uniforms) == 4U);
