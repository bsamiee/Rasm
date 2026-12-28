#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "poured.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint grid_channels = sizeof(packed_int3) / sizeof(int);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto limit_speed(const float2 v, const float limit) -> float2 { return v * metal::min(1.0F, limit / metal::max(metal::fast::length(v), FLT_MIN)); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_poured_seed(device float4* const points [[buffer(0)]], constant effect_poured_step& step [[buffer(1)]]) {
    const uint index = grid_index().x;
    const float4 spawn(step.spawn);
    points[index] = float4(spawn.xy + unit_draws(index, step.seed).xy * spawn.zw, 0.0F, 0.0F);
}

[[kernel]] void effect_poured_scatter(device metal::atomic_int* const grid [[buffer(0)]], const device float4* const points [[buffer(1)]], constant effect_poured_step& step [[buffer(2)]]) {
    const uint2 size(step.cells[0], step.cells[1]);
    const float4 point = points[grid_index().x];
    const float2 sample = metal::clamp((point.xy - step.interval * point.zw) / step.cell - 0.5F, 0.0F, float2(size.x - 1U, size.y - 1U));
    const uint2 first = uint2(sample);
    const float2 fraction = sample - float2(first);
    const float4 prefix = float(effect_poured_mass) * float4((1.0F - fraction.x) * (1.0F - fraction.y), 1.0F - fraction.y, 1.0F - fraction.x * fraction.y, 1.0F);
    const float2 velocity = metal::clamp(point.zw / step.liquid.fastest, -1.0F, 1.0F);
    const auto total = [&](const float mass) { return int3(metal::round(float3(1.0F, velocity) * mass)); };
    const auto deposit = [&](const uint corner) {
        const uint2 offset(corner % 2U, corner / 2U);
        const uint2 next = metal::min(first + offset, size - 1U);
        device metal::atomic_int* const target = grid + grid_channels * (next.y * size.x + next.x);
        const int3 quantities = total(prefix[corner]) - (corner > 0U ? total(prefix[corner - 1U]) : int3(0));
        each(Steps<grid_channels>(), [&](const uint channel) { metal::atomic_fetch_add_explicit(target + channel, quantities[channel], metal::memory_order_relaxed); });
    };
    each(Steps<4U>(), deposit);
}

[[kernel]] void effect_poured_density(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device packed_int3* const grid [[buffer(0)]], constant effect_poured_step& step [[buffer(1)]]) {
    const uint2 gid = grid_position();
    const int3 cell(grid[gid.y * output.get_width() + gid.x]);
    const float mass = float(cell.x) / float(effect_poured_mass);
    const float2 velocity = float2(cell.yz) * (step.liquid.fastest / float(metal::max(1, cell.x)));
    output.write(float4(velocity, mass, metal::max(mass - step.liquid.rest, 0.0F)), gid);
}

[[kernel]] void effect_poured_move(device float4* const points [[buffer(0)]],
    const device float4* const previous [[buffer(1)]],
    constant effect_poured_step& step [[buffer(2)]],
    metal::texture2d<float, metal::access::sample> grid [[texture(0)]],
    metal::texture2d<float, metal::access::sample> container [[texture(1)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const effect_poured liquid = step.liquid;
    const uint index = grid_index().x;
    const float4 point = previous[index];
    const float2 p = point.xy;
    const float2 cell = p / step.cell;
    const float2 pressure = central_difference([&](const float2 at) { return grid.sample(linear, at).a; }, cell, 1.0F);
    const float2 fluid = grid.sample(linear, cell).xy;
    const float2 velocity = limit_speed(metal::mix(point.zw, fluid, liquid.viscosity) + step.interval * (float2(liquid.gravity) - pressure * liquid.pressure / (2.0F * step.cell)), liquid.fastest);
    const float2 proposed = p + step.interval * velocity;
    const float2 texels(step.extent);
    const float side = metal::min(texels.x, texels.y);
    const float2 farthest = (texels - 0.5F) / side;
    const float2 clipped = metal::clamp(proposed, 0.5F / side, farthest);
    const float clearance = metal::is_null_texture(container) ? 0.0F : container.sample(linear, clipped * side).r;
    const auto collided = [&] {
        const float2 gradient = safe_normalize(central_difference([&](const float2 at) { return container.sample(linear, at).r; }, clipped * side, 1.0F));
        const float2 resolved = metal::clamp(clipped - clearance * gradient, 0.5F / side, farthest);
        return float4(resolved, velocity - (1.0F + liquid.restitution) * metal::max(0.0F, metal::dot(velocity, gradient)) * gradient);
    };
    points[index] = clearance > 0.0F ? collided() : float4(clipped, metal::select(velocity, -liquid.restitution * velocity, (proposed - clipped) * velocity > 0.0F));
}

[[kernel]] void effect_poured_outline(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::sample> density [[texture(1)]], constant effect_poured_step& step [[buffer(0)]]) {
    const uint2 gid = grid_position();
    constexpr float farthest = 4.0F;
    const float cell = step.cell * float(metal::min(output.get_width(), output.get_height()));
    const float onset = step.liquid.onset * step.liquid.rest;
    const float2 position = float2(gid) + 0.5F;
    const auto level = [&](const float2 at) { return cubic_bspline(density, at / cell).b; };
    const float steepness = metal::length(central_difference(level, position, 0.5F * cell)) / cell;
    output.write(float4(step.pixel * (onset - level(position)) / metal::max(steepness, onset / (farthest * cell))), gid);
}
