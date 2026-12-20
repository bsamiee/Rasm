#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Render_occlusion {
    metal_camera_parameters camera;
    packed_float4 style;
    uint32_t steps;
    uint32_t seed;
    uint32_t has_normals;
    uint32_t reserved;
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
} Render_shadow;

static_assert(sizeof(Render_occlusion) == 184U && alignof(Render_occlusion) == 4U);
static_assert(sizeof(Filter_occlusion) == 12U && alignof(Filter_occlusion) == 4U);
static_assert(sizeof(Render_shadow) == 216U && alignof(Render_shadow) == 4U);

#ifdef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto covered_position(const float4 world) -> bool { return world.w > 0.0F && present(world.xyz); }
#endif
