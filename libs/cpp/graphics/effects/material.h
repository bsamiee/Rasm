#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_finish_light {
    simd_float4 direction;
    simd_float4 color;
} shader_finish_light;

static_assert(sizeof(shader_finish_light) == 32U && alignof(shader_finish_light) == 16U);
