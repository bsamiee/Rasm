#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effects.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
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

[[stitchable]] half4 wide_gamut_color_space(const float2, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    return map_straight(color, [&](const half3 rgb) {
        const float3 graded = metal::fast::powr(metal::max(float3(rgb), 0.0F), uniforms.params0.x) * uniforms.primary.rgb;
        const float peak = metal::max(metal::max3(graded.r, graded.g, graded.b), 1.0F);
        return graded * ((1.0F + (peak - 1.0F) / (1.0F + uniforms.params0.y * (peak - 1.0F))) / peak);
    });
}

[[stitchable]] half4 primary_cdl_grade(const float2, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    return map_straight(color, [&](const half3 rgb) {
        const float3 graded = metal::fast::powr(metal::max(float3(rgb) * uniforms.primary.rgb + uniforms.secondary.rgb, 0.0F), uniforms.params0.rgb);
        return metal::mix(float3(rec709_luma(graded)), graded, uniforms.params0.w);
    });
}

[[stitchable]] half4 perceptual_color_mixer(const float2, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    return map_straight(color, [&](const half3 source) {
        const auto [target_hue, saturation, luminance, tint] = uniforms.params0;
        const float3 rgb = float3(source);
        const float peak = metal::max3(rgb.r, rgb.g, rgb.b);
        const float chroma = sat(rgb);
        const uint sextant = metal::select(metal::select(2U, 1U, peak == rgb.g), 0U, peak == rgb.r);
        const float hue = (safe_div((rgb.gbr - rgb.brg)[sextant], chroma) + float(2U * sextant)) / 6.0F;
        const float distance = metal::abs(metal::fract(hue - target_hue + 0.5F) - 0.5F);
        const float weight = (1.0F - metal::smoothstep(0.0F, 0.25F, distance)) * metal::saturate(2.0F * chroma);
        const float3 saturated = metal::mix(float3(rec709_luma(rgb)), rgb, 1.0F + saturation * weight);
        return metal::saturate(saturated * (1.0F + luminance * weight) + uniforms.primary.rgb * (tint * weight));
    });
}

[[stitchable]] half4 parametric_curves_lut(const float2, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    return map_straight(color, [&](const half3 rgb) {
        const auto [shadow_lift, gamma, gain, hue_kept] = uniforms.params0;
        const float3 level = metal::saturate(float3(rgb));
        const float3 lifted = metal::saturate(level + shadow_lift * (1.0F - level) * (1.0F - level));
        const float3 curved = metal::saturate(metal::fast::powr(lifted, gamma) * gain);
        return metal::mix(curved, set_lum(float3(rgb), lum(curved)), hue_kept);
    });
}

[[stitchable]] half4 hdr_tone_map(const float2, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    const auto mapped = [&](const float3 light) -> float3 {
        constexpr Tone_curve_parameters channelwise = {.preserve_hue = 0.0F};
        constexpr float white_nits = 203.0F;
        switch (Tone_curve(uniforms.mode)) {
        case Tone_curve::aces:
            return metal::saturate(light * (2.51F * light + 0.03F) / (light * (2.43F * light + 0.59F) + 0.14F));
        case Tone_curve::pbr_neutral:
            return pbr_neutral_applied(metal::max(light, 0.0F));
        case Tone_curve::reinhard:
            return tone_curve_reinhard_applied(light, channelwise);
        case Tone_curve::filmic:
            return tone_curve_hable_applied(metal::max(light, 0.0F), {.statistic = {}, .tone_curve = channelwise, .white = 11.2F, .a = 0.15F, .b = 0.5F, .c = 0.1F, .d = 0.2F, .e = 0.02F, .f = 0.3F});
        case Tone_curve::bt2390:
            return eetf_applied(light, {.source = 1000.0F, .peak = white_nits, .black = 0.0F, .knee_offset = 0.5F, .signal = {.white = white_nits, .peak = white_nits}});
        }
        return light;
    };
    return map_straight(color, [&](const half3 rgb) {
        const float3 light = float3(rgb) * uniforms.params0.x;
        return metal::mix(light, mapped(light), uniforms.params0.y);
    });
}

[[stitchable]] half4 local_tone_clarity(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device rasm_effect_uniforms& uniforms, const int) {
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

[[stitchable]] half4 w3c_composite_blend(const float2 position, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    const float4 source = metal::saturate(uniforms.primary);
    const float coverage = uniforms.mode == blending_mode_code_dissolve ? float(cell_draws(position, uniforms.seed).x < source.a) : source.a;
    return clamp_premultiplied(blend_premultiplied(color, premultiply(half4(float4(source.rgb, coverage))), uniforms.mode));
}

[[stitchable]] half4 false_color_thermal(const float2, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    return map_straight(color, [&](const half3 rgb) {
        constexpr metal::float4x3 palette = metal::float4x3(float3(0.05F, 0.08F, 0.35F), float3(0.10F, 0.55F, 0.78F), float3(0.95F, 0.62F, 0.12F), float3(1.00F, 0.96F, 0.85F));
        const float3 reach = metal::saturate((float(rec709_luma(rgb)) - float3(0.0F, 0.33F, 0.66F)) / float3(0.33F, 0.33F, 0.34F));
        return metal::mix(float3(rgb), palette * (float4(1.0F, reach) - float4(reach, 0.0F)), uniforms.params0.x);
    });
}

[[stitchable]] half4 chroma_key_matte(const float2, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    const auto [tolerance, softness] = uniforms.params0.xy;
    return color * half(metal::smoothstep(tolerance, tolerance + softness, metal::fast::distance(float3(unpremultiply(color).rgb), uniforms.primary.rgb)));
}

[[stitchable]] half4 lens_vignette(const float2 position, const half4 color, const float4 bounds, const device rasm_effect_uniforms& uniforms, const int) {
    const auto [strength, roundness] = uniforms.params0.xy;
    const float spread = 1.0F + 2.2F * metal::length_squared((swiftui_normalized_uv(position, bounds) - 0.5F) * float2(1.0F, roundness));
    return half4(color.rgb * half(metal::mix(1.0F, 1.0F / (spread * spread), strength)), color.a);
}

[[stitchable]] half4 threshold_edge_matte(const float2, const half4 color, const float4, const device rasm_effect_uniforms& uniforms, const int) {
    const auto [threshold, softness] = uniforms.params0.xy;
    const bool contour = uniforms.mode != 0U;
    const float luma = float(rec709_luma(color.rgb));
    const float edge = 2.0F * metal::fast::length(float2(metal::dfdx(luma), metal::dfdy(luma)));
    const half coverage = half(metal::smoothstep(threshold - softness, threshold + softness, contour ? edge : float(rec709_luma(unpremultiply(color).rgb))));
    const half4 foreground = premultiply(half4(metal::saturate(uniforms.primary)));
    return contour ? foreground * coverage : metal::mix(premultiply(half4(metal::saturate(uniforms.secondary))), foreground, coverage) * color.a;
}
