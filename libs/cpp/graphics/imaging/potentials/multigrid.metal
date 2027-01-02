#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "multigrid.hxx"

// --- [VALUES] --------------------------------------------------------------------------

constant bool multigrid_blank [[function_constant(multigrid_constant_blank)]];
constant bool multigrid_corrected [[function_constant(multigrid_constant_corrected)]];
constant bool multigrid_curvature [[function_constant(multigrid_constant_curvature)]];

// --- [TYPES] ---------------------------------------------------------------------------

template <uint Axes, metal::access Access>
struct Field;

template <metal::access Access>
struct Field<3U, Access> {
    using type = metal::texture3d<float, Access>;
};

template <metal::access Access>
struct Field<2U, Access> {
    using type = metal::texture2d<float, Access>;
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

template <typename Value>
struct Conductance {
    Grid grid;
    int3 cell;
    float3 below;
    float3 above;
    Value drain;

    template <typename Cells>
    [[gnu::always_inline]] static auto of(Grid grid, int3 cell, Cells faces, Cells drains) -> Conductance;

    auto total() const -> Value { return metal::dot(below + above, 1.0F) + drain; }

    template <typename Read>
    auto gathered(const Read read) const -> Value {
        const auto side = [&](const float share, const int3 step) { return share > 0.0F ? share * grid.beside(cell, step, Value(0.0F), read) : Value(0.0F); };
        const auto along = [&](const uint axis) { return side(below[axis], -axis_unit(axis)) + side(above[axis], axis_unit(axis)); };
        return along(0U) + along(1U) + along(2U);
    }

    template <typename Read>
    auto balanced(const Value source, const Read read) const -> Value {
        return safe_div(gathered(read) - source, total());
    }
};

template <typename Value>
struct Bottom_cell {
    float3 below;
    float3 above;
    ushort3 before;
    ushort3 after;
    Value source;
    Value share;
    Value drain;
    uint parity;

    template <typename Cells>
    static auto of(Grid grid, uint index, Cells source, Cells faces, Cells drains) -> Bottom_cell;

    auto balanced(const threadgroup Value* const values, const Value surplus) const -> Value {
        const auto along = [&](const uint axis) { return below[axis] * values[before[axis]] + above[axis] * values[after[axis]]; };
        return share * (along(0U) + along(1U) + along(2U) - (source - surplus));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <metal::access Access>
inline auto layered(const metal::texture3d<float, Access> cells) {
    return cells;
}

template <metal::access Access>
inline auto layered(const metal::texture2d<float, Access> cells) {
    return Layer<Access>{cells};
}

template <typename Cells>
inline auto grid_over(const multigrid_box box, const Cells cells) -> Grid {
    const int3 count = int3(Grid::extent(cells));
    const auto holds = [&](const uint sides, const uint first) { return count > 1 && ((uint3(sides) >> (first + uint3(0U, 1U, 2U))) & 1U) != 0U; };
    return {count, float3(0.0F), float3(box.size) / float3(count), holds(box.open, 0U), holds(box.open, 3U), holds(box.joined, 0U)};
}

template <typename Value>
inline auto lanes(const float4 value) -> Value {
    if constexpr (metal::is_same_v<Value, float>) {
        return value.r;
    } else {
        return value;
    }
}

template <typename Value>
template <typename Cells>
[[gnu::always_inline]] inline auto Conductance<Value>::of(const Grid grid, const int3 cell, const Cells faces, const Cells drains) -> Conductance<Value> {
    constexpr float half_cell = 2.0F;
    const auto openness = [&](const uint3 at) { return metal::is_null_texture(faces) ? float4(1.0F) : layered(faces).read(at); };
    const float4 own = openness(uint3(cell));
    const auto beyond = [&](const uint axis) {
        return grid.beside(cell, axis_unit(axis), own.w, [&](const int3 next) {
            const float4 other = openness(uint3(next));
            return other.w > 0.0F ? other[axis] : own.w;
        });
    };
    const auto passing = [&](const float3 open, const bool3 outside, const bool3 opened) __attribute__((always_inline)) {
        const float3 walls = metal::select(metal::select(float3(0.0F), float3(half_cell), opened), float3(1.0F), grid.joined);
        return open * metal::select(float3(1.0F), walls, outside) / (grid.spacing * grid.spacing);
    };
    const Value drain = metal::is_null_texture(drains) ? Value(0.0F) : lanes<Value>(layered(drains).read(uint3(cell)));
    return {grid, cell, passing(own.xyz, cell == 0, grid.open_below), passing(along_axes(beyond), cell == grid.cells - 1, grid.open_above), drain};
}

template <typename Value>
template <typename Cells>
inline auto Bottom_cell<Value>::of(const Grid grid, const uint index, const Cells source, const Cells faces, const Cells drains) -> Bottom_cell<Value> {
    const int3 size = grid.cells;
    const int3 cell = int3(cell_of(index, uint3(size)));
    const Conductance<Value> conductance = Conductance<Value>::of(grid, cell, faces, drains);
    const Value share = safe_div(Value(1.0F), conductance.total());
    const auto beside = [&](const uint axis, const int way) { return grid.beside(cell, way * axis_unit(axis), -1, [&](const int3 next) { return next.x + size.x * (next.y + size.y * next.z); }); };
    const int3 before = along_axes([&](const uint axis) { return beside(axis, -1); });
    const int3 after = along_axes([&](const uint axis) { return beside(axis, 1); });
    return {
        .below = metal::select(float3(0.0F), conductance.below, before >= 0),
        .above = metal::select(float3(0.0F), conductance.above, after >= 0),
        .before = ushort3(metal::max(before, 0)),
        .after = ushort3(metal::max(after, 0)),
        .source = lanes<Value>(layered(source).read(uint3(cell))),
        .share = share,
        .drain = conductance.drain,
        .parity = uint(cell.x + cell.y + cell.z) & 1U
    };
}

template <typename Value, typename Cells>
inline auto applied(const multigrid_box box, const uint3 index, const Cells field, const Cells faces, const Cells drains) -> Value {
    const auto stored = [&](const int3 beside) { return lanes<Value>(layered(field).read(uint3(beside))); };
    const auto conductance = Conductance<Value>::of(grid_over(box, layered(field)), int3(index), faces, drains);
    return conductance.gathered(stored) - conductance.total() * stored(int3(index));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MULTIGRID]

template <uint Axes, typename Value>
[[kernel]] void relax(typename Field<Axes, metal::access::read_write>::type solution [[texture(0)]],
    const typename Field<Axes, metal::access::read>::type source [[texture(1)]],
    const typename Field<Axes, metal::access::read>::type faces [[texture(2)]],
    const typename Field<Axes, metal::access::sample>::type coarse [[texture(3), function_constant(multigrid_corrected)]],
    const typename Field<Axes, metal::access::read>::type drains [[texture(4)]],
    constant multigrid_sweep& sweep [[buffer(0)]]) {
    const uint3 index = grid_index();
    const auto stored = layered(solution);
    const Grid grid = grid_over(sweep.box, stored);
    const int3 cell(int(2U * index.x + ((index.y + index.z + sweep.parity) & 1U)), int2(index.yz));
    const Grid below = multigrid_corrected ? grid_over(sweep.box, layered(coarse)) : grid;
    const float3 ratio = grid.spacing / below.spacing;
    const auto correction = [&](const int3 at) {
        const float3 place = (float3(at) + 0.5F) * ratio;
        return lanes<Value>(layered(coarse).sample(tile_linear, below.coordinate(place))) * below.fallen(place);
    };
    const auto guess = [&](const int3 at) { return (multigrid_blank ? Value(0.0F) : lanes<Value>(stored.read(uint3(at)))) + (multigrid_corrected ? correction(at) : Value(0.0F)); };
    cell.x < grid.cells.x ? stored.write(float4(Conductance<Value>::of(grid, cell, faces, drains).balanced(lanes<Value>(layered(source).read(uint3(cell))), guess)), uint3(cell)) : void();
}

template <uint Axes, typename Value>
[[kernel]] void restricted(typename Field<Axes, metal::access::write>::type coarse [[texture(0)]],
    const typename Field<Axes, metal::access::read>::type solution [[texture(1)]],
    const typename Field<Axes, metal::access::read>::type source [[texture(2)]],
    const typename Field<Axes, metal::access::read>::type faces [[texture(3)]],
    const typename Field<Axes, metal::access::read>::type drains [[texture(4)]],
    constant multigrid_box& box [[buffer(0)]]) {
    const uint3 index = grid_index();
    const auto wanted = layered(source);
    const Grid grid = grid_over(box, wanted);
    const auto remaining = [&](const uint3 at) {
        const auto left = [&] {
            const Conductance<Value> conductance = Conductance<Value>::of(grid, int3(at), faces, drains);
            const auto stored = [&](const int3 beside) { return lanes<Value>(layered(solution).read(uint3(beside))); };
            const Value total = conductance.total();
            return metal::select(Value(0.0F), lanes<Value>(wanted.read(at)) + total * stored(int3(at)) - conductance.gathered(stored), total > 0.0F);
        };
        const bool even = ((at.x + at.y + at.z) & 1U) == 0U;
        return even ? left() : Value(0.0F);
    };
    layered(coarse).write(float4(block_mean<3U>(Blocks::between(wanted, layered(coarse)), index, remaining)), index);
}

template <uint Axes>
[[kernel]] void coarsened(typename Field<Axes, metal::access::write>::type coarse [[texture(0)]],
    typename Field<Axes, metal::access::write>::type pooled [[texture(1)]],
    const typename Field<Axes, metal::access::read>::type faces [[texture(2)]],
    const typename Field<Axes, metal::access::read>::type drains [[texture(3)]]) {
    const uint3 index = grid_index();
    const Blocks blocks = metal::is_null_texture(faces) ? Blocks::between(layered(drains), layered(pooled)) : Blocks::between(layered(faces), layered(coarse));
    const auto opened = [&](const uint axis) { return block_mean<3U>(blocks.face(axis), index, [&](const uint3 at) { return layered(faces).read(at)[axis]; }); };
    metal::is_null_texture(coarse) ? void() : layered(coarse).write(float4(along_axes(opened), block_mean<3U>(blocks, index, [&](const uint3 at) { return layered(faces).read(at).w; })), index);
    metal::is_null_texture(pooled) ? void() : layered(pooled).write(float4(block_mean<3U>(blocks, index, [&](const uint3 at) { return layered(drains).read(at); })), index);
}

template <uint Axes, typename Value, typename Totals>
[[kernel, required_threads_per_threadgroup(multigrid_bottom_lanes, 1, 1)]] void settled(typename Field<Axes, metal::access::read_write>::type solution [[texture(0)]],
    const typename Field<Axes, metal::access::read>::type source [[texture(1)]],
    const typename Field<Axes, metal::access::read>::type faces [[texture(2)]],
    const typename Field<Axes, metal::access::read>::type drains [[texture(3)]],
    constant multigrid_bottom& solve [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]]) {
    threadgroup Value values[multigrid_bottom_cells];
    threadgroup Totals subtotals[uint(multigrid_bottom_lanes) / least_lanes];
    threadgroup Totals whole;
    constexpr uint turns = multigrid_bottom_cells / multigrid_bottom_lanes;
    const Worker worker{lane, multigrid_bottom_lanes};
    const Grid grid = grid_over(solve.box, layered(source));
    const uint3 size = uint3(grid.cells);
    const uint count = metal::min(size.x * size.y * size.z, uint(multigrid_bottom_cells));
    const auto cells = collected<turns>([&](const uint turn) { return Bottom_cell<Value>::of(grid, metal::min(lane + turn * multigrid_bottom_lanes, count - 1U), source, faces, drains); });
    const auto each_own = [&](const auto body) { each_share<turns>(count, worker, [&](const uint index) { body(index, cells[index / multigrid_bottom_lanes]); }); };
    each_own([&](const uint index, const Bottom_cell<Value>) { values[index] = multigrid_blank ? Value(0.0F) : lanes<Value>(layered(solution).read(cell_of(index, size))); });
    const Totals own = fold_share<turns>(count, worker, Totals(0.0F), [&](const uint index, const Totals summed) {
        const Bottom_cell<Value> cell = cells[index / multigrid_bottom_lanes];
        const Value wet = metal::select(Value(0.0F), Value(1.0F), cell.share > 0.0F);
        return summed + Totals(wet * cell.source, wet, cell.drain);
    });
    const Totals total = group_sum(own, subtotals, whole, {part, parts});
    const Value surplus = metal::any(grid.open_below | grid.open_above) ? Value(0.0F) : metal::select(safe_div(total[0], total[1]), Value(0.0F), total[2] > 0.0F);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<2U * multigrid_most_sweeps>(2U * solve.sweeps), [&](const uint pass) {
        each_own([&](const uint index, const Bottom_cell<Value> cell) {
            cell.parity == (pass & 1U) ? void(values[index] = metal::mix(values[index], cell.balanced(values, surplus), solve.relaxation)) : void();
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each_own([&](const uint index, const Bottom_cell<Value>) { layered(solution).write(float4(values[index]), cell_of(index, size)); });
}

INSTANTIATE("imaging_multigrid_relax", kernel, relax, 3U, float);
INSTANTIATE("imaging_multigrid_relax_lanes", kernel, relax, 3U, float4);
INSTANTIATE("imaging_multigrid_relax_flat", kernel, relax, 2U, float);
INSTANTIATE("imaging_multigrid_relax_flat_lanes", kernel, relax, 2U, float4);
INSTANTIATE("imaging_multigrid_restrict", kernel, restricted, 3U, float);
INSTANTIATE("imaging_multigrid_restrict_lanes", kernel, restricted, 3U, float4);
INSTANTIATE("imaging_multigrid_restrict_flat", kernel, restricted, 2U, float);
INSTANTIATE("imaging_multigrid_restrict_flat_lanes", kernel, restricted, 2U, float4);
INSTANTIATE("imaging_multigrid_faces", kernel, coarsened, 3U);
INSTANTIATE("imaging_multigrid_faces_flat", kernel, coarsened, 2U);
INSTANTIATE("imaging_multigrid_bottom", kernel, settled, 3U, float, float3);
INSTANTIATE("imaging_multigrid_bottom_lanes", kernel, settled, 3U, float4, metal::float3x4);
INSTANTIATE("imaging_multigrid_bottom_flat_lanes", kernel, settled, 2U, float4, metal::float3x4);
INSTANTIATE("imaging_multigrid_bottom_flat", kernel, settled, 2U, float, float3);

// --- [STEERING]

template <uint Axes, typename Value>
[[kernel]] void residual(typename Field<Axes, metal::access::read_write>::type source [[texture(0)]],
    const typename Field<Axes, metal::access::read>::type solution [[texture(1)]],
    const typename Field<Axes, metal::access::read>::type faces [[texture(2)]],
    const typename Field<Axes, metal::access::read>::type drains [[texture(3)]],
    constant multigrid_box& box [[buffer(0)]]) {
    const uint3 index = grid_index();
    layered(source).write(float4(lanes<Value>(layered(source).read(index)) - applied<Value>(box, index, solution, faces, drains)), index);
}

template <typename Pair>
[[kernel]] void summed(device Pair& total [[buffer(0)]],
    const device Pair* const pieces [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]]) {
    threadgroup Pair scratch[group_waves];
    threadgroup Pair whole;
    const Pair own = fold_share<0x7FFFFFFFU / multigrid_bottom_lanes>(count, {lane, multigrid_bottom_lanes}, Pair(0.0F), [&](const uint at, const Pair sum) { return sum + pieces[at]; });
    const Pair sum = group_sum(own, scratch, whole, {part, parts});
    lane == 0U ? void(total = sum) : void();
}

template <uint Axes, typename Value, typename Pair>
[[kernel]] void search(typename Field<Axes, metal::access::read_write>::type way [[texture(0)]],
    const typename Field<Axes, metal::access::read>::type change [[texture(1)]],
    const device Pair& aligned [[buffer(0)]],
    const device Pair& sums [[buffer(1)]]) {
    const uint3 index = grid_index();
    layered(way).write(float4(lanes<Value>(layered(change).read(index)) - safe_div(aligned[0], sums[0]) * lanes<Value>(layered(way).read(index))), index);
}

template <uint Axes, typename Value, typename Pair>
[[kernel]] void measure(typename Field<Axes, metal::access::write>::type curved [[texture(0), function_constant(multigrid_curvature)]],
    const typename Field<Axes, metal::access::read>::type way [[texture(1)]],
    const typename Field<Axes, metal::access::read>::type remaining [[texture(2)]],
    const typename Field<Axes, metal::access::read>::type faces [[texture(3), function_constant(multigrid_curvature)]],
    const typename Field<Axes, metal::access::read>::type drains [[texture(4), function_constant(multigrid_curvature)]],
    device Pair* const pieces [[buffer(0)]],
    constant multigrid_box* box [[buffer(1), function_constant(multigrid_curvature)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]]) {
    threadgroup Pair scratch[group_waves];
    threadgroup Pair whole;
    const uint3 index = grid_index();
    const Value own = lanes<Value>(layered(way).read(index));
    const Value other = lanes<Value>(layered(remaining).read(index));
    const auto measured = [&] {
        const Value bent = applied<Value>(*box, index, way, faces, drains);
        layered(curved).write(float4(bent), index);
        return Pair(own * bent, own * other);
    };
    const Pair products = multigrid_curvature ? measured() : Pair(own * other, Value(0.0F));
    const Pair sum = group_sum(products, scratch, whole, {part, parts});
    const uint2 tile = index.xy / uint(multigrid_tile);
    const uint2 tiles = (Grid::extent(layered(way)).xy + uint(multigrid_tile) - 1U) / uint(multigrid_tile);
    lane == 0U ? void(pieces[tile.x + tiles.x * (tile.y + tiles.y * index.z)] = sum) : void();
}

template <uint Axes, typename Value, typename Pair>
[[kernel]] void advance(typename Field<Axes, metal::access::read_write>::type solution [[texture(0)]],
    typename Field<Axes, metal::access::read_write>::type remaining [[texture(1)]],
    const typename Field<Axes, metal::access::read>::type way [[texture(2)]],
    const typename Field<Axes, metal::access::read>::type curved [[texture(3)]],
    const device Pair& sums [[buffer(0)]]) {
    const uint3 index = grid_index();
    const Value share = safe_div(sums[1], sums[0]);
    const Value prior = multigrid_blank ? Value(0.0F) : lanes<Value>(layered(solution).read(index));
    layered(solution).write(float4(prior + share * lanes<Value>(layered(way).read(index))), index);
    layered(remaining).write(float4(lanes<Value>(layered(remaining).read(index)) - share * lanes<Value>(layered(curved).read(index))), index);
}

INSTANTIATE("imaging_multigrid_sum", kernel, summed, float2);
INSTANTIATE("imaging_multigrid_sum_lanes", kernel, summed, metal::float2x4);
INSTANTIATE("imaging_multigrid_residual_flat", kernel, residual, 2U, float);
INSTANTIATE("imaging_multigrid_residual_flat_lanes", kernel, residual, 2U, float4);
INSTANTIATE("imaging_multigrid_residual", kernel, residual, 3U, float);
INSTANTIATE("imaging_multigrid_residual_lanes", kernel, residual, 3U, float4);
INSTANTIATE("imaging_multigrid_search", kernel, search, 2U, float, float2);
INSTANTIATE("imaging_multigrid_search_lanes", kernel, search, 2U, float4, metal::float2x4);
INSTANTIATE("imaging_multigrid_search_deep", kernel, search, 3U, float, float2);
INSTANTIATE("imaging_multigrid_search_deep_lanes", kernel, search, 3U, float4, metal::float2x4);
INSTANTIATE("imaging_multigrid_measure", kernel, measure, 2U, float, float2);
INSTANTIATE("imaging_multigrid_measure_lanes", kernel, measure, 2U, float4, metal::float2x4);
INSTANTIATE("imaging_multigrid_measure_deep", kernel, measure, 3U, float, float2);
INSTANTIATE("imaging_multigrid_measure_deep_lanes", kernel, measure, 3U, float4, metal::float2x4);
INSTANTIATE("imaging_multigrid_advance", kernel, advance, 2U, float, float2);
INSTANTIATE("imaging_multigrid_advance_lanes", kernel, advance, 2U, float4, metal::float2x4);
INSTANTIATE("imaging_multigrid_advance_deep", kernel, advance, 3U, float, float2);
INSTANTIATE("imaging_multigrid_advance_deep_lanes", kernel, advance, 3U, float4, metal::float2x4);
