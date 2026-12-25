#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/filter.h"
#include "graphics/shading/primitives.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Match_apply {
    float strength;
    float tone;
    float color;
    float neutral_protection;
    float skin_protection;
} Match_apply;

static_assert(sizeof(Match_apply) == 20U && alignof(Match_apply) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float match_skin_hue = 0.74F;

static inline auto match_strength(const Match_apply settings) -> float2 { return settings.strength * float2(settings.tone, settings.color); }

static inline auto match_freedom(const Match_apply settings, const float lightness, const float3 polar) -> float2 {
    const auto band = [](const float value, const float4 bounds) { return smootherstep(bounds.x, bounds.y, value) * (1.0F - smootherstep(bounds.z, bounds.w, value)); };
    const float extreme = 1.0F - band(lightness, float4(0.0F, 0.14F, 0.86F, 1.0F));
    const float neutral = settings.neutral_protection * metal::max(0.90F * gaussian_weight(polar.y * polar.y, 0.032F * M_SQRT1_2_F), 0.85F * extreme);
    const float skin =
        settings.skin_protection * gaussian_weight(polar.z * polar.z, 0.38F) * band(polar.y, float4(0.016F, 0.042F, 0.115F, 0.175F)) * band(lightness, float4(0.16F, 0.30F, 0.84F, 0.94F));
    return float2((1.0F - neutral) * (1.0F - 0.82F * skin), skin);
}
#endif
