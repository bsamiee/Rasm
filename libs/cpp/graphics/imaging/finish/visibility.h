#pragma once

#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Render_occlusion {
    metal_camera_parameters camera;
    packed_float4 style;
    uint32_t steps;
    uint32_t seed;
} Render_occlusion;

typedef struct Render_shadow {
    metal_camera_parameters camera;
    packed_float4 sun;
    packed_float4 up;
    packed_float4 tracing;
    uint32_t steps;
    uint32_t samples;
} Render_shadow;

static_assert(sizeof(Render_occlusion) == 176U && alignof(Render_occlusion) == 4U);
static_assert(sizeof(Render_shadow) == 208U && alignof(Render_shadow) == 4U);
