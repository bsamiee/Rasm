#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Peak_key {
    Light_weights light;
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

typedef enum __attribute__((enum_extensibility(closed))) imaging_screen_key_limit : uint32_t { imaging_screen_key_limit_backings = 4U } imaging_screen_key_limit;

typedef struct imaging_screen_key {
    metal_table_texture plate MEANING("The backing alone, lit as it is in the shot, at any size. None keys by the colors below");
    metal_table_texture ground MEANING("Light the new ground throws on the subject, as a blurred picture of it gives, at any size. None takes the light below");
    metal_table_texture core MEANING("Where everything is subject whatever its color, in red");
    metal_table_texture holdout MEANING("Where nothing is, in red, as for a rig beyond the edge of the screen");
    packed_float3 backings MEANING("Light of up to four backings. A pixel is keyed by the one it holds most of")[imaging_screen_key_limit_backings];
    uint32_t count;
    packed_float3 light MEANING("Light the new ground throws on the subject, the same everywhere");
    float balance PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Where the backing's own channel starts to stand out, from the lesser of the other two at 0 to the greater at 1. 0 lets more of the backing through glass and smoke, 1 keeps yellows and cyans "
        "whole");
    float subject PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the backing up to which a pixel is all subject") USUAL(0.0F, 0.2F);
    float backing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the backing from which a pixel is nothing else") USUAL(0.8F, 1.0F);
    float spill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the backing's light taken off the subject, which gets as much of the new ground's in its place");
} imaging_screen_key;

typedef struct Threshold_matte {
    packed_float4 foreground MEANING("Light where the level passes, premultiplied");
    packed_float4 background MEANING("Light where it does not, premultiplied");
    float threshold;
    float softness MEANING("Level on each side of the threshold over which the two mix");
    packed_float3 luminance;
} Threshold_matte;

static_assert(sizeof(Peak_key) == 20U && alignof(Peak_key) == 4U);
static_assert(sizeof(Chroma_key) == 56U && alignof(Chroma_key) == 4U);
static_assert(sizeof(imaging_screen_key) == 112U && alignof(imaging_screen_key) == 8U && __builtin_offsetof(imaging_screen_key, count) == 80U);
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

template <typename Backing>
[[gnu::always_inline]] inline auto screen_keyed(const float4 color, const imaging_screen_key key, const Backing backing, const float3 thrown, const float core, const float holdout) -> float4 {
    struct Backed {
        float3 light;
        float share;
    };

    const float3 rgb = unpremultiply(color).rgb;
    const Backed most = fold(Steps<imaging_screen_key_limit_backings>(key.count), Backed{float3(0.0F), 0.0F}, [&](const uint index, const Backed held) {
        const float3 light = backing(index);
        const uint3 order = channel_order(light);
        const auto standing = [&](const float3 seen) {
            const float2 others(seen[order.y], seen[order.z]);
            return seen[order.x] - metal::mix(metal::min(others.x, others.y), metal::max(others.x, others.y), key.balance);
        };
        const float whole = standing(light);
        const float share = whole > 0.0F ? standing(rgb) / whole : 0.0F;
        return share > held.share ? Backed{light, share} : held;
    });
    const float through = linearstep(key.subject, metal::max(key.backing, key.subject + FLT_EPSILON), most.share) * (1.0F - core);
    const float received = metal::max(most.share - through, 0.0F);
    const float taken = through + received * metal::max(key.spill, through);
    const float3 left = metal::max(rgb - taken * most.light, metal::min(rgb, 0.0F)) + key.spill * received * (1.0F - through) * thrown;
    return (1.0F - holdout) * float4(association(color.a) * left, color.a * (1.0F - through));
}

[[gnu::always_inline]] inline auto screen_key_applied(const float4 color, const Step_site site, const imaging_screen_key key) -> float4 {
    const float2 share = site.point / site.extent;
    const auto read = [&](const metal_table_texture picture, const float3 absent) { return metal::is_null_texture(picture) ? absent : bilinear(picture, share * float2(texture_extent(picture))).rgb; };
    const bool plated = !metal::is_null_texture(key.plate);
    const float3 plate = read(key.plate, float3(0.0F));
    const imaging_screen_key keyed = plated ? with<&imaging_screen_key::count>(key, 1U) : key;
    const auto backing = [&](const uint index) { return plated ? plate : float3(key.backings[index]); };
    return screen_keyed(color, keyed, backing, read(key.ground, float3(key.light)), metal::saturate(read(key.core, float3(0.0F)).r), metal::saturate(read(key.holdout, float3(0.0F)).r));
}

inline auto matted(const Threshold_matte matte, const float level, const float alpha) -> float4 {
    const float share = smooth_edge(matte.threshold - matte.softness, matte.threshold + matte.softness, level);
    return metal::mix(float4(matte.background) * alpha, float4(matte.foreground), share);
}

inline auto threshold_matte_applied(const float4 color, const float2, const Threshold_matte matte) -> float4 { return matted(matte, luminance(color, float3(matte.luminance)), 1.0F) * color.a; }
#endif
