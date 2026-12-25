#pragma once

#include <metal_stdlib>

#include "graphics/shading/geometry.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float4 outside_clip(2.0F, 2.0F, 0.0F, 1.0F);

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Colors>
struct Color_ramp {
    Colors colors;
    uint count;

    auto read(const uint2 at) const -> float4 { return float4(colors[at.x]); }

    auto operator()(const float share) const -> float4 { return ramp_sample(*this, 0U, count, 0.0F, share); }
};

template <typename Colors>
Color_ramp(Colors, uint) -> Color_ramp<Colors>;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto quad_corner(const uint corner) -> float2 { return float2(corner & 1U, corner >> 1U); }

static inline auto clip_position(const float2 pixel, const float2 viewport) -> float4 { return float4(shading::clip_to_ndc(pixel, viewport), 0.0F, 1.0F); }

// --- [REVEALS]

static inline auto reveal_opacity(const float2 position, const float phase, const float grain, const float softness) -> float {
    const auto printed = [&] {
        const float spread = metal::min(0.5F, softness);
        const float threshold = metal::mix(spread, 1.0F - spread, sample_sequence(as_type<uint2>(int2(metal::floor(position / grain))), 0U, 0U)(0U).scalar());
        return smootherstep(threshold - spread, threshold + spread, phase);
    };
    return phase <= 0.0F || phase >= 1.0F || grain <= 0.0F ? phase : printed();
}

template <typename Sample>
static inline auto swept(const Sample tap, const float reach) -> decltype(tap(0.0F)) {
    using Color = decltype(tap(0.0F));
    const float node = metal::sqrt(3.0F / 5.0F) * reach;
    return reach > 0.0F ? Color((8.0F * float4(tap(0.0F)) + 5.0F * (float4(tap(-node)) + float4(tap(node)))) / 18.0F) : tap(0.0F);
}
