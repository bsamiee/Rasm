#pragma once

#include <metal_stdlib>

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto open_volume(const metal::texture2d<float> obstacles, const float2 point) -> float {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    return metal::is_null_texture(obstacles) ? 1.0F : 1.0F - metal::saturate(obstacles.sample(linear, point).r);
}

static inline auto open_faces(const metal::texture2d<float> obstacles, const uint2 at) -> float4 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto measured = [&] {
        const int2 p = int2(at);
        const float center = obstacles.read(at).r;
        const float4 adjacent(obstacles.read(edge, p, int2(1, 0)).r, obstacles.read(edge, p, int2(0, 1)).r, obstacles.read(edge, p, int2(-1, 0)).r, obstacles.read(edge, p, int2(0, -1)).r);
        return 1.0F - metal::saturate(metal::max(center, adjacent));
    };
    return metal::is_null_texture(obstacles) ? float4(1.0F) : measured();
}
