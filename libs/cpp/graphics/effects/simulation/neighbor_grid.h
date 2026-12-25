#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#ifdef __METAL_VERSION__
#include "../../shading/grid.h"
#include "../../shading/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { neighbor_grid_most_in_row = 128 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct neighbor_grid {
    packed_float3 lower PARAMETER("m", -__FLT_MAX__, __FLT_MAX__, "First corner of the grid. Points beyond it join the nearest cell");
    float reach PARAMETER("m", 0.0F, __FLT_MAX__, "Side of a cell, the farthest two neighbors can be apart. A row of 3 cells that holds more than neighbor_grid_most_in_row points is sampled evenly");
    uint32_t cells MEANING("Cells along each axis, one deep for a plane")[3];
    uint32_t stride MEANING("Floats from one point to the next in the buffer that holds them");
} neighbor_grid;

static_assert(sizeof(neighbor_grid) == 32U && alignof(neighbor_grid) == 4U && __builtin_offsetof(neighbor_grid, cells) == 16U);

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    auto around(const device uint* const offsets, const float3 point, const uint draw, const State initial, const Step step) const -> State {
        const uint3 cell = at(point);
        const uint3 low = metal::subsat(cell, uint3(1U));
        const uint3 high = metal::min(cell + 1U, last());
        const uint2 rows = high.yz - low.yz + 1U;
        return fold(Steps<9U>(rows.x * rows.y), initial, [&](const uint row, const State held) {
            const uint first = bucket(low + uint3(0U, row % rows.x, row / rows.x));
            const uint start = offsets[first];
            const uint present = metal::subsat(offsets[first + high.x - low.x + 1U], start);
            const uint stride = metal::max((present + neighbor_grid_most_in_row - 1U) / neighbor_grid_most_in_row, 1U);
            const uint shift = stride > 1U ? branch(draw, row) % stride : 0U;
            const Steps<neighbor_grid_most_in_row> taken((present - shift + stride - 1U) / stride);
            return fold(taken, held, [&](const uint at, const State seen) { return step(start + shift + at * stride, float(stride), seen); });
        });
    }
};

#endif
