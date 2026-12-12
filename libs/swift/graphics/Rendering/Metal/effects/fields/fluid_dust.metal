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

static inline auto curl_at(const metal::texture2d<float, metal::access::sample> velocity, const float2 p) -> float {
    const float2 x(1.0F, 0.0F);
    const float2 y(0.0F, 1.0F);
    return 0.5F * (velocity_at(velocity, p + x).y - velocity_at(velocity, p - x).y - velocity_at(velocity, p + y).x + velocity_at(velocity, p - y).x);
}

static inline auto confinement(const metal::texture2d<float, metal::access::sample> velocity, const float2 p) -> float2 {
    const float2 x(1.0F, 0.0F);
    const float2 y(0.0F, 1.0F);
    const float2 curl_gradient(metal::abs(curl_at(velocity, p + x)) - metal::abs(curl_at(velocity, p - x)), metal::abs(curl_at(velocity, p + y)) - metal::abs(curl_at(velocity, p - y)));
    return safe_normalize(curl_gradient).yx * float2(1.0F, -1.0F) * curl_at(velocity, p);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_fluid_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> velocity [[texture(1)]],
    metal::texture2d<float, metal::access::read> force [[texture(2)]],
    metal::texture2d<float, metal::access::read> dye [[texture(3)]],
    constant float& delta_time [[buffer(0)]],
    constant float& damping [[buffer(1)]],
    constant float2& forces [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float dt = metal::max(delta_time, 0.0F);
    const float2 p = float2(gid) + 0.5F;
    const float2 u = backtrace(velocity, p + float2(0.5F, 0.0F), dt);
    const float2 v = backtrace(velocity, p + float2(0.0F, 0.5F), dt);
    const float2 advected(velocity_at(velocity, u).x, velocity_at(velocity, v).y);
    const float2 swirl = forces.y != 0.0F ? forces.y * confinement(velocity, p) : float2(0.0F);
    const float2 buoyancy(0.0F, -forces.x * dye.read(gid).a);
    const float2 acceleration = force.read(gid).xy + buoyancy + swirl;
    const float2 next = advected * metal::exp(-metal::max(damping, 0.0F) * dt) + dt * acceleration;
    const bool2 interior = gid + 1U < uint2(output.get_width(), output.get_height());
    output.write(float4(metal::select(float2(0.0F), next, interior), 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_divergence(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> velocity [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler zero(metal::coord::pixel, metal::address::clamp_to_zero);
    const auto [right, bottom] = velocity.read(gid).xy;
    const float left = velocity.read(zero, int2(gid), int2(-1, 0)).x;
    const float top = velocity.read(zero, int2(gid), int2(0, -1)).y;
    output.write(float4(right - left + bottom - top, 0.0F, 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_pressure(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> pressure [[texture(1)]],
    metal::texture2d<float, metal::access::read> divergence [[texture(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler zero(metal::coord::pixel, metal::address::clamp_to_zero);
    const int2 p = int2(gid);
    const float neighbors = pressure.read(zero, p, int2(-1, 0)).r + pressure.read(zero, p, int2(1, 0)).r + pressure.read(zero, p, int2(0, -1)).r + pressure.read(zero, p, int2(0, 1)).r;
    const bool2 before = gid > 0U;
    const bool2 after = gid + 1U < uint2(output.get_width(), output.get_height());
    const float diagonal = float(uint(before.x) + uint(before.y) + uint(after.x) + uint(after.y));
    const float jacobi = (neighbors - divergence.read(gid).r) / metal::max(diagonal, 1.0F);
    output.write(float4(metal::mix(pressure.read(gid).r, jacobi, 2.0F / 3.0F), 0.0F, 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_project(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    metal::texture2d<float, metal::access::read> pressure [[texture(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 p = int2(gid);
    const float center = pressure.read(gid).r;
    const float2 gradient = float2(pressure.read(edge, p, int2(1, 0)).r, pressure.read(edge, p, int2(0, 1)).r) - center;
    const bool2 interior = gid + 1U < uint2(output.get_width(), output.get_height());
    output.write(float4(metal::select(float2(0.0F), velocity.read(gid).xy - gradient, interior), 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_dust_predict(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> dye [[texture(1)]],
    metal::texture2d<float, metal::access::sample> velocity [[texture(2)]],
    constant float& delta_time [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    output.write(dye.sample(linear, backtrace(velocity, float2(gid) + 0.5F, delta_time)), gid);
}

[[kernel]] void field_fluid_dust(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> dust [[texture(1)]],
    metal::texture2d<float, metal::access::sample> velocity [[texture(2)]],
    metal::texture2d<float, metal::access::read> injection [[texture(3)]],
    metal::texture2d<float, metal::access::sample> predicted [[texture(4)]],
    constant float& delta_time [[buffer(0)]],
    constant float& dissipation [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(fast)
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);
    const float dt = metal::max(delta_time, 0.0F);
    const float2 p = float2(gid) + 0.5F;
    const float2 departure = metal::floor(backtrace(velocity, p, dt) - 0.5F) + 0.5F;
    const float4 a = dust.sample(nearest, departure);
    const float4 b = dust.sample(nearest, departure + float2(1.0F, 0.0F));
    const float4 c = dust.sample(nearest, departure + float2(0.0F, 1.0F));
    const float4 d = dust.sample(nearest, departure + 1.0F);
    const float4 lower = metal::min(metal::min(a, b), metal::min(c, d));
    const float4 upper = metal::max(metal::max(a, b), metal::max(c, d));
    const float4 backward = predicted.sample(linear, backtrace(velocity, p, -dt));
    const float4 corrected = predicted.read(gid) + 0.5F * (dust.read(gid) - backward);
    const float4 advected = metal::clamp(corrected, lower, upper) * metal::exp(-metal::max(dissipation, 0.0F) * dt);
    const float4 source = injection.read(gid);
    const float alpha = 1.0F - metal::exp(-metal::max(source.a, 0.0F) * dt);
    const float3 color = source.a > 0.0F ? source.rgb * (alpha / source.a) : float3(0.0F);
    output.write(float4(color, alpha) + advected * (1.0F - alpha), gid);
}
