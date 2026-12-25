#pragma once

#ifdef __METAL_VERSION__
#include "procedural.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define GRADIENT_CONSTANT constexpr constant
#else
#define GRADIENT_CONSTANT static const
#endif

GRADIENT_CONSTANT float metal_gradient_scale_one = 0.25F;
GRADIENT_CONSTANT float metal_gradient_scale_two = 0.6616F;
GRADIENT_CONSTANT float metal_gradient_scale_three = 0.982F;
GRADIENT_CONSTANT float metal_gradient_scale_four = 0.8344F;

GRADIENT_CONSTANT float metal_largest_slope_one = 8.0F;
GRADIENT_CONSTANT float metal_largest_slope_two = 3.0F;
GRADIENT_CONSTANT float metal_largest_slope_three = 2.0F;
GRADIENT_CONSTANT float metal_largest_slope_four = 3.0F;

#undef GRADIENT_CONSTANT
