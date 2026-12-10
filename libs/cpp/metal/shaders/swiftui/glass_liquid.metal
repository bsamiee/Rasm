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

inline auto lens_surface_normal(const float2 local, const float2 half_size, const rasm_liquid_lens_uniforms uniforms) -> float3 {
    const float bezel = metal::max(uniforms.corner_radius, 0.25F * metal::min(half_size.x, half_size.y));
    const auto height = [&](const float2 at) -> float {
        const float u = metal::smoothstep(-bezel, 0.0F, sdf_rounded_box(at, half_size, uniforms.corner_radius));
        return metal::sqrt(metal::max(1.0F - u * u, 0.0F));
    };
    constexpr float2 eps = float2(0.75F, 0.0F);
    const float2 rise = float2(height(local + eps.xy) - height(local - eps.xy), height(local + eps.yx) - height(local - eps.yx));
    return safe_normalize(float3(-rise * uniforms.thickness, 2.0F * eps.x));
}

inline auto jelly_sdf(const float3 extent, const float2 stretch, const float time) {
    return [=](const float3 p) -> float {
        const float wave = 0.06F * extent.z * metal::sin(p.x * 0.08F + time * 3.0F) * metal::cos(p.y * 0.08F - time * 2.4F);
        const float2 q = float2(sdf_rounded_box(p.xy / stretch, extent.xy, metal::min(extent.x, extent.y) * 0.35F), metal::abs(p.z) - extent.z + wave);
        return metal::length(metal::max(q, 0.0F)) + metal::min(metal::max(q.x, q.y), 0.0F) - 2.0F;
    };
}

} // namespace

[[stitchable]] half4 clear_glass_surface(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const rasm_clear_glass_uniforms uniforms = load_uniforms<rasm_clear_glass_uniforms>(ptr, size);
    const bool placed = metal::length_squared(uniforms.bounds.zw) > 0.5F;
    const float4 frame = metal::select(float4(swiftui_rect_center(bounds), swiftui_rect_half_size(bounds)), uniforms.bounds, bool4(placed));
    const float2 half_size = metal::max(frame.zw, 1.0F);
    const float2 local = position - frame.xy;
    const float distance = sdf_shape_distance(local, half_size, uniforms.corner_radii, (uniforms.flags & rasm_clear_glass_flag_continuous) != 0U);
    const float px_w = swiftui_pixel_width(position);
    const float feather = metal::max(uniforms.feather, px_w);
    const float coverage = sdf_aa_fill(distance, feather);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto glazed = [&]() -> half4 {
        const float rim = metal::smoothstep(-metal::max(0.5F * metal::min(half_size.x, half_size.y), feather), 0.0F, distance);
        const float2 source = position + local * (uniforms.bend * metal::mix(-0.8F, 1.0F, rim));
        const float2 fringe = safe_normalize(local) * (uniforms.dispersion * rim);
        const float2 spread = float2(uniforms.frost, -uniforms.frost);
        const auto tap = [&](const float2 offset) { return swiftui_sample_clamped(layer, source + offset, bounds); };
        const half4 clear = tap(float2(0.0F));
        const auto split = [&](const half4 red, const half4 blue) { return half4(clear.r * (1.0H - red.a) + red.r * clear.a, clear.g, clear.b * (1.0H - blue.a) + blue.b * clear.a, clear.a); };
        const half4 refracted = metal::any(fringe != 0.0F) ? split(tap(fringe), tap(-fringe)) : clear;
        const half4 scattered = uniforms.frost > 0.0F ? 0.25H * (tap(spread.xx) + tap(spread.yy) + tap(spread.xy) + tap(spread.yx)) : refracted;
        const half4 frosted = metal::mix(refracted, scattered, half(metal::saturate(0.32F * uniforms.frost)));

        const half4 tint = premul_masked(half4(uniforms.tint_color), half(coverage));
        const half4 edge = premul_masked(half4(uniforms.rim_color), half(sdf_aa_stroke(distance, uniforms.rim_width, px_w)));
        const half4 glass = blend_normal_premul(blend_normal_premul(frosted, tint), edge);
        const half3 light = half3(uniforms.rim_color.rgb) * half(rim * uniforms.specular_strength * coverage) + dither_8bit_offset(position);
        return metal::max(glass + half4(light, 0.0H) * glass.a, 0.0H);
    };
    return coverage > 0.0F ? metal::mix(base, glazed(), half(coverage)) : base;
}

[[stitchable]] half4 liquid_lens_surface(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const rasm_liquid_lens_uniforms uniforms = load_uniforms<rasm_liquid_lens_uniforms>(ptr, size);
    const bool placed = metal::length_squared(uniforms.extent) > 0.5F;
    const float4 frame = metal::select(float4(swiftui_rect_center(bounds), swiftui_rect_half_size(bounds)), float4(uniforms.center, uniforms.extent), bool4(placed));
    const float2 local = position - frame.xy;
    const float coverage = sdf_aa_fill(sdf_rounded_box(local, frame.zw, uniforms.corner_radius), swiftui_pixel_width(position));
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto refracted = [&]() -> half4 {
        const float3 normal = lens_surface_normal(local, frame.zw, uniforms);
        const auto band = [&](const uint index) -> half4 {
            const float eta = 1.0F / cauchy_ior(uniforms.refractive_index, uniforms.dispersion, optical_cie_d65_lambdas[index]);
            const float2 offset = metal::refract(float3(0.0F, 0.0F, -1.0F), normal, eta).xy * uniforms.thickness * 12.0F;
            return swiftui_sample_clamped(layer, position + offset, bounds) * half4(half3(optical_cie_d65_weights[index]), 0.2H);
        };
        const half4 spectral = [&](const auto... index) { return (... + band(index)); }(0U, 1U, 2U, 3U, 4U);
        const half4 lens = blend_normal_premul(spectral, premul_safe(half4(uniforms.tint_color)));

        const float f0 = metal::pow((1.0F - uniforms.refractive_index) / (1.0F + uniforms.refractive_index), 2.0F);
        const float fresnel = fresnel_schlick(normal.z, f0) * uniforms.fresnel_strength;
        const float2 sweep = float2(metal::cos(uniforms.band_angle), metal::sin(uniforms.band_angle));
        const float glow = specular_sweep_band(safe_div(local, frame.zw * 2.0F) + 0.5F, sweep, 0.5F, uniforms.band_width);
        const half3 light = half3(uniforms.rim_color.rgb) * half(fresnel + glow * 0.35F * uniforms.rim_color.a) + dither_8bit_offset(position);
        return metal::max(lens + half4(light, 0.0H) * lens.a, 0.0H);
    };
    return coverage > 0.0F ? metal::mix(base, refracted(), half(coverage)) : base;
}

[[stitchable]] half4 glass_enclosure_bevel(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float2 local = position - swiftui_rect_center(bounds);
    const float bevel_width = metal::max(uniforms.params0.y, 1.5F);
    const float2 strength = metal::min(uniforms.params0.zw, 2.0F) * float2(1.0F, 0.45F);

    const auto field = [&](const float2 at) { return sdf_continuous_squircle(at, half_size, uniforms.params0.x); };
    const float dist = field(local);
    const float px_w = swiftui_pixel_width(position);
    const float fill = sdf_aa_fill(dist, px_w);
    const float stroke = sdf_aa_stroke(dist + bevel_width * 0.5F, bevel_width, px_w);
    const float2 grad = safe_normalize(float2(field(local + float2(1.0F, 0.0F)), field(local + float2(0.0F, 1.0F))) - dist);
    const float facing = metal::dot(grad, safe_normalize(float2(-0.6F, -0.8F)));
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const half4 glass = blend_normal_premul(base, premul_masked(half4(uniforms.primary), half(fill)));
    const half3 light = half3(uniforms.secondary.rgb) * half(stroke * metal::dot(metal::saturate(float2(facing, -facing)), strength));
    return metal::select(base, glass + half4(light, 0.0H) * glass.a, bool4(fill > 0.0F));
}

[[stitchable]] half4 glass_relief_surface(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 reach = float2(uniforms.params0.y, 0.0F);
    const auto alpha = [&](const float2 offset) { return float(swiftui_sample_clamped(layer, position + offset, bounds).a); };
    const float2 shift = uniforms.params0.x * float2(alpha(reach.xy) - alpha(-reach.xy), alpha(reach.yx) - alpha(-reach.yx));
    const float3 light = float3(metal::cos(uniforms.params0.z), metal::sin(uniforms.params0.z), 0.7F);
    const float spec = metal::saturate(metal::dot(safe_normalize(float3(-shift, 1.0F)), safe_normalize(light)));
    const half glint = half(metal::powr(spec, 6.0F) * alpha(float2(0.0F)) * uniforms.primary.a);
    const half4 refracted = swiftui_sample_clamped(layer, position - shift, bounds);
    return refracted + half4(half3(uniforms.primary.rgb) * glint, 0.0H) * refracted.a;
}

[[stitchable]] half4 organic_liquid_glass(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float min_side = metal::min(half_size.x, half_size.y);
    const float2 local = position - swiftui_rect_center(bounds);
    const float2 drift = float2(metal::cos(uniforms.time * 1.4F), metal::sin(uniforms.time * 1.1F)) * min_side * 0.35F;
    const float2 drop_offset = metal::select(drift, (uniforms.params1.xy - 0.5F) * bounds.zw, bool2(metal::any(uniforms.params1.xy != 0.0F)));

    const float d_main = sdf_continuous_squircle(local, half_size * 0.78F, min_side * 0.32F);
    const float d_blob = metal::length(local - drop_offset) - min_side * uniforms.params0.y;
    const auto [d, share] = sdf_smin_cubic_blend(d_main, d_blob, metal::max(uniforms.params0.x, 8.0F));
    const float px_w = swiftui_pixel_width(position);
    const float shadow = sdf_analytic_shadow(d - 2.0F, metal::max(uniforms.params0.z, 4.0F));
    const float fill = sdf_aa_fill(d, metal::max(px_w, 1.0F));
    const float rim = metal::smoothstep(-min_side * 0.35F, 0.0F, d);

    const float2 shift = safe_normalize(local - drop_offset * share) * (rim * uniforms.params0.w);
    const half4 refracted = swiftui_sample_clamped(layer, position - shift, bounds);
    const half4 glass = blend_normal_premul(refracted, premul_safe(half4(uniforms.primary)));
    const half4 lit = glass + half4(half3(half(sdf_aa_stroke(d, 1.5F, px_w) * 0.45F + rim * 0.18F)), 0.0H) * glass.a;
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const half4 shadowed = blend_normal_premul(base, premul_masked(half4(uniforms.secondary), half(shadow)));
    return metal::select(base, metal::mix(shadowed, lit, half(fill)), bool4(fill > 0.0F || shadow > 0.005F));
}

[[stitchable]] half4 orbiting_refractive_drops(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 center = swiftui_rect_center(bounds);
    const float min_side = metal::min(bounds.z, bounds.w) * 0.5F;
    const int count = int(uniforms.params0.x);
    const float drop_radius = metal::min(uniforms.params0.y, min_side * 0.5F);
    const float orbit_radius = metal::min(uniforms.params0.z, min_side * 0.85F);
    const float smooth_k = metal::max(uniforms.params0.w, 6.0F);

    const auto merged = [&](const auto& self, const float3 held, const int drop) -> float3 {
        const float theta = uniforms.time * (0.9F + 0.15F * float(drop)) + float(drop) * (math_tau / float(count));
        const float2 delta = position - (center + float2(metal::cos(theta), metal::sin(theta)) * orbit_radius);
        const auto [nearest, share] = sdf_smin_cubic_blend(held.z, metal::length(delta) - drop_radius, smooth_k);
        const float3 state = float3(metal::mix(held.xy, safe_normalize(delta), share), nearest);
        return drop + 1 < count ? self(self, state, drop + 1) : state;
    };
    const float3 drops = merged(merged, float3(0.0F, 0.0F, FLT_MAX), 0);

    const float px_w = swiftui_pixel_width(position);
    const float rim = metal::smoothstep(-drop_radius * 0.8F, 0.0F, drops.z);
    const float light = fresnel_schlick(1.0F - rim, 0.04F) * uniforms.primary.a + sdf_aa_stroke(drops.z, 1.0F, px_w) * 0.35F;
    const half4 refracted = swiftui_sample_clamped(layer, position - drops.xy * (rim * drop_radius * 0.55F), bounds);
    const half4 lit = refracted + half4(half3(uniforms.primary.rgb) * half(light), 0.0H) * refracted.a;
    return metal::mix(swiftui_sample_clamped(layer, position, bounds), lit, half(sdf_aa_fill(drops.z, px_w)));
}

[[stitchable]] half4 volumetric_jelly_sdf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float thickness = metal::max(uniforms.params0.x, 4.0F);
    const float3 origin = float3(position - swiftui_rect_center(bounds), thickness * 1.6F);
    const auto field = jelly_sdf(float3(swiftui_rect_half_size(bounds) * 0.72F, thickness), 1.0F + uniforms.params0.y * float2(1.0F, -0.5F), uniforms.time);

    const auto lit = [&](const float3 p) -> half4 {
        constexpr float2 eps = float2(0.6F, 0.0F);
        const float3 slope = float3(field(p + eps.xyy) - field(p - eps.xyy), field(p + eps.yxy) - field(p - eps.yxy), field(p + eps.yyx) - field(p - eps.yyx));
        const float3 n = safe_normalize(slope);
        const float path_len = metal::max(2.0F * metal::abs(p.z), 1.0F);
        const float3 absorb = metal::exp((uniforms.primary.rgb - 1.0F) * (uniforms.params0.z * path_len));
        const float spec = metal::powr(metal::saturate(metal::dot(n, safe_normalize(float3(-0.5F, -0.6F, 0.8F)))), 18.0F);
        const half4 refracted = swiftui_sample_clamped(layer, position + n.xy * (thickness * 0.65F), bounds);
        const half out_alpha = metal::max(refracted.a, half(uniforms.primary.a));
        return half4(refracted.rgb * half3(absorb) + half3(uniforms.secondary.rgb * spec * uniforms.secondary.a) * out_alpha, out_alpha);
    };
    const auto marched = [&](const auto& self, const float dist, const int steps) -> half4 {
        const float3 p = origin - float3(0.0F, 0.0F, dist);
        const float gap = field(p);
        const bool onward = steps > 1 && dist + gap <= thickness * 3.5F;
        return gap < 0.25F ? lit(p) : onward ? self(self, dist + gap, steps - 1) : swiftui_sample_clamped(layer, position, bounds);
    };
    return marched(marched, 0.0F, 32);
}

[[stitchable]] half4 water_caustic_refraction(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds) * uniforms.params0.x;
    const float t = uniforms.time * uniforms.params0.w;

    const auto octave = [&](const float index) -> float3 {
        constexpr float2 eps = float2(0.05F, 0.0F);
        const float4 p = float4(uv * metal::powr(1.85F, index) + t * float2(0.4F, -0.35F), t * 0.5F, 0.0F);
        const float n0 = gradient_noise(3, p, uniforms.seed);
        const float2 moved = float2(gradient_noise(3, p + eps.xyyy, uniforms.seed), gradient_noise(3, p + eps.yxyy, uniforms.seed));
        return metal::powr(0.55F, index) * float3((moved - n0) / eps.x, metal::powr(1.0F - metal::saturate(metal::abs(n0)), 4.0F));
    };
    const float3 waves = [&](const auto... index) { return (... + octave(index)); }(0.0F, 1.0F, 2.0F, 3.0F);
    const half4 refracted = swiftui_sample_clamped(layer, position + waves.xy * uniforms.params0.y, bounds);
    return refracted + half4(half3(uniforms.primary.rgb) * half(waves.z * uniforms.params0.z), 0.0H) * refracted.a;
}
