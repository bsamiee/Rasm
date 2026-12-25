#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { region_constant_numbers, region_constant_labels };

#ifdef __METAL_VERSION__
constant uint region_numbers [[function_constant(region_constant_numbers)]];
constant uint region_labels [[function_constant(region_constant_labels)]];

struct Region_mask {
    metal::texture2d<float, metal::access::read> numbers;
    metal::texture2d<uint, metal::access::read> labels;

    auto operator()(const int2 at) const -> uint { return region_labels != 0U ? clamped(labels, at).r : region_numbers != 0U ? uint(clamped(numbers, at).r) : 0U; }
};
#endif
