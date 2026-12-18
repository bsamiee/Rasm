#include <metal_stdlib>

#include "coverage.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void trail_agents_seed(device float4* const agents [[buffer(0)]],
    constant uint& seed [[buffer(1)]],
    constant shader_scatter& starts [[buffer(2)]],
    const metal::texture2d<float> food [[texture(0)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent(food.get_width(), food.get_height());
    const float side = metal::min(extent.x, extent.y);
    const float3 draws = unit_draws(pcg(uint3(index, seed, 0U)));
    const auto clustered = [&] {
        const auto elements = starts.elements;
        const Coverage_place place{float4(0.0F, 0.0F, extent), float2(0.0F), 1.0F, metal_display_encoding_linear_srgb, {}};
        const auto read = scatter_reader(starts, place, [&](const float2 at) { return half4(half3(half(food.sample(linear, at).r)), 1.0H); });
        const auto sample = [&](const auto& again, const uint attempt) __attribute__((always_inline)) -> float4 {
            const float4 random = unit_draws(pcg(uint4(index, seed, attempt, 1U)));
            const float octave = metal::min(-metal::log2(metal::max(random.z, FLT_MIN)) * 0.5F, float(elements.levels - 1U));
            const auto lattice = scatter_lattice(elements, int(octave));
            const float2 location = (random.xy - 0.5F) * extent / side;
            const int2 cell = int2(metal::floor((location - lattice.origin) / lattice.cell));
            const auto element = scatter_element(elements, lattice, cell, 0.0F, read);
            const float2 center = element.site * side + 0.5F * extent;
            const float2 offset = bearing(random.w * math_tau) * (metal::fast::sqrt(element.draw.x) * element.size * side);
            const float2 position = center + offset;
            const bool inside = metal::all(position >= 0.0F) && metal::all(position < extent);
            return element.share > 0.0F && element.size > 0.0F && inside ? float4(position, draws.z * math_tau, element.gain * element.share)
                   : attempt < 7U                                        ? again(again, attempt + 1U)
                                                                         : float4(0.0F);
        };
        return sample(sample, 0U);
    };
    agents[index] = starts.elements.levels > 0U ? clustered() : float4(draws.xy * extent, draws.z * math_tau, 1.0F);
}

[[kernel]] void trail_agents(device float4* const agents [[buffer(0)]],
    device metal::atomic_uint* const deposits [[buffer(1)]],
    constant float4& sensor [[buffer(2)]],
    constant float3& movement [[buffer(3)]],
    constant uint2& key [[buffer(4)]],
    metal::texture2d<float, metal::access::sample> trail [[texture(0)]],
    metal::texture2d<float, metal::access::sample> food [[texture(1)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint2 size(trail.get_width(), trail.get_height());
    const float2 extent = float2(size);
    const float4 agent = agents[index];
    const auto moved = [&] {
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
        return float4(metal::fract((agent.xy + bearing(angle) * movement.x) / extent) * extent, angle, agent.w);
    };
    const float4 next = agent.w > 0.0F ? moved() : agent;
    const uint2 deposit = metal::min(uint2(next.xy), size - 1U);
    metal::atomic_fetch_add_explicit(deposits + deposit.y * size.x + deposit.x, uint(metal::clamp(movement.y * agent.w, 0.0F, movement.z)), metal::memory_order_relaxed);
    agents[index] = next;
}

[[kernel]] void trail_agents_diffuse(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> diffused [[texture(1)]],
    metal::texture2d<float, metal::access::sample> trail [[texture(2)]],
    const device uint* const deposits [[buffer(0)]],
    constant float3& decay_diffusion [[buffer(1)]],
    constant float4& tint [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint2 size(trail.get_width(), trail.get_height());
    const float2 center = float2(gid) + 0.5F;
    const float radius = 0.5F * decay_diffusion.z;
    const auto corner = [&](const float2 offset) { return trail.sample(linear, (center + offset * radius) / float2(size)).r; };
    const float blur = 0.25F * (corner(float2(-1.0F)) + corner(float2(1.0F, -1.0F)) + corner(float2(-1.0F, 1.0F)) + corner(float2(1.0F)));
    const float level = metal::mix(trail.read(gid).r, blur, decay_diffusion.y) * decay_diffusion.x + float(deposits[gid.y * size.x + gid.x]) * 0x1p-12F;
    diffused.write(float4(level), gid);
    output.write(premultiply(tint, 1.0F - metal::fast::exp(-level)), gid);
}
