#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/grading.h"
#include "graphics/shading/color/spaces.h"
#include "selection.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Peak_key {
    packed_float3 luminance;
    float stops MEANING("Stops a peak stands above its surroundings");
    float within MEANING("Stops below the brightest light a peak can still be");
} Peak_key;

typedef struct Chroma_key {
    packed_float3 screen MEANING("Light of the screen behind the subject");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the screen that goes");
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turns of hue around the screen's that go in full");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turns of hue on each side over which the key fades");
    float chroma_onset MEANING("Chroma below which a color stays, as grays do");
    float chroma_full MEANING("Chroma above which the hue alone decides");
    float spill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the screen's color taken out of what it lit");
    float spill_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turns of hue beyond the key that count as lit by the screen");
    float spill_softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turns of hue on each side over which that fades beyond the key");
    packed_float3 luminance;
} Chroma_key;

typedef struct Threshold_matte {
    packed_float4 foreground MEANING("Light where the level passes, premultiplied");
    packed_float4 background MEANING("Light where it does not, premultiplied");
    float threshold;
    float softness MEANING("Level on each side of the threshold over which the two mix");
    packed_float3 luminance;
} Threshold_matte;

static_assert(sizeof(Peak_key) == 20U && alignof(Peak_key) == 4U);
static_assert(sizeof(Chroma_key) == 56U && alignof(Chroma_key) == 4U);
static_assert(sizeof(Threshold_matte) == 52U && alignof(Threshold_matte) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
[[gnu::always_inline]] inline auto chroma_key_applied(const float4 color, const float2, const Chroma_key key) -> float4 {
    constexpr Grading_style_parameters scale{.saturation_scale = 1.4F, .style = grading_style_code_linear, .encoding = {}};
    const float3 weights(key.luminance);
    const float3 screen(key.screen);
    const float3 away = screen - metal::dot(screen, weights);
    const float strongest = metal::max3(metal::abs(screen.r), metal::abs(screen.g), metal::abs(screen.b));
    const auto removed = [&]() __attribute__((always_inline)) {
        const float3 tint = metal::normalize(away);
        const float3 rgb = unpremultiply(color).rgb;
        const float3 hsy = to_hsy(rgb, weights, scale);
        const float turn = hsy.x - hexcone_hue(screen);
        const auto within = [&](const float width, const float softness) { return window_weight(turn - metal::rint(turn), width, softness); };
        const float chroma = key.strength * smooth_edge(key.chroma_onset, key.chroma_full, hsy.y);
        const float spill = key.spill > 0.0F ? key.spill * chroma * within(key.width + key.softness + key.spill_width, key.softness + key.spill_softness) : 0.0F;
        const float3 cleaned = metal::max(rgb - spill * metal::max(metal::dot(rgb - hsy.z, tint), 0.0F) * tint, metal::min(rgb, 0.0F));
        return premultiply(float4(cleaned, color.a), 1.0F - chroma * within(key.width, key.softness));
    };
    return color.a > 0.0F && metal::length(away) > 8.0F * FLT_EPSILON * strongest ? removed() : color;
}

inline auto matted(const Threshold_matte matte, const float level, const float alpha) -> float4 {
    const float share = smooth_edge(matte.threshold - matte.softness, matte.threshold + matte.softness, level);
    return metal::mix(float4(matte.background) * alpha, float4(matte.foreground), share);
}

inline auto threshold_matte_applied(const float4 color, const float2, const Threshold_matte matte) -> float4 {
    return matted(matte, metal::dot(unpremultiply_translucent(color).rgb, float3(matte.luminance)), 1.0F) * color.a;
}
#endif
