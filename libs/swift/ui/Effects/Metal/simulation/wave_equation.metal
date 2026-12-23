#include <metal_stdlib>

#include "graphics/shading/primitives.h"
#include "obstacles.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto axial_heights(const metal::texture2d<float, metal::access::read> field, const uint2 at) -> float4 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 p = int2(at);
    return float4(field.read(edge, p, int2(1, 0)).r, field.read(edge, p, int2(0, 1)).r, field.read(edge, p, int2(-1, 0)).r, field.read(edge, p, int2(0, -1)).r);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void field_wave_seed(metal::texture2d<float, metal::access::write> output [[texture(0)]],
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
    const auto integrated = [&] {
        const float2 state = input.read(gid).xy;
        const auto laplacian = [&] { return metal::dot(axial_heights(input, gid) - state.x, open_faces(obstacles, gid)); };
        const float driven = metal::fma(wave.x, forcing.read(gid).r, state.y * wave.z);
        const float advanced = wave.y == 0.0F ? driven : metal::fma(wave.y, laplacian(), driven);
        return float2(metal::fma(wave.x, advanced, state.x), advanced);
    };
    const bool fluid = metal::is_null_texture(obstacles) || metal::saturate(obstacles.read(gid).r) < 1.0F;
    output.write(float4(fluid ? integrated() : float2(0.0F), 0.0F, 1.0F), gid);
}

[[kernel]] void field_wave_gradient(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> field [[texture(1)]],
    const metal::texture2d<float> obstacles [[texture(2)]],
    constant float& strength [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 faces = open_faces(obstacles, gid);
    const auto gradient = [&] {
        const float4 slopes = (axial_heights(field, gid) - field.read(gid).r) * faces;
        return (slopes.xy - slopes.zw) * strength;
    };
    output.write(float4(strength != 0.0F && metal::any(faces > 0.0F) ? gradient() : float2(0.0F), 0.0F, 1.0F), gid);
}
