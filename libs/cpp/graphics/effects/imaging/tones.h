#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/effect.h"
#include "graphics/imaging/color/gain_maps.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto drawn(const Gain_decode record, const Site at) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto boosted = [&] {
        const shading_color_encoding light{at.encoding.primaries, shading_color_transfer_linear};
        const float4 standard = convert_display_encoding(at.color, at.encoding, light);
        const float4 gain = float4(at.image.sample(linear, at.uv()));
        const float4 bright = gain_applied(standard, gain_channels(unpremultiply(gain).rgb, record.channels), record);
        return convert_display_encoding(metal::mix(standard, bright, metal::saturate(gain.a)), light, at.encoding);
    };
    return record.weight > 0.0F ? boosted() : at.color;
}

#endif
