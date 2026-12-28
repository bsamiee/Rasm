#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Bright_pass_parameters {
    float threshold MEANING("Light at which a highlight starts to spread");
    float knee MEANING("Light around the threshold over which it eases in");
#ifdef __METAL_VERSION__
    auto operator()(float4 color) const -> float3;
#endif
} Bright_pass_parameters;

typedef struct Bloom_downsample {
    uint32_t weighted MEANING("1 holds back single bright pixels, which would flicker");
} Bloom_downsample;

typedef struct SUBJECT(light) Bloom_merge {
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wider level in the sum");
    packed_float3 tint;
} Bloom_merge;

static_assert(sizeof(Bright_pass_parameters) == 8U && alignof(Bright_pass_parameters) == 4U);
static_assert(sizeof(Bloom_downsample) == 4U && alignof(Bloom_downsample) == 4U);
static_assert(sizeof(Bloom_merge) == 16U && alignof(Bloom_merge) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto Bright_pass_parameters::operator()(const float4 color) const -> float3 {
    const float coverage = color.a > 0.0F && color.a < 1.0F ? color.a : 1.0F;
    return bright_light(color.rgb, threshold * coverage, knee * coverage);
}
#endif
