#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto velocity_at(const metal::texture2d<float, metal::access::sample> velocity, const float2 p) -> float2 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    return float2(velocity.sample(linear, p - float2(0.5F, 0.0F)).x, velocity.sample(linear, p - float2(0.0F, 0.5F)).y) * metal::saturate(p);
}

static inline auto backtrace(const metal::texture2d<float, metal::access::sample> velocity, const float2 p, const float dt) -> float2 {
    return p - dt * velocity_at(velocity, p - (0.5F * dt) * velocity_at(velocity, p));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_fluid_velocity(Write output [[texture(0)]],
                                     metal::texture2d<float, metal::access::sample> velocity [[texture(1)]],
                                     Read force [[texture(2)]],
                                     constant float& delta_time [[buffer(0)]],
                                     constant float& damping [[buffer(1)]],
                                     const uint2 gid [[thread_position_in_grid]]) {
    const float dt = metal::max(delta_time, 0.0F);
    const float2 p = float2(gid) + 0.5F;
    const float2 u = backtrace(velocity, p + float2(0.5F, 0.0F), dt);
    const float2 v = backtrace(velocity, p + float2(0.0F, 0.5F), dt);
    const float2 advected(velocity_at(velocity, u).x, velocity_at(velocity, v).y);
    const float2 next = advected * metal::exp(-metal::max(damping, 0.0F) * dt) + dt * force.read(gid).xy;
    const bool2 interior = gid + 1U < uint2(output.get_width(), output.get_height());
    output.write(float4(metal::select(float2(0.0F), next, interior), 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_divergence(Write output [[texture(0)]], Read velocity [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler zero(metal::coord::pixel, metal::address::clamp_to_zero);
    const auto [right, bottom] = velocity.read(gid).xy;
    const float left = velocity.read(zero, int2(gid), int2(-1, 0)).x;
    const float top = velocity.read(zero, int2(gid), int2(0, -1)).y;
    output.write(float4(right - left + bottom - top, 0.0F, 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_pressure(Write output [[texture(0)]], Read pressure [[texture(1)]], Read divergence [[texture(2)]], const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler zero(metal::coord::pixel, metal::address::clamp_to_zero);
    const int2 p = int2(gid);
    const float neighbors = pressure.read(zero, p, int2(-1, 0)).r + pressure.read(zero, p, int2(1, 0)).r + pressure.read(zero, p, int2(0, -1)).r + pressure.read(zero, p, int2(0, 1)).r;
    const bool2 before = gid > 0U;
    const bool2 after = gid + 1U < uint2(output.get_width(), output.get_height());
    const float diagonal = float(uint(before.x) + uint(before.y) + uint(after.x) + uint(after.y));
    const float jacobi = (neighbors - divergence.read(gid).r) / metal::max(diagonal, 1.0F);
    output.write(float4(metal::mix(pressure.read(gid).r, jacobi, 2.0F / 3.0F), 0.0F, 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_project(Write output [[texture(0)]], Read velocity [[texture(1)]], Read pressure [[texture(2)]], const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 p = int2(gid);
    const float center = pressure.read(gid).r;
    const float2 gradient = float2(pressure.read(edge, p, int2(1, 0)).r, pressure.read(edge, p, int2(0, 1)).r) - center;
    const bool2 interior = gid + 1U < uint2(output.get_width(), output.get_height());
    output.write(float4(metal::select(float2(0.0F), velocity.read(gid).xy - gradient, interior), 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_dust(Write output [[texture(0)]],
                                 metal::texture2d<float, metal::access::sample> dust [[texture(1)]],
                                 metal::texture2d<float, metal::access::sample> velocity [[texture(2)]],
                                 Read injection [[texture(3)]],
                                 constant float& delta_time [[buffer(0)]],
                                 constant float& dissipation [[buffer(1)]],
                                 const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(fast)
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float dt = metal::max(delta_time, 0.0F);
    const float4 advected = dust.sample(linear, backtrace(velocity, float2(gid) + 0.5F, dt)) * metal::exp(-metal::max(dissipation, 0.0F) * dt);
    const float4 source = injection.read(gid);
    const float alpha = 1.0F - metal::exp(-metal::max(source.a, 0.0F) * dt);
    const float3 color = source.a > 0.0F ? source.rgb * (alpha / source.a) : float3(0.0F);
    output.write(float4(color, alpha) + advected * (1.0F - alpha), gid);
}
