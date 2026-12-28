#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "poisson.hpp"

// --- [VALUES] --------------------------------------------------------------------------

constant uint pressure_blank [[function_constant(pressure_constant_blank)]];
constant uint pressure_corrected [[function_constant(pressure_constant_corrected)]];
constant uint pressure_axis [[function_constant(pressure_constant_axis)]];
constant uint pressure_cells [[function_constant(pressure_constant_cells)]];
constant uint pressure_forward [[function_constant(pressure_constant_forward)]];
constant uint pressure_inverse [[function_constant(pressure_constant_inverse)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Deep {
    template <metal::access Access>
    struct Cells {
        metal::texture3d<float, Access> held;
    };
};

struct Flat {
    template <metal::access Access>
    struct Cells {
        metal::texture2d<float, Access> held;
    };
};

namespace {

template <metal::access Access>
struct Layer {
    metal::texture2d<float, Access> held;

    auto get_width() const -> uint { return held.get_width(); }

    auto get_height() const -> uint { return held.get_height(); }

    auto get_depth() const -> uint { return 1U; }

    auto read(const uint3 at) const -> float4 { return held.read(at.xy); }

    auto write(const float4 value, const uint3 at) const -> void { held.write(value, at.xy); }

    auto sample(const metal::sampler filter, const float3 at) const -> float4 { return held.sample(filter, at.xy); }
};

template <metal::access Access>
inline auto layered(const metal::texture3d<float, Access> cells) {
    return cells;
}

template <metal::access Access>
inline auto layered(const metal::texture2d<float, Access> cells) {
    return Layer<Access>{cells};
}

struct Conductance {
    Grid grid;
    int3 cell;
    float3 below;
    float3 above;
    float drain;

    template <typename Openness>
    static auto between(const Grid grid, const int3 cell, const float drain, const Openness openness) -> Conductance {
        constexpr float half_cell = 2.0F;
        const float4 own = openness(uint3(cell));
        const auto beyond = [&](const uint axis) {
            const int3 next = grid.around(cell + axis_unit(axis));
            return grid.holds(next) ? openness(uint3(next))[axis] : own.w;
        };
        const auto passing = [&](const float3 open, const bool3 outside, const bool3 opened) {
            const float3 walls = metal::select(metal::select(float3(0.0F), float3(half_cell), opened), float3(1.0F), grid.joined);
            return open * metal::select(float3(1.0F), walls, outside) / (grid.spacing * grid.spacing);
        };
        return {grid, cell, passing(own.xyz, cell == 0, grid.open_below), passing(along_axes(beyond), cell == grid.cells - 1, grid.open_above), drain};
    }

    template <typename Cells>
    static auto of(const Grid grid, const int3 cell, const Cells faces, const Cells drains) -> Conductance {
        const float drain = metal::is_null_texture(drains) ? 0.0F : layered(drains).read(uint3(cell)).r;
        return between(grid, cell, drain, [&](const uint3 at) { return metal::is_null_texture(faces) ? float4(1.0F) : layered(faces).read(at); });
    }

    auto total() const -> float { return metal::dot(below + above, 1.0F) + drain; }

    template <typename Read>
    auto gathered(const Read read) const -> float {
        const auto side = [&](const float share, const int3 step) {
            const int3 next = grid.around(cell + step);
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
    float3 below;
    float3 above;
    ushort3 before;
    ushort3 after;
    float source;
    float share;
    float drain;
    uint parity;

    template <typename Cells>
    static auto of(const Grid grid, const uint index, const Cells source, const Cells faces, const Cells drains) -> Bottom_cell {
        const int3 size = grid.cells;
        const int3 cell = int3(cell_of(index, uint3(size)));
        const Conductance conductance = Conductance::of(grid, cell, faces, drains);
        const float share = safe_div(1.0F, conductance.total());
        const auto beside = [&](const uint axis, const int way) {
            const int3 next = grid.around(cell + way * axis_unit(axis));
            return grid.holds(next) ? next.x + size.x * (next.y + size.y * next.z) : -1;
        };
        const int3 before = along_axes([&](const uint axis) { return beside(axis, -1); });
        const int3 after = along_axes([&](const uint axis) { return beside(axis, 1); });
        return {
            .below = metal::select(float3(0.0F), share * conductance.below, before >= 0),
            .above = metal::select(float3(0.0F), share * conductance.above, after >= 0),
            .before = ushort3(metal::max(before, 0)),
            .after = ushort3(metal::max(after, 0)),
            .source = layered(source).read(uint3(cell)).r,
            .share = share,
            .drain = conductance.drain,
            .parity = uint(cell.x + cell.y + cell.z) & 1U
        };
    }

    auto balanced(const threadgroup float* const values, const float surplus) const -> float {
        const auto held = [&](const ushort3 at) { return float3(values[at.x], values[at.y], values[at.z]); };
        return metal::dot(below, held(before)) + metal::dot(above, held(after)) - share * (source - surplus);
    }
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

    auto write(const metal::texture3d<float, metal::access::write> output, const uint at, const float4 value) const -> void {
        each(Steps<4U>(), [&](const uint row) { metal::all(place(at, row) < cells) ? output.write(float4(value[row]), place(at, row)) : void(); });
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MULTIGRID]

template <typename Space>
[[kernel]] void relax(decltype(Space::template Cells<metal::access::read_write>::held) pressure [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) source [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(2)]],
    const decltype(Space::template Cells<metal::access::sample>::held) coarse [[texture(3), function_constant(pressure_corrected)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(4)]],
    constant pressure_sweep& sweep [[buffer(0)]]) {
    const uint3 index = grid_index();
    const auto stored = layered(pressure);
    const Grid grid = Grid::of(sweep.domain, stored);
    const int3 cell(int(2U * index.x + ((index.y + index.z + sweep.parity) & 1U)), int2(index.yz));
    const Grid below = pressure_corrected != 0U ? Grid::of(sweep.domain, layered(coarse)) : grid;
    const float3 ratio = grid.spacing / below.spacing;
    const auto correction = [&](const int3 at) {
        const float3 place = (float3(at) + 0.5F) * ratio;
        return layered(coarse).sample(grid_linear, below.coordinate(place)).r * below.fallen(place);
    };
    const auto guess = [&](const int3 at) { return (pressure_blank != 0U ? 0.0F : stored.read(uint3(at)).r) + (pressure_corrected != 0U ? correction(at) : 0.0F); };
    cell.x < grid.cells.x ? stored.write(float4(Conductance::of(grid, cell, faces, drains).balanced(layered(source).read(uint3(cell)).r, guess)), uint3(cell)) : void();
}

template <typename Space>
[[kernel]] void restricted(decltype(Space::template Cells<metal::access::write>::held) coarse [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) pressure [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) source [[texture(2)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(3)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(4)]],
    constant simulation_domain& domain [[buffer(0)]]) {
    const uint3 index = grid_index();
    const auto wanted = layered(source);
    const Grid grid = Grid::of(domain, wanted);
    const auto remaining = [&](const uint3 at) {
        const auto left = [&] {
            const Conductance conductance = Conductance::of(grid, int3(at), faces, drains);
            const auto stored = [&](const int3 beside) { return layered(pressure).read(uint3(beside)).r; };
            return conductance.total() > 0.0F ? wanted.read(at).r - conductance.gathered(stored) + conductance.total() * stored(int3(at)) : 0.0F;
        };
        const bool even = ((at.x + at.y + at.z) & 1U) == 0U;
        return even ? left() : 0.0F;
    };
    layered(coarse).write(float4(block_mean<3U>(Blocks::between(wanted, layered(coarse)), index, remaining)), index);
}

template <typename Space>
[[kernel]] void coarsened(decltype(Space::template Cells<metal::access::write>::held) coarse [[texture(0)]],
    decltype(Space::template Cells<metal::access::write>::held) pooled [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(2)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(3)]]) {
    const uint3 index = grid_index();
    const Blocks blocks = Blocks::between(layered(faces), layered(coarse));
    const auto opened = [&](const uint axis) { return block_mean<3U>(blocks.face(axis), index, [&](const uint3 at) { return layered(faces).read(at)[axis]; }); };
    layered(coarse).write(float4(along_axes(opened), block_mean<3U>(blocks, index, [&](const uint3 at) { return layered(faces).read(at).w; })), index);
    metal::is_null_texture(pooled) ? void() : layered(pooled).write(float4(block_mean<3U>(blocks, index, [&](const uint3 at) { return layered(drains).read(at).r; })), index);
}

template <typename Space>
[[kernel, required_threads_per_threadgroup(pressure_bottom_lanes, 1, 1)]] void settled(decltype(Space::template Cells<metal::access::write>::held) pressure [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) source [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(2)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(3)]],
    constant pressure_bottom_solve& solve [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]]) {
    threadgroup float values[pressure_bottom_cells];
    threadgroup float3 subtotals[group_threads / 32U];
    threadgroup float3 whole;
    constexpr uint turns = pressure_bottom_cells / pressure_bottom_lanes;
    const Worker worker{lane, pressure_bottom_lanes};
    const Grid grid = Grid::of(solve.domain, layered(source));
    const uint3 size = uint3(grid.cells);
    const uint count = metal::min(size.x * size.y * size.z, uint(pressure_bottom_cells));
    const auto cells = collected<turns>([&](const uint turn) { return Bottom_cell::of(grid, metal::min(lane + turn * pressure_bottom_lanes, count - 1U), source, faces, drains); });
    const auto each_own = [&](const auto body) { each_share<turns>(count, worker, [&](const uint index) { body(index, cells[index / pressure_bottom_lanes]); }); };
    each_own([&](const uint index, const Bottom_cell) { values[index] = 0.0F; });
    const float3 own = fold_share<turns>(count, worker, float3(0.0F), [&](const uint index, const float3 summed) {
        const Bottom_cell cell = cells[index / pressure_bottom_lanes];
        const float wet = float(cell.share > 0.0F);
        return summed + float3(wet * cell.source, wet, cell.drain);
    });
    const float3 total = group_sum(own, subtotals, whole, {part, parts});
    const float surplus = metal::any(grid.open_below | grid.open_above) || total.z > 0.0F ? 0.0F : safe_div(total.x, total.y);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<2U * pressure_most_sweeps>(2U * solve.sweeps), [&](const uint pass) {
        each_own(
            [&](const uint index, const Bottom_cell cell) { cell.parity == (pass & 1U) ? void(values[index] = metal::mix(values[index], cell.balanced(values, surplus), solve.relaxation)) : void(); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each_own([&](const uint index, const Bottom_cell) { layered(pressure).write(float4(values[index]), cell_of(index, size)); });
}

INSTANTIATE("simulation_pressure_relax", kernel, relax, Deep);
INSTANTIATE("simulation_pressure_relax_flat", kernel, relax, Flat);
INSTANTIATE("simulation_pressure_restrict", kernel, restricted, Deep);
INSTANTIATE("simulation_pressure_restrict_flat", kernel, restricted, Flat);
INSTANTIATE("simulation_pressure_faces", kernel, coarsened, Deep);
INSTANTIATE("simulation_pressure_faces_flat", kernel, coarsened, Flat);
INSTANTIATE("simulation_pressure_bottom", kernel, settled, Deep);
INSTANTIATE("simulation_pressure_bottom_flat", kernel, settled, Flat);

// --- [STEERING]

static inline auto add_sum(device metal::atomic_float* const sum, const float share) -> void {
    const float total = metal::simd_sum(share);
    metal::simd_is_first() ? void(metal::atomic_fetch_add_explicit(sum, total, metal::memory_order_relaxed)) : void();
}

[[kernel]] void simulation_pressure_align(const metal::texture2d<float, metal::access::read> change [[texture(0)]],
    const metal::texture2d<float, metal::access::read> curved [[texture(1)]],
    device metal::atomic_float* const aligned [[buffer(0)]]) {
    const uint2 at = grid_position();
    add_sum(aligned, change.read(at).r * curved.read(at).r);
}

[[kernel]] void simulation_pressure_search(metal::texture2d<float, metal::access::read_write> way [[texture(0)]],
    const metal::texture2d<float, metal::access::read> change [[texture(1)]],
    const device float& aligned [[buffer(0)]],
    const device float* const sums [[buffer(1)]]) {
    const uint2 at = grid_position();
    way.write(float4(change.read(at).r - safe_div(aligned, sums[pressure_sum_curved]) * way.read(at).r), at);
}

[[kernel]] void simulation_pressure_measure(metal::texture2d<float, metal::access::write> curved [[texture(0)]],
    const metal::texture2d<float, metal::access::read> way [[texture(1)]],
    const metal::texture2d<float, metal::access::read> remaining [[texture(2)]],
    const metal::texture2d<float, metal::access::read> faces [[texture(3)]],
    const metal::texture2d<float, metal::access::read> drains [[texture(4)]],
    device metal::atomic_float* const sums [[buffer(0)]],
    constant simulation_domain& domain [[buffer(1)]]) {
    const uint3 index = grid_index();
    const auto stored = [&](const int3 beside) { return way.read(uint2(beside.xy)).r; };
    const Conductance conductance = Conductance::of(Grid::of(domain, layered(way)), int3(index), faces, drains);
    const float own = stored(int3(index));
    const float bent = conductance.gathered(stored) - conductance.total() * own;
    curved.write(float4(bent), index.xy);
    add_sum(sums + pressure_sum_curved, own * bent);
    add_sum(sums + pressure_sum_gained, own * remaining.read(index.xy).r);
}

[[kernel]] void simulation_pressure_advance(metal::texture2d<float, metal::access::read_write> pressure [[texture(0)]],
    metal::texture2d<float, metal::access::read_write> remaining [[texture(1)]],
    const metal::texture2d<float, metal::access::read> way [[texture(2)]],
    const metal::texture2d<float, metal::access::read> curved [[texture(3)]],
    const device float* const sums [[buffer(0)]]) {
    const uint2 at = grid_position();
    const float share = safe_div(sums[pressure_sum_gained], sums[pressure_sum_curved]);
    pressure.write(float4(pressure.read(at).r + share * way.read(at).r), at);
    remaining.write(float4(remaining.read(at).r - share * curved.read(at).r), at);
}

// --- [TRANSFORMS]

[[kernel]] void simulation_pressure_transform(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const metal::texture3d<float, metal::access::read> input [[texture(1)]],
    constant simulation_domain& domain [[buffer(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 threads [[threads_per_grid]]) {
    const uint2 index = grid_index().xy;
    const Grid grid = Grid::of(domain, input);
    const Spectral_axis axis = Spectral_axis::of(grid, pressure_axis, pressure_cells);
    const Row_bundle rows = Row_bundle::of(grid, index.y);
    const Fourier_line line{axis.line(), {index.x, threads.x}};
    const auto sampled = [&](const uint at) { return rows.each_row(at, [&](const uint3 cell) { return input.read(cell).r; }); };
    const auto response = [&](const uint3 cell) {
        return safe_div(-1.0F, metal::dot(along_axes([&](const uint along) { return Spectral_axis::of(grid, along, uint(grid.cells[along])).rate(cell[along], grid.spacing[along]); }), 1.0F));
    };
    const Fourier_waves waves = fold(Steps<2U>(pressure_forward + pressure_inverse), Fourier_line::storage(scratch, line.size, local.y), [&](const uint leg, const Fourier_waves held) {
        const bool onward = pressure_forward != 0U && leg == 0U;
        const auto coefficient = [&](const uint order) { return pressure_forward != 0U ? axis.coefficient(order, held) * rows.each_row(order, response) : sampled(order); };
        return line(held, onward ? 1.0F : -1.0F, [&](const uint at) { return onward ? axis.extended(axis.shuffled(at), sampled) : axis.wave(at, coefficient); });
    });
    each_share<pressure_longest_line>(line.size, line.worker, [&](const uint at) {
        const uint cell = pressure_inverse != 0U ? axis.landed(at) : at;
        const auto value = [&] { return pressure_inverse != 0U ? axis.alternated(cell) / float(line.size) * waves(at) : axis.coefficient(cell, waves); };
        cell < axis.cells ? rows.write(output, cell, value()) : void();
    });
}
