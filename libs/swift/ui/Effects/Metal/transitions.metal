#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "surface.h"
#include "transitions.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto transition_mask(const float progress, const float moving) -> float { return metal::select(moving, 1.0F - progress, metal::fract(progress) == 0.0F); }

[[stitchable]] half4 transition_liquid_wipe(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float progress = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const bool horizontal = uniforms.edge >= 2U;
    const bool mirrored = metal::select(uniforms.edge == 0U, (uniforms.edge == 2U) == (uniforms.rtl != 0U), horizontal);
    const float2 axis = float2(bool2(horizontal, !horizontal));
    const float along = metal::dot(uv, axis);
    const float wave = gradient_noise(2, float4(uv * 6.0F, 0.0F, 0.0F), 71U, gradient_shift(71U)) * metal::max(uniforms.params.x, 0.01F);
    const float edge_pos = progress * 1.15F - 0.075F;
    const float signed_d = metal::select(along, 1.0F - along, mirrored) + wave - edge_pos;
    const float mask = metal::smoothstep(-0.04F, 0.04F, signed_d);
    const float meniscus = metal::fast::exp(-576.0F * signed_d * signed_d);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const half4 sampled = meniscus == 0.0F ? base : swiftui_sample_clamped(layer, position + axis * (meniscus * 8.0F), bounds);
    const half alpha = metal::min(sampled.a, base.a);
    const half scale = alpha / metal::max(sampled.a, 1e-4H);
    const half4 wiped = half4(sampled.rgb * scale, alpha) * half(mask);
    return metal::select(wiped, base * half(1.0F - progress), bool4(metal::fract(progress) == 0.0F));
}

[[stitchable]] half4 transition_genie_warp(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float target_x = metal::clamp(uniforms.params.x, 0.05F, 0.95F);
    const float y_pinch = metal::smoothstep(0.0F, 1.0F, uv.y);
    const float squeeze = 1.0F - 0.92F * p * y_pinch * y_pinch;
    const float2 pull = float2(metal::mix(0.5F, target_x, p * y_pinch), p * 0.85F);
    const float2 source = (uv - pull) / float2(squeeze, 1.0F - pull.y) + float2(0.5F, 0.0F);
    const bool visible = p == 0.0F || (p < 1.0F && metal::all(source == metal::saturate(source)));
    return visible ? swiftui_sample_clamped(layer, bounds.xy + source * bounds.zw, bounds) * half(1.0F - p) : half4(0.0H);
}

[[stitchable]] half4 transition_crosswarp(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float dir = metal::select(1.0F, -1.0F, uniforms.rtl != 0U);
    const float x = (uv.x - p * dir) / (1.0F - p * 0.35F) + 0.5F * p * dir;
    const float curve = metal::sinpi(p) * 0.15F * dir;
    const float2 source = float2(x + curve * (uv.y - 0.5F), uv.y);
    const bool visible = p == 0.0F || source.x == metal::saturate(source.x);
    return visible ? swiftui_sample_clamped(layer, bounds.xy + source * bounds.zw, bounds) * half(1.0F - p) : half4(0.0H);
}

[[stitchable]] half4 transition_swirl(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float radius = metal::max(uniforms.params.x, 0.1F);
    const float dist = metal::fast::length(uv);
    const float factor = metal::max(radius - dist, 0.0F) / radius;
    const float theta = factor * factor * 8.0F * p;
    const float2 turn = float2(metal::cos(theta), metal::sin(theta));
    const float2 rotated = metal::float2x2(turn, float2(-turn.y, turn.x)) * uv + 0.5F;
    const half4 sampled = swiftui_sample_clamped(layer, bounds.xy + rotated * bounds.zw, bounds);
    return sampled * half(1.0F - p);
}

[[stitchable]] half4 transition_pixellate(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float max_block = metal::max(uniforms.params.x, 1.0F);
    const float block = 1.0F + max_block * metal::fast::sinpi(p);
    const float2 snapped = (metal::floor((position - bounds.xy) * (1.0F / block)) + 0.5F) * block + bounds.xy;
    const half4 sampled = swiftui_sample_clamped(layer, metal::select(position, snapped, bool2(p > 0.0F)), bounds);
    return sampled * half(1.0F - p);
}

[[stitchable]] half4 transition_radial_sweep(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float angle = metal::fma(metal::precise::atan2(uv.y, uv.x), 1.0F / math_tau, 0.5F);
    const float feather = metal::max(uniforms.params.x, 0.01F);
    const float mask = transition_mask(p, metal::smoothstep(p - feather, p + feather, angle));
    return current_color * half(mask);
}

[[stitchable]] half4 transition_wind_dissolve(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float along = metal::select(uv.x, 1.0F - uv.x, uniforms.rtl != 0U);
    const float rnd = unit_draws(pcg(uint3(uint2(position * 0.5F), 37U))).x;
    const float threshold = along * 0.7F + rnd * 0.3F;
    const float mask = transition_mask(p, metal::smoothstep(p - 0.08F, p + 0.08F, threshold));
    const half4 sampled = swiftui_sample_clamped(layer, position + float2(p * metal::select(18.0F, -18.0F, uniforms.rtl != 0U), 0.0F), bounds);
    return sampled * half(mask);
}

[[stitchable]] half4 transition_geometric_grid(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float cell_size = metal::max(uniforms.params.x, 4.0F);
    const float2 grid_uv = (position - bounds.xy) * (1.0F / cell_size);
    const float2 cell_f = metal::abs(metal::fract(grid_uv) - 0.5F);
    const float dist = (cell_f.x + cell_f.y) * M_SQRT1_2_F;
    const float delay = metal::dot(swiftui_normalized_uv(position, bounds), float2(0.5F));
    const float local_p = metal::saturate(p * 1.4F - delay * 0.4F);
    const float mask = transition_mask(p, metal::smoothstep(local_p - 0.04F, local_p + 0.04F, 1.0F - dist));
    return current_color * half(mask);
}

[[stitchable]] half4 transition_fluid_dust(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const rasm_transition_uniforms uniforms = load_uniforms<rasm_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float nx = gradient_noise(2, float4(uv * 5.0F, 0.0F, 0.0F), 91U, gradient_shift(91U));
    const float ny = gradient_noise(2, float4(uv * 5.0F + 7.3F, 0.0F, 0.0F), 97U, gradient_shift(97U));
    const float2 advected = position + float2(nx, ny) * (p * metal::max(uniforms.params.x, 4.0F));
    const half4 sampled = swiftui_sample_clamped(layer, advected, bounds);
    const float dust = unit_draws(pcg(uint3(uint2(position), 101U))).x;
    const float dissolve = metal::smoothstep(p - 0.1F, p + 0.1F, dust * 0.85F + (1.0F - uv.y) * 0.15F) * (1.0F - p * 0.5F);
    return sampled * half(transition_mask(p, dissolve));
}
