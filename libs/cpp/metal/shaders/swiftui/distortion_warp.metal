#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/distortion.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/swiftui.h"
#include "metal/shaders/shared/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] half4 multi_wave_ripple(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_ripple_uniforms uniforms = load_uniforms<Swiftui_ripple_uniforms>(ptr, size);
    const auto rippled = [&](const auto& self, const float3 sum, const uint index) -> float3 {
        const auto [origin_time, shape] = static_cast<const device Swiftui_ripple_uniforms*>(ptr)->waves[index];
        const auto [amplitude, freq, speed, decay] = shape;
        const float elapsed = uniforms.time - origin_time.z;
        const float2 delta = position - origin_time.xy;
        const float lag = metal::fast::length(delta) - speed * elapsed;
        const float ring = metal::fast::exp(-metal::abs(lag) * decay - elapsed * 0.9F);
        const float phase = lag * freq;
        const float3 next =
            sum + metal::select(float3(0.0F), ring * float3(safe_normalize(delta) * (amplitude * metal::fast::sin(phase)), 0.25F * metal::max(metal::fast::cos(phase), 0.0F)), bool3(elapsed > 0.0F));
        return index + 1U < metal::min(uniforms.count, uint(sizeof(uniforms.waves) / sizeof(uniforms.waves[0]))) ? self(self, next, index + 1U) : next;
    };
    const float3 ripple = uniforms.count > 0U ? rippled(rippled, float3(0.0F), 0U) : float3(0.0F);
    const half4 sampled = swiftui_sample_clamped(layer, position - ripple.xy, bounds);
    return sampled + half4(half3(half(ripple.z)), 0.0H) * sampled.a;
}

[[stitchable]] float2 heat_vibration_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const auto [amplitude, freq, speed] = uniforms.params0.xyz;
    const float2 uv = swiftui_normalized_uv(position, bounds) * metal::max(freq, 1.0F);
    const float t = uniforms.time * speed;
    const float dx = gradient_noise(2, float4(uv + float2(0.0F, t), 0.0F, 0.0F), uniforms.seed);
    const float dy = gradient_noise(2, float4(uv + float2(31.7F, t * 1.13F), 0.0F, 0.0F), uniforms.seed + 3U);
    return position + float2(dx, dy) * amplitude;
}

[[stitchable]] half4 parametric_displacement(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    constexpr float2 reach = float2(1.0F, 0.0F);
    const auto sampled = [&](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds).rgb; };
    const half2 grad = half2(swiftui_luma(sampled(reach.xy) - sampled(-reach.xy)), swiftui_luma(sampled(reach.yx) - sampled(-reach.yx)));
    return swiftui_sample_clamped(layer, position + float2(grad) * uniforms.params0.x, bounds);
}

[[stitchable]] float2 brown_conrady_lens_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const auto [k1, k2, p1, p2] = uniforms.params0;
    const rasm_metal_lens_distortion_parameters lens = {k1, k2, p1, p2, uniforms.params1.x, INFINITY};
    const float2 center = swiftui_rect_center(bounds);
    const float half_diag = metal::max(metal::fast::length(swiftui_rect_half_size(bounds)), 1.0F);
    const float2 warped = applied(lens, (position - center) / half_diag);
    return center + warped * (half_diag * metal::max(uniforms.params1.y, 0.25F));
}

[[stitchable]] float2 projection_reproject(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float zoom = metal::max(uniforms.params0.z, 0.25F);
    const float denom = metal::max(1.0F + metal::dot(uv, uniforms.params0.xy), 0.2F);
    const float2 projected = uv / (denom * zoom) + 0.5F;
    return bounds.xy + projected * bounds.zw;
}

[[stitchable]] float2 curved_edge_scroll_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float edge_band = metal::clamp(uniforms.params0.x, 0.05F, 0.5F);
    const float curl = uniforms.params0.y;
    const auto [top, bottom] = 1.0F - metal::smoothstep(0.0F, edge_band, float2(uv.y, 1.0F - uv.y));
    const float squeeze = 1.0F + (top + bottom) * metal::abs(curl) * 0.015F;
    return float2(bounds.x + ((uv.x - 0.5F) * squeeze + 0.5F) * bounds.z, position.y + (top - bottom) * curl);
}

[[stitchable]] half4 emboss_relief(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const auto embossed = [&]() -> half4 {
        const auto [strength, gray] = uniforms.params0.xy;
        const auto straight = [&](const float2 offset) { return swiftui_unpremul(swiftui_sample_clamped(layer, position + offset, bounds)).rgb; };
        const half relief = half(float(swiftui_luma(straight(uniforms.params0.zw) - straight(-uniforms.params0.zw))) * strength);
        const half3 base = metal::mix(center.rgb / center.a, half3(0.5H), half(metal::saturate(gray)));
        return premul_safe(half4(metal::saturate(base + relief), center.a));
    };
    return center.a < 1e-4H ? center : embossed();
}

[[stitchable]] half4 pixel_sort_spans(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    constexpr int reach = 4;
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 stride = float2(bool2(uniforms.mode == 0U, uniforms.mode != 0U)) * (metal::clamp(uniforms.params0.z, 1.0F, 32.0F) / float(reach));
    const auto banded = [&](const half4 color) -> float {
        const float luma = float(swiftui_luma(color.rgb));
        return metal::select(NAN, luma, luma >= uniforms.params0.x && luma <= uniforms.params0.y);
    };
    const auto brightest = [&](const auto& self, const half4 held, const float peak, const int tap) -> half4 {
        const half4 color = swiftui_sample_clamped(layer, position + stride * float(tap + int(tap >= 0)), bounds);
        const float luma = banded(color);
        const half4 best = metal::select(held, color, bool4(luma > peak));
        return tap + 1 < reach ? self(self, best, metal::fmax(peak, luma), tap + 1) : best;
    };
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float center_luma = banded(center);
    return metal::isnan(center_luma) ? center : brightest(brightest, center, center_luma, -reach);
}

[[stitchable]] float2 interactive_liquify(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 delta = position - (bounds.xy + bounds.zw * uniforms.params0.xy);
    const float falloff = metal::max(1.0F - metal::fast::length(delta) / metal::max(uniforms.params1.x, 1.0F), 0.0F);
    const float pull = falloff * falloff * uniforms.params1.y;
    const float3 share = uniforms.mode == 2U ? float3(0.0F, metal::fast::cos(pull) - 1.0F, metal::fast::sin(pull)) : uniforms.mode == 1U ? float3(0.0F, -0.5F * pull, 0.0F) : float3(-pull, 0.0F, 0.0F);
    return position + metal::float3x2(uniforms.params0.zw, delta, float2(-delta.y, delta.x)) * share;
}

[[stitchable]] float2 wave_equation_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const auto [freq, speed, amp, damping] = uniforms.params0;
    const float2 radial = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float r = metal::fast::length(radial);
    const float env = metal::fast::exp(-r * metal::max(damping, 0.0F));
    const float phase = r * metal::max(freq, 1.0F) * math_tau - uniforms.time * speed;
    return position + safe_normalize(radial) * (metal::fast::cos(phase) * amp * env);
}

[[stitchable]] float2 mesh_deform_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 centered = swiftui_normalized_uv(position, bounds) - 0.5F;
    const auto [bulge, theta] = uniforms.params0.zw * (1.0F - metal::saturate(metal::length_squared(centered) * float2(4.0F, 2.0F)));
    const float2 turn = (1.0F + bulge) * float2(metal::fast::cos(theta), metal::fast::sin(theta));
    const float2 warped = metal::float2x2(turn, float2(-turn.y, turn.x)) * centered + uniforms.params0.xy;
    return bounds.xy + (warped + 0.5F) * bounds.zw;
}
