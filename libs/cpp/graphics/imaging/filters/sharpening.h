#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Adaptive_sharpen_parameters {
    Light_weights light MEANING("Shares of the channels in the light whose contrast sets the gain");
    float amount;
    float radius MEANING("Pixels to the neighbors compared");
    float onset MEANING("Contrast at which the gain starts to fall");
    float ceiling MEANING("Contrast that stays as it is");
} Adaptive_sharpen_parameters;

static_assert(sizeof(Adaptive_sharpen_parameters) == 28U && alignof(Adaptive_sharpen_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Read>
[[gnu::always_inline]] static inline auto sharpened_detail(const float4 center, const Adaptive_sharpen_parameters settings, const Read read) -> float4 {
    struct Ring {
        float3 low;
        float3 high;
        float3 detail;
    };

    const auto sharpened = [&] {
        constexpr float2 isotropic(0.2F, 0.05F);
        const float3 rgb = unpremultiply(center).rgb;
        const auto straight = [&](const float2 offset) __attribute__((always_inline)) {
            const float4 tap = read(offset);
            return metal::mix(rgb, unpremultiply(tap).rgb, metal::saturate(tap.a / center.a));
        };
        const auto ring = [&](const float2 first) {
            const metal::float4x3 taps(straight(first), straight(-first), straight(float2(-first.y, first.x)), straight(float2(first.y, -first.x)));
            const float3 low = metal::min(metal::min(taps[0], taps[1]), metal::min(taps[2], taps[3]));
            const float3 high = metal::max(metal::max(taps[0], taps[1]), metal::max(taps[2], taps[3]));
            return Ring{metal::min(rgb, low), metal::max(rgb, high), 4.0F * rgb - taps * float4(1.0F)};
        };
        const Ring cross = ring(float2(settings.radius, 0.0F));
        const Ring corners = ring(float2(settings.radius));
        const float3 low = 0.5F * (cross.low + metal::min(cross.low, corners.low));
        const float3 high = 0.5F * (cross.high + metal::max(cross.high, corners.high));
        const float contrast = settings.light(high - low) / metal::max(1.0F, metal::abs(settings.light(rgb)));
        const float gain = settings.amount * (settings.ceiling > settings.onset ? 1.0F - metal::smoothstep(settings.onset, settings.ceiling, contrast) : float(contrast <= settings.onset));
        return float4(center.a * metal::clamp(rgb + gain * (isotropic.x * cross.detail + isotropic.y * corners.detail), low, high), center.a);
    };
    return center.a > 0.0F && settings.amount != 0.0F && settings.radius > 0.0F ? sharpened() : center;
}
#endif
