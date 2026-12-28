#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "waves.h"

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto is_open(const Grid_cells openness, const uint3 cell) -> bool { return metal::is_null_texture(openness) || openness.read(cell).w > 0.5F; }

static inline auto driven_at(const Grid_cells forcing, const uint3 cell) -> float { return metal::is_null_texture(forcing) ? 0.0F : forcing.read(cell).r; }

// --- [TYPES] ---------------------------------------------------------------------------

struct Wave_field {
    Grid grid;
    Grid_cells state;
    Grid_cells openness;
    Grid_cells shares;
    bool of_speed;
    int3 cell;

    auto beside(const int3 step) const -> float2 {
        const int3 at = grid.around(cell + step);
        const auto stiffness = [&] {
            const float share = metal::is_null_texture(shares) ? 1.0F : metal::saturate(shares.read(uint3(at)).r);
            return of_speed ? share * share : share;
        };
        return grid.holds(at) && is_open(openness, uint3(at)) ? float2(state.read(uint3(at)).x, stiffness()) : float2(0.0F);
    }

    auto curvature(const float2 held) const -> float {
        constexpr uint3 sides(3U);
        const float3 steepness = grid.steepness();
        const auto read = [&](const uint at) {
            const int3 step = int3(cell_of(at, sides)) - 1;
            return metal::all(step != 0) ? float2(0.0F) : beside(step);
        };
        const auto around = collected(read, metal::make_integer_sequence<uint, 27U>{});
        const auto met = [&](const int3 step) { return around[uint(13 + step.x + 3 * step.y + 9 * step.z)]; };
        const auto edge = [&](const int3 step) {
            const float2 next = met(step);
            return (next.x - held.x) * safe_div(2.0F * next.y * held.y, next.y + held.y);
        };
        const auto square = [&](const int3 first, const int3 second) {
            const float2 a = met(first);
            const float2 b = met(second);
            const float2 c = met(first + second);
            return metal::min(metal::min(held.y, a.y), metal::min(b.y, c.y)) * (held.x - a.x - b.x + c.x);
        };
        const auto along = [&](const uint axis) {
            const uint next = (axis + 1U) % 3U;
            const int3 first = axis_unit(axis);
            const int3 second = axis_unit(next);
            const float crossed = square(first, second) + square(first, -second) + square(-first, second) + square(-first, -second);
            return steepness[axis] * (edge(first) + edge(-first)) + (steepness[axis] + steepness[next]) / 12.0F * crossed;
        };
        return metal::dot(along_axes(along), 1.0F);
    }

    auto escaping() const -> float {
        const float3 outward = metal::select(float3(0.0F), 1.0F, (cell == 0) & grid.open_below) + metal::select(float3(0.0F), 1.0F, (cell == grid.cells - 1) & grid.open_above);
        return metal::dot(outward / grid.spacing, 1.0F);
    }

    auto slope(const float2 held) const -> float3 {
        const auto height = [&](const int3 step) {
            const float2 found = beside(step);
            return found.y > 0.0F ? found.x : held.x;
        };
        return volume_slope(grid.spacing, height);
    }

    auto absorbed(const float width) const -> metal::float2x3 {
        const float3 point = grid.center(cell);
        const auto taken = [&](const float3 distance, const bool3 open) {
            const float3 within = metal::select(float3(0.0F), metal::saturate(1.0F - distance / width), open);
            return 3.0F / width * within * within;
        };
        return width > 0.0F ? metal::float2x3(taken(point, grid.open_below), taken(float3(grid.cells) * grid.spacing - point, grid.open_above)) : metal::float2x3(0.0F);
    }

    auto advanced(const float speed, const float damping, const float absorption, const float driven, const float interval) const -> float2 {
        const float2 held = beside(int3(0));
        const auto integrated = [&] {
            const float local = speed * metal::sqrt(held.y);
            const metal::float2x3 layer = absorbed(absorption);
            const float taken = metal::dot(layer[0] + layer[1], 1.0F);
            const float leaving = taken > 0.0F ? local * local * metal::dot(layer[1] - layer[0], slope(held)) : 0.0F;
            const float lost = damping + local * (escaping() + taken);
            const float pushed = metal::fma(speed * speed, curvature(held), driven - leaving);
            const float rate = metal::fma(interval, pushed, state.read(uint3(cell)).y) / metal::fma(interval, lost, 1.0F);
            return float2(metal::fma(interval, rate, held.x), rate);
        };
        return held.y > 0.0F ? integrated() : float2(0.0F);
    }

    auto surface() const -> float4 {
        const float2 held = beside(int3(0));
        return held.y > 0.0F ? float4(held.x, slope(held)) : float4(0.0F);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_wave_raise(Grid_output output [[texture(0)]], const Grid_cells raised [[texture(1)]], const Grid_cells openness [[texture(2)]]) {
    const uint3 index = grid_index();
    const bool lifted = !metal::is_null_texture(raised) && is_open(openness, index);
    output.write(float4(lifted ? raised.read(index).r : 0.0F, 0.0F, 0.0F, 0.0F), index);
}

[[kernel]] void simulation_wave_advance(Grid_output output [[texture(0)]],
    const Grid_cells state [[texture(1)]],
    const Grid_cells openness [[texture(2)]],
    const Grid_cells speeds [[texture(3)]],
    const Grid_cells forcing [[texture(4)]],
    constant simulation_wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Wave_field field{Grid::of(step.domain, state), state, openness, speeds, true, int3(index)};
    output.write(float4(field.advanced(step.speed, step.damping, step.absorption, driven_at(forcing, index), step.interval), 0.0F, 0.0F), index);
}

[[kernel]] void simulation_wave_slopes(Grid_output output [[texture(0)]],
    const Grid_cells state [[texture(1)]],
    const Grid_cells openness [[texture(2)]],
    const Grid_cells speeds [[texture(3)]],
    constant simulation_wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    output.write(Wave_field{Grid::of(step.domain, state), state, openness, speeds, true, int3(index)}.surface(), index);
}

[[kernel]] void wave_equation(Grid_output output [[texture(0)]],
    const Grid_cells state [[texture(1)]],
    const Grid_cells faces [[texture(2)]],
    const Grid_cells forcing [[texture(3)]],
    const Grid_cells depth [[texture(4)]],
    constant wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Wave_field field{Grid::of(step.domain, state), state, faces, depth, false, int3(index)};
    output.write(float4(field.advanced(step.speed, step.damping, step.shore, driven_at(forcing, index), step.interval), 0.0F, 0.0F), index);
}

[[kernel]] void wave_slopes(
    Grid_output output [[texture(0)]], const Grid_cells state [[texture(1)]], const Grid_cells faces [[texture(2)]], const Grid_cells depth [[texture(3)]], constant wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    output.write(Wave_field{Grid::of(step.domain, state), state, faces, depth, false, int3(index)}.surface(), index);
}
