#include "graphics/effects/simulation/pressure.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/reduction.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint pressure_blank [[function_constant(pressure_constant_blank)]];
constant uint pressure_corrected [[function_constant(pressure_constant_corrected)]];
constant uint pressure_axis [[function_constant(pressure_constant_axis)]];
constant uint pressure_cells [[function_constant(pressure_constant_cells)]];
constant uint pressure_forward [[function_constant(pressure_constant_forward)]];
constant uint pressure_inverse [[function_constant(pressure_constant_inverse)]];

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Conductance {
    Grid grid;
    int3 cell;
    float3 below;
    float3 above;

    template <typename Openness>
    static auto between(const Grid grid, const int3 cell, const Openness openness) -> Conductance {
        constexpr float half_cell = 2.0F;
        const auto beyond = [&](const uint axis) {
            const int3 next = grid.wrapped(cell + axis_unit(axis));
            return grid.holds(next) ? openness(uint3(next))[axis] : 1.0F;
        };
        const auto passing = [&](const float3 open, const bool3 outside, const bool3 opened) {
            const float3 walls = metal::select(metal::select(float3(0.0F), float3(half_cell), opened), float3(1.0F), grid.joined);
            return open * metal::select(float3(1.0F), walls, outside) / (grid.spacing * grid.spacing);
        };
        return {grid, cell, passing(openness(uint3(cell)), cell == 0, grid.open_below), passing(along_axes(beyond), cell == grid.cells - 1, grid.open_above)};
    }

    static auto of(const Grid grid, const int3 cell, const Grid_cells faces) -> Conductance {
        return between(grid, cell, [&](const uint3 at) { return metal::is_null_texture(faces) ? float3(1.0F) : faces.read(at).xyz; });
    }

    auto total() const -> float { return metal::dot(below + above, 1.0F); }

    template <typename Read>
    auto gathered(const Read read) const -> float {
        const auto side = [&](const float share, const int3 step) {
            const int3 next = grid.wrapped(cell + step);
            return share > 0.0F && grid.holds(next) ? share * read(next) : 0.0F;
        };
        return metal::dot(along_axes([&](const uint axis) { return side(below[axis], -axis_unit(axis)) + side(above[axis], axis_unit(axis)); }), 1.0F);
    }

    template <typename Read>
    auto balanced(const float source, const Read read) const -> float {
        return safe_div(gathered(read) - source, total());
    }
};

struct Bottom_cell {
    float value;
    float source;
    packed_half3 below;
};

struct Spectral_axis {
    uint cells;
    bool joined;
    bool below;
    bool above;

    static auto of(const Grid grid, const uint axis, const uint cells) -> Spectral_axis { return {cells, grid.joined[axis], grid.open_below[axis], grid.open_above[axis]}; }

    auto mixed() const -> bool { return !joined && below != above; }

    auto turned() const -> bool { return !joined && below; }

    auto line() const -> uint { return mixed() ? 2U * cells : cells; }

    auto rate(const uint order, const float spacing) const -> float {
        const float index = joined ? 2.0F * float(order) : mixed() ? float(order) + 0.5F : float(order) + float(turned());
        const float swing = 2.0F * metal::sin(0.5F * M_PI_F * index / float(cells)) / spacing;
        return swing * swing;
    }

    auto alternated(const uint cell) const -> float { return turned() && !mixed() && (cell & 1U) != 0U ? -1.0F : 1.0F; }

    auto shuffled(const uint at) const -> uint { return joined ? at : 2U * at < line() ? 2U * at : 2U * (line() - at) - 1U; }

    auto landed(const uint at) const -> uint { return mixed() && turned() ? cells - 1U - shuffled(at) : shuffled(at); }

    auto placed(const uint order) const -> uint { return joined ? order : mixed() ? 2U * order + 1U : turned() ? cells - 1U - order : order; }

    template <typename Read>
    auto extended(const uint at, const Read read) const -> float4 {
        const auto folded = [&] {
            const uint cell = at < cells ? at : 2U * cells - 1U - at;
            return (at < cells ? 1.0F : -1.0F) * read(turned() ? cells - 1U - cell : cell);
        };
        return mixed() ? folded() : alternated(at) * read(at);
    }

    auto coefficient(const uint order, const Fourier_waves waves) const -> float4 {
        const uint place = placed(order);
        const float2 factor = 0.5F * (joined ? float2(1.0F) : bearing(-0.5F * M_PI_F * float(place) / float(line())));
        return complex_product(factor, waves(place)) + complex_product(conjugate(factor), waves((line() - place) % line()));
    }

    template <typename Coefficient>
    auto wave(const uint place, const Coefficient coefficient_at) const -> float4 {
        const uint size = line();
        const auto stored = [&](const uint at) {
            const bool present = at < size && !(mixed() && (at & 1U) == 0U);
            return present ? coefficient_at(mixed() ? at / 2U : placed(at)) : float4(0.0F);
        };
        const auto cosines = [&] {
            const float4 mirrored = place == 0U ? float4(0.0F) : stored(size - place);
            return complex_product(bearing(0.5F * M_PI_F * float(place) / float(size)), stored(place) - complex_product(float2(0.0F, 1.0F), mirrored));
        };
        return joined ? complex_product(float2(0.5F, -0.5F), stored(place)) + complex_product(float2(0.5F), stored((size - place) % size)) : cosines();
    }
};

struct Row_bundle {
    uint3 origin;
    uint3 along;
    uint3 across;
    uint3 cells;

    static auto of(const Grid grid, const uint index) -> Row_bundle {
        const uint first = pressure_axis == 0U ? 1U : 0U;
        const uint second = pressure_axis == 2U ? 1U : 2U;
        const uint3 across = uint3(axis_unit(first));
        const uint rows = (uint(grid.cells[first]) + 3U) / 4U;
        return {4U * (index % rows) * across + index / rows * uint3(axis_unit(second)), uint3(axis_unit(pressure_axis)), across, uint3(grid.cells)};
    }

    auto place(const uint at, const uint row) const -> uint3 { return origin + at * along + row * across; }

    template <typename Value>
    auto each_row(const uint at, const Value value) const -> float4 {
        const auto held = [&](const uint row) { return metal::all(place(at, row) < cells) ? value(place(at, row)) : 0.0F; };
        return {held(0U), held(1U), held(2U), held(3U)};
    }

    auto write(const Grid_output output, const uint at, const float4 value) const -> void {
        each(Steps<4U>(), [&](const uint row) { metal::all(place(at, row) < cells) ? output.write(float4(value[row]), place(at, row)) : void(); });
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MULTIGRID]

[[kernel]] void pressure_relax(metal::texture3d<float, metal::access::read_write> pressure [[texture(0)]],
    const Grid_cells source [[texture(1)]],
    const Grid_cells faces [[texture(2)]],
    const Grid_field coarse [[texture(3), function_constant(pressure_corrected)]],
    constant pressure_sweep& sweep [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Grid grid = Grid::of(sweep.domain, source);
    const int3 cell(int(2U * index.x + ((index.y + index.z + sweep.parity) & 1U)), int2(index.yz));
    const auto correction = [&](const int3 at) {
        const Grid held = Grid::of(sweep.domain, coarse);
        const float3 place = grid.center(at) / held.spacing;
        return coarse.sample(grid_linear, held.coordinate(place)).r * held.fallen(place);
    };
    const auto guess = [&](const int3 at) { return (pressure_blank != 0U ? 0.0F : pressure.read(uint3(at)).r) + (pressure_corrected != 0U ? correction(at) : 0.0F); };
    cell.x < grid.cells.x ? pressure.write(float4(Conductance::of(grid, cell, faces).balanced(source.read(uint3(cell)).r, guess)), uint3(cell)) : void();
}

[[kernel]] void pressure_restrict(Grid_output coarse [[texture(0)]],
    const Grid_cells pressure [[texture(1)]],
    const Grid_cells source [[texture(2)]],
    const Grid_cells faces [[texture(3)]],
    constant simulation_domain& domain [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Grid grid = Grid::of(domain, source);
    const auto remaining = [&](const uint3 at) {
        const int3 cell = int3(at);
        const Conductance conductance = Conductance::of(grid, cell, faces);
        const auto stored = [&](const int3 beside) { return pressure.read(uint3(beside)).r; };
        const bool solved = ((at.x + at.y + at.z) & 1U) != 0U || conductance.total() == 0.0F;
        return solved ? 0.0F : source.read(at).r - conductance.gathered(stored) + conductance.total() * stored(cell);
    };
    coarse.write(float4(block_mean<2U>(Blocks::between(source, coarse), index, remaining)), index);
}

[[kernel]] void pressure_faces(Grid_output coarse [[texture(0)]], const Grid_cells faces [[texture(1)]]) {
    const uint3 index = grid_index();
    const Blocks blocks = Blocks::between(faces, coarse);
    coarse.write(float4(along_axes([&](const uint axis) { return block_mean<2U>(blocks.face(axis), index, [&](const uint3 at) { return faces.read(at)[axis]; }); }), 1.0F), index);
}

[[kernel, max_total_threads_per_threadgroup(pressure_bottom_lanes)]] void pressure_bottom(Grid_output pressure [[texture(0)]],
    const Grid_cells source [[texture(1)]],
    const Grid_cells faces [[texture(2)]],
    constant pressure_bottom_solve& solve [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]],
    const uint3 grid_threads [[threads_per_grid]]) {
    threadgroup Bottom_cell cells[pressure_bottom_cells];
    threadgroup float2 subtotals[group_threads / 32U];
    threadgroup float2 whole;
    const uint threads = grid_threads.x;
    const Grid grid = Grid::of(solve.domain, source);
    const uint3 size = uint3(grid.cells);
    const uint count = metal::min(size.x * size.y * size.z, uint(pressure_bottom_cells));
    const bool free = metal::is_null_texture(faces);
    const auto placed = [&](const uint3 at) { return at.x + size.x * (at.y + size.y * at.z); };
    const auto conductance = [&](const uint index) { return Conductance::between(grid, int3(cell_of(index, size)), [&](const uint3 at) { return float3(half3(cells[placed(at)].below)); }); };
    const auto held = [&](const int3 at) { return cells[placed(uint3(at))].value; };
    each_share<pressure_bottom_cells>(count, lane, threads, [&](const uint index) {
        const uint3 cell = cell_of(index, size);
        cells[index] = {0.0F, source.read(cell).r, packed_half3(free ? half3(1.0H) : half3(faces.read(cell).xyz))};
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float2 own = fold_share<pressure_bottom_cells>(count, lane, threads, float2(0.0F), [&](const uint index, const float2 summed) {
        const float wet = float(conductance(index).total() > 0.0F);
        cells[index].source *= wet;
        return summed + float2(cells[index].source, wet);
    });
    const float2 total = group_reduced(own, float2(0.0F), subtotals, whole, part, parts, [](const float2 share) { return metal::simd_sum(share); }, metal::plus<float2>{});
    const float surplus = metal::any(grid.open_below | grid.open_above) ? 0.0F : safe_div(total.x, total.y);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<2U * pressure_most_sweeps>(2U * solve.sweeps), [&](const uint pass) {
        each_share<pressure_bottom_cells>(count, lane, threads, [&](const uint index) {
            const uint3 cell = cell_of(index, size);
            const auto relaxed = [&] { return metal::mix(cells[index].value, conductance(index).balanced(cells[index].source - surplus, held), solve.relaxation); };
            ((cell.x + cell.y + cell.z + pass) & 1U) == 0U ? void(cells[index].value = relaxed()) : void();
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each_share<pressure_bottom_cells>(count, lane, threads, [&](const uint index) { pressure.write(float4(cells[index].value), cell_of(index, size)); });
}

// --- [TRANSFORMS]

[[kernel]] void pressure_transform(Grid_output output [[texture(0)]],
    const Grid_cells input [[texture(1)]],
    constant simulation_domain& domain [[buffer(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 threads [[threads_per_grid]]) {
    const uint2 index = grid_index().xy;
    const Grid grid = Grid::of(domain, input);
    const Spectral_axis axis = Spectral_axis::of(grid, pressure_axis, pressure_cells);
    const Row_bundle rows = Row_bundle::of(grid, index.y);
    const Fourier_line line{axis.line(), index.x, threads.x};
    const auto sampled = [&](const uint at) { return rows.each_row(at, [&](const uint3 cell) { return input.read(cell).r; }); };
    const auto response = [&](const uint3 cell) {
        return safe_div(-1.0F, metal::dot(along_axes([&](const uint along) { return Spectral_axis::of(grid, along, uint(grid.cells[along])).rate(cell[along], grid.spacing[along]); }), 1.0F));
    };
    const Fourier_waves waves = fold(Steps<2U>(pressure_forward + pressure_inverse), Fourier_line::storage(scratch, line.size, local.y), [&](const uint leg, const Fourier_waves held) {
        const bool onward = pressure_forward != 0U && leg == 0U;
        const auto coefficient = [&](const uint order) { return pressure_forward != 0U ? axis.coefficient(order, held) * rows.each_row(order, response) : sampled(order); };
        return line(held, onward ? 1.0F : -1.0F, [&](const uint at) { return onward ? axis.extended(axis.shuffled(at), sampled) : axis.wave(at, coefficient); });
    });
    each_share<pressure_longest_line>(line.size, line.lane, line.lanes, [&](const uint at) {
        const uint cell = pressure_inverse != 0U ? axis.landed(at) : at;
        const auto value = [&] { return pressure_inverse != 0U ? axis.alternated(cell) / float(line.size) * waves(at) : axis.coefficient(cell, waves); };
        cell < axis.cells ? rows.write(output, cell, value()) : void();
    });
}
