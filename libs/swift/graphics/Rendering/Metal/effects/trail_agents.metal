#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto wrapped_position(const float2 position, const float2 extent) -> float2 { return metal::fract(position / extent) * extent; }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void trail_agents_seed(device float4* const agents [[buffer(0)]],
    const device uint& initialized [[buffer(1)]],
    constant float2& extent [[buffer(2)]],
    constant uint& seed [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    if (initialized == 0U) {
        const float3 draws = unit_draws(pcg(uint3(index, seed, 0U)));
        agents[index] = float4(draws.xy * extent, draws.z * math_tau, 0.0F);
    }
}

[[kernel]] void trail_agents(device float4* const agents [[buffer(0)]],
    device metal::atomic_uint* const deposits [[buffer(1)]],
    constant float4& sensor [[buffer(2)]],
    constant float2& movement [[buffer(3)]],
    constant uint2& key [[buffer(4)]],
    metal::texture2d<float, metal::access::sample> trail [[texture(0)]],
    metal::texture2d<float, metal::access::sample> food [[texture(1)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const float2 extent(trail.get_width(), trail.get_height());
    const float4 agent = agents[index];
    const float turn = sensor.z;
    const auto response = [&](const float angle) {
        const float2 p = (agent.xy + bearing(angle) * sensor.x) / extent;
        return trail.sample(linear, p).r + food.sample(linear, p).r * sensor.w;
    };
    const float center = response(agent.z);
    const float left = response(agent.z - sensor.y);
    const float right = response(agent.z + sensor.y);
    const float bias = left == right ? (unit_draws(pcg(uint3(index, key.x, key.y))).x - 0.5F) * 2.0F : metal::sign(right - left);
    const float angle = agent.z + turn * (center >= metal::max(left, right) ? 0.0F : bias);
    const float2 position = wrapped_position(agent.xy + bearing(angle) * movement.x, extent);
    const uint2 deposit = metal::min(uint2(position), uint2(trail.get_width() - 1U, trail.get_height() - 1U));
    metal::atomic_fetch_add_explicit(deposits + deposit.y * trail.get_width() + deposit.x, uint(movement.y), metal::memory_order_relaxed);
    agents[index] = float4(position, angle, agent.w);
}

[[kernel]] void trail_agents_diffuse(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> trail [[texture(1)]],
    const device uint* const deposits [[buffer(0)]],
    constant float2& decay_diffusion [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::repeat, metal::filter::nearest);
    const float2 extent(trail.get_width(), trail.get_height());
    const auto read = [&](const auto tap) { return trail.sample(linear, (float2(gid) + 0.5F + float2(tap % 3 - 1, tap / 3 - 1)) / extent).r; };
    const float axial = read(1) + read(3) + read(5) + read(7);
    const float diagonal = read(0) + read(2) + read(6) + read(8);
    const float center = trail.read(gid).r;
    const float blur = (diagonal + 2.0F * axial + 4.0F * center) / 16.0F;
    const float deposit = float(deposits[gid.y * output.get_width() + gid.x]) * 0x1p-12F;
    output.write(float4(metal::mix(center, blur, decay_diffusion.y) * decay_diffusion.x + deposit), gid);
}

[[kernel]] void trail_agents_ink(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> trail [[texture(1)]],
    constant float4& tint [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(premultiply(tint, 1.0F - metal::exp(-trail.read(gid).r)), gid);
}
