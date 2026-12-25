#include "graphics/effects/simulation/waves.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Wave_field {
    Grid grid;
    Grid_cells state;
    Grid_cells faces;
    int3 cell;
    float2 held;

    auto open(const int3 at) const -> bool { return grid.holds(at) && (metal::is_null_texture(faces) || faces.read(uint3(at)).w > 0.5F); }

    auto height(const int3 step) const -> float {
        const int3 at = grid.wrapped(cell + step);
        return open(at) ? state.read(uint3(at)).x : held.x;
    }

    auto curvature() const -> float {
        const auto sides = [&](const int3 step) { return height(step) + height(-step); };
        const float3 steepness = metal::select(float3(0.0F), 1.0F / (grid.spacing * grid.spacing), grid.cells > 1);
        const float3 axial = along_axes([&](const uint axis) { return sides(axis_unit(axis)) - 2.0F * held.x; });
        const auto crossed = [&](const uint axis) {
            const uint next = (axis + 1U) % 3U;
            const int3 first = axis_unit(axis);
            const int3 second = axis_unit(next);
            const float mixed = sides(first + second) + sides(first - second) - 4.0F * held.x - 2.0F * (axial[axis] + axial[next]);
            return grid.cells[axis] > 1 && grid.cells[next] > 1 ? mixed * (steepness[axis] + steepness[next]) / 12.0F : 0.0F;
        };
        return metal::dot(axial, steepness) + metal::dot(along_axes(crossed), 1.0F);
    }

    auto escaping() const -> float {
        const float3 outward = metal::select(float3(0.0F), 1.0F, (cell == 0) & grid.open_below) + metal::select(float3(0.0F), 1.0F, (cell == grid.cells - 1) & grid.open_above);
        return metal::dot(outward / grid.spacing, 1.0F);
    }

    auto ashore(const float width) const -> float {
        const float3 point = grid.center(cell);
        const float3 rest = float3(grid.cells) * grid.spacing - point;
        const float3 near = metal::min(metal::select(float3(INFINITY), point, grid.open_below), metal::select(float3(INFINITY), rest, grid.open_above));
        const float depth = metal::saturate(1.0F - metal::min3(near.x, near.y, near.z) / width);
        return width > 0.0F ? depth * depth : 0.0F;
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
    const Wave_field field{Grid::of(step.domain, state), state, faces, int3(index), state.read(index).xy};
    const auto integrated = [&] {
        const float speed = step.speed * (metal::is_null_texture(depth) ? 1.0F : metal::sqrt(metal::saturate(depth.read(index).r)));
        const float driven = metal::is_null_texture(forcing) ? 0.0F : forcing.read(index).r;
        const float lost = step.damping + speed * field.escaping() + (step.shore > 0.0F ? 3.0F * speed / step.shore * field.ashore(step.shore) : 0.0F);
        const float rate = metal::fma(step.interval, metal::fma(speed * speed, field.curvature(), driven), field.held.y) / metal::fma(step.interval, lost, 1.0F);
        return float2(metal::fma(step.interval, rate, field.held.x), rate);
    };
    output.write(float4(field.open(int3(index)) ? integrated() : float2(0.0F), 0.0F, 0.0F), index);
}

[[kernel]] void wave_slopes(Grid_output output [[texture(0)]], const Grid_cells state [[texture(1)]], const Grid_cells faces [[texture(2)]], constant wave_step& step [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Wave_field field{Grid::of(step.domain, state), state, faces, int3(index), state.read(index).xy};
    const float3 slope = along_axes([&](const uint axis) { return field.height(axis_unit(axis)) - field.height(-axis_unit(axis)); }) / (2.0F * field.grid.spacing);
    output.write(float4(field.held.x, slope), index);
}
