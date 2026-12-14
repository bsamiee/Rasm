#include <metal_stdlib>

#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto axial_heights(const metal::texture2d<float, metal::access::read> field, const uint2 at) -> float4 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 p = int2(at);
    return float4(field.read(edge, p, int2(1, 0)).r, field.read(edge, p, int2(0, 1)).r, field.read(edge, p, int2(-1, 0)).r, field.read(edge, p, int2(0, -1)).r);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_wave_seed(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> elevation [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(float4(elevation.read(gid).r, 0.0F, 0.0F, 1.0F), gid);
}

[[kernel]] void field_wave_equation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> forcing [[texture(2)]],
    constant float& wave_speed [[buffer(0)]],
    constant float& delta_time [[buffer(1)]],
    constant float& damping [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const auto [height, velocity] = input.read(gid).xy;
    const float laplacian = metal::dot(axial_heights(input, gid) - height, 1.0F);
    const float speed = metal::max(wave_speed, 0.0F);
    const float dt = metal::clamp(delta_time, 0.0F, 0.7F / metal::max(speed, FLT_MIN));
    const float next_velocity = velocity * metal::fast::exp(-metal::max(damping, 0.0F) * dt) + (speed * dt * laplacian) * speed + dt * forcing.read(gid).r;
    output.write(float4(height + dt * next_velocity, next_velocity, 0.0F, 1.0F), gid);
}

[[kernel]] void field_wave_gradient(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> field [[texture(1)]],
    constant float& strength [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 heights = axial_heights(field, gid);
    output.write(float4((heights.xy - heights.zw) * (0.5F * strength), 0.0F, 1.0F), gid);
}
