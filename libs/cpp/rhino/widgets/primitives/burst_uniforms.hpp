#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_widget_burst_uniforms {
    simd_float4 color;
    simd_float2 center;
    simd_float2 extent;
    uint32_t seed;
    float progress;
    float point_size;
    float swelling;
    float solid MEANING("Share of the radius drawn at full strength");
} rhino_widget_burst_uniforms;

static_assert(sizeof(rhino_widget_burst_uniforms) == 64U && alignof(rhino_widget_burst_uniforms) == 16U && __builtin_offsetof(rhino_widget_burst_uniforms, solid) == 48U);

#ifndef __METAL_VERSION__
}
#endif
