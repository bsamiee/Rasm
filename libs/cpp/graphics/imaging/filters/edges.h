#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/varying.h"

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
    float threshold MEANING("Least difference in light between a line and its surroundings, as a share of white");
    float softness MEANING("Rise in that difference from paper to full ink");
    float coherence MEANING("Reach of the smoothing along a line in line widths, 0 to keep every break");
} Coherent_lines;

static_assert(sizeof(Edge_source_luma_parameters) == 12U && alignof(Edge_source_luma_parameters) == 4U);
static_assert(sizeof(Edge_fold) == 8U && alignof(Edge_fold) == 4U);
static_assert(sizeof(Edge_response_parameters) == 8U && alignof(Edge_response_parameters) == 4U);
static_assert(sizeof(Lines_parameters) == 24U && alignof(Lines_parameters) == 8U);
static_assert(__builtin_offsetof(Lines_parameters, width) == 0U && __builtin_offsetof(Lines_parameters, floor) == 16U);
static_assert(__builtin_offsetof(Lines_parameters, width_by_strength) == 20U);
static_assert(sizeof(Coherent_lines) == 48U && alignof(Coherent_lines) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <typename Pixel>
static inline auto edge_folded(const Pixel held, const Pixel response, const uint strongest) -> Pixel {
    return strongest != 0U ? metal::max(held, metal::abs(response)) : metal::fma(response, response, held);
}

static inline auto edge_resolved(const float3 folded, const Edge_response_parameters parameters) -> float4 {
    return float4((parameters.strongest != 0U ? folded : metal::fast::sqrt(folded)) * parameters.gain, 1.0F);
}

static inline auto stroke_coverage(const float2 offset, const float distance, const float width) -> float {
    const float2 normal = distance > 0.0F ? metal::abs(offset / distance) : float2(1.0F, 0.0F);
    const float major = metal::max(normal.x, normal.y);
    const float minor = metal::min(normal.x, normal.y);
    const auto distribution = [&](const float at) {
        const float span = metal::max(0.5F * (major + minor) - metal::abs(at), 0.0F);
        const float tail = span < minor ? span * span / (2.0F * major * minor) : (span - 0.5F * minor) / major;
        return at < 0.0F ? tail : 1.0F - tail;
    };
    return metal::saturate(distribution(0.5F * width - distance) - distribution(-0.5F * width - distance));
}

#endif
