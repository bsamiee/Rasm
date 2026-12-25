#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../../shading/color.h"
#include "../atmosphere.h"
#include "../simulation/ocean.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_ocean_surface {
    shader_sky_camera camera;
    simd_float3 sizes;
    simd_float3 observer;
    simd_float3 sun;
    simd_float3 water;
    simd_float3 foam;
    simd_float3 absorption;
    simd_float2 breaking;
    float sunlight;
    float foam_coverage;
    float roughness;
    float refractive_index;
    float depth;
    float horizon;
    metal_display_encoding encoding;
} shader_ocean_surface;

static_assert(sizeof(shader_ocean_surface) == 176U && alignof(shader_ocean_surface) == 16U);
