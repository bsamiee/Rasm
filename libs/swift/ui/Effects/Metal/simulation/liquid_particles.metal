#include <metal_stdlib>

#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint liquid_grid_channels = sizeof(packed_int3) / sizeof(int);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto limit_speed(const float2 v, const float limit) -> float2 { return v * metal::min(1.0F, limit / metal::max(metal::fast::length(v), FLT_MIN)); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void liquid_particles_seed(
    device float4* const points [[buffer(0)]], constant float4& spawn [[buffer(1)]], constant uint& seed [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    points[index] = float4(spawn.xy + unit_draws(index, seed).xy * spawn.zw, 0.0F, 0.0F);
}

[[kernel]] void liquid_grid_scatter(const device float4* const points [[buffer(0)]],
    device metal::atomic_int* const grid [[buffer(1)]],
    constant uint2& size [[buffer(2)]],
    constant float4& scale [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const float4 point = points[index];
    const float2 sample = metal::clamp((point.xy - scale.w * point.zw) / scale.x - 0.5F, 0.0F, float2(size.x - 1U, size.y - 1U));
    const uint2 first = uint2(sample);
    const float2 fraction = sample - float2(first);
    const float4 prefix = scale.z * float4((1.0F - fraction.x) * (1.0F - fraction.y), 1.0F - fraction.y, 1.0F - fraction.x * fraction.y, 1.0F);
    const float2 velocity = metal::clamp(point.zw / scale.y, -1.0F, 1.0F);
    const auto total = [&](const float mass) { return int3(metal::round(float3(1.0F, velocity) * mass)); };
    const auto deposit = [&](const uint corner) {
        const uint2 offset(corner % 2U, corner / 2U);
        const uint2 next = metal::min(first + offset, size - 1U);
        device metal::atomic_int* const target = grid + liquid_grid_channels * (next.y * size.x + next.x);
        const int3 quantities = total(prefix[corner]) - (corner > 0U ? total(prefix[corner - 1U]) : int3(0));
        each(Steps<liquid_grid_channels>(), [&](const uint channel) { metal::atomic_fetch_add_explicit(target + channel, quantities[channel], metal::memory_order_relaxed); });
    };
    each(Steps<4U>(), deposit);
}

[[kernel]] void liquid_grid_density(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device packed_int3* const grid [[buffer(0)]],
    constant float4& scale [[buffer(1)]],
    constant float& rest_density [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const int3 cell(grid[gid.y * output.get_width() + gid.x]);
    const float mass = float(cell.x) / scale.z;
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
    const float2 texels(container.get_width(), container.get_height());
    const float side = metal::min(texels.x, texels.y);
    const float2 farthest = (texels - 0.5F) / side;
    const float2 clipped = metal::clamp(proposed, 0.5F / side, farthest);
    const float clearance = container.sample(linear, clipped * side).r;
    const auto collided = [&] {
        const float2 gradient = safe_normalize(central_difference([&](const float2 at) { return container.sample(linear, at).r; }, clipped * side, 1.0F));
        const float2 resolved = metal::clamp(clipped - clearance * gradient, 0.5F / side, farthest);
        return float4(resolved, velocity - (1.0F + solver.w) * metal::max(0.0F, metal::dot(velocity, gradient)) * gradient);
    };
    points[index] = clearance > 0.0F ? collided() : float4(clipped, metal::select(velocity, -solver.w * velocity, (proposed - clipped) * velocity > 0.0F));
}

[[kernel]] void liquid_particles_outline(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::sample> density [[texture(1)]],
    constant float3& outline [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr float farthest = 4.0F;
    const float cell = outline.x;
    const float2 position = float2(gid) + 0.5F;
    const auto level = [&](const float2 at) { return cubic_bspline(density, at / cell).b; };
    const float steepness = metal::length(central_difference(level, position, 0.5F * cell)) / cell;
    output.write(float4(outline.z * (outline.y - level(position)) / metal::max(steepness, outline.y / (farthest * cell))), gid);
}
