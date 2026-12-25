#include <metal_stdlib>

#include "graphics/effects/glass.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/numerics/iteration.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint liquid_grid_channels = sizeof(packed_int3) / sizeof(int);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto limit_speed(const float2 v, const float limit) -> float2 { return v * metal::min(1.0F, limit / metal::max(metal::fast::length(v), FLT_MIN)); }

static inline auto tent_weights(const float at) -> float4 { return metal::saturate(1.0F - metal::abs(at - float4(-1.0F, 0.0F, 1.0F, 2.0F))); }

static inline auto blue_texels(const metal::texture2d<float> image, const float2 corner) -> metal::float4x4 {
    constexpr metal::sampler nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);
    const auto square = [&](const float2 offset) { return image.gather(nearest, corner + offset, int2(0), metal::component::z); };
    const float4 top_left = square(float2(0.0F));
    const float4 top_right = square(float2(2.0F, 0.0F));
    const float4 bottom_left = square(float2(0.0F, 2.0F));
    const float4 bottom_right = square(float2(2.0F));
    return {float4(top_left.wz, top_right.wz), float4(top_left.xy, top_right.xy), float4(bottom_left.wz, bottom_right.wz), float4(bottom_left.xy, bottom_right.xy)};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void liquid_particles_seed(
    device float4* const points [[buffer(0)]], constant float4& spawn [[buffer(1)]], constant uint& seed [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    points[index] = float4(spawn.xy + unit_draws(pcg(uint3(index, seed, 0U))).xy * spawn.zw, 0.0F, 0.0F);
}

[[kernel]] void liquid_grid_scatter(const device float4* const points [[buffer(0)]],
    device metal::atomic_int* const grid [[buffer(1)]],
    constant uint2& size [[buffer(2)]],
    constant float2& scale [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const float4 point = points[index];
    const float2 sample = metal::clamp(point.xy / scale.x - 0.5F, 0.0F, float2(size.x - 1U, size.y - 1U));
    const uint2 first = uint2(sample);
    const float2 fraction = sample - float2(first);
    const float4 prefix = float(shader_liquid_mass_units) * float4((1.0F - fraction.x) * (1.0F - fraction.y), 1.0F - fraction.y, 1.0F - fraction.x * fraction.y, 1.0F);
    const float2 velocity = metal::clamp(point.zw / scale.y, -1.0F, 1.0F);
    const auto total = [&](const float mass) { return int3(metal::round(float3(1.0F, velocity) * mass)); };
    const auto deposit = [&](const uint corner) {
        const uint2 offset(corner % 2U, corner / 2U);
        const uint2 next = metal::min(first + offset, size - 1U);
        device metal::atomic_int* const target = grid + liquid_grid_channels * (next.y * size.x + next.x);
        const int3 quantities = total(prefix[corner]) - (corner > 0U ? total(prefix[corner - 1U]) : int3(0));
        each([&](const uint channel) { metal::atomic_fetch_add_explicit(target + channel, quantities[channel], metal::memory_order_relaxed); },
            metal::make_integer_sequence<uint, liquid_grid_channels>{});
    };
    each(deposit, metal::make_integer_sequence<uint, 4U>{});
}

[[kernel]] void liquid_grid_density(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device packed_int3* const grid [[buffer(0)]],
    constant float2& scale [[buffer(1)]],
    constant float& rest_density [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const int3 cell(grid[gid.y * output.get_width() + gid.x]);
    const float mass = float(cell.x) / float(shader_liquid_mass_units);
    const float2 velocity = float2(cell.yz) * (scale.y / float(metal::max(1, cell.x)));
    output.write(float4(velocity, mass, metal::max(mass - rest_density, 0.0F)), gid);
}

[[kernel]] void liquid_particles(device float4* const points [[buffer(0)]],
    constant float2& scale [[buffer(1)]],
    constant float4& solver [[buffer(2)]],
    constant float2& gravity [[buffer(3)]],
    metal::texture2d<float, metal::access::sample> grid [[texture(0)]],
    metal::texture2d<float, metal::access::sample> container [[texture(1)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float4 point = points[index];
    const float2 p = point.xy;
    const float2 cell = p / scale.x;
    const float2 pressure = central_difference([&](const float2 at) { return grid.sample(linear, at).a; }, cell, 1.0F);
    const float2 fluid = grid.sample(linear, cell).xy;
    const float2 velocity = limit_speed(metal::mix(point.zw, fluid, solver.z) + solver.x * (gravity - pressure * solver.y / (2.0F * scale.x)), scale.y);
    const float2 proposed = p + solver.x * velocity;
    const float2 extent(container.get_width(), container.get_height());
    const float2 clipped = metal::clamp(proposed, 0.5F, extent - 0.5F);
    const float clearance = container.sample(linear, clipped).r;
    const auto collided = [&] {
        const float2 gradient = safe_normalize(central_difference([&](const float2 at) { return container.sample(linear, at).r; }, clipped, 1.0F));
        const float2 resolved = metal::clamp(clipped - clearance * gradient, 0.5F, extent - 0.5F);
        return float4(resolved, velocity - (1.0F + solver.w) * metal::max(0.0F, metal::dot(velocity, gradient)) * gradient);
    };
    points[index] = clearance > 0.0F ? collided() : float4(clipped, metal::select(velocity, -solver.w * velocity, (proposed - clipped) * velocity > 0.0F));
}

[[kernel]] void liquid_particles_surface(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> density [[texture(1)]],
    metal::texture2d<float, metal::access::sample> background [[texture(2)]],
    constant float4& tint [[buffer(0)]],
    constant float4& surface [[buffer(1)]],
    constant float4& lighting [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 p = float2(gid) + 0.5F;
    const float2 cell = p / surface.x - 0.5F;
    const float2 fraction = metal::fract(cell);
    const metal::float4x4 texels = blue_texels(density, cell - fraction);
    const auto tents = [&](const float offset) { return metal::float2x4(tent_weights(fraction.x + offset), tent_weights(fraction.y + offset)); };
    const metal::float2x4 center = tents(0.0F);
    const metal::float2x4 lower = tents(-0.5F);
    const metal::float2x4 upper = tents(0.5F);
    const metal::float2x4 straddle = lower + upper;
    const metal::float2x4 halves = upper - lower;
    const metal::float2x4 whole = tents(1.0F) - tents(-1.0F);
    const auto weighed = [&](const float4 across, const float4 down) { return metal::dot(across, texels * down); };
    const float level = 0.5F * weighed(center[0], center[1]) + 0.125F * weighed(straddle[0], straddle[1]);
    const float area = metal::smoothstep(0.4F * surface.y, surface.y, level);
    const float4 under = background.read(gid);
    const auto liquid = [&]() -> float4 {
        const float2 slope = 0.5F * float2(weighed(halves[0], center[1]), weighed(center[0], halves[1])) + 0.125F * float2(weighed(whole[0], straddle[1]), weighed(straddle[0], whole[1]));
        const float4 back = background.sample(linear, p + slope * (surface.z / (level + surface.y)));
        const float3 attenuation = metal::fast::exp(-metal::max(1.0F - tint.rgb, 0.0F) * (level * tint.a));
        const float3 normal = safe_normalize(float3(-slope, 1.0F));
        const float highlight = metal::fast::powr(metal::saturate(metal::dot(normal, lighting.xyz)), lighting.w) * surface.w;
        return float4(back.rgb * attenuation + highlight, metal::max(back.a, area));
    };
    output.write(area > 0.0F ? metal::mix(under, liquid(), area) : under, gid);
}
