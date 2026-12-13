#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/effects.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Tone_curve : uint {
    aces,
    pbr_neutral,
    reinhard,
    filmic,
    bt2390,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto display_curve(const float3 rgb, const bool decode) -> float3 {
    return exponent_applied(rgb, {.mon_curve = 1U, .mirror = 1U, .pass_thru = 0U, .forward = uint(decode), .power = packed_float3(2.4F), .offset = packed_float3(0.055F)});
}

[[stitchable]] half4 wide_gamut_color_space(const float2, const half4 color, const float4, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    return map_straight(color, [&](const half3 rgb) {
        const float3 input = float3(rgb);
        const float3 graded = metal::copysign(metal::powr(metal::abs(input), uniforms.params0.x), input) * uniforms.primary.rgb;
        const float peak = metal::max(metal::max3(graded.r, graded.g, graded.b), 1.0F);
        const float compression = uniforms.params0.y;
        const float threshold = 1.0F - 0.35F * compression;
        const float3 mapped =
            compression > 0.0F ? gamut_compression_applied(graded, {.threshold = packed_float3(threshold), .scale = packed_float3(1.0F - threshold), .power = 2.0F, .inverted = 0U}) : graded;
        return mapped * ((1.0F + (peak - 1.0F) / (1.0F + compression * (peak - 1.0F))) / peak);
    });
}

[[stitchable]] half4 primary_cdl_grade(const float2, const half4 color, const float4, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    return map_straight(color, [&](const half3 rgb) {
        return cdl_applied(float3(rgb),
            {.forward = 1U,
                .clamps = 0U,
                .slope = packed_float3(uniforms.primary.rgb),
                .offset = packed_float3(uniforms.secondary.rgb),
                .power = packed_float3(uniforms.params0.rgb),
                .saturation = uniforms.params0.w,
                .luma = packed_float3(0.2126F, 0.7152F, 0.0722F)});
    });
}

[[stitchable]] half4 perceptual_color_mixer(const float2, const half4 color, const float4, const device void* const ptr, const int size, const half4 arg_primary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    return map_straight(color, [&](const half3 source) {
        const auto [target_hue, saturation, luminance, tint] = uniforms.params0;
        const bool encoded = uniforms.flags == 0U;
        const float3 linear = encoded ? display_curve(float3(source), true) : float3(source);
        const float3 lab = rgb_to_oklab(linear);
        const float3 cylindrical = polar_lab(lab, target_hue * math_tau);
        const float weight = (1.0F - metal::smoothstep(0.0F, M_PI_2_F, metal::abs(cylindrical.z))) * metal::smoothstep(0.005F, 0.2F, cylindrical.y);
        const float3 adjusted = lab * float3(1.0F + luminance * weight, float2(1.0F + saturation * weight));
        const float3 selected = encoded ? display_curve(primary.rgb, true) : primary.rgb;
        const float3 mixed = metal::mix(adjusted, rgb_to_oklab(selected), tint * weight * primary.a);
        return encoded ? display_curve(oklab_to_rgb(mixed), false) : oklab_to_rgb(mixed);
    });
}

[[stitchable]] half4 parametric_curves_lut(const float2, const half4 color, const float4, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    return map_straight(color, [&](const half3 rgb) {
        const auto [shadow_lift, gamma, gain, hue_kept] = uniforms.params0;
        const float3 level = metal::saturate(float3(rgb));
        const float3 lifted = metal::saturate(level + shadow_lift * (1.0F - level) * (1.0F - level));
        const float3 curved = metal::saturate(metal::powr(lifted, gamma) * gain);
        return metal::mix(curved, set_lum(float3(rgb), lum(curved)), hue_kept);
    });
}

[[stitchable]] half4 hdr_tone_map(const float2, const half4 color, const float4, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto mapped = [&](const float3 light) -> float3 {
        constexpr Tone_curve_parameters channelwise = {.preserve_hue = 0.0F};
        constexpr float white_nits = 203.0F;
        const Tone_curve curve = Tone_curve(uniforms.mode);
        return curve == Tone_curve::aces          ? aces_fitted_applied(metal::max(light, 0.0F))
               : curve == Tone_curve::pbr_neutral ? pbr_neutral_applied(metal::max(light, 0.0F))
               : curve == Tone_curve::reinhard    ? tone_curve_reinhard_applied(light, channelwise)
               : curve == Tone_curve::filmic
                   ? tone_curve_hable_applied(metal::max(light, 0.0F), {.statistic = {}, .tone_curve = channelwise, .white = 11.2F, .a = 0.15F, .b = 0.5F, .c = 0.1F, .d = 0.2F, .e = 0.02F, .f = 0.3F})
               : curve == Tone_curve::bt2390 ? eetf_applied(light, {.source = 1000.0F, .peak = white_nits, .black = 0.0F, .knee_offset = 0.5F, .signal = {.white = white_nits, .peak = white_nits}})
                                             : light;
    };
    return map_straight(color, [&](const half3 rgb) {
        const bool encoded = uniforms.flags == 0U;
        const float3 light = (encoded ? display_curve(float3(rgb), true) : float3(rgb)) * uniforms.params0.x;
        const float3 mapped_light = metal::mix(light, mapped(light), uniforms.params0.y);
        return encoded ? display_curve(mapped_light, false) : mapped_light;
    });
}

[[stitchable]] half4 local_tone_clarity(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto clarified = [&](const auto... axis) {
        const auto [radius, clarity] = uniforms.params0.xy;
        const float strength = clarity * (1.0F - metal::abs(2.0F * float(rec709_luma(unpremultiply(center).rgb)) - 1.0F));
        const float3 surround = (... + (float3(tap(radius * axis).rgb) + float3(tap(-radius * axis).rgb))) / float(2U * sizeof...(axis));
        return clamp_premultiplied(half4(half3(metal::mix(surround, float3(center.rgb), 1.0F + strength)), center.a));
    };
    return center.a > 0.0H ? clarified(float2(1.0F, 0.0F), float2(0.0F, 1.0F), float2(M_SQRT1_2_F), float2(M_SQRT1_2_F, -M_SQRT1_2_F)) : center;
}

[[stitchable]] half4 w3c_composite_blend(const float2 position, const half4 color, const float4, const device void* const ptr, const int size, const half4 arg_primary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 source = float4(primary.rgb, metal::saturate(primary.a));
    const float coverage = uniforms.mode == blending_mode_code_dissolve ? float(cell_draws(position, uniforms.seed).x < source.a) : source.a;
    return blend_premultiplied(color, premultiply(half4(float4(source.rgb, coverage))), uniforms.mode);
}

[[stitchable]] half4 false_color_thermal(const float2, const half4 color, const float4, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    return map_straight(color, [&](const half3 rgb) {
        constexpr metal::float4x3 palette = metal::float4x3(float3(0.05F, 0.08F, 0.35F), float3(0.10F, 0.55F, 0.78F), float3(0.95F, 0.62F, 0.12F), float3(1.00F, 0.96F, 0.85F));
        const float3 reach = metal::saturate((float(rec709_luma(rgb)) - float3(0.0F, 0.33F, 0.66F)) / float3(0.33F, 0.33F, 0.34F));
        return metal::mix(float3(rgb), palette * (float4(1.0F, reach) - float4(reach, 0.0F)), uniforms.params0.x);
    });
}

[[stitchable]] half4 chroma_key_matte(const float2, const half4 color, const float4, const device void* const ptr, const int size, const half4 arg_primary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const auto [tolerance, softness] = uniforms.params0.xy;
    return color * half(metal::smoothstep(tolerance, tolerance + softness, metal::distance(float3(unpremultiply(color).rgb), primary.rgb)));
}

[[stitchable]] half4 lens_vignette(const float2 position, const half4 color, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [strength, roundness] = uniforms.params0.xy;
    const float falloff = relative_illumination(1.0F, 2.2F * metal::length_squared((swiftui_normalized_uv(position, bounds) - 0.5F) * float2(1.0F, roundness)));
    return half4(color.rgb * half(metal::mix(1.0F, falloff, strength)), color.a);
}

[[stitchable]] half4 threshold_edge_matte(const float2, const half4 color, const float4, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const auto [threshold, softness] = uniforms.params0.xy;
    const bool contour = uniforms.mode != 0U;
    const float luma = float(rec709_luma(color.rgb));
    const float edge = 2.0F * metal::length(float2(metal::dfdx(luma), metal::dfdy(luma)));
    const half coverage = half(metal::smoothstep(threshold - softness, threshold + softness, contour ? edge : float(rec709_luma(unpremultiply(color).rgb))));
    const half4 foreground = premultiply(half4(metal::saturate(primary)));
    return contour ? foreground * coverage : metal::mix(premultiply(half4(metal::saturate(secondary))), foreground, coverage) * color.a;
}
