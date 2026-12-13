#pragma once

#include "graphics/shading/noise.h"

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
    constexpr float epsilon = 0.015625F;
    const float4 shift = gradient_shift(seed);
    const float2 slope = central_difference([&](const float2 at) { return gradient_noise(2, float4(at, 0.0F, 0.0F), seed, shift); }, position / scale, epsilon);
    return float2(slope.y, -slope.x) / (2.0F * epsilon);
}
