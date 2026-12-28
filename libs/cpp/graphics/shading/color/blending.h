#pragma once

#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/random/sequences.h"
#include "spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Blending_mode_code : uint32_t {
    blending_mode_code_normal,
    blending_mode_code_multiply,
    blending_mode_code_screen,
    blending_mode_code_overlay,
    blending_mode_code_darken,
    blending_mode_code_lighten,
    blending_mode_code_color_dodge,
    blending_mode_code_color_burn,
    blending_mode_code_hard_light,
    blending_mode_code_soft_light,
    blending_mode_code_difference,
    blending_mode_code_exclusion,
    blending_mode_code_hue,
    blending_mode_code_saturation,
    blending_mode_code_color,
    blending_mode_code_luminosity,
    blending_mode_code_add,
    blending_mode_code_subtract,
    blending_mode_code_divide,
    blending_mode_code_linear_light,
    blending_mode_code_dissolve,
    blending_mode_code_linear_burn,
    blending_mode_code_darker_color,
    blending_mode_code_lighter_color,
    blending_mode_code_vivid_light,
    blending_mode_code_pin_light,
    blending_mode_code_hard_mix
} Blending_mode_code;

typedef enum __attribute__((enum_extensibility(closed))) Blending_space_code : uint32_t {
    blending_space_code_scene_linear,
    blending_space_code_logarithmic,
    blending_space_code_display,
    blending_space_code_signal
} Blending_space_code;

typedef enum __attribute__((enum_extensibility(closed))) Pixel_alpha_composition_mode_code : uint32_t {
    pixel_alpha_composition_mode_code_src_over,
    pixel_alpha_composition_mode_code_src,
    pixel_alpha_composition_mode_code_src_atop,
    pixel_alpha_composition_mode_code_src_in,
    pixel_alpha_composition_mode_code_src_out,
    pixel_alpha_composition_mode_code_dest,
    pixel_alpha_composition_mode_code_dest_atop,
    pixel_alpha_composition_mode_code_dest_over,
    pixel_alpha_composition_mode_code_dest_in,
    pixel_alpha_composition_mode_code_dest_out,
    pixel_alpha_composition_mode_code_clear,
    pixel_alpha_composition_mode_code_xor,
    pixel_alpha_composition_mode_code_plus,
    pixel_alpha_composition_mode_code_light
} Pixel_alpha_composition_mode_code;

typedef struct Blending_parameters {
    Blending_mode_code mode;
    Blending_space_code space;
    float white;
    float grey;
    float latitude;
    packed_float3 luminance;
} Blending_parameters;

static_assert(sizeof(Blending_parameters) == 32U && alignof(Blending_parameters) == 4U);

#ifdef __METAL_VERSION__

static inline auto channel_range(const float3 color) -> float2 { return float2(metal::min3(color.r, color.g, color.b), metal::max3(color.r, color.g, color.b)); }

static inline auto chroma(const float3 color) -> float {
    const float2 range = channel_range(color);
    return range.y - range.x;
}

template <typename T>
static inline auto attenuated(const T light, const T share) -> T {
    return metal::select(light * share, T(0.0F), share == 0.0F);
}

template <typename T>
static inline auto crossfaded(const T from, const T to, const float share) -> T {
    return metal::select(attenuated(from, T(1.0F - share)) + attenuated(to, T(share)), from, from == to);
}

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
[[gnu::always_inline]] static inline auto blend(const Blending_mode_code mode, const Laws laws, const float3 backdrop, const float3 source) -> float3 {
    switch (mode) {
    case blending_mode_code_normal:
    case blending_mode_code_dissolve:
        return source;
    case blending_mode_code_multiply:
        return backdrop * source;
    case blending_mode_code_screen:
        return laws.screen(backdrop, source);
    case blending_mode_code_overlay:
        return laws.hard_light(source, backdrop);
    case blending_mode_code_darken:
        return metal::min(backdrop, source);
    case blending_mode_code_lighten:
        return metal::max(backdrop, source);
    case blending_mode_code_color_dodge:
        return laws.color_dodge(backdrop, source);
    case blending_mode_code_color_burn:
        return laws.color_burn(backdrop, source);
    case blending_mode_code_hard_light:
        return laws.hard_light(backdrop, source);
    case blending_mode_code_soft_light:
        return laws.soft_light(backdrop, source);
    case blending_mode_code_difference:
        return metal::abs(backdrop - source);
    case blending_mode_code_exclusion:
        return laws.exclusion(backdrop, source);
    case blending_mode_code_hue:
        return laws.toned(source, backdrop, backdrop);
    case blending_mode_code_saturation:
        return laws.toned(backdrop, source, backdrop);
    case blending_mode_code_color:
        return laws.toned(source, source, backdrop);
    case blending_mode_code_luminosity:
        return laws.toned(backdrop, backdrop, source);
    case blending_mode_code_add:
        return backdrop + source;
    case blending_mode_code_subtract:
        return backdrop - source;
    case blending_mode_code_divide:
        return safe_div(backdrop, source, backdrop);
    case blending_mode_code_linear_light:
        return laws.linear_light(backdrop, source);
    case blending_mode_code_linear_burn:
        return backdrop + source - 1.0F;
    case blending_mode_code_darker_color:
        return laws.level(source) < laws.level(backdrop) ? source : backdrop;
    case blending_mode_code_lighter_color:
        return laws.level(source) > laws.level(backdrop) ? source : backdrop;
    case blending_mode_code_vivid_light:
        return laws.vivid_light(backdrop, source);
    case blending_mode_code_pin_light:
        return laws.pin_light(backdrop, source);
    case blending_mode_code_hard_mix:
        return metal::step(float3(1.0F), backdrop + source);
    }
}

static inline auto signal_blending(const Blending_mode_code mode, const float white = 1.0F) -> Blending_parameters { return {.mode = mode, .space = blending_space_code_signal, .white = white}; }

template <bool Encode>
static inline auto working_level(const Blending_parameters blending, const float3 level) -> float3 {
    switch (blending.space) {
    case blending_space_code_scene_linear:
    case blending_space_code_signal:
        return level;
    case blending_space_code_logarithmic: {
        const float range = metal::max(metal::exp2(blending.latitude) - 2.0F, 0x1p-10F);
        const float slope = range / blending.grey;
        const float octaves = 2.0F * metal::log2(1.0F + range);
        const float3 magnitude = metal::abs(level);
        return metal::copysign(Encode ? metal::log2(1.0F + magnitude * slope) / octaves : (metal::exp2(magnitude * octaves) - 1.0F) / slope, level);
    }
    case blending_space_code_display:
        return Encode ? srgb_encoded(level) : srgb_decoded(level);
    }
}

static inline auto blend(const Blending_parameters blending, const float3 backdrop, const float3 source) -> float3 {
    constexpr float brightest = 0x1p48F;
    const auto entered = [&](const float3 light) { return working_level<true>(blending, metal::clamp(light / blending.white, -brightest, brightest)); };
    const float3 under = entered(backdrop);
    const float3 over = entered(source);
    const float3 joined = blending.space == blending_space_code_scene_linear ? blend(blending.mode, Light_laws{blending.grey, float3(blending.luminance)}, under, over)
                                                                             : blend(blending.mode, Signal_laws{}, under, over);
    return blending.white * working_level<false>(blending, joined);
}

static inline auto replaces(const Blending_mode_code mode) -> bool { return mode == blending_mode_code_normal || mode == blending_mode_code_dissolve; }

// --- [COMPOSITING]

template <typename T>
static inline auto source_over(const metal::vec<T, 4> backdrop, const metal::vec<T, 4> source) -> metal::vec<T, 4> {
    return source.a == T(1) ? source : metal::fma(backdrop, metal::vec<T, 4>(T(1) - source.a), source);
}

static inline auto blended_emission(const Blending_parameters blending, const float4 backdrop, const Light_layer layer) -> float3 {
    const auto mixed = [&] {
        const float3 overlap = layer.coverage * blend(blending, unpremultiply(backdrop).rgb, layer.matter().emission);
        return backdrop.a == 1.0F ? overlap : metal::fma(float3(backdrop.a), overlap, (1.0F - backdrop.a) * layer.emission);
    };
    return replaces(blending.mode) || backdrop.a <= 0.0F || layer.coverage <= 0.0F ? layer.emission : mixed();
}

static inline auto composite(const Blending_parameters blending, const Pixel_alpha_composition_mode_code mode, const float4 backdrop, const Light_layer layer, const float share) -> float4 {
    const auto lit = [&] {
        return replaces(blending.mode) ? backdrop.rgb + attenuated(layer.emission, float3(share)) : crossfaded(backdrop.rgb, blend(blending, backdrop.rgb, layer.emission), share);
    };
    const auto matted = [&] {
        constexpr ulong codes = (0b11'01UL << (4U * pixel_alpha_composition_mode_code_src_over))
                                | (0b00'01UL << (4U * pixel_alpha_composition_mode_code_src))
                                | (0b11'10UL << (4U * pixel_alpha_composition_mode_code_src_atop))
                                | (0b00'10UL << (4U * pixel_alpha_composition_mode_code_src_in))
                                | (0b00'11UL << (4U * pixel_alpha_composition_mode_code_src_out))
                                | (0b01'00UL << (4U * pixel_alpha_composition_mode_code_dest))
                                | (0b10'11UL << (4U * pixel_alpha_composition_mode_code_dest_atop))
                                | (0b01'11UL << (4U * pixel_alpha_composition_mode_code_dest_over))
                                | (0b10'00UL << (4U * pixel_alpha_composition_mode_code_dest_in))
                                | (0b11'00UL << (4U * pixel_alpha_composition_mode_code_dest_out))
                                | (0b00'00UL << (4U * pixel_alpha_composition_mode_code_clear))
                                | (0b11'11UL << (4U * pixel_alpha_composition_mode_code_xor))
                                | (0b01'01UL << (4U * pixel_alpha_composition_mode_code_plus));
        const Light_layer over = layer.weighted(share);
        const auto factor = [&](const uint slot, const float covered, const float4 bare) {
            const uint code = uint(codes >> (4U * uint(mode) + slot)) & 3U;
            return metal::select(float4(float(code & 1U)), metal::select(float4(covered), bare, bool4(code & 1U)), bool4(code > 1U));
        };
        const float4 source(blended_emission(blending, backdrop, layer), 1.0F - layer.transmission.a);
        const float4 total = attenuated(source, share * factor(0U, backdrop.a, float4(1.0F - backdrop.a))) + attenuated(backdrop, factor(2U, over.coverage, over.transmission));
        return float4(total.rgb, metal::min(total.a, 1.0F));
    };
    return mode == pixel_alpha_composition_mode_code_light ? float4(lit(), backdrop.a) : matted();
}

template <typename Threshold>
static inline auto composite(
    const Blending_parameters blending, const Pixel_alpha_composition_mode_code mode, const float4 backdrop, const Light_layer layer, const float share, const Threshold threshold) -> float4 {
    const bool dissolves = blending.mode == blending_mode_code_dissolve;
    return composite(blending, mode, backdrop, dissolves ? layer.weighted(share).dissolved(threshold()) : layer, dissolves ? 1.0F : share);
}

// --- [DISSOLVE]

static inline auto dissolve_threshold(const uint2 pixel, const uint seed) -> float { return sample_sequence(pixel, 0U, seed)(0U).square.x; }
#endif
