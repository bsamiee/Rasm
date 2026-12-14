#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/pair.h"
#include "graphics/effects/transitions.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "surface.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

// --- [PAIRS]

struct Cleared_image {
    auto get_width() const -> uint { return 0U; }

    auto get_height() const -> uint { return 0U; }

    auto sample(const metal::sampler, const float2) const -> half4 { return half4(0.0H); }
};

struct Value_grid {
    const device float* values;
    uint count;
    uint2 extent;

    auto get_width() const -> uint { return extent.x; }

    auto get_height() const -> uint { return extent.y; }

    auto read(const uint2 at) const -> float4 {
        const uint index = (at.y * extent.x + at.x) * 2U;
        return index + 1U < count ? float4(values[index], values[index + 1U], 0.0F, 1.0F) : float4(0.0F);
    }
};

template <typename Image>
struct Layer_sources {
    float4 bounds;
    SwiftUI::Layer layer;
    Value_grid grid;
    shader_transition_pixels pixels;
    Image destination;

    auto from(const float2 uv) const -> float4 { return pair_decoded(float4(layer.sample(bounds.xy + metal::saturate(uv) * bounds.zw)), pixels); }

    auto arriving(const float2 uv) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return float4(destination.sample(linear, uv));
    }

    auto to(const float2 uv) const -> float4 { return pair_decoded(arriving(uv), pixels); }

    auto field(const float2 uv) const -> float4 { return bilinear(grid, uv * float2(grid.extent), rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp); }
};

// --- [SINGLES]

static inline auto transition_mask(const float progress, const float moving) -> float { return metal::select(moving, 1.0F - progress, metal::fract(progress) == 0.0F); }

struct Liquid_wipe {
    shader_liquid_wipe record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 original = at.clamped(at.site.position);
        const auto wipe = [&] {
            const float2 uv = at.site.uv();
            const float2 flow_uv = metal::select(uv, 1.0F - uv, record.flow < 0.0F);
            const float wave = record.amplitude > 0.0F ? record.amplitude * metal::clamp(gradient_noise(flow_uv * 6.0F, 71U), -1.0F, 1.0F) : 0.0F;
            const float margin = record.amplitude + record.feather;
            const float edge = metal::mix(-margin, 1.0F + margin, record.progress);
            const float distance = metal::dot(flow_uv, metal::abs(record.flow)) + wave - edge;
            const float mask = record.feather > 0.0F ? metal::smoothstep(-record.feather, record.feather, distance) : metal::step(0.0F, distance);
            const float fade = metal::saturate(metal::min(record.progress, 1.0F - record.progress) / metal::max(margin, FLT_EPSILON));
            const float normalized_distance = distance / metal::max(record.band, FLT_EPSILON);
            const float offset = record.reach * fade * metal::fast::exp(-normalized_distance * normalized_distance);
            const half4 sampled = offset == 0.0F ? original : at.clamped(at.site.position + record.flow * offset);
            const half alpha_scale = sampled.a > original.a ? original.a / sampled.a : 1.0H;
            return sampled * (alpha_scale * half(mask));
        };
        return record.progress == 0.0F ? original : record.progress == 1.0F ? half4(0.0H) : wipe();
    }
};

struct Genie_warp {
    shader_genie_warp record;

    auto operator()(const Layer_site at) const -> half4 {
        const float p = record.progress;
        const float2 uv = at.site.uv();
        const float y_pinch = metal::smoothstep(0.0F, 1.0F, uv.y);
        const float squeeze = 1.0F - 0.92F * p * y_pinch * y_pinch;
        const float2 pull = float2(metal::mix(0.5F, record.target, p * y_pinch), p * 0.85F);
        const float2 source = (uv - pull) / float2(squeeze, 1.0F - pull.y) + float2(0.5F, 0.0F);
        const bool visible = p == 0.0F || (p < 1.0F && metal::all(source == metal::saturate(source)));
        return visible ? at.clamped(at.site.bounds.xy + source * at.site.bounds.zw) * half(1.0F - p) : half4(0.0H);
    }
};

struct Crosswarp {
    shader_crosswarp record;

    auto operator()(const Layer_site at) const -> half4 {
        const float p = record.progress;
        const float2 uv = at.site.uv();
        const float x = (uv.x - p * record.direction) / (1.0F - p * 0.35F) + 0.5F * p * record.direction;
        const float curve = metal::sinpi(p) * 0.15F * record.direction;
        const float2 source = float2(x + curve * (uv.y - 0.5F), uv.y);
        const bool visible = p == 0.0F || source.x == metal::saturate(source.x);
        return visible ? at.clamped(at.site.bounds.xy + source * at.site.bounds.zw) * half(1.0F - p) : half4(0.0H);
    }
};

struct Swirl {
    shader_swirl record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 uv = at.site.uv() - 0.5F;
        const float factor = metal::max(record.radius - metal::fast::length(uv), 0.0F) / record.radius;
        const float2 rotated = rotation(factor * factor * 8.0F * record.progress) * uv + 0.5F;
        return at.clamped(at.site.bounds.xy + rotated * at.site.bounds.zw) * half(1.0F - record.progress);
    }
};

struct Pixellate {
    shader_pixellate record;

    auto operator()(const Layer_site at) const -> half4 {
        const float block = 1.0F + record.block * metal::sinpi(record.progress);
        const float2 snapped = (metal::floor((at.site.position - at.site.bounds.xy) / block) + 0.5F) * block + at.site.bounds.xy;
        return at.clamped(metal::select(at.site.position, snapped, bool2(record.progress > 0.0F))) * half(1.0F - record.progress);
    }
};

struct Radial_sweep {
    shader_radial_sweep record;

    auto operator()(const Site at) const -> half4 {
        const float2 uv = at.uv() - 0.5F;
        const float angle = metal::fma(metal::precise::atan2(uv.y, uv.x), 1.0F / math_tau, 0.5F);
        return at.color * half(transition_mask(record.progress, metal::smoothstep(record.progress - record.feather, record.progress + record.feather, angle)));
    }
};

struct Wind_dissolve {
    shader_wind_dissolve record;

    auto operator()(const Layer_site at) const -> half4 {
        const float p = record.progress;
        const float along = 0.5F + record.direction * (at.site.uv().x - 0.5F);
        const float threshold = along * 0.7F + cell_draws(at.site.position * 0.5F, 37U).x * 0.3F;
        const half4 sampled = at.clamped(at.site.position + float2(p * 18.0F * record.direction, 0.0F));
        return sampled * half(transition_mask(p, metal::smoothstep(p - 0.08F, p + 0.08F, threshold)));
    }
};

struct Geometric_grid {
    shader_geometric_grid record;

    auto operator()(const Site at) const -> half4 {
        const float2 cell = metal::abs(metal::fract((at.position - at.bounds.xy) / record.cell) - 0.5F);
        const float dist = (cell.x + cell.y) * M_SQRT1_2_F;
        const float delay = metal::dot(at.uv(), float2(0.5F));
        const float local = metal::saturate(record.progress * 1.4F - delay * 0.4F);
        return at.color * half(transition_mask(record.progress, metal::smoothstep(local - 0.04F, local + 0.04F, 1.0F - dist)));
    }
};

struct Fluid_dust {
    shader_fluid_dust record;

    auto operator()(const Layer_site at) const -> half4 {
        const float p = record.progress;
        const float2 uv = at.site.uv();
        const float2 stream = float2(gradient_noise(uv * 5.0F, 91U), gradient_noise(uv * 5.0F + 7.3F, 97U));
        const half4 sampled = at.clamped(at.site.position + stream * (p * record.drift));
        const float dust = cell_draws(at.site.position, 101U).x;
        const float dissolve = metal::smoothstep(p - 0.1F, p + 0.1F, dust * 0.85F + (1.0F - uv.y) * 0.15F) * (1.0F - p * 0.5F);
        return sampled * half(transition_mask(p, dissolve));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <bool Bounded, typename Transition, typename Image>
static inline auto paired_layer(const float2 position, const Transition transition, const float progress, const Layer_sources<Image> sources) -> half4 {
    const float4 bounds = sources.bounds;
    const Pair_location location{swiftui_normalized_uv(position, bounds), metal::max(bounds.zw, 1e-4F), bounds.zw, float2(sources.destination.get_width(), sources.destination.get_height())};
    const auto applied = [&]() { return pair_encoded(paired(transition, location, progress, sources), sources.pixels); };
    const auto endpoint = [&](const bool incoming) { return incoming ? sources.arriving(location.uv) : float4(sources.layer.sample(position)); };
    return metal::all(location.uv == metal::saturate(location.uv)) ? half4(Bounded ? pair_transition(progress, endpoint, applied) : applied()) : half4(0.0H);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [PAIRS]

template <typename Transition, bool Bounded = true>
[[stitchable]] half4 transition_to_clear(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const float progress,
    const device float* const values,
    const int count,
    const float2 grid,
    const half4 gray,
    const half4 red) {
    const shader_transition_pixels pixels{swiftui_display_encoding(gray, red), shader_transition_alpha_premultiplied};
    const Layer_sources<Cleared_image> sources{bounds, layer, {values, uint(count), uint2(grid)}, pixels, {}};
    return load_record<Transition>(ptr, size, [&] { return layer.sample(position); }, [&](const Transition transition) { return paired_layer<Bounded>(position, transition, progress, sources); });
}

template <typename Transition, bool Bounded = true>
[[stitchable]] half4 transition_to_image(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const float progress,
    const device float* const values,
    const int count,
    const float2 grid,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> destination) {
    const shader_transition_pixels pixels{swiftui_display_encoding(gray, red), shader_transition_alpha_premultiplied};
    const Layer_sources<metal::texture2d<half>> sources{bounds, layer, {values, uint(count), uint2(grid)}, pixels, destination};
    return load_record<Transition>(ptr, size, [&] { return layer.sample(position); }, [&](const Transition transition) { return paired_layer<Bounded>(position, transition, progress, sources); });
}

template [[host_name("transition_linear_crossfade_clear")]] [[stitchable]] decltype(transition_to_clear<shader_linear_crossfade>) transition_to_clear<shader_linear_crossfade>;
template [[host_name("transition_map_wipe_clear")]] [[stitchable]] decltype(transition_to_clear<shader_map_wipe>) transition_to_clear<shader_map_wipe>;
template [[host_name("transition_container_morph_clear")]] [[stitchable]] decltype(transition_to_clear<shader_container_morph, false>) transition_to_clear<shader_container_morph, false>;
template [[host_name("transition_displace_crossfade_clear")]] [[stitchable]] decltype(transition_to_clear<shader_displace_crossfade>) transition_to_clear<shader_displace_crossfade>;
template [[host_name("transition_cross_zoom_clear")]] [[stitchable]] decltype(transition_to_clear<shader_cross_zoom>) transition_to_clear<shader_cross_zoom>;
template [[host_name("transition_whip_pan_clear")]] [[stitchable]] decltype(transition_to_clear<shader_whip_pan>) transition_to_clear<shader_whip_pan>;
template [[host_name("transition_page_curl_clear")]] [[stitchable]] decltype(transition_to_clear<shader_page_curl>) transition_to_clear<shader_page_curl>;
template [[host_name("transition_tile_flip_clear")]] [[stitchable]] decltype(transition_to_clear<shader_tile_flip>) transition_to_clear<shader_tile_flip>;
template [[host_name("transition_panel_fold_clear")]] [[stitchable]] decltype(transition_to_clear<shader_panel_fold>) transition_to_clear<shader_panel_fold>;
template [[host_name("transition_linear_crossfade_image")]] [[stitchable]] decltype(transition_to_image<shader_linear_crossfade>) transition_to_image<shader_linear_crossfade>;
template [[host_name("transition_map_wipe_image")]] [[stitchable]] decltype(transition_to_image<shader_map_wipe>) transition_to_image<shader_map_wipe>;
template [[host_name("transition_container_morph_image")]] [[stitchable]] decltype(transition_to_image<shader_container_morph, false>) transition_to_image<shader_container_morph, false>;
template [[host_name("transition_displace_crossfade_image")]] [[stitchable]] decltype(transition_to_image<shader_displace_crossfade>) transition_to_image<shader_displace_crossfade>;
template [[host_name("transition_cross_zoom_image")]] [[stitchable]] decltype(transition_to_image<shader_cross_zoom>) transition_to_image<shader_cross_zoom>;
template [[host_name("transition_whip_pan_image")]] [[stitchable]] decltype(transition_to_image<shader_whip_pan>) transition_to_image<shader_whip_pan>;
template [[host_name("transition_page_curl_image")]] [[stitchable]] decltype(transition_to_image<shader_page_curl>) transition_to_image<shader_page_curl>;
template [[host_name("transition_tile_flip_image")]] [[stitchable]] decltype(transition_to_image<shader_tile_flip>) transition_to_image<shader_tile_flip>;
template [[host_name("transition_panel_fold_image")]] [[stitchable]] decltype(transition_to_image<shader_panel_fold>) transition_to_image<shader_panel_fold>;

// --- [SINGLES]

template [[host_name("transition_liquid_wipe")]] [[stitchable]] decltype(layer_effect<Liquid_wipe>) layer_effect<Liquid_wipe>;
template [[host_name("transition_genie_warp")]] [[stitchable]] decltype(layer_effect<Genie_warp>) layer_effect<Genie_warp>;
template [[host_name("transition_crosswarp")]] [[stitchable]] decltype(layer_effect<Crosswarp>) layer_effect<Crosswarp>;
template [[host_name("transition_swirl")]] [[stitchable]] decltype(layer_effect<Swirl>) layer_effect<Swirl>;
template [[host_name("transition_pixellate")]] [[stitchable]] decltype(layer_effect<Pixellate>) layer_effect<Pixellate>;
template [[host_name("transition_radial_sweep")]] [[stitchable]] decltype(color_effect<Radial_sweep>) color_effect<Radial_sweep>;
template [[host_name("transition_wind_dissolve")]] [[stitchable]] decltype(layer_effect<Wind_dissolve>) layer_effect<Wind_dissolve>;
template [[host_name("transition_geometric_grid")]] [[stitchable]] decltype(color_effect<Geometric_grid>) color_effect<Geometric_grid>;
template [[host_name("transition_fluid_dust")]] [[stitchable]] decltype(layer_effect<Fluid_dust>) layer_effect<Fluid_dust>;
