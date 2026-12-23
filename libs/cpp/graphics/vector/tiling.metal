#include <metal_stdlib>

#include "graphics/vector/vector.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_strip_overlap {
    uint preceding;
    uint2 columns;

    auto present() const -> bool { return columns.x < columns.y; }
};

struct Tile_strip_tally {
    uint preceding;
    uint count;
    uint2 batches;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto partition(const uint size, const uint parts, const uint index) -> uint2 {
    const uint width = size / parts;
    const uint extra = size % parts;
    return uint2(index * width + metal::min(index, extra), width + uint(index < extra));
}

auto tile_overlap(const vector_tile_range range, const uint2 first, const uint width) -> Tile_strip_overlap {
    const uint rows = metal::min(metal::subsat(first.y, range.first.y), range.extent.y);
    const uint preceding = rows * range.extent.x;
    const auto intersect = [&] {
        const uint before = metal::min(metal::subsat(first.x, range.first.x), range.extent.x);
        const uint start = metal::min(metal::subsat(range.first.x, first.x), width);
        return Tile_strip_overlap{preceding + before, uint2(start, start + metal::min(range.extent.x - before, width - start))};
    };
    return first.y >= range.first.y && rows < range.extent.y ? intersect() : Tile_strip_overlap{preceding, uint2(0U)};
}

template <uint Stride>
[[gnu::always_inline]] auto transpose_word(const uint row, const uint lane) -> uint {
    constexpr uint low = ~0U / (1U + (1U << Stride));
    const uint peer = metal::simd_shuffle_xor(row, ushort(Stride));
    const uint exchanged = (lane & Stride) == 0U ? (row & low) | ((peer & low) << Stride) : (row & ~low) | ((peer & ~low) >> Stride);
    return transpose_word<Stride / 2U>(exchanged, lane);
}

template <>
[[gnu::always_inline]] auto transpose_word<0U>(const uint row, const uint) -> uint {
    return row;
}

[[gnu::always_inline]] auto tile_members(const uint2 columns, const uint lane, const uint simd_width, const bool complete) -> uint {
    constexpr uint word_bits = metal::numeric_limits<uint>::digits;
    const bool present = columns.x < columns.y;
    const uint2 common = metal::simd_max(present ? columns : uint2(0U));
    const auto exchange = [&] {
        const uint bit = present ? 1U << lane : 0U;
        const auto uniform = [&] { return metal::simd_or(bit) & (lane >= common.x && lane < common.y ? ~0U : 0U); };
        const auto transpose = [&] {
            const auto lower = [](const uint column_end) { return column_end != 0U ? ~0U >> (word_bits - column_end) : 0U; };
            return transpose_word<word_bits / 2U>(lower(columns.y) ^ lower(columns.x), lane);
        };
        const auto gather = [&] {
            struct Votes {
                metal::simd_vote::vote_t pending;
                uint members;
            };
            const auto active = metal::extract_bits(static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(present)), 0U, simd_width);
            return fold(0U, uint(metal::popcount(active)), 1U, Votes{active, 0U}, [&](const uint, const Votes held) {
                const uint3 source = metal::simd_broadcast(uint3(columns, bit), ushort(metal::ctz(held.pending)));
                const uint covers = lane >= source.x && lane < source.y ? source.z : 0U;
                return Votes{held.pending & (held.pending - 1U), held.members | covers};
            }).members;
        };
        return metal::simd_all(!present || metal::all(columns == common)) ? uniform() : complete ? transpose() : gather();
    };
    return common.x < common.y ? exchange() : 0U;
}

[[gnu::always_inline]] auto bin_strip(const device vector_tile_range* const ranges,
    device vector_tile_bin* const bins,
    device uint* const indices,
    const uint2 first,
    const uint width,
    const uint primitive_count,
    const uint lane,
    const uint batch_size,
    const uint simd_width,
    const bool complete) -> void {
    const uint batches = primitive_count / batch_size + uint(primitive_count % batch_size != 0U);
    const auto overlap = [&](const uint batch) {
        const uint base = batch * batch_size;
        return lane < batch_size && lane < primitive_count - base ? tile_overlap(ranges[base + lane], first, width) : Tile_strip_overlap{0U, uint2(0U)};
    };
    const auto tally = [&](const bool count_columns) {
        const auto partial = fold(0U, batches, 1U, Tile_strip_tally{0U, 0U, uint2(batches, 0U)}, [&](const uint batch, const Tile_strip_tally held) {
            const auto range = overlap(batch);
            const uint count = count_columns ? metal::popcount(tile_members(range.columns, lane, simd_width, complete)) : 0U;
            return Tile_strip_tally{held.preceding + range.preceding, held.count + count, range.present() ? uint2(metal::min(held.batches.x, batch), batch + 1U) : held.batches};
        });
        return Tile_strip_tally{metal::simd_sum(partial.preceding), partial.count, uint2(metal::simd_min(partial.batches.x), metal::simd_max(partial.batches.y))};
    };
    const auto single_column = [&] {
        const auto total = metal::all(first == 0U) ? Tile_strip_tally{0U, 0U, uint2(0U, batches)} : tally(false);
        const uint end = fold(total.batches.x, total.batches.y, 1U, total.preceding, [&](const uint batch, const uint slot) {
            const uint member = uint(overlap(batch).present());
            const uint rank = metal::simd_prefix_exclusive_sum(member);
            const uint count = metal::simd_sum(member);
            each(rank, rank + member, 1U, [&](const uint index) { indices[slot + index] = batch * batch_size + lane; });
            return slot + count;
        });
        return vector_tile_bin{total.preceding, end - total.preceding};
    };
    const auto across_columns = [&] {
        const auto total = tally(true);
        const uint offset = total.preceding + metal::simd_prefix_exclusive_sum(total.count);
        fold(total.batches.x, total.batches.y, 1U, offset, [&](const uint batch, const uint slot) {
            const uint members = tile_members(overlap(batch).columns, lane, simd_width, complete);
            const uint count = metal::popcount(members);
            fold(0U, count, 1U, members, [&](const uint rank, const uint pending) {
                indices[slot + rank] = batch * batch_size + metal::ctz(pending);
                return pending & (pending - 1U);
            });
            return slot + count;
        });
        return vector_tile_bin{offset, total.count};
    };
    const auto bin = width == 1U ? single_column() : across_columns();
    each(lane, width, width, [&](const uint column) { bins[column] = bin; });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_tile_bins(constant vector_tile_uniforms& uniforms [[buffer(0)]],
    const device vector_tile_range* const ranges [[buffer(1)]],
    device vector_tile_bin* const bins [[buffer(2)]],
    device uint* const indices [[buffer(3)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 groups [[threadgroups_per_grid]],
    const uint simdgroup [[simdgroup_index_in_threadgroup]],
    const uint simdgroups [[simdgroups_per_threadgroup]],
    const uint simd_width [[threads_per_simdgroup]]) {
    const uint2 grid = vector_tile_grid(uniforms);
    const uint2 span = partition(grid.x, groups.x, group.x);
    const uint2 strip = partition(group.y < grid.y ? span.y : 0U, simdgroups, simdgroup);
    const uint lane = metal::simd_prefix_exclusive_sum(1U);
    const uint lanes = metal::simd_sum(1U);
    constexpr uint word_bits = metal::numeric_limits<uint>::digits;
    const uint batch_size = metal::min(lanes, word_bits);
    const bool complete = lanes == word_bits && simd_width == word_bits;
    each(0U, strip.y, batch_size, [&](const uint offset) {
        const uint2 tile = uint2(span.x + strip.x + offset, group.y);
        bin_strip(ranges, bins + size_t(tile.y) * grid.x + tile.x, indices, tile, metal::min(batch_size, strip.y - offset), uniforms.primitive_count, lane, batch_size, simd_width, complete);
    });
}
