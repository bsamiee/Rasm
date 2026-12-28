#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/special_functions.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float deposit_units = 0x1p12F;
constexpr constant uint placement_attempts = 8U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
        const Site place{float4(0.0F, 0.0F, extent), float2(0.0F), 1.0F, metal_display_encoding_linear_srgb, {}};
        const auto read = scatter_reader(starts, place, [&](const float2 at) { return half4(half3(half(food.sample(linear, at).r)), 1.0H); });
        const auto sample = [&](const uint attempt, const float4 held) -> float4 {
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
            return element.share > 0.0F && element.size > 0.0F && inside ? float4(position, draws.z * math_tau, element.gain * element.share) : held;
        };
        const auto searching = [](const float4 held) { return held.w < 0.0F; };
        const float4 place_found = fold(Steps<placement_attempts>(), float4(0.0F, 0.0F, 0.0F, -1.0F), sample, searching);
        return searching(place_found) ? float4(0.0F) : place_found;
    };
    agents[index] = starts.elements.levels > 0U ? clustered() : float4(draws.xy * extent, draws.z * math_tau, 1.0F);
}

[[kernel]] void trail_agents(device float4* const agents [[buffer(0)]],
    device metal::atomic_uint* const deposits [[buffer(1)]],
    constant float4& sensor [[buffer(2)]],
    constant float4& movement [[buffer(3)]],
    constant uint2& key [[buffer(4)]],
    metal::texture2d<float, metal::access::sample> trail [[texture(0)]],
    metal::texture2d<float, metal::access::sample> food [[texture(1)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint2 size(trail.get_width(), trail.get_height());
    const float2 extent = float2(size);
    const float4 agent = agents[index];
    const auto advance = [&] {
        const float2 heading = bearing(agent.z);
        const auto steered = [&] {
            const auto spread = rotation(sensor.y);
            const auto response = [&](const float2 toward) {
                const float2 p = (agent.xy + toward * sensor.x) / extent;
                const float level = trail.sample(linear, p).r;
                return sensor.w > 0.0F ? metal::fma(food.sample(linear, p).r, sensor.w, level) : level;
            };
            const float center = response(heading);
            const float left = response(heading * spread);
            const float right = response(spread * heading);
            const auto choose = [&] { return left == right ? (unit_draws(pcg(uint3(index, key.x, key.y))).x - 0.5F) * 2.0F : metal::sign(right - left); };
            return center >= metal::max(left, right) ? agent.z : coordinate_remainder(metal::fma(sensor.z, choose(), agent.z), math_tau);
        };
        const float directed = sensor.x > 0.0F && sensor.z > 0.0F ? steered() : agent.z;
        const auto perturbed = [&] {
            const float turn = 2.0F * unit_draws(pcg(uint4(index, key.x, key.y, 3U))).x - 1.0F;
            return coordinate_remainder(metal::fma(turn, movement.w, directed), math_tau);
        };
        const float angle = movement.w > 0.0F ? perturbed() : directed;
        const float2 direction = angle == agent.z ? heading : bearing(angle);
        const float2 position = metal::fract((agent.xy + direction * movement.x) / extent) * extent;
        agents[index] = float4(position, angle, agent.w);
        const float exact = metal::clamp(metal::min(deposit_units * movement.y, movement.z) * agent.w, 0.0F, movement.z);
        const float fraction = metal::fract(exact);
        const uint amount = uint(exact) + uint(fraction > 0.0F && unit_draws(pcg(uint4(index, key.x, key.y, 2U))).x < fraction);
        const auto publish = [&] {
            const uint2 at = metal::min(uint2(position), size - 1U);
            return metal::atomic_fetch_add_explicit(deposits + at.y * size.x + at.x, amount, metal::memory_order_relaxed);
        };
        return amount > 0U ? publish() : 0U;
    };
    static_cast<void>(agent.w > 0.0F ? advance() : 0U);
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
    const float current = trail.read(gid).r;
    const auto diffused_level = [&] {
        const auto corner = [&](const float2 offset) { return trail.sample(linear, (center + offset * radius) / float2(size)).r; };
        const float blur = 0.25F * (corner(float2(-1.0F)) + corner(float2(1.0F, -1.0F)) + corner(float2(-1.0F, 1.0F)) + corner(float2(1.0F)));
        return metal::mix(current, blur, decay_diffusion.y);
    };
    const float diffuse = decay_diffusion.y > 0.0F && radius > 0.0F ? diffused_level() : current;
    const float level = metal::fma(diffuse, decay_diffusion.x, float(deposits[gid.y * size.x + gid.x]) / deposit_units);
    diffused.write(float4(level), gid);
    output.write(premultiply(tint, -expm1(-level)), gid);
}
