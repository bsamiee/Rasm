#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Edge_fold {
    uint32_t strongest;
    uint32_t first;
} Edge_fold;

typedef struct Edge_seeds {
    float threshold;
} Edge_seeds;

typedef struct Edge_response_parameters {
    uint32_t strongest;
    float gain;
} Edge_response_parameters;

typedef struct Lines_parameters {
    float width;
    float floor;
} Lines_parameters;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pixel>
static inline auto edge_folded(const Pixel held, const Pixel response, const bool strongest) -> Pixel {
    return strongest ? metal::max(held, metal::abs(response)) : held + response * response;
}

static inline auto edge_resolved(const float3 folded, const Edge_response_parameters parameters) -> float4 {
    return float4((parameters.strongest != 0U ? folded : metal::fast::sqrt(folded)) * parameters.gain, 1.0F);
}

#endif
