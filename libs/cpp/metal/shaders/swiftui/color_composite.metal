#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/swiftui.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr constant float3 thermal_palette_stops[4] = {
    float3(0.05F, 0.08F, 0.35F),
    float3(0.10F, 0.55F, 0.78F),
    float3(0.95F, 0.62F, 0.12F),
    float3(1.00F, 0.96F, 0.85F),
};

inline auto eval_w3c_blend(const uint mode, const float3 dst, const float3 src) -> float3 {
    switch (mode) {
    case 1U:
        return dst * src;
    case 2U:
        return screen(dst, src);
    case 3U:
        return hard_light(dst, src);
    case 4U:
        return soft_light(dst, src);
    case 5U:
        return color_dodge(dst, src);
    case 6U:
        return color_burn(dst, src);
    case 7U:
        return metal::min(dst, src);
    case 8U:
        return metal::max(dst, src);
    case 9U:
        return metal::abs(dst - src);
    case 10U:
        return set_lum(set_sat(src, sat(dst)), lum(dst));
    case 11U:
        return set_lum(dst, lum(src));
    default:
        return src;
    }
}

inline auto smooth_curve(const float x, const float shadow_lift, const float mid_gamma, const float highlight_gain) -> float {
    const float s = metal::saturate(x);
    const float lifted = metal::saturate(s + shadow_lift * (1.0F - s) * (1.0F - s));
    const float gamma = metal::powr(metal::max(lifted, 1e-4F), metal::clamp(mid_gamma, 0.25F, 4.0F));
    return metal::saturate(gamma * highlight_gain);
}

inline auto aces_filmic(const float3 x) -> float3 {
    constexpr float a = 2.51F;
    constexpr float b = 0.03F;
    constexpr float c = 2.43F;
    constexpr float d = 0.59F;
    constexpr float e = 0.14F;
    return metal::saturate((x * (a * x + b)) / (x * (c * x + d) + e));
}

inline auto pbr_neutral_tonemap(const float3 color) -> float3 {
    constexpr float start_compression = 0.8F - 0.04F;
    constexpr float desaturation = 0.15F;
    float3 c = metal::max(color, float3(0.0F));
    const float x = metal::min3(c.r, c.g, c.b);
    const float offset = x < 0.08F ? x - 6.25F * x * x : 0.04F;
    c -= offset;
    const float peak = metal::max3(c.r, c.g, c.b);
    if (peak < start_compression) {
        return c;
    }
    const float d = 1.0F - start_compression;
    const float new_peak = 1.0F - d * d / (peak + d - start_compression);
    c *= new_peak / metal::max(peak, 1e-4F);
    const float g = 1.0F - 1.0F / (desaturation * (peak - new_peak) + 1.0F);
    return metal::mix(c, float3(new_peak), g);
}

} // namespace

[[stitchable]] half4 wide_gamut_color_space(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half3 straight = current_color.rgb / current_color.a;
    const half3 gain = half3(uniforms.primary.rgb);
    const half gamma = half(metal::clamp(uniforms.params0.x, 0.25F, 4.0F));
    const half gamut_compress = half(metal::saturate(uniforms.params0.y));
    half3 c = metal::powr(metal::max(straight, half3(0.0H)), gamma) * gain;
    const half peak = metal::max3(c.r, c.g, c.b);
    if (peak > half(1.0H) && gamut_compress > half(0.0H)) {
        const half compressed = half(1.0H) + (peak - half(1.0H)) / (half(1.0H) + gamut_compress * (peak - half(1.0H)));
        c *= compressed / peak;
    }
    return half4(c * current_color.a, current_color.a);
}

[[stitchable]] half4 primary_cdl_grade(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float3 slope = uniforms.primary.rgb;
    const float3 offset = uniforms.secondary.rgb;
    const float3 power = metal::max(uniforms.params0.rgb, float3(0.2F));
    const float sat = metal::clamp(uniforms.params0.w, 0.0F, 3.0F);
    const float3 straight = float3(current_color.rgb / current_color.a);
    const float3 cdl = metal::powr(metal::max(straight * slope + offset, float3(0.0F)), power);
    const float luma = metal::dot(cdl, color_rec709_luma);
    const float3 graded = metal::mix(float3(luma), cdl, sat);
    return half4(half3(graded) * current_color.a, current_color.a);
}

[[stitchable]] half4 perceptual_color_mixer(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float3 straight = float3(current_color.rgb / current_color.a);
    const float max_c = metal::max3(straight.r, straight.g, straight.b);
    const float min_c = metal::min3(straight.r, straight.g, straight.b);
    const float delta = max_c - min_c;
    const float hue_norm = delta > 1e-4F ? ((max_c == straight.r   ? (straight.g - straight.b) / delta + (straight.g < straight.b ? 6.0F : 0.0F)
                                             : max_c == straight.g ? (straight.b - straight.r) / delta + 2.0F
                                                                   : (straight.r - straight.g) / delta + 4.0F)
                                            / 6.0F)
                                         : 0.0F;
    const float target_hue = metal::fract(uniforms.params0.x);
    const float hue_dist = metal::abs(metal::fract(hue_norm - target_hue + 0.5F) - 0.5F);
    const float weight = metal::smoothstep(0.25F, 0.0F, hue_dist) * metal::saturate(delta * 2.0F);
    const float luma = metal::dot(straight, color_rec709_luma);
    const float3 saturated = metal::mix(float3(luma), straight, 1.0F + uniforms.params0.y * weight);
    const float3 shifted = metal::saturate(saturated * (1.0F + uniforms.params0.z * weight) + uniforms.primary.rgb * (weight * uniforms.params0.w));
    return half4(half3(shifted) * current_color.a, current_color.a);
}

[[stitchable]] half4 parametric_curves_lut(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float3 straight = float3(current_color.rgb / current_color.a);
    const float shadow = uniforms.params0.x;
    const float mid = metal::clamp(uniforms.params0.y, 0.25F, 4.0F);
    const float high = metal::clamp(uniforms.params0.z, 0.25F, 3.0F);
    const float preserve_hue = metal::saturate(uniforms.params0.w);
    const float3 curved = float3(smooth_curve(straight.r, shadow, mid, high), smooth_curve(straight.g, shadow, mid, high), smooth_curve(straight.b, shadow, mid, high));
    const float target_luma = metal::dot(curved, color_rec709_luma);
    const float3 preserved = set_lum(straight, metal::saturate(target_luma));
    const float3 final_rgb = metal::mix(curved, preserved, preserve_hue);
    return half4(half3(final_rgb) * current_color.a, current_color.a);
}

[[stitchable]] half4 hdr_tone_map(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float exposure = metal::powr(2.0F, uniforms.params0.x);
    const float3 hdr = float3(current_color.rgb / current_color.a) * exposure;
    const float3 mapped = uniforms.mode == 0U ? aces_filmic(hdr) : uniforms.mode == 1U ? pbr_neutral_tonemap(hdr) : hdr / (1.0F + hdr);
    const float3 mixed = metal::mix(hdr, mapped, metal::saturate(uniforms.params0.y));
    return half4(half3(mixed) * current_color.a, current_color.a);
}

[[stitchable]] half4 local_tone_clarity(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    if (center.a < 1e-4H) {
        return center;
    }
    const float radius = metal::clamp(uniforms.params0.x, 2.0F, 24.0F);
    const float clarity = metal::clamp(uniforms.params0.y, -1.0F, 2.0F);
    float3 mean = float3(0.0F);
    for (uint i = 0U; i < 8U; ++i) {
        float cs = 0.0F;
        const float sn = metal::sincos(float(i) * (math_tau / 8.0F), cs);
        mean += float3(swiftui_sample_clamped(layer, position + float2(cs, sn) * radius, bounds).rgb);
    }
    mean *= 0.125F;
    const float3 detail = float3(center.rgb) - mean;
    const float midtone_w = 1.0F - metal::abs(float(swiftui_luma(center.rgb / center.a)) * 2.0F - 1.0F);
    return half4(metal::clamp(center.rgb + half3(detail * (clarity * midtone_w)), half3(0.0H), half3(center.a)), center.a);
}

[[stitchable]] half4 w3c_composite_blend(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float3 dst = float3(swiftui_unpremul(current_color).rgb);
    const float3 src = uniforms.primary.rgb;
    const float src_a = metal::saturate(uniforms.primary.a);
    const float3 blended = eval_w3c_blend(uniforms.mode, dst, src);
    const half4 src_premul = premul_safe(half4(half3(metal::mix(src, blended, metal::saturate(float(current_color.a)))), half(src_a)));
    return blend_normal_premul(current_color, src_premul);
}

[[stitchable]] half4 false_color_thermal(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float luma = metal::saturate(float(swiftui_luma(current_color.rgb / current_color.a)));
    const float3 thermal = luma < 0.33F   ? metal::mix(thermal_palette_stops[0], thermal_palette_stops[1], luma * 3.03F)
                           : luma < 0.66F ? metal::mix(thermal_palette_stops[1], thermal_palette_stops[2], (luma - 0.33F) * 3.03F)
                                          : metal::mix(thermal_palette_stops[2], thermal_palette_stops[3], (luma - 0.66F) * 2.94F);
    const float3 out = metal::mix(float3(current_color.rgb / current_color.a), thermal, metal::saturate(uniforms.params0.x));
    return half4(half3(out) * current_color.a, current_color.a);
}

[[stitchable]] half4 chroma_key_matte(const float2, const half4 current_color, const float4, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float3 key = uniforms.primary.rgb;
    const float tolerance = metal::max(uniforms.params0.x, 0.02F);
    const float softness = metal::max(uniforms.params0.y, 0.02F);
    const float3 straight = float3(current_color.rgb / current_color.a);
    const float d = metal::distance(straight, key);
    const float mask = metal::smoothstep(tolerance, tolerance + softness, d);
    const half new_alpha = half(float(current_color.a) * mask);
    return half4(half3(straight) * new_alpha, new_alpha);
}

[[stitchable]] half4 lens_vignette(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float strength = metal::clamp(uniforms.params0.x, 0.0F, 1.0F);
    const float roundness = metal::clamp(uniforms.params0.y, 0.25F, 2.0F);
    const float2 aspect_uv = float2(uv.x, uv.y * roundness);
    const float cos_theta = 1.0F / metal::sqrt(1.0F + metal::dot(aspect_uv, aspect_uv) * 2.2F);
    const float falloff = metal::mix(1.0F, metal::powr(cos_theta, 4.0F), strength);
    return half4(current_color.rgb * half(falloff), current_color.a);
}

[[stitchable]] half4 threshold_edge_matte(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float threshold = metal::clamp(uniforms.params0.x, 0.01F, 0.99F);
    const float softness = metal::max(uniforms.params0.y, 0.01F);
    if (uniforms.mode == 0U) {
        const float luma = float(swiftui_luma(center.rgb));
        const float step_v = metal::smoothstep(threshold - softness, threshold + softness, luma);
        const half3 fg = half3(uniforms.primary.rgb) * half(uniforms.primary.a);
        const half3 bg = half3(uniforms.secondary.rgb) * half(uniforms.secondary.a);
        return half4(metal::mix(bg, fg, half(step_v)) * center.a, center.a);
    }
    const float lx =
        float(swiftui_luma(swiftui_sample_clamped(layer, position + float2(1.0F, 0.0F), bounds).rgb)) - float(swiftui_luma(swiftui_sample_clamped(layer, position - float2(1.0F, 0.0F), bounds).rgb));
    const float ly =
        float(swiftui_luma(swiftui_sample_clamped(layer, position + float2(0.0F, 1.0F), bounds).rgb)) - float(swiftui_luma(swiftui_sample_clamped(layer, position - float2(0.0F, 1.0F), bounds).rgb));
    const float edge = metal::smoothstep(threshold - softness, threshold + softness, metal::length(float2(lx, ly)));
    return premul_safe(half4(half3(uniforms.primary.rgb), half(edge * uniforms.primary.a)));
}
