#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/effects.h"
#include "graphics/effects/ripple.h"
#include "graphics/shading/color.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISTORTIONS]

[[stitchable]] float2 heat_vibration_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [amplitude, frequency, speed] = uniforms.params0.xyz;
    const float2 at = swiftui_normalized_uv(position, bounds) * frequency;
    const float rise = uniforms.time * speed;
    const float sway = gradient_noise(2, float4(at.x, at.y + rise, 0.0F, 0.0F), uniforms.seed);
    const float bob = gradient_noise(2, float4(at.x + 31.7F, at.y + rise * 1.13F, 0.0F, 0.0F), uniforms.seed + 3U);
    return position + float2(sway, bob) * amplitude;
}

[[stitchable]] float2 brown_conrady_lens_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [k1, k2, p1, p2] = uniforms.params0;
    const float2 center = swiftui_rect_center(bounds);
    const float reach = metal::max(metal::length(swiftui_rect_half_size(bounds)), 1.0F);
    return center + distorted({k1, k2, p1, p2, uniforms.params1.x, INFINITY}, (position - center) / reach) * (reach * uniforms.params1.y);
}

[[stitchable]] float2 projection_reproject(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float2 center = swiftui_rect_center(bounds);
    const float depth = metal::max(1.0F + metal::dot(swiftui_normalized_uv(position, bounds) - 0.5F, uniforms.params0.xy), 0.2F);
    return center + (position - center) / (depth * uniforms.params0.z);
}

[[stitchable]] float2 curved_edge_scroll_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [edge_band, curl] = uniforms.params0.xy;
    const float down = swiftui_normalized_uv(position, bounds).y;
    const auto [top, bottom] = 1.0F - metal::smoothstep(0.0F, edge_band, float2(down, 1.0F - down));
    return position + curl * float2((position.x - swiftui_rect_center(bounds).x) * metal::copysign(0.015F, curl) * (top + bottom), top - bottom);
}

[[stitchable]] float2 interactive_liquify(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [radius, strength] = uniforms.params1.xy;
    const float2 delta = position - bounds.xy - bounds.zw * uniforms.params0.xy;
    const float falloff = metal::max(1.0F - metal::length(delta) / radius, 0.0F);
    const float pull = falloff * falloff * strength;
    return position + metal::float3x2(-pull * uniforms.params0.zw, -0.5F * pull * delta, rotation(pull) * delta - delta) * float3(uniforms.mode == uint3(0U, 1U, 2U));
}

[[stitchable]] float2 wave_equation_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [frequency, speed, amplitude, damping] = uniforms.params0;
    const float2 radial = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float reach = metal::length(radial);
    return position + safe_normalize(radial) * (amplitude * metal::exp(-reach * damping) * metal::cos(reach * frequency * math_tau - uniforms.time * speed));
}

[[stitchable]] float2 mesh_deform_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float2 centered = swiftui_normalized_uv(position, bounds) - 0.5F;
    const auto [bulge, twist] = uniforms.params0.zw * (1.0F - metal::saturate(metal::length_squared(centered) * float2(4.0F, 2.0F)));
    return swiftui_rect_center(bounds) + (rotation(twist) * centered * (1.0F + bulge) + uniforms.params0.xy) * bounds.zw;
}

// --- [LAYERS]

[[stitchable]] half4 multi_wave_ripple(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_ripple_uniforms>(ptr, size);
    const auto wave = [&](const float4 origin_time_crest, const float4 shape) {
        const auto [amplitude, frequency, speed, decay] = shape;
        const float elapsed = origin_time_crest.z;
        const float2 delta = position - bounds.xy - origin_time_crest.xy;
        const float lag = metal::length(delta) - speed * elapsed;
        const float ring = elapsed > 0.0F ? metal::exp(-metal::abs(lag) * decay) : 0.0F;
        const auto [crest, slope] = bearing(lag * frequency);
        return ring * float3(safe_normalize(delta) * (amplitude * slope), origin_time_crest.w * metal::max(crest, 0.0F));
    };
    const auto summed = [&](const auto& self, const float3 sum, const uint index) -> float3 {
        return index < metal::min(uniforms.count, uint(sizeof(uniforms.waves) / sizeof(uniforms.waves[0])))
                   ? self(self, sum + wave(uniforms.waves[index].origin_time_crest, uniforms.waves[index].amp_freq_speed_decay), index + 1U)
                   : sum;
    };
    const float3 ripple = summed(summed, float3(0.0F), 0U);
    return screen_surface(swiftui_sample_inside(layer, position - ripple.xy, bounds), half3(half(ripple.z)));
}

[[stitchable]] half4 parametric_displacement(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto tap = tapped(layer, position, bounds);
    const float2 slope = central_difference([&](const float2 offset) { return float(rec709_luma(tap(offset).rgb)); }, float2(0.0F), 1.0F);
    return tap(metal::clamp(slope, -1.0F, 1.0F) * uniforms.params0.x);
}

[[stitchable]] half4 emboss_relief(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto tap = tapped(layer, position, bounds);
    return map_straight(tap(float2(0.0F)), [&](const half3 rgb) {
        const auto height = [&](const float2 offset) { return rec709_luma(unpremultiply(tap(offset)).rgb); };
        const half relief = half(uniforms.params0.x) * (height(uniforms.params0.zw) - height(-uniforms.params0.zw));
        return metal::saturate(metal::mix(rgb, 0.5H, half(uniforms.params0.y)) + relief);
    });
}

[[stitchable]] half4 pixel_sort_spans(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float pitch = uniforms.params0.z;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const auto level = [](const half4 color) { return float(rec709_luma(unpremultiply(color).rgb)); };
    const auto spanned = [&](const half4 color) { return color.a > 0.0H && level(color) >= uniforms.params0.x && level(color) <= uniforms.params0.y; };
    const auto ordered = [&](const auto... index) {
        constexpr uint slots = sizeof...(index);
        const float2 direction = uniforms.mode == 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
        const uint selected = metal::min(uint(metal::fract(metal::dot(position - bounds.xy, direction) / pitch) * float(slots)), slots - 1U);
        const metal::array<half4, slots> samples = {(index == selected ? center : tap(direction * (pitch / float(slots) * (float(index) - float(selected)))))...};
        const uint inside = (... | (uint(spanned(samples[index])) << index));
        const uint before = metal::clz(~(inside << (slots - selected) << (32U - slots)));
        const uint through = selected + metal::ctz(~(inside >> selected));
        const auto held = [&](const uint slot) { return slot >= selected - before && slot < through; };
        const auto levels = [&](const uint first) { return float4(level(samples[first]), level(samples[first + 1U]), level(samples[first + 2U]), level(samples[first + 3U])); };
        const uint4 low(0U, 1U, 2U, 3U);
        const uint4 high = low + 4U;
        const float4 near = levels(0U);
        const float4 far = levels(4U);
        const bool4 near_held = low >= selected - before && low < through;
        const bool4 far_held = high >= selected - before && high < through;
        const auto candidate = [&](const uint slot) {
            const float pivot = slot < 4U ? near[slot] : far[slot - 4U];
            const uint4 under = uint4(near_held && (near < pivot || (near == pivot && low < slot))) + uint4(far_held && (far < pivot || (far == pivot && high < slot)));
            return held(slot) && under.x + under.y + under.z + under.w == before ? samples[slot] : half4(0.0H);
        };
        return (... + candidate(index));
    };
    return spanned(center) ? ordered(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U) : center;
}
