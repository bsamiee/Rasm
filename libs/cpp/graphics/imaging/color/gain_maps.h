#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(tone) imaging_gain_map {
    packed_float3 least MEANING("Stops from the standard picture to the alternate one where the map holds 0");
    packed_float3 greatest MEANING("Stops where it holds 1");
    packed_float3 gamma MEANING("Power on the share between both, as the map stores it");
    packed_float3 standard_offset MEANING("Light added to the standard picture before its stops are taken, which keeps black finite");
    packed_float3 alternate_offset MEANING("The same for the alternate picture");
    packed_float3 luminance MEANING("Shares of red, green and blue in the light that one gain for all of them is taken from. 0 for a gain of each");
    float weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Way from the standard picture to the alternate one, by what the display can show now");
    uint32_t applied MEANING("1 to turn the standard picture into the alternate one by its map, 0 to measure the map from both");

#ifdef __METAL_VERSION__
    auto measured(const float4 standard, const float4 alternate) const -> float4 {
        const float3 shares(luminance);
        const auto stops = [&](const float4 color, const float3 offset) {
            const float3 rgb = color.a > 0.0F ? unpremultiply(color).rgb : float3(0.0F);
            return metal::log2(metal::max((metal::any(shares != 0.0F) ? float3(metal::dot(rgb, shares)) : rgb) + offset, FLT_MIN));
        };
        const float3 gain = stops(alternate, alternate_offset) - stops(standard, standard_offset);
        return float4(metal::powr(metal::saturate(safe_div(gain - float3(least), float3(greatest) - float3(least))), float3(gamma)), 1.0F);
    }

    auto shown(const float4 standard, const float4 stored) const -> float4 {
        const auto lit = [&] {
            const float3 code = unpremultiply(stored).rgb;
            const float3 share = metal::powr(metal::saturate(metal::any(float3(luminance) != 0.0F) ? float3(code.r) : code), 1.0F / float3(gamma));
            const float3 offset = metal::mix(float3(standard_offset), float3(alternate_offset), weight);
            const float coverage = association(standard.a);
            const float3 light = metal::fma(standard.rgb + coverage * float3(standard_offset), metal::exp2(weight * metal::mix(float3(least), float3(greatest), share)), -coverage * offset);
            return metal::mix(standard, float4(light, standard.a), metal::saturate(stored.a));
        };
        return weight > 0.0F && standard.a > 0.0F ? lit() : standard;
    }
#endif
} imaging_gain_map;

static_assert(sizeof(imaging_gain_map) == 80U && alignof(imaging_gain_map) == 4U);
