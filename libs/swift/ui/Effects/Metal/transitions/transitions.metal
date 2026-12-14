#include <SwiftUI/SwiftUI_Metal.h>

#include "graphics/effects/transitions.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "surface.h"
#include "transitions/paired.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

struct Cleared_image {
    auto get_width() const -> uint { return 0U; }

    auto get_height() const -> uint { return 0U; }

    auto sample(const metal::sampler, const float2) const -> half4 { return half4(0.0H); }
};

template <typename Image>
struct Layer_sources {
    float4 bounds;
    const device float* samples;
    uint2 grid;
    SwiftUI::Layer layer;
    uint count;
    Pair_pixel_format format;
    Image destination;

    auto from(const float2 uv) const -> float4 { return format.decode(float4(layer.sample(bounds.xy + metal::saturate(uv) * bounds.zw))); }

    auto arriving(const float2 uv) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return float4(destination.sample(linear, uv));
    }

    auto to(const float2 uv) const -> float4 { return format.decode(arriving(uv)); }

    auto field(const float2 uv) const -> float4 {
        const uint2 extent = metal::max(grid, 1U);
        const float2 point = metal::saturate(uv) * float2(extent - 1U);
        const uint2 first = uint2(point);
        const uint2 second = metal::min(first + 1U, extent - 1U);
        const float2 blend = metal::fract(point);
        const auto sample = [&](const uint2 at) {
            const uint index = (at.y * extent.x + at.x) * 2U;
            return index + 1U < count ? float2(samples[index], samples[index + 1U]) : float2(0.0F);
        };
        return float4(metal::mix(metal::mix(sample(first), sample(uint2(second.x, first.y)), blend.x), metal::mix(sample(uint2(first.x, second.y)), sample(second), blend.x), blend.y), 0.0F, 1.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto& Step, bool Bounded, typename Image>
static inline auto paired_layer(const float2 position, const shader_paired_transition_uniforms uniforms, const Layer_sources<Image> sources, const device half4* const palette, const bool themed)
    -> half4 {
    const float4 bounds = sources.bounds;
    const Pair_location location{swiftui_normalized_uv(position, bounds), metal::max(bounds.zw, 1e-4F), bounds.zw, float2(sources.destination.get_width(), sources.destination.get_height())};
    const auto applied = [&]() {
        const auto color = [&](const uint index, const float4 stored) { return themed ? unpremultiply(sources.format.decode(float4(palette[index]))) : paired_linear(stored); };
        return sources.format.encode(Step(location, paired_colors(uniforms, color(2U, uniforms.tint), color(3U, uniforms.ground)), sources));
    };
    const auto endpoint = [&](const bool incoming) { return incoming ? sources.arriving(location.uv) : float4(sources.layer.sample(position)); };
    return metal::all(location.uv == metal::saturate(location.uv)) ? half4(Bounded ? pair_transition(uniforms.progress, endpoint, applied) : applied()) : half4(0.0H);
}

static inline auto transition_mask(const float progress, const float moving) -> float { return metal::select(moving, 1.0F - progress, metal::fract(progress) == 0.0F); }

[[stitchable]] half4 transition_liquid_wipe(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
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
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float radius = metal::max(uniforms.params.x, 0.1F);
    const float dist = metal::fast::length(uv);
    const float factor = metal::max(radius - dist, 0.0F) / radius;
    const float theta = factor * factor * 8.0F * p;
    const float2 rotated = rotation(theta) * uv + 0.5F;
    const half4 sampled = swiftui_sample_clamped(layer, bounds.xy + rotated * bounds.zw, bounds);
    return sampled * half(1.0F - p);
}

[[stitchable]] half4 transition_pixellate(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float max_block = metal::max(uniforms.params.x, 1.0F);
    const float block = 1.0F + max_block * metal::sinpi(p);
    const float2 snapped = (metal::floor((position - bounds.xy) * (1.0F / block)) + 0.5F) * block + bounds.xy;
    const half4 sampled = swiftui_sample_clamped(layer, metal::select(position, snapped, bool2(p > 0.0F)), bounds);
    return sampled * half(1.0F - p);
}

[[stitchable]] half4 transition_radial_sweep(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float angle = metal::fma(metal::precise::atan2(uv.y, uv.x), 1.0F / math_tau, 0.5F);
    const float feather = metal::max(uniforms.params.x, 0.01F);
    const float mask = transition_mask(p, metal::smoothstep(p - feather, p + feather, angle));
    return current_color * half(mask);
}

[[stitchable]] half4 transition_wind_dissolve(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float along = metal::select(uv.x, 1.0F - uv.x, uniforms.rtl != 0U);
    const float rnd = cell_draws(position * 0.5F, 37U).x;
    const float threshold = along * 0.7F + rnd * 0.3F;
    const float mask = transition_mask(p, metal::smoothstep(p - 0.08F, p + 0.08F, threshold));
    const half4 sampled = swiftui_sample_clamped(layer, position + float2(p * metal::select(18.0F, -18.0F, uniforms.rtl != 0U), 0.0F), bounds);
    return sampled * half(mask);
}

[[stitchable]] half4 transition_geometric_grid(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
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
    const shader_transition_uniforms uniforms = load_uniforms<shader_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float nx = gradient_noise(uv * 5.0F, 91U);
    const float ny = gradient_noise(uv * 5.0F + 7.3F, 97U);
    const float2 advected = position + float2(nx, ny) * (p * metal::max(uniforms.params.x, 4.0F));
    const half4 sampled = swiftui_sample_clamped(layer, advected, bounds);
    const float dust = cell_draws(position, 101U).x;
    const float dissolve = metal::smoothstep(p - 0.1F, p + 0.1F, dust * 0.85F + (1.0F - uv.y) * 0.15F) * (1.0F - p * 0.5F);
    return sampled * half(transition_mask(p, dissolve));
}

// --- [PAIRS]

template <auto& Step, bool Bounded = true>
[[stitchable]] half4 transition_to_clear(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const device float* const values,
    const int count,
    const device half4* const palette,
    const int colors) {
    const shader_paired_transition_uniforms uniforms = load_uniforms<shader_paired_transition_uniforms>(ptr, size);
    const Pair_pixel_format format(colors >= 4 ? swiftui_display_encoding(palette[0], palette[1]) : 3U);
    const Layer_sources<Cleared_image> sources{bounds, values, uniforms.field_size, layer, uint(count), format, {}};
    return paired_layer<Step, Bounded>(position, uniforms, sources, palette, colors >= 4);
}

template <auto& Step, bool Bounded = true>
[[stitchable]] half4 transition_to_image(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const device float* const values,
    const int count,
    const device half4* const palette,
    const int colors,
    const metal::texture2d<half> destination) {
    const shader_paired_transition_uniforms uniforms = load_uniforms<shader_paired_transition_uniforms>(ptr, size);
    const Pair_pixel_format format(colors >= 4 ? swiftui_display_encoding(palette[0], palette[1]) : 3U);
    const Layer_sources<metal::texture2d<half>> sources{bounds, values, uniforms.field_size, layer, uint(count), format, destination};
    return paired_layer<Step, Bounded>(position, uniforms, sources, palette, colors >= 4);
}

template [[host_name("transition_linear_crossfade_clear")]] [[stitchable]] decltype(transition_to_clear<pair_linear_crossfade<Layer_sources<Cleared_image>>>)
    transition_to_clear<pair_linear_crossfade<Layer_sources<Cleared_image>>>;
template [[host_name(
    "transition_map_wipe_clear")]] [[stitchable]] decltype(transition_to_clear<pair_map_wipe<Layer_sources<Cleared_image>>>) transition_to_clear<pair_map_wipe<Layer_sources<Cleared_image>>>;
template [[host_name("transition_container_morph_clear")]] [[stitchable]] decltype(transition_to_clear<pair_container_morph<Layer_sources<Cleared_image>>, false>)
    transition_to_clear<pair_container_morph<Layer_sources<Cleared_image>>, false>;
template [[host_name("transition_displace_crossfade_clear")]] [[stitchable]] decltype(transition_to_clear<pair_displace_crossfade<Layer_sources<Cleared_image>>>)
    transition_to_clear<pair_displace_crossfade<Layer_sources<Cleared_image>>>;
template [[host_name(
    "transition_cross_zoom_clear")]] [[stitchable]] decltype(transition_to_clear<pair_cross_zoom<Layer_sources<Cleared_image>>>) transition_to_clear<pair_cross_zoom<Layer_sources<Cleared_image>>>;
template [[host_name(
    "transition_whip_pan_clear")]] [[stitchable]] decltype(transition_to_clear<pair_whip_pan<Layer_sources<Cleared_image>>>) transition_to_clear<pair_whip_pan<Layer_sources<Cleared_image>>>;
template [[host_name(
    "transition_page_curl_clear")]] [[stitchable]] decltype(transition_to_clear<pair_page_curl<Layer_sources<Cleared_image>>>) transition_to_clear<pair_page_curl<Layer_sources<Cleared_image>>>;
template [[host_name(
    "transition_tile_flip_clear")]] [[stitchable]] decltype(transition_to_clear<pair_tile_flip<Layer_sources<Cleared_image>>>) transition_to_clear<pair_tile_flip<Layer_sources<Cleared_image>>>;
template [[host_name(
    "transition_panel_fold_clear")]] [[stitchable]] decltype(transition_to_clear<pair_panel_fold<Layer_sources<Cleared_image>>>) transition_to_clear<pair_panel_fold<Layer_sources<Cleared_image>>>;
template [[host_name("transition_linear_crossfade_image")]] [[stitchable]] decltype(transition_to_image<pair_linear_crossfade<Layer_sources<metal::texture2d<half>>>>)
    transition_to_image<pair_linear_crossfade<Layer_sources<metal::texture2d<half>>>>;
template [[host_name("transition_map_wipe_image")]] [[stitchable]] decltype(transition_to_image<pair_map_wipe<Layer_sources<metal::texture2d<half>>>>)
    transition_to_image<pair_map_wipe<Layer_sources<metal::texture2d<half>>>>;
template [[host_name("transition_container_morph_image")]] [[stitchable]] decltype(transition_to_image<pair_container_morph<Layer_sources<metal::texture2d<half>>>, false>)
    transition_to_image<pair_container_morph<Layer_sources<metal::texture2d<half>>>, false>;
template [[host_name("transition_displace_crossfade_image")]] [[stitchable]] decltype(transition_to_image<pair_displace_crossfade<Layer_sources<metal::texture2d<half>>>>)
    transition_to_image<pair_displace_crossfade<Layer_sources<metal::texture2d<half>>>>;
template [[host_name("transition_cross_zoom_image")]] [[stitchable]] decltype(transition_to_image<pair_cross_zoom<Layer_sources<metal::texture2d<half>>>>)
    transition_to_image<pair_cross_zoom<Layer_sources<metal::texture2d<half>>>>;
template [[host_name("transition_whip_pan_image")]] [[stitchable]] decltype(transition_to_image<pair_whip_pan<Layer_sources<metal::texture2d<half>>>>)
    transition_to_image<pair_whip_pan<Layer_sources<metal::texture2d<half>>>>;
template [[host_name("transition_page_curl_image")]] [[stitchable]] decltype(transition_to_image<pair_page_curl<Layer_sources<metal::texture2d<half>>>>)
    transition_to_image<pair_page_curl<Layer_sources<metal::texture2d<half>>>>;
template [[host_name("transition_tile_flip_image")]] [[stitchable]] decltype(transition_to_image<pair_tile_flip<Layer_sources<metal::texture2d<half>>>>)
    transition_to_image<pair_tile_flip<Layer_sources<metal::texture2d<half>>>>;
template [[host_name("transition_panel_fold_image")]] [[stitchable]] decltype(transition_to_image<pair_panel_fold<Layer_sources<metal::texture2d<half>>>>)
    transition_to_image<pair_panel_fold<Layer_sources<metal::texture2d<half>>>>;
