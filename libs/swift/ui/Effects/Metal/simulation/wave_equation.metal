#include <metal_stdlib>

#include "graphics/shading/primitives.h"
#include "obstacles.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto axial_heights(const metal::texture2d<float, metal::access::read> field, const uint2 at) -> float4 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 p = int2(at);
    return float4(field.read(edge, p, int2(1, 0)).r, field.read(edge, p, int2(0, 1)).r, field.read(edge, p, int2(-1, 0)).r, field.read(edge, p, int2(0, -1)).r);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_wave_seed(
    metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> elevation [[texture(1)]],
    const metal::texture2d<float> obstacles [[texture(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float volume = open_volume(obstacles, float2(gid) + 0.5F);
    output.write(float4(elevation.read(gid).r * volume, 0.0F, 0.0F, 1.0F), gid);
}

[[kernel]] void field_wave_equation(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> forcing [[texture(2)]],
    const metal::texture2d<float> obstacles [[texture(3)]],
    constant float3& wave [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const auto [height, velocity] = input.read(gid).xy;
    const float volume = open_volume(obstacles, float2(gid) + 0.5F);
    const float laplacian = metal::dot(axial_heights(input, gid) - height, open_faces(obstacles, gid));
    const float next_velocity = velocity * wave.z + wave.y * laplacian + wave.x * forcing.read(gid).r;
    const float2 next = volume > 0.0F ? float2(height + wave.x * next_velocity, next_velocity) : float2(0.0F);
    output.write(float4(next, 0.0F, 1.0F), gid);
}

[[kernel]] void field_wave_gradient(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> field [[texture(1)]],
    const metal::texture2d<float> obstacles [[texture(2)]],
    constant float& strength [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 slopes = (axial_heights(field, gid) - field.read(gid).r) * open_faces(obstacles, gid);
    output.write(float4((slopes.xy - slopes.zw) * strength, 0.0F, 1.0F), gid);
}
