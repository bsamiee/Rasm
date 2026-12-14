#include <metal_stdlib>

#include "simulation/cells.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint... Lane>
static inline auto block_total(const device uint4* const block, metal::integer_sequence<uint, Lane...>) -> uint {
    const uint4 partial = (... + block[Lane]);
    return partial.x + partial.y + partial.z + partial.w;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void cell_sort_count(const device float2* const points [[buffer(0)]],
    device metal::atomic_uint* const counts [[buffer(1)]],
    device uint2* const slots [[buffer(2)]],
    constant float& cell_size [[buffer(3)]],
    constant uint2& grid [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const uint2 cell = cell_at(points[index], cell_size, grid);
    const uint bucket = cell.y * grid.x + cell.x;
    slots[index] = uint2(bucket, metal::atomic_fetch_add_explicit(counts + bucket, 1U, metal::memory_order_relaxed));
}

[[kernel]] void cell_sort_reduce(const device uint4* const counts [[buffer(0)]], device uint* const totals [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    totals[index] = block_total(counts + index * 32U, metal::make_integer_sequence<uint, 32>{});
}

[[kernel]] void cell_sort_scan(device uint4* const counts [[buffer(0)]], const device uint* const carries [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    const uint4 own = counts[index];
    const uint3 within(own.x, own.x + own.y, own.x + own.y + own.z);
    counts[index] = carries[index / 32U] + metal::simd_prefix_exclusive_sum(within.z + own.w) + uint4(0U, within);
}

[[kernel]] void cell_sort_scatter(const device uint* const offsets [[buffer(0)]],
    const device uint2* const slots [[buffer(1)]],
    device uint* const ordered [[buffer(2)]],
    const uint index [[thread_position_in_grid]]) {
    const uint2 slot = slots[index];
    ordered[offsets[slot.x] + slot.y] = index;
}
