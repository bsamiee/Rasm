#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/effect.h"
#include "graphics/imaging/filters/antialiasing.h"
#include "graphics/imaging/filters/debanding.h"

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

#endif
