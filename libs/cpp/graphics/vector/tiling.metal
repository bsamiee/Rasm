#include <metal_stdlib>

#include "graphics/vector/vector.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(32, 1, 1)]] void vector_tile_bins(constant vector_tile_uniforms& uniforms [[buffer(0)]],
    const device vector_tile_range* const ranges [[buffer(1)]],
    device vector_tile_bin* const bins [[buffer(2)]],
    device uint* const indices [[buffer(3)]],
    const uint2 tile [[threadgroup_position_in_grid]],
    const uint2 grid [[threadgroups_per_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    const auto contribution = [&](const uint index) __attribute__((always_inline)) {
        const vector_tile_range range = ranges[index];
        const uint2 offset = metal::subsat(tile, range.first);
        const bool2 inside = tile >= range.first && offset < range.extent;
        const uint2 before = metal::min(offset, range.extent);
        return uint2(before.y * range.extent.x + (inside.y ? before.x : 0U), uint(metal::all(inside)));
    };
    const auto tally = [&](const auto& self, const uint2 sum, const uint index) -> uint2 { return index < uniforms.primitive_count ? self(self, sum + contribution(index), index + lanes) : sum; };
    const uint2 first = lane < uniforms.primitive_count ? contribution(lane) : uint2(0U);
    const uint2 bin = metal::simd_sum(tally(tally, first, lane + lanes));
    const vector_tile_bin entry{bin.x, bin.y};
    static_cast<void>(metal::simd_is_first() ? (bins[tile.y * grid.x + tile.x] = entry) : entry);

    const uint end = bin.x + bin.y;
    const auto write = [&](const auto& self, const uint slot, const uint index) -> uint {
        const uint included = index == lane ? first.y : index < uniforms.primitive_count ? contribution(index).y : 0U;
        const uint rank = metal::simd_prefix_exclusive_sum(included);
        const uint next = slot + metal::simd_sum(included);
        static_cast<void>(included != 0U ? (indices[slot + rank] = index) : index);
        return next < end ? self(self, next, index + lanes) : next;
    };
    static_cast<void>(bin.y != 0U ? write(write, bin.x, lane) : bin.x);
}
