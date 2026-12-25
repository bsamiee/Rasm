#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { render_shadow_most_samples = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Render_occlusion {
    metal_camera_parameters camera;
    packed_float4 style;
    uint32_t steps;
    uint32_t seed;
    uint32_t has_normals;
    uint32_t frame;
} Render_occlusion;

typedef struct Filter_occlusion {
    float smoothing;
    float normal_power;
    uint32_t stride;
} Filter_occlusion;

typedef struct Render_shadow {
    metal_camera_parameters camera;
    packed_float4 sun;
    packed_float4 up;
    packed_float4 tracing;
    uint32_t steps;
    uint32_t samples;
    uint32_t has_normals;
    uint32_t seed;
    uint32_t frame;
    packed_float2 soft;
    float fade;
    float grazing;
} Render_shadow;

static_assert(sizeof(Render_occlusion) == 184U && alignof(Render_occlusion) == 4U);
static_assert(sizeof(Filter_occlusion) == 12U && alignof(Filter_occlusion) == 4U);
static_assert(sizeof(Render_shadow) == 236U && alignof(Render_shadow) == 4U);
