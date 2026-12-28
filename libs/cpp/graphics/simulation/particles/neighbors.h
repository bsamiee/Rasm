#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { neighbor_grid_most_in_row = 128 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct neighbor_grid {
    packed_float3 lower PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "First corner of the grid. Points beyond it join the nearest cell");
    float reach PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Side of a cell, the farthest two neighbors can be apart");
    uint32_t cells MEANING("Cells along each axis, one deep for a plane")[3];
    uint32_t stride MEANING("Floats from one point to the next. Nonfinite points follow the last cell in the order");
} neighbor_grid;

typedef struct simulation_neighbors {
    neighbor_grid grid;
    uint32_t capacity MEANING("Most points");
} simulation_neighbors;

typedef enum __attribute__((enum_extensibility(closed))) simulation_neighbors_role : uint32_t {
    simulation_neighbors_role_count MEANING("How many points there are, where the GPU counted them. Without it the capacity holds"),
    simulation_neighbors_role_points MEANING("Points in the unit of the grid, one at each stride"),
    simulation_neighbors_role_starts MEANING("Place of the first point of each cell in the order, and one more that ends the last cell"),
    simulation_neighbors_role_order MEANING("Pairs of a cell and a point by cell, those of one cell in the order of the points")
} simulation_neighbors_role;

static_assert(sizeof(simulation_neighbors) == 36U && alignof(simulation_neighbors) == 4U);
static_assert(sizeof(neighbor_grid) == 32U && alignof(neighbor_grid) == 4U && __builtin_offsetof(neighbor_grid, cells) == 16U);

#ifdef __METAL_VERSION__

struct Neighbor_cells {
    neighbor_grid grid;

    auto last() const -> uint3 { return uint3(grid.cells[0], grid.cells[1], grid.cells[2]) - 1U; }

    auto at(const float3 point) const -> uint3 {
        const float3 place = (point - float3(grid.lower)) / grid.reach;
        return uint3(metal::clamp(metal::select(float3(0.0F), place, metal::isfinite(place)), 0.0F, float3(last())));
    }

    auto bucket(const uint3 cell) const -> uint { return cell.x + grid.cells[0] * (cell.y + grid.cells[1] * cell.z); }

    template <typename State, typename Step>
    auto rows(const device uint* const offsets, const float3 point, const State initial, const Step step) const -> State {
        const uint3 cell = at(point);
        const uint3 low = metal::subsat(cell, uint3(1U));
        const uint3 high = metal::min(cell + 1U, last());
        const uint2 span = high.yz - low.yz + 1U;
        return fold(Steps<9U>(span.x * span.y), initial, [&](const uint row, const State held) {
            const uint first = bucket(low + uint3(0U, row % span.x, row / span.x));
            return step(row, offsets[first], offsets[first + high.x - low.x + 1U], held);
        });
    }

    template <typename State, typename Step>
    auto sampled(const device uint* const offsets, const float3 point, const uint draw, const State initial, const Step step) const -> State {
        return rows(offsets, point, initial, [&](const uint row, const uint start, const uint end, const State held) {
            const uint count = metal::subsat(end, start);
            const uint width = count / neighbor_grid_most_in_row;
            const uint extra = count % neighbor_grid_most_in_row;
            const uint seed = branch(draw, row);
            return fold(Steps<neighbor_grid_most_in_row>(metal::min(count, uint(neighbor_grid_most_in_row))), held, [&](const uint at, const State seen) {
                const uint first = start + at * width + metal::min(at, extra);
                const uint span = width + uint(at < extra);
                const uint chosen = span > 1U ? branch(seed, at) % span : 0U;
                return step(first + chosen, float(span), seen);
            });
        });
    }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that sort points into the cells of a grid, for Neighbor_cells to read") size_t simulation_neighbors_plan(
    const simulation_neighbors* neighbors, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
