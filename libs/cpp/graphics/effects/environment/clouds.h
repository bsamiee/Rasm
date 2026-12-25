#pragma once

#include "sky.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_clouds {
    shader_sky_camera camera;
    simd_float2 base;
    simd_float2 travel;
    float coverage;
    float density;
    float turbulence;
    float reach;
    uint32_t steps;
    uint32_t seed;
    float erosion;
    float jitter;
    uint32_t shadow_steps;
    uint32_t octaves;
    simd_float4 profile;
    float scattering_albedo;
    simd_float3 phase;
} shader_clouds;

static_assert(sizeof(shader_clouds) == 144U && alignof(shader_clouds) == 16U);
