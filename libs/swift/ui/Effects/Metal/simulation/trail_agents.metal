#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void trail_agents_seed(
    device float4* const agents [[buffer(0)]], constant float2& extent [[buffer(1)]], constant uint& seed [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    const float3 draws = unit_draws(pcg(uint3(index, seed, 0U)));
    agents[index] = float4(draws.xy * extent, draws.z * math_tau, 0.0F);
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
    const uint2 size(trail.get_width(), trail.get_height());
    const float2 extent = float2(size);
    const float4 agent = agents[index];
    const float2 heading = bearing(agent.z);
    const float2 spread = bearing(sensor.y);
    const auto response = [&](const float2 toward) {
        const float2 p = (agent.xy + toward * sensor.x) / extent;
        return trail.sample(linear, p).r + food.sample(linear, p).r * sensor.w;
    };
    const float center = response(heading);
    const float left = response(heading * rotation(spread));
    const float right = response(rotation(spread) * heading);
    const float bias = left == right ? (unit_draws(pcg(uint3(index, key.x, key.y))).x - 0.5F) * 2.0F : metal::sign(right - left);
    const float angle = agent.z + sensor.z * (center >= metal::max(left, right) ? 0.0F : bias);
    const float2 position = metal::fract((agent.xy + bearing(angle) * movement.x) / extent) * extent;
    const uint2 deposit = metal::min(uint2(position), size - 1U);
    metal::atomic_fetch_add_explicit(deposits + deposit.y * size.x + deposit.x, uint(movement.y), metal::memory_order_relaxed);
    agents[index] = float4(position, angle, agent.w);
}

[[kernel]] void trail_agents_diffuse(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> diffused [[texture(1)]],
    metal::texture2d<float, metal::access::sample> trail [[texture(2)]],
    const device uint* const deposits [[buffer(0)]],
    constant float2& decay_diffusion [[buffer(1)]],
    constant float4& tint [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint2 size(trail.get_width(), trail.get_height());
    const auto corner = [&](const float2 offset) { return trail.sample(linear, (float2(gid) + offset) / float2(size)).r; };
    const float blur = 0.25F * (corner(float2(0.0F)) + corner(float2(1.0F, 0.0F)) + corner(float2(0.0F, 1.0F)) + corner(float2(1.0F)));
    const float level = metal::mix(trail.read(gid).r, blur, decay_diffusion.y) * decay_diffusion.x + float(deposits[gid.y * size.x + gid.x]) * 0x1p-12F;
    diffused.write(float4(level), gid);
    output.write(premultiply(tint, 1.0F - metal::fast::exp(-level)), gid);
}
