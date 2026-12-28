#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/effect.h"
#include "graphics/imaging/color/gain_maps.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto drawn(const Gain_decode record, const Site at) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto boosted = [&] {
        const shading_color_encoding light{at.encoding.primaries, shading_color_transfer_linear};
        const float4 lit = gain_decoded(convert_display_encoding(at.color, at.encoding, light), at.image.sample(linear, at.uv()), record);
        return convert_display_encoding(lit, light, at.encoding);
    };
    return record.weight > 0.0F ? boosted() : at.color;
}

#endif
