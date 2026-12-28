#include "graphics/scheduling/ordering.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "neighbors.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_neighbors_cells(device uint2* const pairs [[buffer(0)]],
    const device float* const points [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant neighbor_grid& grid [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const Neighbor_cells cells{grid};
    const auto placed = [&] {
        const device float* const at = points + ulong(index) * grid.stride;
        const float3 point(at[0], at[1], grid.stride > 2U ? at[2] : 0.0F);
        return uint2(present(point) ? cells.bucket(cells.at(point)) : cells.bucket(cells.last()) + 1U, index);
    };
    index < count ? void(pairs[index] = placed()) : void();
}

// --- [LEVELS]

[[kernel]] void neighbor_grid_count(
    const device float* points [[buffer(0)]], device metal::atomic_uint* counts [[buffer(1)]], device uint2* slots [[buffer(2)]], constant neighbor_grid& grid [[buffer(3)]]) {
    const uint index = grid_index().x;
    const Neighbor_cells cells{grid};
    const device float* const at = points + ulong(index) * grid.stride;
    const float3 point(at[0], at[1], grid.stride > 2U ? at[2] : 0.0F);
    const uint bucket = present(point) ? cells.bucket(cells.at(point)) : cells.bucket(cells.last()) + 1U;
    slots[index] = uint2(bucket, metal::atomic_fetch_add_explicit(counts + bucket, 1U, metal::memory_order_relaxed));
}

[[kernel]] void neighbor_grid_scatter(const device uint* offsets [[buffer(0)]], const device uint2* slots [[buffer(1)]], device uint* ordered [[buffer(2)]]) {
    const uint index = grid_index().x;
    ordered[offsets[slots[index].x] + slots[index].y] = index;
}

[[kernel]] void prefix_reduce(const device uint4* counts [[buffer(0)]], device uint* totals [[buffer(1)]], const uint width [[threads_per_threadgroup]]) {
    const uint index = grid_index().x;
    const uint4 own = counts[index];
    const uint total = metal::simd_sum((own.x + own.y) + (own.z + own.w));
    metal::simd_is_first() ? void(totals[index / width] = total) : void();
}

[[kernel]] void prefix_scan(device uint4* counts [[buffer(0)]], const device uint* carries [[buffer(1)]], const uint width [[threads_per_threadgroup]]) {
    const uint index = grid_index().x;
    const uint4 own = counts[index];
    const uint3 within(own.x, own.x + own.y, own.x + own.y + own.z);
    counts[index] = carries[index / width] + metal::simd_prefix_exclusive_sum(within.z + own.w) + uint4(0U, within);
}
