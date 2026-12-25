#pragma once

#include "domain.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_boundary {
    Relief_domain domain MEANING("Tile the edge repeats over. A side holds at most 16,384 texels where it is periodic and 32,767 elsewhere");
    float level PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Coverage at the edge") USUAL(0.5F, 0.5F);
    uint32_t channel MEANING("Channel of the mask");
} Relief_boundary;

typedef struct Relief_profile {
    float start PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance from the edge at which the curve begins, negative inside") USUAL(-0.05F, 0.05F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance the curve spans") USUAL(0.0005F, 0.05F);
    float rise PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Height at a curve value of 1") USUAL(-0.02F, 0.02F);
    uint32_t entries MEANING("Texels of the curve");
} Relief_profile;

static_assert(sizeof(Relief_boundary) == 24U && alignof(Relief_boundary) == 4U);
static_assert(sizeof(Relief_profile) == 16U && alignof(Relief_profile) == 4U);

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

static inline auto profile_height(const metal_table_texture curve, const Relief_profile profile, const float distance) -> float {
    return profile.rise * ramp_sample(curve, 0U, profile.entries, 0.0F, metal::saturate((distance - profile.start) / profile.width)).r;
}

#endif
