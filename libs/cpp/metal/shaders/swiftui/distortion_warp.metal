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
    const uint count = metal::min(uniforms.count, 8U);
    if (count == 0U) {
        return swiftui_sample_clamped(layer, position, bounds);
    }
    float2 offset_acc = float2(0.0F);
    float highlight = 0.0F;
    for (uint i = 0U; i < count; ++i) {
        const Swiftui_ripple_wave wave = uniforms.waves[i];
        const float elapsed = uniforms.time - wave.origin_time.z;
        if (elapsed <= 0.0F) {
            continue;
        }
        const float2 delta = position - wave.origin_time.xy;
        const float dist = metal::length(delta);
        const float amplitude = wave.amp_freq_speed_decay.x;
        const float freq = wave.amp_freq_speed_decay.y;
        const float speed = wave.amp_freq_speed_decay.z;
        const float decay = wave.amp_freq_speed_decay.w;
        const float wavefront = speed * elapsed;
        const float ring = metal::exp(-metal::abs(dist - wavefront) * decay) * metal::exp(-elapsed * 0.9F);
        const float phase = (dist - wavefront) * freq;
        const float disp = amplitude * ring * metal::sin(phase);
        offset_acc += safe_normalize(delta) * disp;
        highlight += 0.25F * ring * metal::max(metal::cos(phase), 0.0F);
    }
    half4 sampled = swiftui_sample_clamped(layer, position - offset_acc, bounds);
    sampled.rgb += half3(half(highlight) * sampled.a);
    return sampled;
}

[[stitchable]] float2 heat_vibration_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float amplitude = uniforms.params0.x;
    const float freq = metal::max(uniforms.params0.y, 1.0F);
    const float speed = uniforms.params0.z;
    const float t = uniforms.time * speed;
    const float dx = gradient_noise(2, float4(uv * freq + float2(0.0F, t), 0.0F, 0.0F), uniforms.seed);
    const float dy = gradient_noise(2, float4(uv * freq + float2(31.7F, t * 1.13F), 0.0F, 0.0F), uniforms.seed + 3U);
    return position + float2(dx, dy) * amplitude;
}

[[stitchable]] half4 parametric_displacement(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float strength = uniforms.params0.x;
    const float l0 = float(swiftui_luma(swiftui_sample_clamped(layer, position + float2(1.0F, 0.0F), bounds).rgb));
    const float l1 = float(swiftui_luma(swiftui_sample_clamped(layer, position - float2(1.0F, 0.0F), bounds).rgb));
    const float l2 = float(swiftui_luma(swiftui_sample_clamped(layer, position + float2(0.0F, 1.0F), bounds).rgb));
    const float l3 = float(swiftui_luma(swiftui_sample_clamped(layer, position - float2(0.0F, 1.0F), bounds).rgb));
    const float2 grad = float2(l0 - l1, l2 - l3);
    return swiftui_sample_clamped(layer, position + grad * strength, bounds);
}

[[stitchable]] float2 brown_conrady_lens_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 center = swiftui_rect_center(bounds);
    const float half_diag = metal::max(metal::length(swiftui_rect_half_size(bounds)), 1.0F);
    const float2 norm = (position - center) / half_diag;
    rasm_metal_lens_distortion_parameters lens;
    lens.k1 = uniforms.params0.x;
    lens.k2 = uniforms.params0.y;
    lens.p1 = uniforms.params0.z;
    lens.p2 = uniforms.params0.w;
    lens.k3 = uniforms.params1.x;
    lens.fold = 4.0F;
    const float2 warped = applied(lens, norm);
    return center + warped * (half_diag * metal::max(uniforms.params1.y, 0.25F));
}

[[stitchable]] float2 projection_reproject(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float tilt_x = uniforms.params0.x;
    const float tilt_y = uniforms.params0.y;
    const float zoom = metal::max(uniforms.params0.z, 0.25F);
    const float denom = metal::max(1.0F + uv.x * tilt_x + uv.y * tilt_y, 0.2F);
    const float2 projected = (uv / (denom * zoom)) + 0.5F;
    return bounds.xy + projected * bounds.zw;
}

[[stitchable]] float2 curved_edge_scroll_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float edge_band = metal::clamp(uniforms.params0.x, 0.05F, 0.5F);
    const float curl = uniforms.params0.y;
    const float top_mask = metal::smoothstep(edge_band, 0.0F, uv.y);
    const float bot_mask = metal::smoothstep(1.0F - edge_band, 1.0F, uv.y);
    const float shift = (top_mask - bot_mask) * curl;
    const float squeeze = 1.0F + (top_mask + bot_mask) * metal::abs(curl) * 0.015F;
    return float2(bounds.x + ((uv.x - 0.5F) * squeeze + 0.5F) * bounds.z, position.y + shift);
}

[[stitchable]] half4 emboss_relief(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    if (center.a < 1e-4H) {
        return center;
    }
    const float strength = uniforms.params0.x;
    const float angle = uniforms.params0.y;
    float cs = 0.0F;
    const float sn = metal::sincos(angle, cs);
    const float2 dir = float2(cs, sn);
    const float l0 = float(swiftui_luma(swiftui_unpremul(swiftui_sample_clamped(layer, position - dir, bounds)).rgb));
    const float l1 = float(swiftui_luma(swiftui_unpremul(swiftui_sample_clamped(layer, position + dir, bounds)).rgb));
    const float relief = (l1 - l0) * strength;
    const half3 straight = center.rgb / center.a;
    const half3 embossed = metal::saturate(metal::mix(straight + half3(half(relief)), half3(0.5H + half(relief)), half(metal::saturate(uniforms.params0.z))));
    return half4(embossed * center.a, center.a);
}

[[stitchable]] half4 pixel_sort_spans(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float low = uniforms.params0.x;
    const float high = uniforms.params0.y;
    const float span_len = metal::clamp(uniforms.params0.z, 1.0F, 32.0F);
    const float center_luma = float(swiftui_luma(center.rgb));
    if (center_luma < low || center_luma > high) {
        return center;
    }
    const float2 axis = uniforms.mode == 0U ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    half4 picked = center;
    float best_luma = center_luma;
    for (int i = -4; i <= 4; ++i) {
        const half4 tap = swiftui_sample_clamped(layer, position + axis * (float(i) * span_len * 0.25F), bounds);
        const float tap_luma = float(swiftui_luma(tap.rgb));
        if (tap_luma >= low && tap_luma <= high && tap_luma > best_luma) {
            best_luma = tap_luma;
            picked = tap;
        }
    }
    return picked;
}

[[stitchable]] float2 interactive_liquify(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 pointer_pos = bounds.xy + bounds.zw * float2(uniforms.params0.x, uniforms.params0.y);
    const float2 brush_vec = float2(uniforms.params0.z, uniforms.params0.w);
    const float radius = metal::max(uniforms.params1.x, 1.0F);
    const float strength = uniforms.params1.y;
    const float2 delta = position - pointer_pos;
    const float dist = metal::length(delta);
    if (dist >= radius) {
        return position;
    }
    const float falloff = metal::powr(1.0F - dist / radius, 2.0F);
    if (uniforms.mode == 1U) {
        return position - delta * (falloff * strength * 0.5F);
    }
    if (uniforms.mode == 2U) {
        const float angle = falloff * strength;
        float cs = 0.0F;
        const float sn = metal::sincos(angle, cs);
        return pointer_pos + float2(delta.x * cs - delta.y * sn, delta.x * sn + delta.y * cs);
    }
    return position - brush_vec * (falloff * strength);
}

[[stitchable]] float2 wave_equation_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float freq = metal::max(uniforms.params0.x, 1.0F);
    const float speed = uniforms.params0.y;
    const float amp = uniforms.params0.z;
    const float damping = metal::max(uniforms.params0.w, 0.0F);
    const float2 radial = uv - float2(0.5F);
    const float r = metal::length(radial);
    const float env = metal::exp(-r * damping);
    const float phase = r * freq * math_tau - uniforms.time * speed;
    return position + safe_normalize(radial) * (metal::cos(phase) * amp * env);
}

[[stitchable]] float2 mesh_deform_warp(const float2 position, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 c_offset = float2(uniforms.params0.x, uniforms.params0.y);
    const float bulge = uniforms.params0.z;
    const float twist = uniforms.params0.w;
    const float2 centered = uv - 0.5F;
    const float r2 = metal::dot(centered, centered);
    const float radial_scale = 1.0F + bulge * (1.0F - metal::saturate(r2 * 4.0F));
    const float theta = twist * (1.0F - metal::saturate(r2 * 2.0F));
    float cs = 0.0F;
    const float sn = metal::sincos(theta, cs);
    const float2 warped = float2(centered.x * cs - centered.y * sn, centered.x * sn + centered.y * cs) * radial_scale + c_offset;
    return bounds.xy + (warped + 0.5F) * bounds.zw;
}
