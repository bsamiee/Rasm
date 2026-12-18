#include <metal_stdlib>

#include "graphics/shading/primitives.h"
#include "obstacles.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool fluid_swirls [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto velocity_at(const metal::texture2d<float, metal::access::sample> velocity, const float2 p) -> float2 {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    return float2(velocity.sample(linear, p - float2(0.5F, 0.0F)).x, velocity.sample(linear, p - float2(0.0F, 0.5F)).y) * metal::saturate(p);
}

static inline auto backtrace(const metal::texture2d<float, metal::access::sample> velocity, const metal::texture2d<float> obstacles, const float2 p, const float dt) -> float2 {
    const float2 midpoint = p - (0.5F * dt) * velocity_at(velocity, p);
    const float2 departure = p - dt * velocity_at(velocity, midpoint);
    const float open = metal::is_null_texture(obstacles) ? 1.0F : metal::min(open_volume(obstacles, midpoint), open_volume(obstacles, departure));
    return metal::mix(p, departure, open);
}

static inline auto confinement(const metal::texture2d<float, metal::access::read> vorticity, const uint2 at) -> float2 {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 p = int2(at);
    const float4 around(vorticity.read(edge, p, int2(1, 0)).r, vorticity.read(edge, p, int2(0, 1)).r, vorticity.read(edge, p, int2(-1, 0)).r, vorticity.read(edge, p, int2(0, -1)).r);
    const float4 spin = metal::abs(around);
    return safe_normalize(spin.xy - spin.zw).yx * float2(1.0F, -1.0F) * vorticity.read(at).r;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void field_fluid_vorticity(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> velocity [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    const float2 p = float2(gid) + 0.5F;
    const float2 x(1.0F, 0.0F);
    const float curl = velocity_at(velocity, p + x).y - velocity_at(velocity, p - x).y - velocity_at(velocity, p + x.yx).x + velocity_at(velocity, p - x.yx).x;
    output.write(float4(0.5F * curl), gid);
}

[[kernel]] void field_fluid_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> velocity [[texture(1)]],
    metal::texture2d<float, metal::access::read> force [[texture(2)]],
    metal::texture2d<float, metal::access::read> dye [[texture(3)]],
    metal::texture2d<float, metal::access::read> vorticity [[texture(4)]],
    const metal::texture2d<float> obstacles [[texture(5)]],
    constant float& delta_time [[buffer(0)]],
    constant float& retention [[buffer(1)]],
    constant float2& forces [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float dt = metal::max(delta_time, 0.0F);
    const float2 p = float2(gid) + 0.5F;
    const float2 u = backtrace(velocity, obstacles, p + float2(0.5F, 0.0F), dt);
    const float2 v = backtrace(velocity, obstacles, p + float2(0.0F, 0.5F), dt);
    const float2 advected(velocity_at(velocity, u).x, velocity_at(velocity, v).y);
    const float2 swirl = is_function_constant_defined(fluid_swirls) && fluid_swirls ? forces.y * confinement(vorticity, gid) : float2(0.0F);
    const float2 acceleration = force.read(gid).xy + float2(0.0F, -forces.x * dye.read(gid).a) + swirl;
    const float2 next = advected * retention + dt * acceleration;
    const bool2 interior = gid + 1U < uint2(output.get_width(), output.get_height());
    output.write(float4(metal::select(float2(0.0F), next * open_faces(obstacles, gid).xy, interior), 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_divergence(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> velocity [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler zero(metal::coord::pixel, metal::address::clamp_to_zero);
    const auto [right, bottom] = velocity.read(gid).xy;
    const float left = velocity.read(zero, int2(gid), int2(-1, 0)).x;
    const float top = velocity.read(zero, int2(gid), int2(0, -1)).y;
    output.write(float4(right - left + bottom - top, 0.0F, 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_pressure(metal::texture2d<float, metal::access::read_write> pressure [[texture(0)]],
    metal::texture2d<float, metal::access::read> divergence [[texture(1)]],
    const metal::texture2d<float> obstacles [[texture(2)]],
    constant float2& parity_relaxation [[buffer(0)]],
    const uint index [[thread_position_in_grid]]) {
    const uint2 size(divergence.get_width(), divergence.get_height());
    const uint parity = uint(parity_relaxation.x);
    const uint row = size.x / 2U;
    const uint cell = 2U * index + parity;
    const uint2 p = (size.x & 1U) != 0U ? uint2(cell % size.x, cell / size.x) : uint2(2U * (index % row) + ((index / row + parity) & 1U), index / row);
    const float own = pressure.read(p).r;
    const float4 open = open_faces(obstacles, p);
    const auto neighbor = [&](const bool within, const uint2 at, const float face) { return within && face > 0.0F ? float2(pressure.read(at).r, 1.0F) * face : float2(0.0F); };
    const float2 around = neighbor(p.x + 1U < size.x, p + uint2(1U, 0U), open.x) + neighbor(p.y + 1U < size.y, p + uint2(0U, 1U), open.y) + neighbor(p.x > 0U, p - uint2(1U, 0U), open.z)
                          + neighbor(p.y > 0U, p - uint2(0U, 1U), open.w);
    const float solved = around.y > 0.0F ? (around.x - divergence.read(p).r) / around.y : 0.0F;
    pressure.write(float4(around.y > 0.0F ? metal::mix(own, solved, parity_relaxation.y) : 0.0F), p);
}

[[kernel]] void field_fluid_project(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    metal::texture2d<float, metal::access::read> pressure [[texture(2)]],
    const metal::texture2d<float> obstacles [[texture(3)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
    const int2 p = int2(gid);
    const float2 gradient = float2(pressure.read(edge, p, int2(1, 0)).r, pressure.read(edge, p, int2(0, 1)).r) - pressure.read(gid).r;
    const bool2 interior = gid + 1U < uint2(output.get_width(), output.get_height());
    output.write(float4(metal::select(float2(0.0F), velocity.read(gid).xy - gradient * open_faces(obstacles, gid).xy, interior), 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_dust_predict(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> dye [[texture(1)]],
    metal::texture2d<float, metal::access::sample> velocity [[texture(2)]],
    const metal::texture2d<float> obstacles [[texture(3)]],
    constant float& delta_time [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    output.write(dye.sample(linear, backtrace(velocity, obstacles, float2(gid) + 0.5F, delta_time)), gid);
}

[[kernel]] void field_fluid_dust(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> history [[texture(1)]],
    metal::texture2d<float, metal::access::sample> dust [[texture(2)]],
    metal::texture2d<float, metal::access::sample> velocity [[texture(3)]],
    metal::texture2d<float, metal::access::read> injection [[texture(4)]],
    metal::texture2d<float, metal::access::sample> predicted [[texture(5)]],
    const metal::texture2d<float> obstacles [[texture(6)]],
    constant float& delta_time [[buffer(0)]],
    constant float& retention [[buffer(1)]],
    constant float4& lighting [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);
    const float dt = metal::max(delta_time, 0.0F);
    const float2 p = float2(gid) + 0.5F;
    const float2 departure = metal::floor(backtrace(velocity, obstacles, p, dt) - 0.5F) + 0.5F;
    const float4 a = dust.sample(nearest, departure);
    const float4 b = dust.sample(nearest, departure + float2(1.0F, 0.0F));
    const float4 c = dust.sample(nearest, departure + float2(0.0F, 1.0F));
    const float4 d = dust.sample(nearest, departure + 1.0F);
    const float4 lower = metal::min(metal::min(a, b), metal::min(c, d));
    const float4 upper = metal::max(metal::max(a, b), metal::max(c, d));
    const float4 backward = predicted.sample(linear, backtrace(velocity, obstacles, p, -dt));
    const float4 corrected = predicted.read(gid) + 0.5F * (dust.read(gid) - backward);
    const float4 advected = metal::clamp(corrected, lower, upper) * retention;
    const float4 source = injection.read(gid);
    const float rise = float(output.get_height()) - p.y;
    const float height = metal::saturate(lighting.w - rise + 0.5F);
    const float alpha = 1.0F - metal::fast::exp(-metal::max(source.a, 0.0F) * dt * height);
    const float3 color = source.a > 0.0F ? source.rgb * (alpha / source.a) : float3(0.0F);
    const float4 next = (float4(color, alpha) + advected * (1.0F - alpha)) * open_volume(obstacles, p);
    const auto shaded = [&] {
        const float toward = predicted.sample(linear, p + lighting.xy).a;
        return metal::fast::exp2(lighting.z * (next.a - toward));
    };
    const float light = next.a > 0.0F && lighting.z != 0.0F ? shaded() : 1.0F;
    history.write(next, gid);
    output.write(float4(next.rgb * light, next.a), gid);
}
