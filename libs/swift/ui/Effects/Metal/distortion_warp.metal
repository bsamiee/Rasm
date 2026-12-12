#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effects.h"
#include "graphics/shading/color.h"
#include "graphics/shading/distortion.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "ripple.h"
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
    const float reach = metal::max(metal::fast::length(swiftui_rect_half_size(bounds)), 1.0F);
    return center + distorted({k1, k2, p1, p2, uniforms.params1.x, INFINITY}, (position - center) / reach).value * (reach * uniforms.params1.y);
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
    const float falloff = metal::max(1.0F - metal::fast::length(delta) / radius, 0.0F);
    const float pull = falloff * falloff * strength;
    return position + metal::float3x2(-pull * uniforms.params0.zw, -0.5F * pull * delta, rotation(pull) * delta - delta) * float3(uniforms.mode == uint3(0U, 1U, 2U));
}

[[stitchable]] float2 wave_equation_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto [frequency, speed, amplitude, damping] = uniforms.params0;
    const float2 radial = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float reach = metal::fast::length(radial);
    return position + safe_normalize(radial) * (amplitude * metal::fast::exp(-reach * damping) * metal::fast::cos(reach * frequency * math_tau - uniforms.time * speed));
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
    const auto wave = [&](const float4 origin_time, const float4 shape) {
        const auto [amplitude, frequency, speed, decay] = shape;
        const float elapsed = origin_time.z;
        const float2 delta = position - bounds.xy - origin_time.xy;
        const float lag = metal::fast::length(delta) - speed * elapsed;
        const float ring = elapsed > 0.0F ? metal::fast::exp(-metal::abs(lag) * decay - 0.9F * elapsed) : 0.0F;
        const float crest = metal::saturate(metal::abs(amplitude) / 32.0F) * metal::max(metal::fast::cos(lag * frequency), 0.0F);
        return ring * float3(safe_normalize(delta) * (amplitude * metal::fast::sin(lag * frequency)), crest);
    };
    const auto summed = [&](const auto& self, const float3 sum, const uint index) -> float3 {
        return index < metal::min(uniforms.count, uint(sizeof(uniforms.waves) / sizeof(uniforms.waves[0])))
                   ? self(self, sum + wave(uniforms.waves[index].origin_time, uniforms.waves[index].amp_freq_speed_decay), index + 1U)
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
    constexpr int slots = 8;
    const float low = uniforms.params0.x;
    const float high = uniforms.params0.y;
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const float level = float(rec709_luma(unpremultiply(center).rgb));
    const auto ordered = [&](const auto... index) {
        const float2 direction = uniforms.mode == 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
        const float spacing = uniforms.params0.z / float(slots);
        const int selected = metal::clamp(int(metal::fract(metal::dot(position - bounds.xy, direction) / uniforms.params0.z) * float(slots)), 0, slots - 1);
        const metal::array<half4, slots> samples = {((index == selected) ? center : tap(direction * (spacing * float(index - selected))))...};
        const metal::array<float, slots> levels = {(samples[uint(index)].a > 0.0H ? float(rec709_luma(unpremultiply(samples[uint(index)]).rgb)) : INFINITY)...};
        const auto edge = [&](const auto& self, const int current, const int step) -> int {
            return current >= 0 && current < slots && (levels[uint(current)] >= low && levels[uint(current)] <= high) ? self(self, current + step, step) : current - step;
        };
        const int first = edge(edge, selected - 1, -1);
        const int last = edge(edge, selected + 1, 1);
        const auto candidate = [&](const int slot) {
            const float pivot = levels[uint(slot)];
            const int rank = (... + int(index >= first && index <= last && (levels[uint(index)] < pivot || (levels[uint(index)] == pivot && index < slot))));
            return slot >= first && slot <= last && rank == selected - first ? samples[uint(slot)] : half4(0.0H);
        };
        return (... + candidate(index));
    };
    return center.a > 0.0H && level >= low && level <= high ? ordered(0, 1, 2, 3, 4, 5, 6, 7) : center;
}
