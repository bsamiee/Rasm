#pragma once

#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/random/sequences.h"
#include "spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shading_blend_mode : uint32_t {
    shading_blend_mode_normal,
    shading_blend_mode_multiply,
    shading_blend_mode_screen,
    shading_blend_mode_overlay,
    shading_blend_mode_darken,
    shading_blend_mode_lighten,
    shading_blend_mode_color_dodge,
    shading_blend_mode_color_burn,
    shading_blend_mode_hard_light,
    shading_blend_mode_soft_light,
    shading_blend_mode_difference,
    shading_blend_mode_exclusion,
    shading_blend_mode_hue,
    shading_blend_mode_saturation,
    shading_blend_mode_color,
    shading_blend_mode_luminosity,
    shading_blend_mode_add,
    shading_blend_mode_subtract,
    shading_blend_mode_divide,
    shading_blend_mode_linear_light,
    shading_blend_mode_dissolve,
    shading_blend_mode_linear_burn,
    shading_blend_mode_darker_color,
    shading_blend_mode_lighter_color,
    shading_blend_mode_vivid_light,
    shading_blend_mode_pin_light,
    shading_blend_mode_hard_mix
} shading_blend_mode;

typedef enum __attribute__((enum_extensibility(closed))) shading_blend_space : uint32_t {
    shading_blend_space_scene_linear,
    shading_blend_space_logarithmic,
    shading_blend_space_display,
    shading_blend_space_signal
} shading_blend_space;

typedef enum __attribute__((enum_extensibility(closed))) shading_blend_operator : uint32_t {
    shading_blend_operator_source_over,
    shading_blend_operator_source,
    shading_blend_operator_source_atop,
    shading_blend_operator_source_in,
    shading_blend_operator_source_out,
    shading_blend_operator_destination,
    shading_blend_operator_destination_atop,
    shading_blend_operator_destination_over,
    shading_blend_operator_destination_in,
    shading_blend_operator_destination_out,
    shading_blend_operator_clear,
    shading_blend_operator_xor,
    shading_blend_operator_plus,
    shading_blend_operator_light
} shading_blend_operator;

typedef struct shading_blend_settings {
    shading_blend_mode mode;
    shading_blend_space space;
    float white;
    float grey;
    float latitude;
    packed_float3 luminance;
} shading_blend_settings;

static_assert(sizeof(shading_blend_settings) == 32U && alignof(shading_blend_settings) == 4U);

#ifdef __METAL_VERSION__

template <typename T>
static inline auto attenuated(const T light, const T share) -> T {
    return metal::select(light * share, T(0.0F), share == 0.0F);
}

template <typename T>
static inline auto crossfaded(const T from, const T to, const float share) -> T {
    return metal::select(attenuated(from, T(1.0F - share)) + attenuated(to, T(share)), from, from == to);
}

struct Light_layer {
    float3 emission;
    float4 transmission;
    float coverage;

    auto weighted(const float share) const -> Light_layer { return {attenuated(emission, float3(share)), metal::mix(float4(1.0F), transmission, share), coverage * share}; }

    auto matter() const -> Light_layer { return coverage > 0.0F ? Light_layer{emission / coverage, metal::max(1.0F - (1.0F - transmission) / coverage, 0.0F), 1.0F} : *this; }

    auto dissolved(const float threshold) const -> Light_layer {
        const auto bare = [&] { return coverage > 0.0F ? Light_layer{float3(0.0F), metal::min(transmission / (1.0F - coverage), 1.0F), 0.0F} : *this; };
        return threshold < coverage ? matter() : bare();
    }

    auto over(const Light_layer behind) const -> Light_layer {
        return {emission + attenuated(behind.emission, transmission.rgb), transmission * behind.transmission, metal::fma(1.0F - coverage, behind.coverage, coverage)};
    }

    auto packed() const -> float4 { return float4(emission, 1.0F - transmission.a); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

static inline auto packed_layer(const float4 premultiplied) -> Light_layer { return {premultiplied.rgb, float4(1.0F - premultiplied.a), premultiplied.a}; }

static inline auto lit_over(const float4 base, const float3 light) -> float4 { return float4(base.rgb + light, metal::max(base.a, metal::saturate(channel_range(light).y))); }

// --- [MODES]

template <typename Laws>
static inline auto blend(const shading_blend_mode mode, const Laws& laws, const float3 backdrop, const float3 source) -> float3 {
    switch (mode) {
    case shading_blend_mode_normal:
    case shading_blend_mode_dissolve:
        return source;
    case shading_blend_mode_multiply:
        return backdrop * source;
    case shading_blend_mode_screen:
        return laws.screen(backdrop, source);
    case shading_blend_mode_overlay:
        return laws.hard_light(source, backdrop);
    case shading_blend_mode_darken:
        return metal::min(backdrop, source);
    case shading_blend_mode_lighten:
        return metal::max(backdrop, source);
    case shading_blend_mode_color_dodge:
        return laws.color_dodge(backdrop, source);
    case shading_blend_mode_color_burn:
        return laws.color_burn(backdrop, source);
    case shading_blend_mode_hard_light:
        return laws.hard_light(backdrop, source);
    case shading_blend_mode_soft_light:
        return laws.soft_light(backdrop, source);
    case shading_blend_mode_difference:
        return metal::abs(backdrop - source);
    case shading_blend_mode_exclusion:
        return laws.exclusion(backdrop, source);
    case shading_blend_mode_hue:
        return laws.toned(source, backdrop, backdrop);
    case shading_blend_mode_saturation:
        return laws.toned(backdrop, source, backdrop);
    case shading_blend_mode_color:
        return laws.toned(source, source, backdrop);
    case shading_blend_mode_luminosity:
        return laws.toned(backdrop, backdrop, source);
    case shading_blend_mode_add:
        return backdrop + source;
    case shading_blend_mode_subtract:
        return backdrop - source;
    case shading_blend_mode_divide:
        return safe_div(backdrop, source, backdrop);
    case shading_blend_mode_linear_light:
        return laws.linear_light(backdrop, source);
    case shading_blend_mode_linear_burn:
        return backdrop + source - 1.0F;
    case shading_blend_mode_darker_color:
        return laws.level(source) < laws.level(backdrop) ? source : backdrop;
    case shading_blend_mode_lighter_color:
        return laws.level(source) > laws.level(backdrop) ? source : backdrop;
    case shading_blend_mode_vivid_light:
        return laws.vivid_light(backdrop, source);
    case shading_blend_mode_pin_light:
        return laws.pin_light(backdrop, source);
    case shading_blend_mode_hard_mix:
        return metal::step(float3(1.0F), backdrop + source);
    }
}

static inline auto signal_blending(const shading_blend_mode mode, const float white = 1.0F) -> shading_blend_settings { return {.mode = mode, .space = shading_blend_space_signal, .white = white}; }

static inline auto blend(const shading_blend_settings blending, const float3 backdrop, const float3 source) -> float3 {
    struct Signal_laws {
        auto level(const float3 color) const -> float { return color.r + color.g + color.b; }

        auto screen(const float3 backdrop, const float3 source) const -> float3 { return metal::fma(1.0F - backdrop, source, backdrop); }

        auto hard_light(const float3 backdrop, const float3 source) const -> float3 { return metal::select(screen(backdrop, 2.0F * source - 1.0F), 2.0F * backdrop * source, source <= 0.5F); }

        auto soft_light(const float3 backdrop, const float3 source) const -> float3 {
            const float3 lifted = metal::select(metal::sqrt(metal::max(backdrop, 0.0F)), ((16.0F * backdrop - 12.0F) * backdrop + 4.0F) * backdrop, backdrop <= 0.25F);
            const float3 slope = 2.0F * source - 1.0F;
            return backdrop + metal::select(slope * (lifted - backdrop), slope * backdrop * (1.0F - backdrop), source <= 0.5F);
        }

        auto quotient(const float3 part, const float3 room) const -> float3 {
            return metal::select(metal::max(part, metal::min(safe_div(part, metal::max(room, 0.0F), float3(1.0F)), 1.0F)), part, part <= 0.0F);
        }

        auto color_dodge(const float3 backdrop, const float3 source) const -> float3 { return quotient(backdrop, 1.0F - source); }

        auto color_burn(const float3 backdrop, const float3 source) const -> float3 { return 1.0F - quotient(1.0F - backdrop, source); }

        auto exclusion(const float3 backdrop, const float3 source) const -> float3 { return backdrop + source - 2.0F * backdrop * source; }

        auto linear_light(const float3 backdrop, const float3 source) const -> float3 { return backdrop + 2.0F * source - 1.0F; }

        auto vivid_light(const float3 backdrop, const float3 source) const -> float3 {
            return metal::select(color_dodge(backdrop, 2.0F * source - 1.0F), color_burn(backdrop, 2.0F * source), source <= 0.5F);
        }

        auto pin_light(const float3 backdrop, const float3 source) const -> float3 {
            return metal::select(metal::max(backdrop, 2.0F * source - 1.0F), metal::min(backdrop, 2.0F * source), source <= 0.5F);
        }

        auto toned(const float3 hue, const float3 purity, const float3 light) const -> float3 {
            constexpr float3 weights(0.3F, 0.59F, 0.11F);
            const float2 range = channel_range(hue);
            const float3 saturated = chroma(purity) * linearstep(float3(range.x), float3(range.y), hue);
            const float luminosity = metal::dot(light, weights);
            const float3 shifted = saturated + (luminosity - metal::dot(saturated, weights));
            const float2 reach = channel_range(shifted);
            const float kept = metal::min3(1.0F, safe_div(luminosity, luminosity - reach.x, 1.0F), safe_div(1.0F - luminosity, reach.y - luminosity, 1.0F));
            return luminosity == metal::saturate(luminosity) ? metal::mix(float3(luminosity), shifted, kept) : shifted;
        }
    };

    struct Light_laws {
        float grey;
        float3 luminance;

        auto level(const float3 light) const -> float { return metal::dot(light, luminance); }

        auto squared(const float3 light) const -> float3 { return light * (2.0F + metal::abs(light)); }

        auto rooted(const float3 square) const -> float3 {
            const float3 finite = metal::clamp(square, -FLT_MAX, FLT_MAX);
            return finite / (1.0F + metal::sqrt(1.0F + metal::abs(finite)));
        }

        auto screen(const float3 backdrop, const float3 source) const -> float3 { return rooted(squared(backdrop) + squared(source)); }

        auto exposed(const float3 backdrop, const float3 gain) const -> float3 { return 0.5F * rooted(attenuated(gain * gain, squared(2.0F * backdrop))); }

        auto hard_light(const float3 backdrop, const float3 source) const -> float3 {
            const float3 dim = grey / metal::max(source, grey);
            return metal::select(backdrop * (2.0F - dim) + (source - grey) * (1.0F - dim), backdrop * (source / grey), source <= grey);
        }

        auto soft_light(const float3 backdrop, const float3 source) const -> float3 { return exposed(backdrop, metal::exp2(1.0F - 2.0F * grey / (metal::max(source, 0.0F) + grey))); }

        auto color_dodge(const float3 backdrop, const float3 source) const -> float3 { return exposed(backdrop, 1.0F + metal::max(source, 0.0F) / grey); }

        auto color_burn(const float3 backdrop, const float3 source) const -> float3 { return exposed(backdrop, metal::max(source, 0.0F)); }

        auto exclusion(const float3 backdrop, const float3 source) const -> float3 {
            const float3 total = backdrop + source;
            const float3 shared = metal::max(safe_div(2.0F * backdrop * source, total), 0.0F);
            return total - 2.0F * shared * (shared / (shared + grey));
        }

        auto linear_light(const float3 backdrop, const float3 source) const -> float3 { return backdrop + source - grey; }

        auto vivid_light(const float3 backdrop, const float3 source) const -> float3 { return exposed(backdrop, metal::max(source, 0.0F) / grey); }

        auto pin_light(const float3 backdrop, const float3 source) const -> float3 {
            const auto dark = source < grey;
            return metal::select(metal::max(backdrop, source - grey), metal::min(backdrop, grey * source / metal::select(float3(1.0F), grey - source, dark)), dark);
        }

        auto toned(const float3 hue, const float3 purity, const float3 light) const -> float3 {
            const auto share = [&](const float3 color) { return safe_div(color, float3(level(color)), float3(1.0F)); };
            const float3 tint = share(hue);
            const float limit = metal::max(safe_div(1.0F, 1.0F - channel_range(tint).x, 1.0F), 1.0F);
            return level(light) * (1.0F + metal::min(safe_div(chroma(share(purity)), chroma(tint)), limit) * (tint - 1.0F));
        }
    };

    constexpr float brightest = 0x1p48F;
    const auto curved = [&](const float3 level, const bool encodes) -> float3 {
        switch (blending.space) {
        case shading_blend_space_scene_linear:
        case shading_blend_space_signal:
            return level;
        case shading_blend_space_logarithmic: {
            const float range = metal::max(metal::exp2(blending.latitude) - 2.0F, 0x1p-10F);
            const float slope = range / blending.grey;
            const float octaves = 2.0F * metal::log2(1.0F + range);
            const float3 magnitude = metal::abs(level);
            return metal::copysign(encodes ? metal::log2(1.0F + magnitude * slope) / octaves : (metal::exp2(magnitude * octaves) - 1.0F) / slope, level);
        }
        case shading_blend_space_display:
            return encodes ? srgb_encoded(level) : srgb_decoded(level);
        }
    };
    const auto entered = [&](const float3 light) { return curved(metal::clamp(light / blending.white, -brightest, brightest), true); };
    const float3 under = entered(backdrop);
    const float3 over = entered(source);
    const float3 joined = blending.space == shading_blend_space_scene_linear ? blend(blending.mode, Light_laws{blending.grey, float3(blending.luminance)}, under, over)
                                                                             : blend(blending.mode, Signal_laws{}, under, over);
    return blending.white * curved(joined, false);
}

static inline auto replaces(const shading_blend_mode mode) -> bool { return mode == shading_blend_mode_normal || mode == shading_blend_mode_dissolve; }

// --- [COMPOSITING]

template <typename T>
static inline auto source_over(const metal::vec<T, 4> backdrop, const metal::vec<T, 4> source) -> metal::vec<T, 4> {
    return source.a == T(1) ? source : metal::fma(backdrop, metal::vec<T, 4>(T(1) - source.a), source);
}

static inline auto blended_emission(const shading_blend_settings blending, const float4 backdrop, const Light_layer layer) -> float3 {
    const auto mixed = [&] {
        const float3 overlap = layer.coverage * blend(blending, unpremultiply(backdrop).rgb, layer.matter().emission);
        return backdrop.a == 1.0F ? overlap : metal::fma(float3(backdrop.a), overlap, (1.0F - backdrop.a) * layer.emission);
    };
    return replaces(blending.mode) || backdrop.a <= 0.0F || layer.coverage <= 0.0F ? layer.emission : mixed();
}

static inline auto composite(const shading_blend_settings blending, const shading_blend_operator mode, const float4 backdrop, const Light_layer layer, const float share) -> float4 {
    const auto lit = [&] {
        return replaces(blending.mode) ? backdrop.rgb + attenuated(layer.emission, float3(share)) : crossfaded(backdrop.rgb, blend(blending, backdrop.rgb, layer.emission), share);
    };
    const auto matted = [&] {
        constexpr ulong codes = (0b11'01UL << (4U * shading_blend_operator_source_over))
                                | (0b00'01UL << (4U * shading_blend_operator_source))
                                | (0b11'10UL << (4U * shading_blend_operator_source_atop))
                                | (0b00'10UL << (4U * shading_blend_operator_source_in))
                                | (0b00'11UL << (4U * shading_blend_operator_source_out))
                                | (0b01'00UL << (4U * shading_blend_operator_destination))
                                | (0b10'11UL << (4U * shading_blend_operator_destination_atop))
                                | (0b01'11UL << (4U * shading_blend_operator_destination_over))
                                | (0b10'00UL << (4U * shading_blend_operator_destination_in))
                                | (0b11'00UL << (4U * shading_blend_operator_destination_out))
                                | (0b00'00UL << (4U * shading_blend_operator_clear))
                                | (0b11'11UL << (4U * shading_blend_operator_xor))
                                | (0b01'01UL << (4U * shading_blend_operator_plus));
        const Light_layer over = layer.weighted(share);
        const auto factor = [&](const uint slot, const float covered, const float4 bare) {
            const uint code = uint(codes >> (4U * uint(mode) + slot)) & 3U;
            return metal::select(float4(float(code & 1U)), metal::select(float4(covered), bare, bool4(code & 1U)), bool4(code > 1U));
        };
        const float4 source(blended_emission(blending, backdrop, layer), 1.0F - layer.transmission.a);
        const float4 total = attenuated(source, share * factor(0U, backdrop.a, float4(1.0F - backdrop.a))) + attenuated(backdrop, factor(2U, over.coverage, over.transmission));
        return float4(total.rgb, metal::min(total.a, 1.0F));
    };
    return mode == shading_blend_operator_light ? float4(lit(), backdrop.a) : matted();
}

template <typename Threshold>
static inline auto composite(const shading_blend_settings blending, const shading_blend_operator mode, const float4 backdrop, const Light_layer layer, const float share, const Threshold& threshold)
    -> float4 {
    const bool dissolves = blending.mode == shading_blend_mode_dissolve;
    return composite(blending, mode, backdrop, dissolves ? layer.weighted(share).dissolved(threshold()) : layer, dissolves ? 1.0F : share);
}

// --- [DISSOLVE]

static inline auto dissolve_threshold(const uint2 pixel, const uint seed) -> float { return sample_sequence(pixel, 0U, seed)(0U).square.x; }
#endif
