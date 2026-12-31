#include "graphics/scheduling/ordering.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

#include "neighbors.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void simulation_neighbors_cells(
    device uint2* const pairs [[buffer(0)]], const device float* const points [[buffer(1)]], constant uint& count [[buffer(2)]], constant simulation_neighbor_grid& grid [[buffer(3)]]) {
    const uint index = grid_index().x;
    const Neighbor_cells cells{grid};
    const auto placed = [&] {
        const device float* const at = points + ulong(index) * grid.stride;
        const float3 point(at[0], at[1], grid.stride > 2U ? at[2] : 0.0F);
        return uint2(present(point) ? cells.bucket(cells.at(point)) : cells.bucket(cells.last()) + 1U, index);
    };
    index < count ? void(pairs[index] = placed()) : void();
}
