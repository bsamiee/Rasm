#pragma once

#include "graphics/shading/fields/noise.h"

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

static inline auto particle_curl(const float2 position, const float scale, const uint seed) -> float2 { return gradient_noise<float4>(position / scale, seed).yx * float2(1.0F, -1.0F); }
