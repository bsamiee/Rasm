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

        const half4 tint = premul_safe(half4(uniforms.tint_color), half(coverage));
        const half4 edge = premul_safe(half4(uniforms.rim_color), half(sdf_aa_stroke(distance, uniforms.rim_width, px_w)));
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
    const auto field = [&](const float2 at) __attribute__((always_inline)) { return sdf_rounded_box(at, frame.zw, uniforms.corner_radius); };
    const float coverage = sdf_aa_fill(field(local), swiftui_pixel_width(position));
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto refracted = [&]() -> half4 {
        constexpr float2 eps = float2(0.75F, 0.0F);
        const float bezel = metal::max(uniforms.corner_radius, 0.25F * metal::min(frame.z, frame.w));
        const float4 edge = metal::smoothstep(-bezel, 0.0F, float4(field(local + eps.xy), field(local - eps.xy), field(local + eps.yx), field(local - eps.yx)));
        const float4 height = metal::sqrt(metal::max(1.0F - edge * edge, 0.0F));
        const float2 tilt = (height.yw - height.xz) * uniforms.thickness;
        const float3 normal = safe_normalize(float3(tilt, 2.0F * eps.x));
        const auto spectrum = [&](const auto tap) { return [&](const auto... index) { return (... + (tap(index) * half4(half3(optical_cie_d65_weights[index]), 0.2H))); }(0U, 1U, 2U, 3U, 4U); };
        const auto bent = [&](const uint index) __attribute__((always_inline)) {
            const float eta = 1.0F / cauchy_ior(uniforms.refractive_index, uniforms.dispersion, optical_cie_d65_lambdas[index]);
            const float2 offset = metal::refract(float3(0.0F, 0.0F, -1.0F), normal, eta).xy * uniforms.thickness * 12.0F;
            return swiftui_sample_clamped(layer, position + offset, bounds);
        };
        const half4 spectral = metal::any(tilt != 0.0F) ? spectrum(bent) : spectrum([&](const uint) { return base; });
        const half4 lens = blend_normal_premul(spectral, premul_safe(half4(uniforms.tint_color)));

        const float mismatch = (1.0F - uniforms.refractive_index) / (1.0F + uniforms.refractive_index);
        const float fresnel = fresnel_schlick(normal.z, mismatch * mismatch) * uniforms.fresnel_strength;
        const float2 sweep = float2(metal::fast::cos(uniforms.band_angle), metal::fast::sin(uniforms.band_angle));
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
    const float facing = metal::dot(grad, float2(-0.6F, -0.8F));
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const half4 glass = blend_normal_premul(base, premul_safe(half4(uniforms.primary), half(fill)));
    const half3 light = half3(uniforms.secondary.rgb) * half(stroke * metal::dot(metal::saturate(float2(facing, -facing)), strength));
    return metal::select(base, glass + half4(light, 0.0H) * glass.a, bool4(fill > 0.0F));
}

[[stitchable]] half4 glass_relief_surface(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 reach = float2(uniforms.params0.y, 0.0F);
    const auto alpha = [&](const float2 offset) { return float(swiftui_sample_clamped(layer, position + offset, bounds).a); };
    const float2 shift = uniforms.params0.x * float2(alpha(reach.xy) - alpha(-reach.xy), alpha(reach.yx) - alpha(-reach.yx));
    const float3 light = float3(metal::fast::cos(uniforms.params0.z), metal::fast::sin(uniforms.params0.z), 0.7F);
    const float spec = metal::saturate(metal::dot(safe_normalize(float3(-shift, 1.0F)), safe_normalize(light)));
    const half glint = half(metal::fast::powr(spec, 6.0F) * alpha(float2(0.0F)) * uniforms.primary.a);
    const half4 refracted = swiftui_sample_clamped(layer, position - shift, bounds);
    return refracted + half4(half3(uniforms.primary.rgb) * glint, 0.0H) * refracted.a;
}

[[stitchable]] half4 organic_liquid_glass(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float min_side = metal::min(half_size.x, half_size.y);
    const float2 local = position - swiftui_rect_center(bounds);
    const auto drift = [&] { return float2(metal::cos(uniforms.time * 1.4F), metal::sin(uniforms.time * 1.1F)) * min_side * 0.35F; };
    const float2 drop_offset = metal::any(uniforms.params1.xy != 0.0F) ? (uniforms.params1.xy - 0.5F) * bounds.zw : drift();

    const float d_main = sdf_continuous_squircle(local, half_size * 0.78F, min_side * 0.32F);
    const float d_blob = metal::fast::length(local - drop_offset) - min_side * uniforms.params0.y;
    const auto [d, share] = sdf_smin_cubic_blend(d_main, d_blob, metal::max(uniforms.params0.x, 8.0F));
    const float px_w = swiftui_pixel_width(position);
    const float shadow = sdf_analytic_shadow(d - 2.0F, metal::max(uniforms.params0.z, 4.0F));
    const float fill = sdf_aa_fill(d, metal::max(px_w, 1.0F));
    const float rim = metal::smoothstep(-min_side * 0.35F, 0.0F, d);
    const half sheen = half(sdf_aa_stroke(d, 1.5F, px_w) * 0.45F + rim * 0.18F);

    const float2 shift = safe_normalize(local - drop_offset * share) * (rim * uniforms.params0.w);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const half4 shadowed = blend_normal_premul(base, premul_safe(half4(uniforms.secondary), half(shadow)));
    const auto lit = [&]() -> half4 {
        const half4 refracted = swiftui_sample_clamped(layer, position - shift, bounds);
        const half4 glass = blend_normal_premul(refracted, premul_safe(half4(uniforms.primary)));
        return glass + half4(half3(sheen), 0.0H) * glass.a;
    };
    return fill > 0.0F ? metal::mix(shadowed, lit(), half(fill)) : shadow > 0.005F ? shadowed : base;
}

[[stitchable]] half4 orbiting_refractive_drops(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 center = swiftui_rect_center(bounds);
    const float min_side = metal::min(bounds.z, bounds.w) * 0.5F;
    const float count = metal::trunc(uniforms.params0.x);
    const float drop_radius = metal::min(uniforms.params0.y, min_side * 0.5F);
    const float orbit_radius = metal::min(uniforms.params0.z, min_side * 0.85F);
    const float smooth_k = metal::max(uniforms.params0.w, 6.0F);
    const float lead = uniforms.time * 0.9F;
    const float spacing = uniforms.time * 0.15F + math_tau / count;
    const float2 spin = float2(metal::cos(spacing), metal::sin(spacing));
    const metal::float2x2 turn = metal::float2x2(spin, float2(-spin.y, spin.x));

    const auto merged = [&](const auto& self, const float3 held, const float3 orbit) -> float3 {
        const float2 delta = position - (center + orbit.xy * orbit_radius);
        const auto [nearest, share] = sdf_smin_cubic_blend(held.z, metal::fast::length(delta) - drop_radius, smooth_k);
        const float3 state = float3(metal::mix(held.xy, safe_normalize(delta), share), nearest);
        return orbit.z > 1.0F ? self(self, state, float3(turn * orbit.xy, orbit.z - 1.0F)) : state;
    };
    const float3 drops = merged(merged, float3(0.0F, 0.0F, FLT_MAX), float3(metal::cos(lead), metal::sin(lead), count));

    const float px_w = swiftui_pixel_width(position);
    const float fill = sdf_aa_fill(drops.z, px_w);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto lit = [&]() -> half4 {
        const float rim = metal::smoothstep(-drop_radius * 0.8F, 0.0F, drops.z);
        const float light = fresnel_schlick(1.0F - rim, 0.04F) * uniforms.primary.a + sdf_aa_stroke(drops.z, 1.0F, px_w) * 0.35F;
        const half4 refracted = swiftui_sample_clamped(layer, position - drops.xy * (rim * drop_radius * 0.55F), bounds);
        return refracted + half4(half3(uniforms.primary.rgb) * half(light), 0.0H) * refracted.a;
    };
    return fill > 0.0F ? metal::mix(base, lit(), half(fill)) : base;
}

[[stitchable]] half4 volumetric_jelly_sdf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float thickness = metal::max(uniforms.params0.x, 4.0F);
    const float2 local = position - swiftui_rect_center(bounds);
    const float2 extent = swiftui_rect_half_size(bounds) * 0.72F;
    const float2 inverse_stretch = 1.0F / (1.0F + uniforms.params0.y * float2(1.0F, -0.5F));
    const auto slab = [&](const float2 at) __attribute__((always_inline)) -> float2 {
        const float wave = 0.06F * thickness * metal::sin(at.x * 0.08F + uniforms.time * 3.0F) * metal::cos(at.y * 0.08F - uniforms.time * 2.4F);
        return float2(sdf_rounded_box(at * inverse_stretch, extent, metal::min(extent.x, extent.y) * 0.35F), wave);
    };
    const auto field = [&](const float2 plane, const float depth) -> float {
        const float2 q = float2(plane.x, metal::abs(depth) - thickness + plane.y);
        return metal::fast::length(metal::max(q, 0.0F)) + metal::min(metal::max(q.x, q.y), 0.0F) - 2.0F;
    };
    const float2 column = slab(local);

    const auto lit = [&](const float depth) -> half4 {
        constexpr float2 eps = float2(0.6F, 0.0F);
        const auto across = [&](const float2 offset) __attribute__((always_inline)) { return field(slab(local + offset), depth) - field(slab(local - offset), depth); };
        const float3 n = safe_normalize(float3(across(eps.xy), across(eps.yx), field(column, depth + eps.x) - field(column, depth - eps.x)));
        const float path_len = metal::max(2.0F * metal::abs(depth), 1.0F);
        const float3 absorb = metal::fast::exp((uniforms.primary.rgb - 1.0F) * (uniforms.params0.z * path_len));
        const float spec = metal::fast::powr(metal::saturate(metal::dot(n, safe_normalize(float3(-0.5F, -0.6F, 0.8F)))), 18.0F);
        const half4 refracted = swiftui_sample_clamped(layer, position + n.xy * (thickness * 0.65F), bounds);
        const half out_alpha = metal::max(refracted.a, half(uniforms.primary.a));
        return half4(refracted.rgb * half3(absorb) + half3(uniforms.secondary.rgb * spec * uniforms.secondary.a) * out_alpha, out_alpha);
    };
    const auto marched = [&](const auto& self, const float dist, const int steps) -> half4 {
        const float depth = thickness * 1.6F - dist;
        const float gap = field(column, depth);
        const bool onward = steps > 1 && dist + gap <= thickness * 3.5F;
        return gap < 0.25F ? lit(depth) : onward ? self(self, dist + gap, steps - 1) : swiftui_sample_clamped(layer, position, bounds);
    };
    return marched(marched, 0.0F, 32);
}

[[stitchable]] half4 water_caustic_refraction(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds) * uniforms.params0.x;
    const float t = uniforms.time * uniforms.params0.w;
    const float4 shift = gradient_shift(uniforms.seed);

    const auto octave = [&](const float2 level) -> float3 {
        constexpr float2 eps = float2(0.05F, 0.0F);
        const float4 p = float4(uv * level.x + t * float2(0.4F, -0.35F), t * 0.5F, 0.0F);
        const float n0 = gradient_noise(3, p, uniforms.seed, shift);
        const float2 moved = float2(gradient_noise(3, p + eps.xyyy, uniforms.seed, shift), gradient_noise(3, p + eps.yxyy, uniforms.seed, shift));
        return level.y * float3((moved - n0) / eps.x, metal::fast::powr(1.0F - metal::saturate(metal::abs(n0)), 4.0F));
    };
    constexpr float2 ratio = float2(1.85F, 0.55F);
    const float3 waves = [&](const auto... level) { return (... + octave(level)); }(float2(1.0F), ratio, ratio * ratio, ratio * ratio * ratio);
    const half4 refracted = swiftui_sample_clamped(layer, position + waves.xy * uniforms.params0.y, bounds);
    return refracted + half4(half3(uniforms.primary.rgb) * half(waves.z * uniforms.params0.z), 0.0H) * refracted.a;
}
