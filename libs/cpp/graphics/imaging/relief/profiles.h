#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "domain.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_boundary {
    Relief_domain domain MEANING("Tile the edge repeats over. A side holds at most 16,384 texels where it is periodic and 32,767 elsewhere");
    float level PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Coverage at the edge") USUAL(0.5F, 0.5F);
    uint32_t channel MEANING("Channel of the mask");
} Relief_boundary;

static_assert(sizeof(Relief_boundary) == 24U && alignof(Relief_boundary) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

static inline auto edge_distance(const float2 site, const float inset, const float2 fall, const float sense, const float2 texel_size) -> float4 {
    constexpr float half_texel = 0.5F;
    const float2 outward = metal::any(fall != 0.0F) ? metal::normalize(fall) : sense * metal::normalize(site);
    const float2 along = float2(-outward.y, outward.x) * texel_size;
    const float2 offset = (site - inset * outward) * texel_size;
    const float lateral = metal::dot(offset, along) / metal::length_squared(along);
    const float held = metal::clamp(lateral, -half_texel, half_texel);
    const float2 reach = offset - held * along;
    const float2 facing = held == lateral ? metal::normalize(outward / texel_size) : sense * safe_normalize(reach);
    return float4(sense * metal::length(reach), facing, 1.0F);
}

#endif
