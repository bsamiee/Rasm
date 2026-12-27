#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#if __STDC_HOSTED__ && __has_include(<simd/vector_types.h>)
#include <simd/vector_types.h>
#endif
#endif

#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_finish_light {
    simd_float4 direction;
    simd_float4 color;
} shader_finish_light;

typedef struct shader_world_texture {
    simd_float4 origin;
    float tile;
    float sharpness;
    float rotation;
    float variation;
    uint32_t seed;
    float rotation_variation;
    float blend_exponent;
    float normal_strength;
} shader_world_texture;

static_assert(sizeof(shader_finish_light) == 32U && alignof(shader_finish_light) == 16U);
static_assert(sizeof(shader_world_texture) == 48U && alignof(shader_world_texture) == 16U);
