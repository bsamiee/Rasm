#pragma once

#include <metal_stdlib>

#include "graphics/shading/fields.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

struct Visualization_ramp {
    const constant float4* colors;

    auto read(const uint2 at) const -> float4 { return colors[at.x]; }
};

struct Visualization_vertex {
    float4 position [[position]];
    float2 local;
    uint item [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto visualization_ramp(const constant float4* const colors, const uint count, const float value) -> float4 { return ramp_sample(Visualization_ramp{colors}, 0U, count, 0.0F, value); }

static inline auto visualization_clip(const float2 pixel, const float2 extent) -> float4 { return float4(pixel / extent * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F), 0.0F, 1.0F); }

static inline auto strip_corner(const uint corner) -> float2 { return float2(corner & 1U, corner >> 1U); }

static inline auto rectangle_corner(const float4 rectangle, const float2 extent, const uint corner, const uint item) -> Visualization_vertex {
    const float2 local = rectangle.xy + strip_corner(corner) * rectangle.zw;
    return {visualization_clip(local, extent), local, item};
}

static inline auto glyph_reveal_opacity(const float2 position, const float phase, const float2 ink) -> float {
    const auto printed = [&]() {
        const float noise = ign_dither(metal::floor(position / ink.x));
        const float spread = metal::min(0.5F, ink.y);
        const float threshold = metal::mix(spread, 1.0F - spread, noise);
        return spread > 0.0F ? smootherstep(threshold - spread, threshold + spread, phase) : metal::step(threshold, phase);
    };
    return phase <= 0.0F || phase >= 1.0F || ink.x <= 0.0F ? phase : printed();
}

template <typename Weight, typename Sample>
static inline auto glyph_reveal_sample(const Sample tap, const float radius) -> decltype(tap(0.0F)) {
    const auto center = tap(0.0F);
    return radius > 0.0F ? center * Weight(0.4F) + (tap(-radius) + tap(radius)) * Weight(0.3F) : center;
}
