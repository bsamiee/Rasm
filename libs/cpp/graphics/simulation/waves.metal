#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"

#include "domain.h"
#include "waves.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Wave_field {
    Grid grid;
    metal::texture3d<float, metal::access::read> state;
    metal::texture3d<float, metal::access::read> openness;
    metal::texture3d<float> shares;
    int3 cell;

    auto stiffness(const uint3 at) const -> float {
        const float share = is_open(openness, at) ? metal::saturate(pictured(shares, grid, float3(at) + 0.5F, float4(1.0F)).x) : 0.0F;
        return share * share;
    }

    auto beside(const int3 step) const -> float2 {
        return grid.beside(cell, step, float2(0.0F), [&](const int3 at) {
            const float strength = stiffness(uint3(at));
            return strength > 0.0F ? float2(state.read(uint3(at)).x, strength) : float2(0.0F);
        });
    }

    auto faces() const {
        return collected<6U>([&](const uint side) { return beside(side_step(side)); });
    }

    auto curvature(const float2 held, const thread metal::array<float2, 6U>& around) const -> float {
        const float3 steepness = grid.steepness();
        const auto edge = [&](const float2 next) { return (next.x - held.x) * safe_div(2.0F * next.y * held.y, next.y + held.y); };
        const auto square = [&](const uint first, const uint second) {
            const float2 a = around[first];
            const float2 b = around[second];
            const float2 c = beside(side_step(first) + side_step(second));
            return metal::min(metal::min(held.y, a.y), metal::min(b.y, c.y)) * (held.x - a.x - b.x + c.x);
        };
        const auto along = [&](const uint axis) {
            const uint next = (axis + 1U) % 3U;
            const uint a = 2U * axis;
            const uint b = 2U * next;
            const float crossed = grid.cells[axis] > 1 && grid.cells[next] > 1 ? square(a + 1U, b + 1U) + square(a + 1U, b) + square(a, b + 1U) + square(a, b) : 0.0F;
            return steepness[axis] * (edge(around[a + 1U]) + edge(around[a])) + (steepness[axis] + steepness[next]) / 12.0F * crossed;
        };
        return metal::dot(along_axes(along), 1.0F);
    }

    auto escaping() const -> float {
        const float3 outward = metal::select(float3(0.0F), 1.0F, (cell == 0) & grid.open_below) + metal::select(float3(0.0F), 1.0F, (cell == grid.cells - 1) & grid.open_above);
        return metal::dot(outward / grid.spacing, 1.0F);
    }

    auto slope(const float held, const thread metal::array<float2, 6U>& around) const -> float3 {
        const auto height = [&](const float2 found) { return found.y > 0.0F ? found.x : held; };
        return along_axes([&](const uint axis) { return height(around[2U * axis + 1U]) - height(around[2U * axis]); }) / (2.0F * grid.spacing);
    }

    auto absorbed(const float width) const -> metal::float2x3 {
        const float3 point = (float3(cell) + 0.5F) * grid.spacing;
        const auto taken = [&](const float3 distance, const bool3 open) {
            const float3 within = metal::select(float3(0.0F), metal::saturate(1.0F - distance / width), open);
            return 3.0F / width * within * within;
        };
        return width > 0.0F ? metal::float2x3(taken(point, grid.open_below), taken(float3(grid.cells) * grid.spacing - point, grid.open_above)) : metal::float2x3(0.0F);
    }

    auto advanced(constant simulation_wave_step& step, const metal::texture3d<float> forcing) const -> float2 {
        const float strength = stiffness(uint3(cell));
        const auto integrated = [&] {
            const float2 motion = state.read(uint3(cell)).xy;
            const auto around = faces();
            const float local = step.speed * metal::sqrt(strength);
            const metal::float2x3 layer = absorbed(step.absorption);
            const float taken = metal::dot(layer[0] + layer[1], 1.0F);
            const float leaving = taken > 0.0F ? local * local * metal::dot(layer[1] - layer[0], slope(motion.x, around)) : 0.0F;
            const float lost = step.damping + local * (escaping() + taken);
            const float driven = pictured(forcing, grid, float3(cell) + 0.5F, float4(0.0F)).x;
            const float pushed = metal::fma(step.speed * step.speed, curvature(float2(motion.x, strength), around), driven - leaving);
            const float rate = metal::fma(step.interval, pushed, motion.y) / metal::fma(step.interval, lost, 1.0F);
            return float2(metal::fma(step.interval, rate, motion.x), rate);
        };
        return strength > 0.0F ? integrated() : float2(0.0F);
    }

    auto surface() const -> float4 {
        const float2 held = beside(int3(0));
        return held.y > 0.0F ? float4(held.x, slope(held.x, faces())) : float4(0.0F);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_wave_raise(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const metal::texture3d<float> raised [[texture(1)]],
    const metal::texture3d<float, metal::access::read> openness [[texture(2)]],
    constant simulation_wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const float height = is_open(openness, index) ? pictured(raised, grid_over(step.domain, output), float3(index) + 0.5F, float4(0.0F)).x : 0.0F;
    output.write(float4(height, 0.0F, 0.0F, 0.0F), index);
}

[[kernel]] void simulation_wave_advance(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const metal::texture3d<float, metal::access::read> state [[texture(1)]],
    const metal::texture3d<float, metal::access::read> openness [[texture(2)]],
    const metal::texture3d<float> speeds [[texture(3)]],
    const metal::texture3d<float> forcing [[texture(4)]],
    constant simulation_wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Wave_field field{grid_over(step.domain, state), state, openness, speeds, int3(index)};
    output.write(float4(field.advanced(step, forcing), 0.0F, 0.0F), index);
}

[[kernel]] void simulation_wave_slopes(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const metal::texture3d<float, metal::access::read> state [[texture(1)]],
    const metal::texture3d<float, metal::access::read> openness [[texture(2)]],
    const metal::texture3d<float> speeds [[texture(3)]],
    constant simulation_wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    output.write(Wave_field{grid_over(step.domain, state), state, openness, speeds, int3(index)}.surface(), index);
}
