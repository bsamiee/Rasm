#include "domain.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "waves.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Wave_field {
    Grid grid;
    Grid_cells state;
    Grid_cells faces;
    Grid_cells depth;
    int3 cell;

    auto water(const int3 step) const -> float2 {
        const int3 at = grid.around(cell + step);
        const bool open = grid.holds(at) && (metal::is_null_texture(faces) || faces.read(uint3(at)).w > 0.5F);
        return open ? float2(state.read(uint3(at)).x, metal::is_null_texture(depth) ? 1.0F : metal::saturate(depth.read(uint3(at)).r)) : float2(0.0F);
    }

    auto curvature(const float2 held) const -> float {
        constexpr uint3 sides(3U);
        const float3 steepness = grid.steepness();
        const auto read = [&](const uint at) {
            const int3 step = int3(cell_of(at, sides)) - 1;
            return metal::all(step != 0) ? float2(0.0F) : water(step);
        };
        const auto around = collected(read, metal::make_integer_sequence<uint, 27U>{});
        const auto met = [&](const int3 step) { return around[uint(13 + step.x + 3 * step.y + 9 * step.z)]; };
        const auto edge = [&](const int3 step) {
            const float2 beside = met(step);
            return (beside.x - held.x) * safe_div(2.0F * beside.y * held.y, beside.y + held.y);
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
        const auto height = [&](const int3 beside) {
            const float2 found = water(beside);
            return found.y > 0.0F ? found.x : held.x;
        };
        return volume_slope(grid.spacing, height);
    }

    auto ashore(const float width) const -> metal::float2x3 {
        const float3 point = grid.center(cell);
        const auto swallowed = [&](const float3 distance, const bool3 open) {
            const float3 within = metal::select(float3(0.0F), metal::saturate(1.0F - distance / width), open);
            return 3.0F / width * within * within;
        };
        return width > 0.0F ? metal::float2x3(swallowed(point, grid.open_below), swallowed(float3(grid.cells) * grid.spacing - point, grid.open_above)) : metal::float2x3(0.0F);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void wave_equation(Grid_output output [[texture(0)]],
    const Grid_cells state [[texture(1)]],
    const Grid_cells faces [[texture(2)]],
    const Grid_cells forcing [[texture(3)]],
    const Grid_cells depth [[texture(4)]],
    constant wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Wave_field field{Grid::of(step.domain, state), state, faces, depth, int3(index)};
    const float2 held = field.water(int3(0));
    const auto integrated = [&] {
        const float speed = step.speed * metal::sqrt(held.y);
        const metal::float2x3 shore = field.ashore(step.shore);
        const float swallowed = metal::dot(shore[0] + shore[1], 1.0F);
        const float leaving = swallowed > 0.0F ? speed * speed * metal::dot(shore[1] - shore[0], field.slope(held)) : 0.0F;
        const float driven = (metal::is_null_texture(forcing) ? 0.0F : forcing.read(index).r) - leaving;
        const float lost = step.damping + speed * (field.escaping() + swallowed);
        const float rate = metal::fma(step.interval, metal::fma(step.speed * step.speed, field.curvature(held), driven), state.read(index).y) / metal::fma(step.interval, lost, 1.0F);
        return float2(metal::fma(step.interval, rate, held.x), rate);
    };
    output.write(float4(held.y > 0.0F ? integrated() : float2(0.0F), 0.0F, 0.0F), index);
}

[[kernel]] void wave_slopes(
    Grid_output output [[texture(0)]], const Grid_cells state [[texture(1)]], const Grid_cells faces [[texture(2)]], const Grid_cells depth [[texture(3)]], constant wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Wave_field field{Grid::of(step.domain, state), state, faces, depth, int3(index)};
    const float2 held = field.water(int3(0));
    output.write(held.y > 0.0F ? float4(held.x, field.slope(held)) : float4(0.0F), index);
}
