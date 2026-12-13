#include <metal_stdlib>

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cell_index(const float2 p, const float cell_size, const uint2 grid) -> uint {
    const float2 local = p / cell_size;
    const float2 coordinate = metal::clamp(metal::select(float2(0.0F), local, metal::isfinite(local)), 0.0F, float2(grid - 1U));
    const uint2 cell = uint2(coordinate);
    return cell.y * grid.x + cell.x;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void cell_sort_clear(device metal::atomic_uint* const counts [[buffer(0)]], const uint index [[thread_position_in_grid]]) {
    metal::atomic_store_explicit(counts + index, 0U, metal::memory_order_relaxed);
}

[[kernel]] void cell_sort_count(const device float2* const points [[buffer(0)]],
    device metal::atomic_uint* const counts [[buffer(1)]],
    device uint* const ranks [[buffer(2)]],
    constant float& cell_size [[buffer(3)]],
    constant uint2& grid [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const uint cell = cell_index(points[index], cell_size, grid);
    ranks[index] = metal::atomic_fetch_add_explicit(counts + cell, 1U, metal::memory_order_relaxed);
}

[[kernel]] void cell_sort_scan(const device uint* const input [[buffer(0)]], device uint* const output [[buffer(1)]], constant uint& span [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    output[index] = input[index] + (index >= span ? input[index - span] : 0U);
}

[[kernel]] void cell_sort_offsets(const device uint* const sums [[buffer(0)]], device uint* const offsets [[buffer(1)]], const uint index [[thread_position_in_grid]]) {
    offsets[index] = index > 0U ? sums[index - 1U] : 0U;
}

[[kernel]] void cell_sort_scatter(const device float2* const points [[buffer(0)]],
    const device uint* const offsets [[buffer(1)]],
    const device uint* const ranks [[buffer(2)]],
    device uint* const ordered [[buffer(3)]],
    constant float& cell_size [[buffer(4)]],
    constant uint2& grid [[buffer(5)]],
    const uint index [[thread_position_in_grid]]) {
    const uint cell = cell_index(points[index], cell_size, grid);
    ordered[offsets[cell] + ranks[index]] = index;
}
