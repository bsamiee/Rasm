#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "compute_shader_types.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/optics.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "metal/shaders/shared/msl/swiftui.h"
#include "metal/shaders/shared/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto lens_height_profile(const float2 local, const float2 half_size, const float corner_radius) -> float {
    const float distance = sdf_rounded_box(local, half_size, corner_radius);
    const float bezel = metal::max(corner_radius, 0.25F * metal::min(half_size.x, half_size.y));
    const float u = metal::smoothstep(-bezel, 0.0F, distance);
    return metal::sqrt(metal::max(1.0F - u * u, 0.0F));
}

inline auto lens_surface_normal(const float2 local, const float2 half_size, const float corner_radius, const float thickness) -> float3 {
    constexpr float eps = 0.75F;
    const float dx = lens_height_profile(local + float2(eps, 0.0F), half_size, corner_radius) - lens_height_profile(local - float2(eps, 0.0F), half_size, corner_radius);
    const float dy = lens_height_profile(local + float2(0.0F, eps), half_size, corner_radius) - lens_height_profile(local - float2(0.0F, eps), half_size, corner_radius);
    return safe_normalize(float3(-dx * thickness, -dy * thickness, 2.0F * eps));
}

inline auto jelly_sdf(const float3 p, const float2 half_size, const float thickness, const float squash, const float time) -> float {
    const float wave = 0.06F * thickness * metal::sin(p.x * 0.08F + time * 3.0F) * metal::cos(p.y * 0.08F - time * 2.4F);
    const float2 scaled_xy = p.xy / metal::max(float2(1.0F + squash, 1.0F - 0.5F * squash), float2(0.4F));
    const float d2 = sdf_rounded_box(scaled_xy, half_size, metal::min(half_size.x, half_size.y) * 0.35F);
    const float dz = metal::abs(p.z) - thickness + wave;
    return metal::length(metal::max(float2(d2, dz), 0.0F)) + metal::min(metal::max(d2, dz), 0.0F) - 2.0F;
}

} // namespace

[[stitchable]] half4 clear_glass_surface(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const rasm_clear_glass_uniforms uniforms = load_uniforms<rasm_clear_glass_uniforms>(ptr, size);
    const float4 resolved_bounds = metal::length_squared(uniforms.bounds.zw) > 0.5F ? uniforms.bounds : float4(swiftui_rect_center(bounds), swiftui_rect_half_size(bounds));
    const float2 center = resolved_bounds.xy;
    const float2 half_size = metal::max(resolved_bounds.zw, float2(1.0F));
    const float2 local = position - center;
    const float min_side = metal::min(half_size.x, half_size.y);
    const float distance = sdf_shape_distance(local, half_size, uniforms.corner_radii, (uniforms.flags & rasm_clear_glass_flag_continuous) != 0U);
    const float px_w = swiftui_pixel_width(position);
    const float feather = metal::max(uniforms.feather, px_w);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    if (distance >= feather) {
        return base;
    }

    const float coverage = sdf_aa_fill(distance, feather);
    const float rim_width = metal::max(0.5F * min_side, feather);
    const float rim = metal::smoothstep(-rim_width, 0.0F, distance);
    const float2 source = position + local * (uniforms.bend * metal::mix(-0.8F, 1.0F, rim));

    half4 refracted = swiftui_sample_clamped(layer, source, bounds);
    if (rim > 0.0F && uniforms.dispersion != 0.0F) {
        const float2 fringe = safe_normalize(local) * (uniforms.dispersion * rim);
        const half4 red_tap = swiftui_sample_clamped(layer, source + fringe, bounds);
        const half4 blue_tap = swiftui_sample_clamped(layer, source - fringe, bounds);
        refracted.rb = refracted.rb * (1.0H - half2(red_tap.a, blue_tap.a)) + half2(red_tap.r, blue_tap.b) * refracted.a;
    }

    if (uniforms.frost > 0.0F) {
        const float2 d0 = float2(uniforms.frost, uniforms.frost);
        const float2 d1 = float2(uniforms.frost, -uniforms.frost);
        const half4 scattered = 0.25H
                                * (swiftui_sample_clamped(layer, source + d0, bounds) + swiftui_sample_clamped(layer, source - d0, bounds) + swiftui_sample_clamped(layer, source + d1, bounds)
                                   + swiftui_sample_clamped(layer, source - d1, bounds));
        const half frost_mix = half(metal::saturate(0.32F * uniforms.frost));
        refracted = metal::mix(refracted, scattered, frost_mix);
    }

    const float stroke = sdf_aa_stroke(distance, uniforms.rim_width, px_w);
    const half4 tint_premul = premul_safe(half4(half3(uniforms.tint_color.rgb), half(uniforms.tint_color.a * coverage)));
    const half4 rim_premul = premul_safe(half4(half3(uniforms.rim_color.rgb), half(uniforms.rim_color.a * stroke)));
    half4 glass = blend_normal_premul(refracted, tint_premul);
    glass = blend_normal_premul(glass, rim_premul);
    glass.rgb += half3(uniforms.rim_color.rgb) * half(rim * uniforms.specular_strength * coverage) * glass.a;
    glass.rgb = metal::max(glass.rgb + dither_8bit_offset(position) * glass.a, 0.0H);
    return metal::mix(base, glass, half(coverage));
}

[[stitchable]] half4 liquid_lens_surface(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const rasm_liquid_lens_uniforms uniforms = load_uniforms<rasm_liquid_lens_uniforms>(ptr, size);
    const float2 center = metal::length_squared(uniforms.extent) > 0.5F ? uniforms.center : swiftui_rect_center(bounds);
    const float2 extent = metal::length_squared(uniforms.extent) > 0.5F ? uniforms.extent : swiftui_rect_half_size(bounds);
    const float2 local = position - center;
    const float distance = sdf_rounded_box(local, extent, uniforms.corner_radius);
    const float px_w = swiftui_pixel_width(position);
    const float coverage = sdf_aa_fill(distance, px_w);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    if (coverage <= 0.0F) {
        return base;
    }

    const float3 normal = lens_surface_normal(local, extent, uniforms.corner_radius, uniforms.thickness);
    const float3 incident = float3(0.0F, 0.0F, -1.0F);
    const float cos_theta = metal::saturate(metal::dot(-incident, normal));
    const float f0 = metal::pow((1.0F - uniforms.refractive_index) / (1.0F + uniforms.refractive_index), 2.0F);
    const float fresnel = fresnel_schlick(cos_theta, f0) * uniforms.fresnel_strength;

    half3 spectral = half3(0.0H);
    half sampled_alpha = 0.0H;
    const float n_dot_i = metal::dot(normal, incident);
    for (uint band = 0U; band < 5U; ++band) {
        const float ior = cauchy_ior(uniforms.refractive_index, uniforms.dispersion, optical_cie_d65_lambdas[band]);
        const float eta = 1.0F / ior;
        const float k = 1.0F - eta * eta * (1.0F - n_dot_i * n_dot_i);
        const float3 ray = k < 0.0F ? metal::reflect(incident, normal) : metal::refract(incident, normal, eta);
        const float2 offset = ray.xy * uniforms.thickness * 12.0F;
        const half4 sample = swiftui_sample_clamped(layer, position + offset, bounds);
        spectral += sample.rgb * half3(optical_cie_d65_weights[band]);
        sampled_alpha += sample.a * 0.2H;
    }

    const float2 normalized_uv = safe_div(local, extent * 2.0F) + 0.5F;
    float cos_b = 0.0F;
    const float sin_b = metal::sincos(uniforms.band_angle, cos_b);
    const float band_glow = specular_sweep_band(normalized_uv, float2(cos_b, sin_b), 0.5F, uniforms.band_width);

    const half4 refracted = half4(spectral, sampled_alpha);
    const half4 tint_premul = premul_safe(half4(half3(uniforms.tint_color.rgb), half(uniforms.tint_color.a)));
    half4 lens = blend_normal_premul(refracted, tint_premul);
    lens.rgb += half3(uniforms.rim_color.rgb) * half(fresnel + band_glow * 0.35F * uniforms.rim_color.a) * lens.a;
    lens.rgb = metal::max(lens.rgb + dither_8bit_offset(position) * lens.a, 0.0H);
    return metal::mix(base, lens, half(coverage));
}

[[stitchable]] half4 glass_enclosure_bevel(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float2 center = swiftui_rect_center(bounds);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float2 local = position - center;
    const float corner_radius = metal::max(uniforms.params0.x, 0.0F);
    const float bevel_width = metal::max(uniforms.params0.y, 1.5F);
    const float key_strength = metal::clamp(uniforms.params0.z, 0.0F, 2.0F);
    const float fill_strength = metal::clamp(uniforms.params0.w, 0.0F, 2.0F);

    const float dist = sdf_continuous_squircle(local, half_size, corner_radius);
    const float px_w = swiftui_pixel_width(position);
    const float fill = sdf_aa_fill(dist, px_w);
    if (fill <= 0.0F) {
        return base;
    }
    const float stroke = sdf_aa_stroke(dist + bevel_width * 0.5F, bevel_width, px_w);
    const float2 grad = safe_normalize(
        float2(sdf_continuous_squircle(local + float2(1.0F, 0.0F), half_size, corner_radius) - dist, sdf_continuous_squircle(local + float2(0.0F, 1.0F), half_size, corner_radius) - dist));
    const float2 light_dir = safe_normalize(float2(-0.6F, -0.8F));
    const float key = metal::saturate(metal::dot(grad, light_dir));
    const float fill_rim = metal::saturate(metal::dot(grad, -light_dir));
    const half4 tint = premul_safe(half4(half3(uniforms.primary.rgb), half(uniforms.primary.a * fill)));
    half4 result = blend_normal_premul(base, tint);
    result.rgb += half3(uniforms.secondary.rgb) * half(stroke * (key * key_strength + fill_rim * fill_strength * 0.45F)) * result.a;
    return result;
}

[[stitchable]] half4 glass_relief_surface(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float depth = metal::clamp(uniforms.params0.x, 0.0F, 12.0F);
    const float smoothness = metal::clamp(uniforms.params0.y, 0.5F, 4.0F);
    const float angle = uniforms.params0.z;
    const half a_center = swiftui_sample_clamped(layer, position, bounds).a;
    const float ax0 = float(swiftui_sample_clamped(layer, position - float2(smoothness, 0.0F), bounds).a);
    const float ax1 = float(swiftui_sample_clamped(layer, position + float2(smoothness, 0.0F), bounds).a);
    const float ay0 = float(swiftui_sample_clamped(layer, position - float2(0.0F, smoothness), bounds).a);
    const float ay1 = float(swiftui_sample_clamped(layer, position + float2(0.0F, smoothness), bounds).a);
    const float2 slope = float2(ax1 - ax0, ay1 - ay0);
    const half4 refracted = swiftui_sample_clamped(layer, position - slope * depth, bounds);
    float cos_a = 0.0F;
    const float sin_a = metal::sincos(angle, cos_a);
    const float spec = metal::saturate(metal::dot(safe_normalize(float3(-slope * depth, 1.0F)), safe_normalize(float3(cos_a, sin_a, 0.7F))));
    half4 out = refracted;
    out.rgb += half3(uniforms.primary.rgb) * half(metal::powr(spec, 6.0F)) * a_center * half(uniforms.primary.a) * out.a;
    return out;
}

[[stitchable]] half4 organic_liquid_glass(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float2 center = swiftui_rect_center(bounds);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float min_side = metal::min(half_size.x, half_size.y);
    const float2 local = position - center;
    const float morph_k = metal::max(uniforms.params0.x, 8.0F);
    const float pointer_px = metal::length(uniforms.params1.xy);
    const float2 drop_offset = pointer_px > 0.0F ? (uniforms.params1.xy - 0.5F) * bounds.zw : float2(metal::cos(uniforms.time * 1.4F), metal::sin(uniforms.time * 1.1F)) * min_side * 0.35F;

    const float d_main = sdf_continuous_squircle(local, half_size * 0.78F, min_side * 0.32F);
    const float d_blob = metal::length(local - drop_offset) - min_side * metal::clamp(uniforms.params0.y, 0.12F, 0.48F);
    const float2 blended = sdf_smin_cubic_blend(d_main, d_blob, morph_k);
    const float d = blended.x;

    const float px_w = swiftui_pixel_width(position);
    const float shadow = sdf_analytic_shadow(d - 2.0F, metal::max(uniforms.params0.z, 4.0F));
    const float fill = sdf_aa_fill(d, metal::max(px_w, 1.0F));
    if (fill <= 0.0F && shadow <= 0.005F) {
        return base;
    }

    const float2 grad = safe_normalize(local - drop_offset * blended.y);
    const float rim = metal::smoothstep(-min_side * 0.35F, 0.0F, d);
    const float refract_px = metal::clamp(uniforms.params0.w, 0.0F, 24.0F);
    const half4 refracted = swiftui_sample_clamped(layer, position - grad * (rim * refract_px), bounds);
    const half4 shadowed = blend_normal_premul(base, half4(half3(uniforms.secondary.rgb) * half(shadow * uniforms.secondary.a), half(shadow * uniforms.secondary.a)));
    const half4 glass = blend_normal_premul(refracted, premul_safe(half4(half3(uniforms.primary.rgb), half(uniforms.primary.a))));
    const float stroke = sdf_aa_stroke(d, 1.5F, px_w);
    half4 lit_glass = glass;
    lit_glass.rgb += half3(1.0H) * half(stroke * 0.45F + rim * 0.18F) * lit_glass.a;
    return metal::mix(shadowed, lit_glass, half(fill));
}

[[stitchable]] half4 orbiting_refractive_drops(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float2 center = swiftui_rect_center(bounds);
    const float min_side = metal::min(bounds.z, bounds.w) * 0.5F;
    const int count = metal::clamp(int(uniforms.params0.x), 1, 6);
    const float drop_radius = metal::clamp(uniforms.params0.y, 4.0F, min_side * 0.5F);
    const float orbit_radius = metal::clamp(uniforms.params0.z, 0.0F, min_side * 0.85F);
    const float smooth_k = metal::max(uniforms.params0.w, 6.0F);

    float d_min = 1e5F;
    float2 weighted_grad = float2(0.0F);
    for (int i = 0; i < count; ++i) {
        const float theta = uniforms.time * (0.9F + 0.15F * float(i)) + float(i) * (math_tau / float(count));
        float cs = 0.0F;
        const float sn = metal::sincos(theta, cs);
        const float2 drop_pos = center + float2(cs, sn) * orbit_radius;
        const float2 delta = position - drop_pos;
        const float d_i = metal::length(delta) - drop_radius;
        const float2 res = sdf_smin_cubic_blend(d_min, d_i, smooth_k);
        weighted_grad = metal::mix(weighted_grad, safe_normalize(delta), res.y);
        d_min = res.x;
    }

    const float px_w = swiftui_pixel_width(position);
    const float fill = sdf_aa_fill(d_min, px_w);
    if (fill <= 0.0F) {
        return base;
    }
    const float rim = metal::smoothstep(-drop_radius * 0.8F, 0.0F, d_min);
    const float f0 = 0.04F;
    const float fresnel = fresnel_schlick(metal::saturate(1.0F - rim), f0);
    half4 refracted = swiftui_sample_clamped(layer, position - weighted_grad * (rim * drop_radius * 0.55F), bounds);
    refracted.rgb += half3(uniforms.primary.rgb) * half(fresnel * uniforms.primary.a + sdf_aa_stroke(d_min, 1.0F, px_w) * 0.35F) * refracted.a;
    return metal::mix(base, refracted, half(fill));
}

[[stitchable]] half4 volumetric_jelly_sdf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float2 half_size = swiftui_rect_half_size(bounds) * 0.72F;
    const float thickness = metal::clamp(uniforms.params0.x, 4.0F, 48.0F);
    const float squash = metal::clamp(uniforms.params0.y, -0.35F, 0.35F);
    const float density = metal::clamp(uniforms.params0.z, 0.01F, 0.25F);
    const float2 local = position - swiftui_rect_center(bounds);

    float3 ro = float3(local, thickness * 1.6F);
    const float3 rd = float3(0.0F, 0.0F, -1.0F);
    float dist = 0.0F;
    bool hit = false;
    for (int step = 0; step < 32; ++step) {
        const float d = jelly_sdf(ro + rd * dist, half_size, thickness, squash, uniforms.time);
        if (d < 0.25F) {
            hit = true;
            break;
        }
        dist += d;
        if (dist > thickness * 3.5F) {
            break;
        }
    }
    if (!hit) {
        return base;
    }

    const float3 p = ro + rd * dist;
    constexpr float eps = 0.6F;
    const float3 n = safe_normalize(
        float3(jelly_sdf(p + float3(eps, 0.0F, 0.0F), half_size, thickness, squash, uniforms.time) - jelly_sdf(p - float3(eps, 0.0F, 0.0F), half_size, thickness, squash, uniforms.time),
               jelly_sdf(p + float3(0.0F, eps, 0.0F), half_size, thickness, squash, uniforms.time) - jelly_sdf(p - float3(0.0F, eps, 0.0F), half_size, thickness, squash, uniforms.time),
               jelly_sdf(p + float3(0.0F, 0.0F, eps), half_size, thickness, squash, uniforms.time) - jelly_sdf(p - float3(0.0F, 0.0F, eps), half_size, thickness, squash, uniforms.time)));
    const float path_len = metal::max(2.0F * metal::abs(p.z), 1.0F);
    const float3 absorb = metal::exp(-(float3(1.0F) - uniforms.primary.rgb) * (density * path_len));
    const float spec = metal::powr(metal::saturate(metal::dot(n, safe_normalize(float3(-0.5F, -0.6F, 0.8F)))), 18.0F);
    const half4 refracted = swiftui_sample_clamped(layer, position + n.xy * (thickness * 0.65F), bounds);
    const half out_alpha = metal::max(refracted.a, half(uniforms.primary.a));
    const half3 tinted = refracted.rgb * half3(absorb) + half3(uniforms.secondary.rgb * spec * uniforms.secondary.a) * out_alpha;
    return half4(tinted, out_alpha);
}

[[stitchable]] half4 water_caustic_refraction(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float scale = metal::max(uniforms.params0.x, 1.0F);
    const float amplitude = metal::clamp(uniforms.params0.y, 0.0F, 24.0F);
    const float caustic_gain = metal::clamp(uniforms.params0.z, 0.0F, 2.0F);
    const float speed = uniforms.params0.w;
    const float2 uv = swiftui_normalized_uv(position, bounds) * scale;
    const float t = uniforms.time * speed;

    float2 grad = float2(0.0F);
    float caustic = 0.0F;
    float amp = 1.0F;
    float freq = 1.0F;
    for (int oct = 0; oct < 4; ++oct) {
        const float4 p = float4(uv * freq + float2(t * 0.4F, -t * 0.35F), t * 0.5F, float(oct));
        const float n0 = gradient_noise(3, p, uniforms.seed);
        const float nx = gradient_noise(3, p + float4(0.05F, 0.0F, 0.0F, 0.0F), uniforms.seed);
        const float ny = gradient_noise(3, p + float4(0.0F, 0.05F, 0.0F, 0.0F), uniforms.seed);
        grad += float2(nx - n0, ny - n0) * (20.0F * amp);
        caustic += metal::powr(1.0F - metal::saturate(metal::abs(n0)), 4.0F) * amp;
        amp *= 0.55F;
        freq *= 1.85F;
    }
    const half4 refracted = swiftui_sample_clamped(layer, position + grad * amplitude, bounds);
    return half4(refracted.rgb + half3(uniforms.primary.rgb) * half(caustic * caustic_gain * float(refracted.a)), refracted.a);
}
