#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/parameter.h"
#include "../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shader_working_space : uint32_t {
    shader_working_space_signal,
    shader_working_space_linear,
    shader_working_space_logarithmic,
    shader_working_space_scene
} shader_working_space;

typedef struct shader_color_view {
    shader_working_space space MEANING("Numbers the steps read: as stored, as light, as the logarithm of light, or as light the picture stores without a curve");
    float share MEANING("Share of the change that shows, mixed in those numbers");
} shader_color_view;

typedef struct shader_clarity {
    simd_float4 tone;
    float radius;
    float amount;
    float spatial_sigma;
    float range_sigma;
} shader_clarity;

static_assert(sizeof(shader_color_view) == 8U && alignof(shader_color_view) == 4U);
static_assert(sizeof(shader_clarity) == 32U && alignof(shader_clarity) == 16U);
