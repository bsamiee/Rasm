#pragma once

#include "graphics/imaging/optics/maps.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Bloom_downsample {
    uint32_t weighted;
} Bloom_downsample;

typedef struct Bloom_merge {
    float fine;
    float coarse;
} Bloom_merge;

typedef struct Ghost_copies {
    int32_t pass;
    int32_t iterations;
    float modulation;
} Ghost_copies;

typedef struct Spread_veiling_parameters {
    float degrees_per_pixel;
    Spread_block block;
} Spread_veiling_parameters;

typedef struct Bright_pass_parameters {
    float threshold;
    float knee;
} Bright_pass_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto bright_pass_applied(const float3 color, const Bright_pass_parameters parameters) -> float3 {
    const float peak = metal::max3(color.r, color.g, color.b);
    const float passed = soft_knee(peak, parameters.threshold, metal::min(parameters.knee, parameters.threshold));
    return peak > 0.0F && passed > 0.0F ? color * (metal::isinf(peak) ? 1.0F : passed / peak) : float3(0.0F);
}
#endif
