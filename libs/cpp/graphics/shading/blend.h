#pragma once

#ifdef __METAL_VERSION__
#include "color.h"
#include "primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NONSEPARABLE]

static inline auto lum(const float3 color) -> float { return metal::dot(color, float3(0.3F, 0.59F, 0.11F)); }

static inline auto sat(const float3 color) -> float { return metal::max3(color.r, color.g, color.b) - metal::min3(color.r, color.g, color.b); }

static inline auto set_sat(const float3 color, const float saturation) -> float3 {
    const float range = sat(color);
    return range > 0.0F ? (color - metal::min3(color.r, color.g, color.b)) * (saturation / range) : float3(0.0F);
}

static inline auto clip_color(const float3 shifted, const float level) -> float3 {
    const float least = metal::min3(shifted.r, shifted.g, shifted.b);
    const float most = metal::max3(shifted.r, shifted.g, shifted.b);
    const float2 lower = least < 0.0F ? float2(level, level - least) : float2(1.0F);
    const float2 upper = most > 1.0F ? float2(1.0F - level, most - level) : float2(1.0F);
    const float2 reach = upper.x * lower.y < lower.x * upper.y ? upper : lower;
    return metal::mix(float3(level), shifted, reach.x / reach.y);
}

static inline auto set_lum(const float3 color, const float level) -> float3 {
    const float3 shifted = color + (level - lum(color));
    return level >= 0.0F && level <= 1.0F ? clip_color(shifted, level) : shifted;
}

// --- [SEPARABLE]

template <typename T, int N>
static inline auto premul_screen(const metal::vec<T, N> backdrop, const metal::vec<T, N> source) -> metal::vec<T, N> {
    return metal::fma(metal::vec<T, N>(T(1)) - backdrop, source, backdrop);
}

static inline auto hard_light(const float3 backdrop, const float3 source) -> float3 { return metal::select(premul_screen(backdrop, 2.0F * source - 1.0F), 2.0F * backdrop * source, source <= 0.5F); }

static inline auto soft_light(const float3 backdrop, const float3 source) -> float3 {
    const float3 darkened = metal::select(metal::fast::sqrt(backdrop), ((16.0F * backdrop - 12.0F) * backdrop + 4.0F) * backdrop, backdrop <= 0.25F);
    const float3 slope = 2.0F * source - 1.0F;
    return backdrop + metal::select(slope * (darkened - backdrop), slope * backdrop * (1.0F - backdrop), source <= 0.5F);
}

static inline auto color_dodge(const float3 backdrop, const float3 source) -> float3 {
    return metal::select(metal::select(metal::min(float3(1.0F), backdrop / (1.0F - source)), float3(1.0F), source >= 1.0F), float3(0.0F), backdrop == 0.0F);
}

static inline auto color_burn(const float3 backdrop, const float3 source) -> float3 {
    return metal::select(metal::select(1.0F - metal::min(float3(1.0F), (1.0F - backdrop) / source), float3(0.0F), source <= 0.0F), float3(1.0F), backdrop >= 1.0F);
}

// --- [MODES]

[[gnu::always_inline]] static inline auto blend(const Blending_mode_code mode, const float3 backdrop, const float3 source) -> float3 {
    switch (mode) {
    case blending_mode_code_normal:
    case blending_mode_code_dissolve:
        return source;
    case blending_mode_code_multiply:
        return backdrop * source;
    case blending_mode_code_screen:
        return premul_screen(backdrop, source);
    case blending_mode_code_overlay:
        return hard_light(source, backdrop);
    case blending_mode_code_darken:
        return metal::min(backdrop, source);
    case blending_mode_code_lighten:
        return metal::max(backdrop, source);
    case blending_mode_code_color_dodge:
        return color_dodge(backdrop, source);
    case blending_mode_code_color_burn:
        return color_burn(backdrop, source);
    case blending_mode_code_hard_light:
        return hard_light(backdrop, source);
    case blending_mode_code_soft_light:
        return soft_light(backdrop, source);
    case blending_mode_code_difference:
        return metal::abs(backdrop - source);
    case blending_mode_code_exclusion:
        return backdrop + source - 2.0F * backdrop * source;
    case blending_mode_code_hue:
        return set_lum(set_sat(source, sat(backdrop)), lum(backdrop));
    case blending_mode_code_saturation:
        return set_lum(set_sat(backdrop, sat(source)), lum(backdrop));
    case blending_mode_code_color:
        return set_lum(source, lum(backdrop));
    case blending_mode_code_luminosity:
        return set_lum(backdrop, lum(source));
    case blending_mode_code_add:
        return backdrop + source;
    case blending_mode_code_subtract:
        return backdrop - source;
    case blending_mode_code_divide:
        return metal::select(backdrop / source, backdrop, source == 0.0F);
    case blending_mode_code_linear_light:
        return backdrop + 2.0F * source - 1.0F;
    case blending_mode_code_linear_burn:
        return backdrop + source - 1.0F;
    case blending_mode_code_darker_color:
        return metal::dot(source, float3(1.0F)) < metal::dot(backdrop, float3(1.0F)) ? source : backdrop;
    case blending_mode_code_lighter_color:
        return metal::dot(source, float3(1.0F)) > metal::dot(backdrop, float3(1.0F)) ? source : backdrop;
    case blending_mode_code_vivid_light:
        return metal::select(color_dodge(backdrop, 2.0F * source - 1.0F), color_burn(backdrop, 2.0F * source), source <= 0.5F);
    case blending_mode_code_pin_light:
        return metal::select(metal::max(backdrop, 2.0F * source - 1.0F), metal::min(backdrop, 2.0F * source), source <= 0.5F);
    case blending_mode_code_hard_mix:
        return metal::step(float3(1.0F), backdrop + source);
    }
}

// --- [COMPOSITION]

template <typename T>
static inline auto blend_normal_premul(const metal::vec<T, 4> backdrop, const metal::vec<T, 4> source) -> metal::vec<T, 4> {
    return metal::fma(backdrop, metal::vec<T, 4>(T(1) - source.a), source);
}

template <typename T>
static inline auto blend_premultiplied(const metal::vec<T, 4> backdrop, const metal::vec<T, 4> source, const Blending_mode_code mode) -> metal::vec<T, 4> {
    const auto mixed = [&] {
        const float3 back = float3(backdrop.rgb) / float(backdrop.a);
        const float3 front = float3(source.rgb) / float(source.a);
        const float3 overlap = blend(mode, back, front);
        const float4 under = float4(backdrop);
        const float4 over = float4(source);
        const float3 rgb = under.rgb * (1.0F - over.a) + over.rgb * (1.0F - under.a) + overlap * (under.a * over.a);
        return metal::vec<T, 4>(metal::vec<T, 3>(rgb), T(metal::fma(1.0F - over.a, under.a, over.a)));
    };
    return mode == blending_mode_code_screen                                                                                    ? premul_screen(backdrop, source)
           : mode == blending_mode_code_normal || mode == blending_mode_code_dissolve || backdrop.a == T(0) || source.a == T(0) ? blend_normal_premul(backdrop, source)
                                                                                                                                : mixed();
}

static inline auto porter_duff_factors(const Pixel_alpha_composition_mode_code mode, const float source, const float backdrop) -> float2 {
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
    const uint op = mode <= pixel_alpha_composition_mode_code_plus ? uint(mode) : uint(pixel_alpha_composition_mode_code_clear);
    const uint2 code = (uint2(uint(codes >> (4U * op))) >> uint2(0U, 2U)) & 3U;
    const float2 covered = metal::select(float2(0.0F), float2(backdrop, source), code > 1U);
    return metal::select(covered, 1.0F - covered, bool2(code & 1U));
}

#endif
