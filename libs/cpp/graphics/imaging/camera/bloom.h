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

typedef struct Glare_source {
    Bright_pass_parameters bright;
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its brightness a source holds back light with");
    shading_color_encoding encoding MEANING("How the picture is stored");
} Glare_source;

typedef struct Glare_join {
    shading_color_encoding source MEANING("How the picture is stored");
    shading_color_encoding destination MEANING("How the result is stored");
    float intensity MEANING("Factor on the light added");
    float core MEANING("Share of the source its spread replaces, 0 where the spread adds to it");
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture the opacity of the spread holds back");
#ifdef __METAL_VERSION__
    auto operator()(float4 base, float4 spread, float3 emitted, float4 tint) const -> float4;
#endif
} Glare_join;

typedef struct Bloom_downsample {
    uint32_t weighted MEANING("1 holds back single bright pixels, which would flicker");
} Bloom_downsample;

typedef struct Bloom_merge {
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wider level in the sum");
    packed_float3 tint;
} Bloom_merge;

typedef struct Ghost_copies {
    int32_t count MEANING("Reflections between pairs of faces");
    float first MEANING("Size of the first image over that of the picture, below 0 upside down");
    float last MEANING("Size of the last image over that of the picture");
    float modulation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its two other colors the coating of each pair takes");
    float shift MEANING("Growth of red against blue in the image, as a share");
} Ghost_copies;

static_assert(sizeof(Bright_pass_parameters) == 8U && alignof(Bright_pass_parameters) == 4U);
static_assert(sizeof(Glare_source) == 16U && alignof(Glare_source) == 4U);
static_assert(sizeof(Glare_join) == 20U && alignof(Glare_join) == 4U);
static_assert(sizeof(Bloom_downsample) == 4U && alignof(Bloom_downsample) == 4U);
static_assert(sizeof(Bloom_merge) == 16U && alignof(Bloom_merge) == 4U);
static_assert(sizeof(Ghost_copies) == 20U && alignof(Ghost_copies) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto Bright_pass_parameters::operator()(const float4 color) const -> float3 {
    const float coverage = color.a > 0.0F && color.a < 1.0F ? color.a : 1.0F;
    return bright_light(color.rgb, threshold * coverage, knee * coverage);
}

inline auto Glare_join::operator()(const float4 base, const float4 spread, const float3 emitted, const float4 tint) const -> float4 {
    const float3 light = tint.rgb * metal::max(spread.rgb, 0.0F) - core * emitted;
    return float4(base.rgb * metal::saturate(1.0F - spread.a * occlusion) + tint.a * intensity * light, base.a);
}
#endif
