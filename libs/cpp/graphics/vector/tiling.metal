#include <metal_stdlib>

#include "graphics/vector/vector.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint tile_group_width = metal::numeric_limits<metal::simd_vote::vote_t>::digits;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto tile_interval(const vector_tile_range range, const uint2 first, const uint width) -> uint3 {
    const uint2 before = metal::min(metal::subsat(first, range.first), range.extent);
    const bool in_row = first.y >= range.first.y && before.y < range.extent.y;
    const uint prefix = before.y * range.extent.x + (in_row ? before.x : 0U);
    const uint2 interval = metal::min(metal::subsat(range.first.x + uint2(0U, range.extent.x), first.x), width);
    return uint3(prefix, in_row ? interval : uint2(0U));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void vector_tile_bins(constant vector_tile_uniforms& uniforms [[buffer(0)]],
    const device vector_tile_range* const ranges [[buffer(1)]],
    device vector_tile_bin* const bins [[buffer(2)]],
    device uint* const indices [[buffer(3)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 groups [[threadgroups_per_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    const uint columns = vector_tile_grid(uniforms).x;
    const uint span = 1U + (columns - 1U) / groups.x;
    const uint2 first = uint2(group.x * span, group.y);
    const uint width = metal::min(span, metal::subsat(columns, first.x));
    const uint primitive_count = uniforms.primitive_count;
    const uint batches = primitive_count / lanes + uint(primitive_count % lanes != 0U);
    const uint bin_base = first.y * columns + first.x;
    const auto interval = [&](const uint index) __attribute__((always_inline)) { return index < primitive_count ? tile_interval(ranges[index], first, width) : uint3(0U); };
    threadgroup metal::atomic_uint deltas[tile_group_width];
    const auto clear = [&]() __attribute__((always_inline)) {
        metal::atomic_store_explicit(deltas + lane, 0U, metal::memory_order_relaxed);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return uint2(0U);
    };
    const bool shared_span = width > 1U;
    const uint2 tally = fold(0U, batches, 1U, shared_span ? clear() : uint2(0U), [&](const uint batch, const uint2 sum) {
        const uint3 range = interval(batch * lanes + lane);
        const bool included = range.y < range.z;
        const auto add_interval = [&]() __attribute__((always_inline)) {
            metal::atomic_fetch_add_explicit(deltas + range.y, 1U, metal::memory_order_relaxed);
            return range.z < width ? metal::atomic_fetch_sub_explicit(deltas + range.z, 1U, metal::memory_order_relaxed) : 0U;
        };
        static_cast<void>(shared_span && included ? add_interval() : 0U);
        return sum + uint2(range.x, uint(included));
    });
    const uint2 bin = metal::simd_sum(tally);
    const auto write_tile = [&]() __attribute__((always_inline)) {
        const vector_tile_bin entry{bin.x, bin.y};
        static_cast<void>(metal::simd_is_first() ? (bins[bin_base] = entry) : entry);
        return fold(
            0U,
            batches,
            1U,
            bin.x,
            [&](const uint batch, const uint slot) __attribute__((always_inline)) {
                const uint index = batch * lanes + lane;
                const uint3 range = interval(index);
                const uint included = uint(range.y < range.z);
                const uint rank = metal::simd_prefix_exclusive_sum(included);
                static_cast<void>(included != 0U ? (indices[slot + rank] = index) : index);
                return slot + metal::simd_sum(included);
            },
            [end = bin.x + bin.y](const uint slot) { return slot < end; });
    };
    const auto write_span = [&]() __attribute__((always_inline)) {
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const uint area = metal::simd_prefix_inclusive_sum(metal::atomic_load_explicit(deltas + lane, metal::memory_order_relaxed));
        const uint offset = bin.x + metal::simd_prefix_exclusive_sum(area);
        const vector_tile_bin entry{offset, area};
        static_cast<void>(lane < width ? (bins[bin_base + lane] = entry) : entry);
        return fold(0U, bin.y != 0U ? batches : 0U, 1U, offset, [&](const uint batch, const uint first_slot) {
            const uint2 coverage = interval(batch * lanes + lane).yz;
            const auto pending = static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(coverage.x < coverage.y));
            const auto scattered = fold(
                0U,
                lanes,
                1U,
                metal::vec<metal::simd_vote::vote_t, 2>(first_slot, pending),
                [&](const uint, const auto held) __attribute__((always_inline)) {
                    const uint slot = uint(held.x);
                    const ushort source = ushort(metal::ctz(held.y));
                    const uint2 covered = metal::simd_shuffle(coverage, source);
                    const uint index = batch * lanes + source;
                    const bool included = lane >= covered.x && lane < covered.y;
                    static_cast<void>(included ? (indices[slot] = index) : index);
                    return metal::vec<metal::simd_vote::vote_t, 2>(slot + uint(included), held.y & (held.y - 1U));
                },
                [](const auto held) { return held.y != 0U; });
            return uint(scattered.x);
        });
    };
    static_cast<void>(shared_span ? write_span() : width == 1U ? write_tile() : 0U);
}
