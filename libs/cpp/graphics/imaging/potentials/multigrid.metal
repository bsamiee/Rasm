#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/grid.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "multigrid.hxx"

// --- [VALUES] --------------------------------------------------------------------------

constant uint multigrid_blank [[function_constant(multigrid_constant_blank)]];
constant uint multigrid_corrected [[function_constant(multigrid_constant_corrected)]];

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
struct Conductance {
    Grid grid;
    int3 cell;
    float3 below;
    float3 above;
    Value drain;

    template <typename Openness>
    [[gnu::always_inline]] static auto between(const Grid grid, const int3 cell, const Value drain, const Openness openness) -> Conductance {
        constexpr float half_cell = 2.0F;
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
        return {grid, cell, passing(own.xyz, cell == 0, grid.open_below), passing(along_axes(beyond), cell == grid.cells - 1, grid.open_above), drain};
    }

    template <typename Cells>
    [[gnu::always_inline]] static auto of(const Grid grid, const int3 cell, const Cells faces, const Cells drains) -> Conductance {
        const Value drain = metal::is_null_texture(drains) ? Value(0.0F) : lanes<Value>(layered(drains).read(uint3(cell)));
        return between(grid, cell, drain, [&](const uint3 at) { return metal::is_null_texture(faces) ? float4(1.0F) : layered(faces).read(at); });
    }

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
    float drain;
    uint parity;

    template <typename Cells>
    static auto of(const Grid grid, const uint index, const Cells source, const Cells faces, const Cells drains) -> Bottom_cell {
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
            .drain = float4(conductance.drain).r,
            .parity = uint(cell.x + cell.y + cell.z) & 1U
        };
    }

    auto balanced(const threadgroup Value* const values, const float surplus) const -> Value {
        const auto along = [&](const uint axis) { return below[axis] * values[before[axis]] + above[axis] * values[after[axis]]; };
        return share * (along(0U) + along(1U) + along(2U) - (source - surplus));
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MULTIGRID]

template <typename Space, typename Value>
[[kernel]] void relax(decltype(Space::template Cells<metal::access::read_write>::held) solution [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) source [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(2)]],
    const decltype(Space::template Cells<metal::access::sample>::held) coarse [[texture(3), function_constant(multigrid_corrected)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(4)]],
    constant multigrid_sweep& sweep [[buffer(0)]]) {
    const uint3 index = grid_index();
    const auto stored = layered(solution);
    const Grid grid = grid_over(sweep.box, stored);
    const int3 cell(int(2U * index.x + ((index.y + index.z + sweep.parity) & 1U)), int2(index.yz));
    const Grid below = multigrid_corrected != 0U ? grid_over(sweep.box, layered(coarse)) : grid;
    const float3 ratio = grid.spacing / below.spacing;
    const auto correction = [&](const int3 at) {
        const float3 place = (float3(at) + 0.5F) * ratio;
        return lanes<Value>(layered(coarse).sample(grid_linear, below.coordinate(place))) * below.fallen(place);
    };
    const auto guess = [&](const int3 at) { return (multigrid_blank != 0U ? Value(0.0F) : lanes<Value>(stored.read(uint3(at)))) + (multigrid_corrected != 0U ? correction(at) : Value(0.0F)); };
    cell.x < grid.cells.x ? stored.write(float4(Conductance<Value>::of(grid, cell, faces, drains).balanced(lanes<Value>(layered(source).read(uint3(cell))), guess)), uint3(cell)) : void();
}

template <typename Space, typename Value>
[[kernel]] void restricted(decltype(Space::template Cells<metal::access::write>::held) coarse [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) solution [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) source [[texture(2)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(3)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(4)]],
    constant multigrid_box& box [[buffer(0)]]) {
    const uint3 index = grid_index();
    const auto wanted = layered(source);
    const Grid grid = grid_over(box, wanted);
    const auto remaining = [&](const uint3 at) {
        const auto left = [&] {
            const Conductance<Value> conductance = Conductance<Value>::of(grid, int3(at), faces, drains);
            const auto stored = [&](const int3 beside) { return lanes<Value>(layered(solution).read(uint3(beside))); };
            return metal::select(Value(0.0F), lanes<Value>(wanted.read(at)) + conductance.total() * stored(int3(at)) - conductance.gathered(stored), conductance.total() > 0.0F);
        };
        const bool even = ((at.x + at.y + at.z) & 1U) == 0U;
        return even ? left() : Value(0.0F);
    };
    layered(coarse).write(float4(block_mean<3U>(Blocks::between(wanted, layered(coarse)), index, remaining)), index);
}

template <typename Space>
[[kernel]] void coarsened(decltype(Space::template Cells<metal::access::write>::held) coarse [[texture(0)]],
    decltype(Space::template Cells<metal::access::write>::held) pooled [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(2)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(3)]]) {
    const uint3 index = grid_index();
    const Blocks blocks = metal::is_null_texture(faces) ? Blocks::between(layered(drains), layered(pooled)) : Blocks::between(layered(faces), layered(coarse));
    const auto opened = [&](const uint axis) { return block_mean<3U>(blocks.face(axis), index, [&](const uint3 at) { return layered(faces).read(at)[axis]; }); };
    metal::is_null_texture(coarse) ? void() : layered(coarse).write(float4(along_axes(opened), block_mean<3U>(blocks, index, [&](const uint3 at) { return layered(faces).read(at).w; })), index);
    metal::is_null_texture(pooled) ? void() : layered(pooled).write(float4(block_mean<3U>(blocks, index, [&](const uint3 at) { return layered(drains).read(at); })), index);
}

template <typename Space, typename Value>
[[kernel, required_threads_per_threadgroup(multigrid_bottom_lanes, 1, 1)]] void settled(decltype(Space::template Cells<metal::access::read_write>::held) solution [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) source [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(2)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(3)]],
    constant multigrid_bottom& solve [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]]) {
    threadgroup Value values[multigrid_bottom_cells];
    threadgroup float3 subtotals[group_threads / 32U];
    threadgroup float3 whole;
    constexpr uint turns = multigrid_bottom_cells / multigrid_bottom_lanes;
    const Worker worker{lane, multigrid_bottom_lanes};
    const Grid grid = grid_over(solve.box, layered(source));
    const uint3 size = uint3(grid.cells);
    const uint count = metal::min(size.x * size.y * size.z, uint(multigrid_bottom_cells));
    const auto cells = collected<turns>([&](const uint turn) { return Bottom_cell<Value>::of(grid, metal::min(lane + turn * multigrid_bottom_lanes, count - 1U), source, faces, drains); });
    const auto each_own = [&](const auto body) { each_share<turns>(count, worker, [&](const uint index) { body(index, cells[index / multigrid_bottom_lanes]); }); };
    each_own([&](const uint index, const Bottom_cell<Value>) { values[index] = multigrid_blank != 0U ? Value(0.0F) : lanes<Value>(layered(solution).read(cell_of(index, size))); });
    const float3 own = fold_share<turns>(count, worker, float3(0.0F), [&](const uint index, const float3 summed) {
        const Bottom_cell<Value> cell = cells[index / multigrid_bottom_lanes];
        const float wet = float(float4(cell.share).r > 0.0F);
        return summed + float3(wet * float4(cell.source).r, wet, cell.drain);
    });
    const float3 total = group_sum(own, subtotals, whole, {part, parts});
    const float surplus = metal::any(grid.open_below | grid.open_above) || total.z > 0.0F ? 0.0F : safe_div(total.x, total.y);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(Steps<2U * multigrid_most_sweeps>(2U * solve.sweeps), [&](const uint pass) {
        each_own([&](const uint index, const Bottom_cell<Value> cell) {
            cell.parity == (pass & 1U) ? void(values[index] = metal::mix(values[index], cell.balanced(values, surplus), solve.relaxation)) : void();
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    each_own([&](const uint index, const Bottom_cell<Value>) { layered(solution).write(float4(values[index]), cell_of(index, size)); });
}

INSTANTIATE("imaging_multigrid_relax", kernel, relax, Deep, float);
INSTANTIATE("imaging_multigrid_relax_lanes", kernel, relax, Deep, float4);
INSTANTIATE("imaging_multigrid_relax_flat", kernel, relax, Flat, float);
INSTANTIATE("imaging_multigrid_restrict", kernel, restricted, Deep, float);
INSTANTIATE("imaging_multigrid_restrict_lanes", kernel, restricted, Deep, float4);
INSTANTIATE("imaging_multigrid_restrict_flat", kernel, restricted, Flat, float);
INSTANTIATE("imaging_multigrid_faces", kernel, coarsened, Deep);
INSTANTIATE("imaging_multigrid_faces_flat", kernel, coarsened, Flat);
INSTANTIATE("imaging_multigrid_bottom", kernel, settled, Deep, float);
INSTANTIATE("imaging_multigrid_bottom_lanes", kernel, settled, Deep, float4);
INSTANTIATE("imaging_multigrid_bottom_flat", kernel, settled, Flat, float);

// --- [STEERING]

template <typename Cells>
static inline auto applied(const multigrid_box box, const uint3 index, const Cells field, const Cells faces, const Cells drains) -> float {
    const auto stored = [&](const int3 beside) { return layered(field).read(uint3(beside)).r; };
    const auto conductance = Conductance<float>::of(grid_over(box, layered(field)), int3(index), faces, drains);
    return conductance.gathered(stored) - conductance.total() * stored(int3(index));
}

[[kernel]] void imaging_multigrid_residual(metal::texture3d<float, metal::access::read_write> source [[texture(0)]],
    const metal::texture3d<float, metal::access::read> solution [[texture(1)]],
    const metal::texture3d<float, metal::access::read> faces [[texture(2)]],
    const metal::texture3d<float, metal::access::read> drains [[texture(3)]],
    constant multigrid_box& box [[buffer(0)]]) {
    const uint3 index = grid_index();
    source.write(float4(source.read(index).r - applied(box, index, solution, faces, drains)), index);
}

static inline auto subtotal(device float2* const pieces, const uint3 size, const float2 value, const uint lane, const Worker wave, threadgroup float2* const scratch, threadgroup float2& whole)
    -> void {
    const uint2 tile = grid_index().xy / uint(multigrid_tile);
    const uint2 tiles = (size.xy + uint(multigrid_tile) - 1U) / uint(multigrid_tile);
    const uint index = tile.x + tiles.x * (tile.y + tiles.y * grid_index().z);
    const float2 sum = group_sum(value, scratch, whole, wave);
    lane == 0U ? void(pieces[index] = sum) : void();
}

[[kernel]] void imaging_multigrid_sum(device float2& total [[buffer(0)]],
    const device float2* const pieces [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]]) {
    threadgroup float2 scratch[group_waves];
    threadgroup float2 whole;
    const float2 own = fold_share<0x7FFFFFFFU / multigrid_bottom_lanes>(count, {lane, multigrid_bottom_lanes}, float2(0.0F), [&](const uint at, const float2 sum) { return sum + pieces[at]; });
    const float2 sum = group_sum(own, scratch, whole, {part, parts});
    lane == 0U ? void(total = sum) : void();
}

template <typename Space>
[[kernel]] void align(const decltype(Space::template Cells<metal::access::read>::held) change [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) curved [[texture(1)]],
    device float2* const pieces [[buffer(0)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]]) {
    threadgroup float2 scratch[group_waves];
    threadgroup float2 whole;
    const uint3 index = grid_index();
    const float product = layered(change).read(index).r * layered(curved).read(index).r;
    subtotal(pieces, Grid::extent(layered(change)), float2(product, 0.0F), lane, {part, parts}, scratch, whole);
}

template <typename Space>
[[kernel]] void search(decltype(Space::template Cells<metal::access::read_write>::held) way [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) change [[texture(1)]],
    const device float2& aligned [[buffer(0)]],
    const device float2& sums [[buffer(1)]]) {
    const uint3 index = grid_index();
    layered(way).write(float4(layered(change).read(index).r - safe_div(aligned.x, sums.x) * layered(way).read(index).r), index);
}

template <typename Space>
[[kernel]] void measure(decltype(Space::template Cells<metal::access::write>::held) curved [[texture(0)]],
    const decltype(Space::template Cells<metal::access::read>::held) way [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) remaining [[texture(2)]],
    const decltype(Space::template Cells<metal::access::read>::held) faces [[texture(3)]],
    const decltype(Space::template Cells<metal::access::read>::held) drains [[texture(4)]],
    device float2* const pieces [[buffer(0)]],
    constant multigrid_box& box [[buffer(1)]],
    const uint lane [[thread_index_in_threadgroup]],
    const uint part [[simdgroup_index_in_threadgroup]],
    const uint parts [[simdgroups_per_threadgroup]]) {
    threadgroup float2 scratch[group_waves];
    threadgroup float2 whole;
    const uint3 index = grid_index();
    const float bent = applied(box, index, way, faces, drains);
    layered(curved).write(float4(bent), index);
    const float2 products = layered(way).read(index).r * float2(bent, layered(remaining).read(index).r);
    subtotal(pieces, Grid::extent(layered(way)), products, lane, {part, parts}, scratch, whole);
}

template <typename Space>
[[kernel]] void advance(decltype(Space::template Cells<metal::access::read_write>::held) solution [[texture(0)]],
    decltype(Space::template Cells<metal::access::read_write>::held) remaining [[texture(1)]],
    const decltype(Space::template Cells<metal::access::read>::held) way [[texture(2)]],
    const decltype(Space::template Cells<metal::access::read>::held) curved [[texture(3)]],
    const device float2& sums [[buffer(0)]]) {
    const uint3 index = grid_index();
    const float share = safe_div(sums.y, sums.x);
    layered(solution).write(float4(layered(solution).read(index).r + share * layered(way).read(index).r), index);
    layered(remaining).write(float4(layered(remaining).read(index).r - share * layered(curved).read(index).r), index);
}

INSTANTIATE("imaging_multigrid_align", kernel, align, Flat);
INSTANTIATE("imaging_multigrid_align_deep", kernel, align, Deep);
INSTANTIATE("imaging_multigrid_search", kernel, search, Flat);
INSTANTIATE("imaging_multigrid_search_deep", kernel, search, Deep);
INSTANTIATE("imaging_multigrid_measure", kernel, measure, Flat);
INSTANTIATE("imaging_multigrid_measure_deep", kernel, measure, Deep);
INSTANTIATE("imaging_multigrid_advance", kernel, advance, Flat);
INSTANTIATE("imaging_multigrid_advance_deep", kernel, advance, Deep);
