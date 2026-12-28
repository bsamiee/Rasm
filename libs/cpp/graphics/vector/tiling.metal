#include <metal_stdlib>

#include "drawings.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reservation.h"
#include "paints.h"
#include "paths.h"
#include "tiles.h"
#include "windows.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint simd_lanes = 32U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_occupancy {
    const device vector_shape* shapes;
    const device vector_placement* placements;
    const device vector_tile* tiles;
    const device vector_paint* paints;

    auto reference(const uint shape, const uint2 tile) const -> vector_tile_reference { return {shape, outline_tile(placements[shape], tile)}; }

    auto inked(const vector_tile_reference at) const -> bool { return tiles[at.tile].count != 0U || winding_filled(tiles[at.tile].backdrop, shapes[at.shape].fill_rule); }

    auto opaque(const uint paint) const -> bool { return paint == vector_none || (paints[paint].kind == vector_paint_kind_solid && paints[paint].tint[3] == 1.0F); }

    auto covering(const vector_tile_reference at) const -> bool {
        const device vector_shape& shape = shapes[at.shape];
        return inked(at) && tiles[at.tile].count == 0U && shape.mask >= at.shape && shape.blend_mode == blending_mode_code_normal && opaque(shape.paint);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto strip_overlap(const vector_tile_range range, const uint first, const uint width) -> uint2 {
    const uint before = metal::min(metal::subsat(first, range.first.x), range.extent.x);
    const uint start = metal::min(metal::subsat(range.first.x, first), width);
    return uint2(before, metal::insert_bits(0U, ~0U, start, metal::min(range.extent.x - before, width - start)));
}

auto transposed(const uint bits, const uint lane) -> uint {
    return fold(Steps<uint(__builtin_ctz(simd_lanes))>(), uint3(bits, ~0U >> (simd_lanes / 2U), simd_lanes / 2U), [&](const uint, const uint3 held) {
        const uint low = held.y;
        const uint stride = held.z;
        const uint peer = metal::simd_shuffle_xor(held.x, ushort(stride));
        const uint word = (lane & stride) == 0U ? (held.x & low) | ((peer & low) << stride) : (held.x & ~low) | ((peer & ~low) >> stride);
        return uint3(word, low ^ (low << (stride / 2U)), stride / 2U);
    }).x;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(simd_lanes, 1U, 1U)]] void vector_tiles(const device vector_placement* const placements [[buffer(2)]],
    device vector_tile* const tiles [[buffer(3)]],
    device vector_totals& totals [[buffer(4)]],
    device vector_tile_reference* const dense [[buffer(5)]],
    constant uint& capacity [[buffer(6)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    struct Row {
        int winding;
        uint slot;
        uint dense;
        uint coverage;
        uint checkpoint;
    };

    struct Counts {
        uint segments;
        uint dense;
        uint most;
        uint coverage;
        uint checkpoints;
    };

    const uint shape = grid_group(group, uint2(simd_lanes, 1U)).x;
    const uint first = placements[shape].first_tile;
    const uint2 extent = placements[shape].outline.extent;
    const Steps<vector_grid_limit> steps(extent.x);
    each(Steps<vector_grid_limit / simd_lanes>((metal::subsat(extent.y, lane) + simd_lanes - 1U) / simd_lanes), [&](const uint round) {
        device vector_tile* const held = tiles + first + (round * simd_lanes + lane) * extent.x;
        const Counts counts = fold(steps, Counts{}, [&](const uint column, const Counts sum) {
            const uint count = held[column].count;
            const bool partitioned = count > vector_dense_segments;
            return Counts{
                metal::addsat(sum.segments, count),
                sum.dense + uint(count > vector_tile_segments && !partitioned),
                metal::max(sum.most, count),
                sum.coverage + coverage_planes(count),
                sum.checkpoints + uint(partitioned)
            };
        });
        const Row start{
            0,
            reserved(reinterpret_cast<device metal::atomic_uint&>(totals.segments), counts.segments),
            reserved(reinterpret_cast<device metal::atomic_uint&>(totals.dense), counts.dense),
            reserved(reinterpret_cast<device metal::atomic_uint&>(totals.coverage), counts.coverage),
            reserved(reinterpret_cast<device metal::atomic_uint&>(totals.checkpoints), counts.checkpoints),
        };
        const uint most = counts.segments >= vector_none - start.slot ? uint(vector_none) : counts.most;
        metal::atomic_fetch_max_explicit(reinterpret_cast<device metal::atomic_uint*>(&totals.most), most, metal::memory_order_relaxed);
        fold(steps, start, [&](const uint column, const Row before) {
            const vector_tile counted = held[column];
            const bool crowded = counted.count > vector_tile_segments;
            const bool partitioned = counted.count > vector_dense_segments;
            const Row next{
                before.winding + counted.backdrop,
                before.slot + counted.count,
                before.dense + uint(crowded && !partitioned),
                before.coverage + coverage_planes(counted.count),
                before.checkpoint + uint(partitioned),
            };
            held[column] = {next.winding, next.slot, counted.count, crowded ? before.coverage : uint(vector_none)};
            crowded ? void(dense[partitioned ? capacity - 1U - before.checkpoint : before.dense] = {shape, uint(&held[column] - tiles)}) : void();
            return next;
        });
    });
}

[[kernel, required_threads_per_threadgroup(simd_lanes, 1U, 1U)]] void vector_tile_rows(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    device vector_tile_row* const rows [[buffer(8)]],
    device uint* const row_shapes [[buffer(9)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint row = grid_group(group, uint2(simd_lanes, 1U)).x;
    const Steps<vector_shape_limit / simd_lanes> steps((view.shape_count + simd_lanes - 1U) / simd_lanes);
    const auto crossed = [&](const uint batch) {
        const uint shape = batch * simd_lanes + lane;
        const vector_tile_range shown = shape < view.shape_count && shapes[shape].drawn != 0U ? placements[shape].shown : vector_tile_range{uint2(0U), uint2(0U)};
        const uint above = metal::min(metal::subsat(row, shown.first.y), shown.extent.y);
        return uint3(above, above * shown.extent.x, uint(row >= shown.first.y && above < shown.extent.y));
    };
    const uint3 tally = metal::simd_sum(fold(steps, uint3(0U), [&](const uint batch, const uint3 held) { return held + crossed(batch); }));
    fold(steps, tally.x, [&](const uint batch, const uint slot) {
        const uint kept = crossed(batch).z;
        const uint at = slot + metal::simd_prefix_exclusive_sum(kept);
        kept != 0U ? void(row_shapes[at] = batch * simd_lanes + lane) : void();
        return slot + metal::simd_sum(kept);
    });
    lane == 0U ? void(rows[row] = {tally.x, tally.z, tally.y}) : void();
}

[[kernel, required_threads_per_threadgroup(simd_lanes, 1U, 1U)]] void vector_tile_bins(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    device vector_tile_bin* const bins [[buffer(5)]],
    device vector_tile_reference* const references [[buffer(6)]],
    const device vector_paint* const paints [[buffer(7)]],
    const device vector_tile_row* const rows [[buffer(8)]],
    const device uint* const row_shapes [[buffer(9)]],
    const uint2 local [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 group = grid_group(local, uint2(simd_lanes, 1U));
    const uint2 grid = vector_tile_grid(view);
    const uint2 first(group.x * simd_lanes, group.y);
    const uint width = metal::min(metal::subsat(grid.x, first.x), simd_lanes);
    const vector_tile_row row = rows[group.y];
    const Steps<vector_shape_limit / simd_lanes> steps((row.count + simd_lanes - 1U) / simd_lanes);
    const Tile_occupancy occupancy{shapes, placements, tiles, paints};
    const auto crossing = [&](const uint batch) {
        const uint index = batch * simd_lanes + lane;
        const uint2 overlap = index < row.count ? strip_overlap(placements[row_shapes[row.first + index]].shown, first.x, width) : uint2(0U);
        return uint2(overlap.x, metal::simd_any(overlap.y != 0U) ? transposed(overlap.y, lane) : 0U);
    };
    const uint2 tally = fold(steps, uint2(0U), [&](const uint batch, const uint2 held) {
        const uint2 found = crossing(batch);
        return held + uint2(found.x, metal::popcount(found.y));
    });
    const uint offset = row.references + metal::simd_sum(tally.x) + metal::simd_prefix_exclusive_sum(tally.y);
    const uint end = fold(steps, offset, [&](const uint batch, const uint slot) {
        const uint members = crossing(batch).y;
        return fold(Steps<simd_lanes>(uint(metal::popcount(members))), uint2(members, slot), [&](const uint, const uint2 held) {
            const uint2 tile = first + uint2(lane, 0U);
            const vector_tile_reference own = occupancy.reference(row_shapes[row.first + batch * simd_lanes + metal::ctz(held.x)], tile);
            const uint over = shapes[own.shape].over;
            const bool inked = occupancy.inked(own) || (over != vector_none && occupancy.inked(occupancy.reference(over, tile)));
            const uint at = occupancy.covering(own) ? offset : held.y;
            inked ? void(references[at] = own) : void();
            return uint2(held.x & (held.x - 1U), at + uint(inked));
        }).y;
    });
    lane < width ? void(bins[group.y * grid.x + first.x + lane] = {offset, end - offset}) : void();
}
