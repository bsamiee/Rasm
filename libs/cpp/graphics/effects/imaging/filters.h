#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/effect.h"
#include "graphics/imaging/filters/antialiasing.h"
#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/debanding.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Layer>
struct Layer_light {
    Layer_site<Layer> at;
    imaging_blur_edge edge;

    auto operator()(const float2 place) const -> float4 {
        const metal_wrap_mode_code wrap = blurs::wrap_of(edge);
        const float4 bounds = at.site.bounds;
        const auto repeated = [&] { return bounds.xy + wrapped_point(wrap, wrap, place - bounds.xy, bounds.zw).xy; };
        return at.site.linear(edge == imaging_blur_edge_transparent ? at.sample(place) : at.clamped(wrap_period(wrap, 1.0F) > 0.0F ? repeated() : place));
    }
};

template <typename Layer>
Layer_light(Layer_site<Layer>, imaging_blur_edge) -> Layer_light<Layer>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const Deband record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const shading_color_encoding codes{site.encoding.primaries, shading_color_transfer_srgb};
    const auto coded = [&](const float2 point) __attribute__((always_inline)) { return convert_display_encoding(at.clamped(point), site.encoding, codes); };
    return convert_display_encoding(debanded(coded, site.position, int2(metal::floor(site.texel())), record), codes, site.encoding);
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const Antialias record, const Layer_site<Layer> at) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Site site = at;
    const Antialias settings = with<&Antialias::encoded>(record, uint(site.encoding.transfer != shading_color_transfer_linear));
    const auto color = [&](const float2 point) __attribute__((always_inline)) { return at.clamped(point); };
    const auto signal = [&](const float2 point) __attribute__((always_inline)) { return edge_signal(color(point), settings); };
    const auto kept = [&](const float2 point) { return float(site.image.sample(linear, with<&Site::position>(site, point).uv()).r); };
    return antialiased(signal, color, kept, site.position, site.pixel, settings);
}

// --- [BLURS]

static inline auto beyond_layer(const imaging_blur_edge edge) -> imaging_blur_edge { return edge == imaging_blur_edge_transparent ? imaging_blur_edge_clamp : edge; }

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_blur& record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const imaging_blur blur = with<&imaging_blur::edge>(record, beyond_layer(record.edge));
    const auto shape = [&](const float2 uv, const float) { return site.image.sample(uv).a; };
    return site.shown(blurs::view(blur, site, Layer_light{at, record.edge}, shape, mask.amount));
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_path_blur& record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const imaging_path_blur blur = with<&imaging_path_blur::edge, &imaging_path_blur::shutter>(record, beyond_layer(record.edge), with<&imaging_shutter::seconds>(record.shutter, 0.0F));
    const auto still = [](const float2, const float) { return float2(0.0F); };
    return site.shown(blurs::view(blur, site, Layer_light{at, record.edge}, blurs::flow_of(blur, site, still), mask.amount, gamut_of(site.encoding)));
}

#endif
