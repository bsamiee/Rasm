#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#endif

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_luminance_sampling {
    simd_uint2 grid MEANING("Columns and rows of the places read. A picture of the same size is read pixel by pixel, a larger one at four places of each cell");
    metal_pixel_encoding pixels MEANING("How its colors are stored");
} effect_luminance_sampling;

typedef struct effect_luminance_sum {
#ifdef __METAL_VERSION__
    metal::atomic_float light;
    metal::atomic_float weight;
#else
    float light MEANING("Rec.709 luminance over every place read, each weighed by its opacity");
    float weight MEANING("Opacity over every place read");
#endif
} effect_luminance_sum;

static_assert(sizeof(effect_luminance_sampling) == 16U && alignof(effect_luminance_sampling) == 8U);
static_assert(sizeof(effect_luminance_sum) == 8U && alignof(effect_luminance_sum) == 4U);
