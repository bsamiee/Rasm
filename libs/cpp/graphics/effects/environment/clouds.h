#pragma once

#include "../../shading/transport.h"
#include "sky.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_cloud_most_steps = 128, shader_cloud_most_shadow_steps = 64, shader_cloud_noise = 5 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_clouds {
    metal_depth_view view MEANING("Camera with y up, and depth in kilometers");
    simd_float2 base;
    simd_float2 travel;
    float coverage;
    float density;
    float turbulence;
    float reach;
    uint32_t steps PARAMETER("1", 1, shader_cloud_most_steps, "Steps along a ray of view") USUAL(16, 64);
    uint32_t seed;
    float erosion;
    float jitter;
    uint32_t shadow_steps PARAMETER("1", 1, shader_cloud_most_shadow_steps, "Steps toward the sun, and as many away from it") USUAL(4, 16);
    uint32_t octaves;
    simd_float4 profile;
    float scattering_albedo;
    simd_float3 phase;
} shader_clouds;

static_assert(2 * shader_cloud_most_shadow_steps * shader_cloud_noise <= metal_march_most_noise && shader_cloud_most_steps * shader_cloud_noise <= metal_march_most_noise);
static_assert(sizeof(shader_clouds) == 288U && alignof(shader_clouds) == 16U);
