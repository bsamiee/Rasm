#pragma once

#include "graphics/imaging/masks/keying.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { line_profile_taps = 64, line_trace_taps = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Edge_source_luma_parameters {
    packed_float3 luminance;
} Edge_source_luma_parameters;

typedef struct Edge_fold {
    uint32_t strongest;
    uint32_t first;
} Edge_fold;

typedef struct Edge_response_parameters {
    uint32_t strongest;
    float gain;
} Edge_response_parameters;

typedef struct Lines_parameters {
    metal_varying_parameters width;
    float floor;
    float width_by_strength;
} Lines_parameters;

typedef struct Coherent_lines {
    packed_float4 ink;
    packed_float4 paper;
    float width MEANING("Width of a line in texels");
    float threshold MEANING("Least difference in light between a line of that width and its surroundings, as a share of white");
    float softness MEANING("Rise in that difference from paper to full ink");
    float coherence MEANING("Reach of the smoothing each way along a line in line widths, 0 to keep every break");
    float fill PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light below which the paper fills with ink, 0 for lines alone") USUAL(0.0F, 0.5F);
} Coherent_lines;

typedef struct Edge_matte {
    Threshold_matte matte MEANING("Slope of light at which a texel counts as an edge, where 1 is black to white within the reach, and its two colors");
    float reach MEANING("Width each way over which the slope is measured, 0 for none");
} Edge_matte;

static_assert(sizeof(Edge_source_luma_parameters) == 12U && alignof(Edge_source_luma_parameters) == 4U);
static_assert(sizeof(Edge_fold) == 8U && alignof(Edge_fold) == 4U);
static_assert(sizeof(Edge_response_parameters) == 8U && alignof(Edge_response_parameters) == 4U);
static_assert(sizeof(Lines_parameters) == 24U && alignof(Lines_parameters) == 8U);
static_assert(sizeof(Coherent_lines) == 52U && alignof(Coherent_lines) == 4U);
static_assert(sizeof(Edge_matte) == 56U && alignof(Edge_matte) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Pixel>
static inline auto edge_folded(const Pixel held, const Pixel response, const uint strongest) -> Pixel {
    return strongest != 0U ? metal::max(held, metal::abs(response)) : metal::fma(response, response, held);
}

static inline auto edge_resolved(const float3 folded, const Edge_response_parameters parameters) -> float4 {
    return float4((parameters.strongest != 0U ? folded : metal::fast::sqrt(folded)) * parameters.gain, 1.0F);
}

template <typename Read>
[[gnu::always_inline]] inline auto edge_matted(const Read read, const float2 at, const Edge_matte edge) -> float4 {
    const auto slope = [&]() __attribute__((always_inline)) {
        const auto level = [&](const float2 point) __attribute__((always_inline)) { return metal::dot(unpremultiply_translucent(read(point)).rgb, float3(edge.matte.luminance)); };
        const auto across = [&](const float2 axis) __attribute__((always_inline)) { return level(at + edge.reach * axis) - level(at - edge.reach * axis); };
        const float down = across(float2(1.0F, 1.0F));
        const float up = across(float2(1.0F, -1.0F));
        return metal::length(10.0F * float2(across(float2(1.0F, 0.0F)), across(float2(0.0F, 1.0F))) + 3.0F * float2(down + up, down - up)) / 16.0F;
    };
    return matted(edge.matte, edge.reach > 0.0F ? slope() : 0.0F, read(at).a);
}

static inline auto stroke_coverage(const float2 across, const float distance, const float width) -> float {
    const float length = metal::length(across);
    const float2 pixel = length > 0.0F ? metal::abs(across / length) : float2(1.0F, 0.0F);
    const auto passed = [&](const float bound) { return trapezoid_cdf(bound - distance + 0.5F * (pixel.x + pixel.y), pixel); };
    return metal::saturate(passed(0.5F * width) - passed(-0.5F * width));
}

#endif
