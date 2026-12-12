#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_wave_seed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> elevation [[texture(1)]],
    const device uint& initialized [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    if (initialized == 0U) {
        output.write(float4(elevation.read(gid).r, 0.0F, 0.0F, 1.0F), gid);
    }
}

[[kernel]] void field_wave_equation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> forcing [[texture(2)]],
    constant float& wave_speed [[buffer(0)]],
    constant float& delta_time [[buffer(1)]],
    constant float& damping [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const auto [height, velocity] = input.read(gid).xy;
    const int2 p = int2(gid);
    const float laplacian = input.read(edge, p, int2(-1, 0)).r + input.read(edge, p, int2(1, 0)).r + input.read(edge, p, int2(0, -1)).r + input.read(edge, p, int2(0, 1)).r - 4.0F * height;
    const float speed = metal::max(wave_speed, 0.0F);
    const float dt = metal::clamp(delta_time, 0.0F, 0.7F / metal::max(speed, FLT_MIN));
    const float courant = speed * dt;
    const float next_velocity = velocity * metal::exp(-metal::max(damping, 0.0F) * dt) + (courant * laplacian) * speed + dt * forcing.read(gid).r;
    output.write(float4(height + dt * next_velocity, next_velocity, 0.0F, 1.0F), gid);
}

[[kernel]] void field_wave_gradient(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> field [[texture(1)]],
    constant float& strength [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 p = int2(gid);
    const float2 slope(field.read(edge, p, int2(1, 0)).r - field.read(edge, p, int2(-1, 0)).r, field.read(edge, p, int2(0, 1)).r - field.read(edge, p, int2(0, -1)).r);
    output.write(float4(slope * (0.5F * strength), 0.0F, 1.0F), gid);
}
