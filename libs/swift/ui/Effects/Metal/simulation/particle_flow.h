#pragma once

#include "graphics/shading/noise.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Texture, typename Point>
static inline auto particle_flow_sample(const Texture field, const Point at) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    return field.sample(linear, at);
}

template <typename Point, typename Field>
static inline auto particle_flow_step(const Point position, const float travel, const Field field) -> Point {
    const Point middle = position + field(position) * (travel * 0.5F);
    return metal::all(metal::isfinite(middle)) ? position + field(middle) * travel : Point(NAN);
}

static inline auto particle_curl(const float2 position, const float scale, const uint seed) -> float2 {
    const auto slope = [](const float share, const float along, const float3 heading, const float3 slopes) { return slopes.xy * along + share * heading.xy; };
    const float2 gradient = gradient_sum(Noise_point(position / scale), seed, float2(0.0F), slope);
    return float2(gradient.y, -gradient.x);
}
