#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/compute/color/composite.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/swiftui.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr constant metal::float4x3 thermal_palette = metal::float4x3(float3(0.05F, 0.08F, 0.35F), float3(0.10F, 0.55F, 0.78F), float3(0.95F, 0.62F, 0.12F), float3(1.00F, 0.96F, 0.85F));

inline auto smooth_curve(const float3 x, const float3 curve) -> float3 {
    const auto [shadow_lift, mid_gamma, highlight_gain] = curve;
    const float3 s = metal::saturate(x);
    const float3 lifted = metal::saturate(s + shadow_lift * (1.0F - s) * (1.0F - s));
    return metal::saturate(metal::powr(metal::max(lifted, 1e-4F), mid_gamma) * highlight_gain);
}

inline auto aces_filmic(const float3 x) -> float3 { return metal::saturate(x * (2.51F * x + 0.03F) / (x * (2.43F * x + 0.59F) + 0.14F)); }

inline auto pbr_neutral_tonemap(const float3 color) -> float3 {
    constexpr float start_compression = 0.8F - 0.04F;
    constexpr float desaturation = 0.15F;
    constexpr float d = 1.0F - start_compression;
    const float3 lit = metal::max(color, 0.0F);
    const float toe = metal::min(metal::min3(lit.r, lit.g, lit.b), 0.08F);
    const float3 c = lit - (toe - 6.25F * toe * toe);
    const float peak = metal::max(metal::max3(c.r, c.g, c.b), start_compression);
    const float new_peak = 1.0F - d * d / (peak + d - start_compression);
    const float g = 1.0F - 1.0F / (desaturation * (peak - new_peak) + 1.0F);
    return metal::mix(c * (new_peak / peak), float3(new_peak), g);
}

} // namespace

[[stitchable]] half4 wide_gamut_color_space(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 straight = swiftui_unpremul(current_color);
    const half3 c = metal::powr(metal::max(straight.rgb, 0.0H), half(uniforms.params0.x)) * half3(uniforms.primary.rgb);
    const half peak = metal::max(metal::max3(c.r, c.g, c.b), 1.0H);
    const half compressed = 1.0H + (peak - 1.0H) / (1.0H + half(uniforms.params0.y) * (peak - 1.0H));
    return metal::select(current_color, premul_safe(half4(c * (compressed / peak), straight.a)), bool4(straight.a > 0.0H));
}

[[stitchable]] half4 primary_cdl_grade(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 straight = swiftui_unpremul(current_color);
    const float3 sloped = float3(straight.rgb) * uniforms.primary.rgb + uniforms.secondary.rgb;
    const float3 cdl = metal::powr(metal::max(sloped, 0.0F), metal::max(uniforms.params0.rgb, 0.2F));
    const float luma = metal::dot(cdl, color_rec709_luma);
    const float3 graded = metal::mix(float3(luma), cdl, uniforms.params0.w);
    return metal::select(current_color, premul_safe(half4(half3(graded), straight.a)), bool4(straight.a > 0.0H));
}

[[stitchable]] half4 perceptual_color_mixer(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 source = swiftui_unpremul(current_color);
    const float3 straight = float3(source.rgb);
    const float max_c = metal::max3(straight.r, straight.g, straight.b);
    const float delta = sat(straight);
    const float3 sextant = safe_div(straight.gbr - straight.brg, float3(delta)) + float3(0.0F, 2.0F, 4.0F);
    const float hue = metal::select(metal::select(sextant.z, sextant.y, max_c == straight.g), sextant.x, max_c == straight.r) / 6.0F;
    const float hue_dist = metal::abs(metal::fract(hue - uniforms.params0.x + 0.5F) - 0.5F);
    const float weight = (1.0F - metal::smoothstep(0.0F, 0.25F, hue_dist)) * metal::saturate(delta * 2.0F);
    const float luma = metal::dot(straight, color_rec709_luma);
    const float3 saturated = metal::mix(float3(luma), straight, 1.0F + uniforms.params0.y * weight);
    const float3 shifted = metal::saturate(saturated * (1.0F + uniforms.params0.z * weight) + uniforms.primary.rgb * (weight * uniforms.params0.w));
    return metal::select(current_color, premul_safe(half4(half3(shifted), source.a)), bool4(source.a > 0.0H));
}

[[stitchable]] half4 parametric_curves_lut(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 straight = swiftui_unpremul(current_color);
    const float3 curved = smooth_curve(float3(straight.rgb), uniforms.params0.xyz);
    const float3 preserved = set_lum(float3(straight.rgb), metal::saturate(metal::dot(curved, color_rec709_luma)));
    const float3 final_rgb = metal::mix(curved, preserved, uniforms.params0.w);
    return metal::select(current_color, premul_safe(half4(half3(final_rgb), straight.a)), bool4(straight.a > 0.0H));
}

[[stitchable]] half4 hdr_tone_map(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 straight = swiftui_unpremul(current_color);
    const float3 hdr = float3(straight.rgb) * metal::exp2(uniforms.params0.x);
    const float3 mapped = uniforms.mode == 0U ? aces_filmic(hdr) : uniforms.mode == 1U ? pbr_neutral_tonemap(hdr) : hdr / (1.0F + hdr);
    const float3 mixed = metal::mix(hdr, mapped, uniforms.params0.y);
    return metal::select(current_color, premul_safe(half4(half3(mixed), straight.a)), bool4(straight.a > 0.0H));
}

[[stitchable]] half4 local_tone_clarity(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const half4 straight = swiftui_unpremul(center);
    const float radius = metal::max(uniforms.params0.x, 2.0F);
    const auto detail = [=](const auto... tap) {
        constexpr float share = 1.0F / float(sizeof...(tap));
        return float3(center.rgb) - share * (... + float3(swiftui_sample_clamped(layer, position + radius * float2(metal::cospi(2.0F * share * tap), metal::sinpi(2.0F * share * tap)), bounds).rgb));
    };
    const float strength = uniforms.params0.y * (1.0F - metal::abs(float(swiftui_luma(straight.rgb)) * 2.0F - 1.0F));
    return straight.a > 0.0H ? half4(metal::clamp(center.rgb + half3(detail(0.0F, 1.0F, 2.0F, 3.0F, 4.0F, 5.0F, 6.0F, 7.0F) * strength), 0.0H, center.a), center.a) : center;
}

[[stitchable]] half4 w3c_composite_blend(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float3 dst = float3(swiftui_unpremul(current_color).rgb);
    const float3 src = uniforms.primary.rgb;
    const float3 blended = blend(static_cast<Blending_mode_code>(uniforms.mode), dst, src);
    const float3 mixed = metal::mix(src, blended, metal::saturate(float(current_color.a)));
    return blend_normal_premul(current_color, premul_safe(half4(half3(mixed), half(metal::saturate(uniforms.primary.a)))));
}

[[stitchable]] half4 false_color_thermal(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 straight = swiftui_unpremul(current_color);
    const float luma = float(swiftui_luma(straight.rgb));
    const float3 reach = metal::saturate((luma - float3(0.0F, 0.33F, 0.66F)) / float3(0.33F, 0.33F, 0.34F));
    const float3 thermal = thermal_palette * (float4(1.0F, reach) - float4(reach, 0.0F));
    const float3 out = metal::mix(float3(straight.rgb), thermal, uniforms.params0.x);
    return metal::select(current_color, premul_safe(half4(half3(out), straight.a)), bool4(straight.a > 0.0H));
}

[[stitchable]] half4 chroma_key_matte(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 straight = swiftui_unpremul(current_color);
    const float tolerance = uniforms.params0.x;
    const float mask = metal::smoothstep(tolerance, tolerance + uniforms.params0.y, metal::distance(float3(straight.rgb), uniforms.primary.rgb));
    return current_color * half(metal::select(1.0F, mask, straight.a > 0.0H));
}

[[stitchable]] half4 lens_vignette(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 aspect_uv = (swiftui_normalized_uv(position, bounds) - 0.5F) * float2(1.0F, uniforms.params0.y);
    const float inv_cos_sq = 1.0F + metal::length_squared(aspect_uv) * 2.2F;
    const float falloff = metal::mix(1.0F, 1.0F / (inv_cos_sq * inv_cos_sq), uniforms.params0.x);
    return half4(current_color.rgb * half(metal::select(1.0F, falloff, current_color.a >= 1e-4H)), current_color.a);
}

[[stitchable]] half4 threshold_edge_matte(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float threshold = uniforms.params0.x;
    const float softness = uniforms.params0.y;
    const bool contour = uniforms.mode != 0U;
    const auto slope = [=](const float2 axis) {
        return float(swiftui_luma(swiftui_sample_clamped(layer, position + axis, bounds).rgb)) - float(swiftui_luma(swiftui_sample_clamped(layer, position - axis, bounds).rgb));
    };
    const float signal = contour ? metal::length(float2(slope(float2(1.0F, 0.0F)), slope(float2(0.0F, 1.0F)))) : float(swiftui_luma(center.rgb));
    const half coverage = half(metal::smoothstep(threshold - softness, threshold + softness, signal));
    const half4 fg = premul_safe(half4(uniforms.primary));
    const half4 bg = premul_safe(half4(uniforms.secondary));
    return metal::select(half4(metal::mix(bg.rgb, fg.rgb, coverage), 1.0H) * center.a, fg * coverage, bool4(contour));
}
