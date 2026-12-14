#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "glass/glass_optics.h"
#include "graphics/effects/effects.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto layer_taps(const SwiftUI::Layer layer, const float4 bounds) {
    return [=](const float2 at) __attribute__((always_inline)) { return swiftui_sample_clamped(layer, at, bounds); };
}

static inline auto placed_region(const float4 region, const float4 bounds) -> float4 { return metal::all(region.zw > 0.0F) ? float4(bounds.xy + region.xy, region.zw) : bounds; }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[stitchable]] half4 clear_glass_surface(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_tint_color, const half4 arg_rim_color, const float material) {
    const shader_clear_glass_uniforms uniforms = load_uniforms<shader_clear_glass_uniforms>(ptr, size);
    const float4 region = placed_region(uniforms.bounds, bounds);
    const Glass_site site{float4(swiftui_rect_center(region), swiftui_rect_half_size(region)),
        swiftui_sample_inside(layer, position, bounds),
        arg_tint_color,
        arg_rim_color,
        position,
        swiftui_pixel_width(position),
        Optical_material(uint(material)),
        true};
    const auto sample = layer_taps(layer, bounds);
    const auto scattered = [&](const half4 refracted, const float2 source) -> half4 {
        const float2 reach = float2(0.5F + uniforms.frost * 0.75F, 0.0F);
        const auto ring = [&](const float2 x, const float2 y) { return sample(source + x) + sample(source - x) + sample(source + y) + sample(source - y); };
        const half4 centered = (refracted * 4.0H + ring(reach.xy, reach.yx)) * 0.125H;
        return uniforms.frost >= 2.0F ? (centered * 4.0H + ring(reach.xx, float2(reach.x, -reach.x))) * 0.125H : centered;
    };
    return clear_glass(site, uniforms, sample, [&](const half4 refracted, const float2 source) {
        return uniforms.frost > 0.0F ? metal::mix(refracted, scattered(refracted, source), half(metal::saturate(0.32F * uniforms.frost))) : refracted;
    });
}

[[stitchable]] half4 liquid_lens_surface(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_tint_color, const half4 arg_rim_color, const float material) {
    const shader_liquid_lens_uniforms uniforms = load_uniforms<shader_liquid_lens_uniforms>(ptr, size);
    const float4 region = placed_region(uniforms.bounds, bounds);
    const float4 frame =
        metal::all(uniforms.extent > 0.0F) ? float4(bounds.xy + uniforms.center, uniforms.extent) : float4(swiftui_rect_center(region), swiftui_rect_half_size(region));
    const Glass_site site{frame,
        swiftui_sample_inside(layer, position, bounds),
        arg_tint_color,
        arg_rim_color,
        position,
        swiftui_pixel_width(position),
        Optical_material(uint(material)),
        true};
    return liquid_lens(site, uniforms, layer_taps(layer, bounds));
}

[[stitchable]] half4 glass_enclosure_bevel(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float2 local = position - swiftui_rect_center(bounds);
    const float bevel_width = metal::max(uniforms.params0.y, 1.5F);
    const auto field = [&](const float2 at) { return sdf_continuous_squircle(at, half_size, uniforms.params0.x); };
    const float dist = field(local);
    const float px_w = swiftui_pixel_width(position);
    const float fill = sdf_aa_fill(dist, px_w);
    const float stroke = sdf_aa_stroke(dist + bevel_width * 0.5F, bevel_width, px_w);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto beveled = [&](const half4 glass) -> half4 {
        const float2 strength = metal::min(uniforms.params0.zw, 2.0F) * float2(1.0F, 0.45F);
        const float2 grad = safe_normalize(float2(field(local + float2(1.0F, 0.0F)), field(local + float2(0.0F, 1.0F))) - dist);
        const float facing = metal::dot(grad, float2(-0.6F, -0.8F));
        return screen_surface(glass, unpremultiply(arg_secondary).rgb * half(stroke * metal::dot(metal::saturate(float2(facing, -facing)), strength)));
    };
    const half4 glass = blend_normal_premul(base, arg_primary * half(fill));
    return fill <= 0.0F ? base : stroke > 0.0F ? beveled(glass) : glass;
}

[[stitchable]] half4 glass_relief_surface(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto alpha = [&](const float2 offset) { return float(swiftui_sample_clamped(layer, position + offset, bounds).a); };
    const float2 shift = uniforms.params0.x * central_difference(alpha, float2(0.0F), uniforms.params0.y);
    const float3 light = float3(bearing(uniforms.params0.z), 0.7F);
    const float spec = metal::saturate(metal::dot(safe_normalize(float3(-shift, 1.0F)), safe_normalize(light)));
    const half glint = half(metal::powr(spec, 6.0F) * alpha(float2(0.0F)));
    return screen_surface(swiftui_sample_clamped(layer, position - shift, bounds), arg_primary.rgb * glint);
}

[[stitchable]] half4 organic_liquid_glass(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float min_side = metal::min(half_size.x, half_size.y);
    const float2 local = position - swiftui_rect_center(bounds);
    const auto drift = [&] { return float2(metal::cos(uniforms.time * 1.4F), metal::sin(uniforms.time * 1.1F)) * min_side * 0.35F; };
    const float2 drop_offset = metal::any(uniforms.params1.xy != 0.0F) ? (uniforms.params1.xy - 0.5F) * bounds.zw : drift();

    const float d_main = sdf_continuous_squircle(local, half_size * 0.78F, min_side * 0.32F);
    const float d_blob = metal::length(local - drop_offset) - min_side * uniforms.params0.y;
    const auto [d, share] = sdf_smin_cubic_blend(d_main, d_blob, metal::max(uniforms.params0.x, 8.0F));
    const float px_w = swiftui_pixel_width(position);
    const float shadow = sdf_analytic_shadow(d - 2.0F, metal::max(uniforms.params0.z, 4.0F));
    const float fill = sdf_aa_fill(d, metal::max(px_w, 1.0F));
    const float rim = metal::smoothstep(-min_side * 0.35F, 0.0F, d);
    const half sheen = half(sdf_aa_stroke(d, 1.5F, px_w) * 0.45F + rim * 0.18F);

    const float2 shift = safe_normalize(local - drop_offset * share) * (rim * uniforms.params0.w);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const half4 shadowed = blend_normal_premul(base, arg_secondary * half(shadow));
    const auto lit = [&]() -> half4 {
        const half4 refracted = swiftui_sample_clamped(layer, position - shift, bounds);
        const half4 glass = blend_normal_premul(refracted, arg_primary);
        return screen_surface(glass, half3(sheen));
    };
    return fill > 0.0F ? metal::mix(shadowed, lit(), half(fill)) : shadow > 0.005F ? shadowed : base;
}

[[stitchable]] half4 orbiting_refractive_drops(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float2 center = swiftui_rect_center(bounds);
    const float min_side = metal::min(bounds.z, bounds.w) * 0.5F;
    const float count = metal::max(1.0F, metal::trunc(uniforms.params0.x));
    const float drop_radius = metal::min(uniforms.params0.y, min_side * 0.5F);
    const float orbit_radius = metal::min(uniforms.params0.z, min_side * 0.85F);
    const float smooth_k = metal::max(uniforms.params0.w, 6.0F);
    const float lead = uniforms.time * 0.9F;
    const float spacing = uniforms.time * 0.15F + math_tau / count;
    const metal::float2x2 turn = rotation(spacing);

    const auto merged = [&](const auto& self, const float3 held, const float3 orbit) -> float3 {
        const float2 delta = position - (center + orbit.xy * orbit_radius);
        const auto [nearest, share] = sdf_smin_cubic_blend(held.z, metal::length(delta) - drop_radius, smooth_k);
        const float3 state = float3(metal::mix(held.xy, safe_normalize(delta), share), nearest);
        return orbit.z > 1.0F ? self(self, state, float3(turn * orbit.xy, orbit.z - 1.0F)) : state;
    };
    const float3 drops = merged(merged, float3(0.0F, 0.0F, FLT_MAX), float3(bearing(lead), count));

    const float px_w = swiftui_pixel_width(position);
    const float fill = sdf_aa_fill(drops.z, px_w);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const auto lit = [&]() -> half4 {
        const float rim = metal::smoothstep(-drop_radius * 0.8F, 0.0F, drops.z);
        const float light = fresnel_schlick(1.0F - rim, 0.04F) * primary.a + sdf_aa_stroke(drops.z, 1.0F, px_w) * 0.35F;
        const half4 refracted = swiftui_sample_clamped(layer, position - drops.xy * (rim * drop_radius * 0.55F * uniforms.params1.x), bounds);
        return screen_surface(refracted, half3(primary.rgb) * half(light));
    };
    return fill > 0.0F ? metal::mix(base, lit(), half(fill)) : base;
}

[[stitchable]] half4 volumetric_jelly_sdf(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float thickness = metal::max(uniforms.params0.x, 4.0F);
    const float2 local = position - swiftui_rect_center(bounds);
    const float2 extent = swiftui_rect_half_size(bounds) * 0.72F;
    const float2 inverse_stretch = 1.0F / (1.0F + uniforms.params0.y * float2(1.0F, -0.5F));
    const auto edge = [&](const float2 at) { return sdf_rounded_box(at * inverse_stretch, extent, metal::min(extent.x, extent.y) * 0.35F); };
    const float rounding = metal::max(edge(local), 0.0F);

    const auto lit = [&]() -> half4 {
        constexpr float frequency = 0.08F;
        constexpr float reach = 0.6F;
        const float2 phase = local * frequency + uniforms.time * float2(3.0F, -2.4F);
        const float2 sine = metal::sin(phase);
        const float2 cosine = metal::cos(phase);
        const float swell = 0.06F * thickness;
        const float2 profile = float2(rounding, metal::sqrt(4.0F - rounding * rounding));
        const float depth = thickness - swell * sine.x * cosine.y + profile.y;
        const float2 side = rounding > 0.0F ? central_difference(edge, local, reach) / (2.0F * reach) : float2(0.0F);
        const float2 ripple = swell * frequency * float2(cosine.x * cosine.y, -sine.x * sine.y);
        const float3 n = safe_normalize(float3(profile.x * side + profile.y * ripple, profile.y));
        const float3 absorb = metal::exp((primary.rgb - 1.0F) * (uniforms.params0.z * 2.0F * depth));
        const float spec = metal::powr(metal::saturate(metal::dot(n, safe_normalize(float3(-0.5F, -0.6F, 0.8F)))), 18.0F);
        const half4 refracted = swiftui_sample_clamped(layer, position + n.xy * (thickness * 0.65F), bounds);
        const half out_alpha = metal::max(refracted.a, half(metal::saturate(primary.a)));
        const half4 absorbed = half4(metal::min(refracted.rgb * half3(absorb), half3(out_alpha)), out_alpha);
        return screen_surface(absorbed, arg_secondary.rgb * half(spec));
    };
    return rounding < 2.0F ? lit() : swiftui_sample_clamped(layer, position, bounds);
}

[[stitchable]] half4 water_caustic_refraction(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float2 uv = swiftui_normalized_uv(position, bounds) * uniforms.params0.x;
    const float t = uniforms.time * uniforms.params0.w;
    const float4 shift = gradient_shift(uniforms.seed);

    const auto octave = [&](const float2 level) -> float3 {
        constexpr float2 eps = float2(0.05F, 0.0F);
        const float4 p = float4(uv * level.x + t * float2(0.4F, -0.35F), t * 0.5F, 0.0F);
        const float n0 = gradient_noise(3, p, uniforms.seed, shift);
        const float2 moved = float2(gradient_noise(3, p + eps.xyyy, uniforms.seed, shift), gradient_noise(3, p + eps.yxyy, uniforms.seed, shift));
        return level.y * float3((moved - n0) / eps.x, metal::powr(1.0F - metal::saturate(metal::abs(n0)), 4.0F));
    };
    constexpr float2 ratio = float2(1.85F, 0.55F);
    const float3 waves = [&](const auto... level) { return (... + octave(level)); }(float2(1.0F), ratio, ratio * ratio, ratio * ratio * ratio);
    const half4 refracted = swiftui_sample_clamped(layer, position + waves.xy * uniforms.params0.y, bounds);
    return swiftui_contains(position, bounds) ? screen_surface(refracted, half3(primary.rgb) * half(waves.z * uniforms.params0.z)) : half4(0.0H);
}
