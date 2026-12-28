#include <metal_stdlib>

#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool fluid_swirls [[function_constant(0)]];
constexpr metal::sampler fluid_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto velocity_at(const metal::texture2d<float, metal::access::sample> velocity, const float2 p) -> float2 {
    return float2(velocity.sample(fluid_linear, p - float2(0.5F, 0.0F)).x, velocity.sample(fluid_linear, p - float2(0.0F, 0.5F)).y) * metal::saturate(p);
}

static inline auto open_volume(const metal::texture2d<float> obstacles, const float2 point) -> float {
    return metal::is_null_texture(obstacles) ? 1.0F : 1.0F - metal::saturate(obstacles.sample(fluid_linear, point).r);
}

static inline auto open_faces(const metal::texture2d<float> obstacles, const uint2 at) -> float4 {
    const auto measured = [&] {
        const auto beside = [&](const int across, const int down) { return obstacles.read(edge_texels, int2(at), int2(across, down)).r; };
        return 1.0F - metal::saturate(metal::max(beside(0, 0), float4(beside(1, 0), beside(0, 1), beside(-1, 0), beside(0, -1))));
    };
    return metal::is_null_texture(obstacles) ? float4(1.0F) : measured();
}

static inline auto face_apertures(const metal::texture2d<float> obstacles, const uint2 p, const uint2 extent) -> float4 {
    return metal::select(float4(0.0F), open_faces(obstacles, p), bool4(p + 1U < extent, p > 0U));
}

static inline auto backtrace(const metal::texture2d<float, metal::access::sample> velocity, const metal::texture2d<float> obstacles, const float2 p, const float dt) -> float2 {
    const float2 midpoint = p - (0.5F * dt) * velocity_at(velocity, p);
    const float2 departure = p - dt * velocity_at(velocity, midpoint);
    const float open = metal::min(open_volume(obstacles, midpoint), open_volume(obstacles, departure));
    return metal::mix(p, departure, open);
}

static inline auto confinement(const metal::texture2d<float, metal::access::read> vorticity, const uint2 at) -> float2 {
    const auto beside = [&](const int across, const int down) { return clamped(vorticity, int2(at), int2(across, down)).r; };
    const float4 spin = metal::abs(float4(beside(1, 0), beside(0, 1), beside(-1, 0), beside(0, -1)));
    return safe_normalize(spin.xy - spin.zw).yx * float2(1.0F, -1.0F) * vorticity.read(at).r;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    constant float4& motion [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float dt = motion.x;
    const float2 p = float2(gid) + 0.5F;
    const float2 u = backtrace(velocity, obstacles, p + float2(0.5F, 0.0F), dt);
    const float2 v = backtrace(velocity, obstacles, p + float2(0.0F, 0.5F), dt);
    const float2 advected(velocity_at(velocity, u).x, velocity_at(velocity, v).y);
    const float2 swirl = is_function_constant_defined(fluid_swirls) && fluid_swirls ? motion.w * confinement(vorticity, gid) : float2(0.0F);
    const float2 acceleration = force.read(gid).xy + float2(0.0F, -motion.z * dye.read(gid).a) + swirl;
    const float2 aperture = face_apertures(obstacles, gid, texture_extent(output)).xy;
    output.write(float4(metal::select(float2(0.0F), metal::fma(dt, acceleration, advected * motion.y), aperture > 0.0F), 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_divergence(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    const metal::texture2d<float> obstacles [[texture(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler zero(metal::coord::pixel, metal::address::clamp_to_zero);
    const int2 p = int2(gid);
    const float4 faces(velocity.read(gid).xy, velocity.read(zero, p, int2(-1, 0)).x, velocity.read(zero, p, int2(0, -1)).y);
    const float4 apertures = face_apertures(obstacles, gid, texture_extent(output));
    output.write(float4(metal::dot(faces, apertures * float4(1.0F, 1.0F, -1.0F, -1.0F)), 0.0F, 0.0F, 1.0F), gid);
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
    const float4 apertures = face_apertures(obstacles, p, size);
    const float weight = (apertures.x + apertures.y) + (apertures.z + apertures.w);
    const auto relaxed = [&] {
        const auto neighbor = [&](const uint2 at, const float aperture) { return aperture > 0.0F ? pressure.read(at).r : 0.0F; };
        const float4 around(neighbor(p + uint2(1U, 0U), apertures.x), neighbor(p + uint2(0U, 1U), apertures.y), neighbor(p - uint2(1U, 0U), apertures.z), neighbor(p - uint2(0U, 1U), apertures.w));
        const float solved = (metal::dot(around, apertures) - divergence.read(p).r) / weight;
        return metal::mix(pressure.read(p).r, solved, parity_relaxation.y);
    };
    pressure.write(float4(weight > 0.0F ? relaxed() : 0.0F), p);
}

[[kernel]] void field_fluid_project(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    metal::texture2d<float, metal::access::read> pressure [[texture(2)]],
    const metal::texture2d<float> obstacles [[texture(3)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 gradient = float2(clamped(pressure, int2(gid), int2(1, 0)).r, clamped(pressure, int2(gid), int2(0, 1)).r) - pressure.read(gid).r;
    const float2 aperture = face_apertures(obstacles, gid, texture_extent(output)).xy;
    const float2 projected = velocity.read(gid).xy - gradient;
    output.write(float4(metal::select(float2(0.0F), projected, aperture > 0.0F), 0.0F, 1.0F), gid);
}

[[kernel]] void field_fluid_dust_predict(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> dye [[texture(1)]],
    metal::texture2d<float, metal::access::sample> velocity [[texture(2)]],
    const metal::texture2d<float> obstacles [[texture(3)]],
    constant float& delta_time [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(dye.sample(fluid_linear, backtrace(velocity, obstacles, float2(gid) + 0.5F, delta_time)), gid);
}

[[kernel]] void field_fluid_dust(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> history [[texture(1)]],
    metal::texture2d<float, metal::access::sample> dust [[texture(2)]],
    metal::texture2d<float, metal::access::sample> velocity [[texture(3)]],
    metal::texture2d<float, metal::access::read> injection [[texture(4)]],
    metal::texture2d<float, metal::access::sample> predicted [[texture(5)]],
    const metal::texture2d<float> obstacles [[texture(6)]],
    constant float4& transport [[buffer(0)]],
    constant float4& lighting [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);
    const float dt = transport.x;
    const float2 p = float2(gid) + 0.5F;
    const bool corrects = !metal::is_null_texture(predicted);
    const float4 forward = corrects ? predicted.read(gid) : dt > 0.0F ? dust.sample(fluid_linear, backtrace(velocity, obstacles, p, dt)) : dust.read(gid);
    const auto correct = [&] {
        const float2 departure = metal::floor(backtrace(velocity, obstacles, p, dt) - 0.5F) + 0.5F;
        const float4 a = dust.sample(nearest, departure);
        const float4 b = dust.sample(nearest, departure + float2(1.0F, 0.0F));
        const float4 c = dust.sample(nearest, departure + float2(0.0F, 1.0F));
        const float4 d = dust.sample(nearest, departure + 1.0F);
        const float4 backward = predicted.sample(fluid_linear, backtrace(velocity, obstacles, p, -dt));
        const float4 corrected = forward + (0.5F * transport.w) * (dust.read(gid) - backward);
        return metal::clamp(corrected, metal::min(metal::min(a, b), metal::min(c, d)), metal::max(metal::max(a, b), metal::max(c, d)));
    };
    const float4 advected = (corrects ? correct() : forward) * transport.y;
    const float4 source = injection.read(gid);
    const float rise = float(output.get_height()) - p.y;
    const float height = metal::saturate(lighting.w - rise + 0.5F);
    const float alpha = source.a > 0.0F && dt > 0.0F && height > 0.0F && transport.z > 0.0F ? -expm1(-source.a * dt * height * transport.z) : 0.0F;
    const float3 color = alpha > 0.0F ? source.rgb * (alpha / source.a) : float3(0.0F);
    const float volume = open_volume(obstacles, p);
    const float4 next = volume > 0.0F ? float4(color, alpha) * volume + advected * (1.0F - alpha * volume) : float4(0.0F);
    const auto shaded = [&] {
        const float2 offset = p + lighting.xy;
        const float toward = corrects ? predicted.sample(fluid_linear, offset).a : dust.sample(fluid_linear, dt > 0.0F ? backtrace(velocity, obstacles, offset, dt) : offset).a;
        return metal::fast::exp2(lighting.z * (next.a - toward));
    };
    const float light = next.a > 0.0F && lighting.z != 0.0F ? shaded() : 1.0F;
    history.write(next, gid);
    output.write(float4(next.rgb * light, next.a), gid);
}
