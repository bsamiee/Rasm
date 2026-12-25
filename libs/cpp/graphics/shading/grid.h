#pragma once

#include "primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { grid_origin_slot = 30 };

#ifdef __METAL_VERSION__

uint3 grid_thread [[thread_position_in_grid]];
constant metal::packed_uint3* constant grid_origin [[buffer(grid_origin_slot)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto grid_index() -> uint3 { return grid_thread + uint3(*grid_origin); }

static inline auto grid_position() -> uint2 { return grid_index().xy; }

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_grid(const uint2 extent, const State initial, const Step step) -> State {
    return fold(0U, extent.y, 1U, initial, [&](const uint row, const State prior) {
        return fold(0U, extent.x, 1U, prior, [&](const uint column, const State held) { return step(uint2(column, row), held); });
    });
}

#endif
