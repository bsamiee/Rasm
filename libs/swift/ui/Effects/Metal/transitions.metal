#include <SwiftUI/SwiftUI_Metal.h>
#include <pair.h>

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
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
    const float progress = metal::saturate(uniforms.progress);
    const auto base = [&] { return swiftui_sample_clamped(layer, position, bounds); };
    const auto wipe = [&] {
        const float2 uv = swiftui_normalized_uv(position, bounds);
        const bool horizontal = uniforms.edge >= 2U;
        const bool mirrored = metal::select(uniforms.edge == 0U, (uniforms.edge == 2U) == (uniforms.rtl != 0U), horizontal);
        const float2 axis = float2(bool2(horizontal, !horizontal));
        const float2 flow = mirrored ? -axis : axis;
        const float2 flow_uv = metal::select(uv, 1.0F - uv, flow < 0.0F);
        const auto [amplitude, reach, feather, band] = uniforms.params;
        const float wave = amplitude > 0.0F ? amplitude * metal::clamp(gradient_noise(flow_uv * 6.0F, 71U), -1.0F, 1.0F) : 0.0F;
        const float margin = amplitude + feather;
        const float edge = metal::mix(-margin, 1.0F + margin, progress);
        const float distance = metal::dot(flow_uv, axis) + wave - edge;
        const float mask = feather > 0.0F ? metal::smoothstep(-feather, feather, distance) : metal::step(0.0F, distance);
        const float fade = metal::saturate(metal::min(progress, 1.0F - progress) / metal::max(margin, FLT_EPSILON));
        const float normalized_distance = distance / metal::max(band, FLT_EPSILON);
        const float offset = reach * fade * metal::fast::exp(-normalized_distance * normalized_distance);
        const half4 original = base();
        const half4 sampled = offset == 0.0F ? original : swiftui_sample_clamped(layer, position + flow * offset, bounds);
        const half alpha_scale = sampled.a > original.a ? original.a / sampled.a : 1.0H;
        return sampled * (alpha_scale * half(mask));
    };
    return progress == 0.0F ? base() : progress == 1.0F ? half4(0.0H) : wipe();
}

[[stitchable]] half4 transition_genie_warp(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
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
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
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
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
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
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float max_block = metal::max(uniforms.params.x, 1.0F);
    const float block = 1.0F + max_block * metal::fast::sinpi(p);
    const float2 snapped = (metal::floor((position - bounds.xy) * (1.0F / block)) + 0.5F) * block + bounds.xy;
    const half4 sampled = swiftui_sample_clamped(layer, metal::select(position, snapped, bool2(p > 0.0F)), bounds);
    return sampled * half(1.0F - p);
}

[[stitchable]] half4 transition_radial_sweep(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float angle = metal::fma(metal::precise::atan2(uv.y, uv.x), 1.0F / math_tau, 0.5F);
    const float feather = metal::max(uniforms.params.x, 0.01F);
    const float mask = transition_mask(p, metal::smoothstep(p - feather, p + feather, angle));
    return current_color * half(mask);
}

[[stitchable]] half4 transition_wind_dissolve(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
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
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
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
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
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

// --- [PAIR_SAMPLING]

static inline auto transition_field(const device float* const samples, const int count, const uint2 size, const float2 uv) -> float4 {
    const uint2 extent = metal::max(size, 1U);
    const float2 point = metal::saturate(uv) * float2(extent - 1U);
    const uint2 first = uint2(metal::floor(point));
    const uint2 second = metal::min(first + 1U, extent - 1U);
    const float2 blend = metal::fract(point);
    const auto sample = [&](const uint2 at) {
        const uint index = (at.y * extent.x + at.x) * 2U;
        return index + 1U < uint(metal::max(count, 0)) ? float2(samples[index], samples[index + 1U]) : float2(0.0F);
    };
    return float4(metal::mix(metal::mix(sample(first), sample(uint2(second.x, first.y)), blend.x), metal::mix(sample(uint2(first.x, second.y)), sample(second), blend.x), blend.y), 0.0F, 1.0F);
}

template <typename To, typename Step>
static inline auto transition_layer(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const float2 to_extent,
    const To to,
    const Step step,
    const bool bounded,
    const device void* const uniforms_ptr,
    const int uniforms_size,
    const device float* const samples,
    const int sample_count,
    const device half4* const palette,
    const int palette_count) -> half4 {
    const Pair_location location{swiftui_normalized_uv(position, bounds), metal::max(bounds.zw, 1e-4F), bounds.zw, to_extent};
    const Pair_pixel_format format(palette_count >= 4 ? swiftui_display_encoding(palette[0], palette[1]) : 3U);
    const shader_paired_transition_uniforms stored = load_uniforms<shader_paired_transition_uniforms>(uniforms_ptr, uniforms_size);
    const auto apply = [&] {
        shader_paired_transition_uniforms result = stored;
        result.tint = palette_count >= 4 ? unpremultiply(format.decode(float4(palette[2]))) : float4(display_decoded(stored.tint.rgb, 1U), stored.tint.a);
        result.ground = palette_count >= 4 ? unpremultiply(format.decode(float4(palette[3]))) : float4(display_decoded(stored.ground.rgb, 1U), stored.ground.a);
        const auto from = [&](const float2 uv) { return format.decode(float4(layer.sample(bounds.xy + metal::saturate(uv) * bounds.zw))); };
        const auto incoming = [&](const float2 uv) { return format.decode(to(uv)); };
        const auto field = [&](const float2 uv) { return transition_field(samples, sample_count, stored.field_size, uv); };
        const Pair_sources inputs{from, incoming, field};
        return format.encode(step(location, result, inputs));
    };
    const auto endpoint = [&](const bool incoming) { return incoming ? to(location.uv) : float4(layer.sample(position)); };
    return metal::all(location.uv == metal::saturate(location.uv)) ? half4(bounded ? pair_transition(stored.progress, endpoint, apply) : apply()) : half4(0.0H);
}

#define PAIRED_TRANSITION_ENTRY(Name, Bounded) \
    [[stitchable]] half4 transition_##Name##_clear(const float2 position, \
        const SwiftUI::Layer layer, \
        const float4 bounds, \
        const device void* const uniforms, \
        const int size, \
        const device float* const values, \
        const int count, \
        const device half4* const palette, \
        const int colors) { \
        const auto clear = [](const float2) { return float4(0.0F); }; \
        const auto apply = [](const Pair_location point, const shader_paired_transition_uniforms state, const auto input) { return pair_##Name(point, state, input); }; \
        return transition_layer(position, layer, bounds, float2(0.0F), clear, apply, Bounded, uniforms, size, values, count, palette, colors); \
    } \
    [[stitchable]] half4 transition_##Name##_image(const float2 position, \
        const SwiftUI::Layer layer, \
        const float4 bounds, \
        const device void* const uniforms, \
        const int size, \
        const device float* const values, \
        const int count, \
        const device half4* const palette, \
        const int colors, \
        const metal::texture2d<half> destination) { \
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear); \
        const auto to = [&](const float2 uv) { return float4(destination.sample(linear, uv)); }; \
        const auto apply = [](const Pair_location point, const shader_paired_transition_uniforms state, const auto input) { return pair_##Name(point, state, input); }; \
        const float2 extent = float2(destination.get_width(), destination.get_height()); \
        return transition_layer(position, layer, bounds, extent, to, apply, Bounded, uniforms, size, values, count, palette, colors); \
    }

PAIRED_TRANSITION_ENTRY(linear_crossfade, true)
PAIRED_TRANSITION_ENTRY(map_wipe, true)
PAIRED_TRANSITION_ENTRY(container_morph, false)
PAIRED_TRANSITION_ENTRY(displace_crossfade, true)
PAIRED_TRANSITION_ENTRY(cross_zoom, true)
PAIRED_TRANSITION_ENTRY(whip_pan, true)
PAIRED_TRANSITION_ENTRY(page_curl, true)
PAIRED_TRANSITION_ENTRY(tile_flip, true)
PAIRED_TRANSITION_ENTRY(panel_fold, true)

#undef PAIRED_TRANSITION_ENTRY
