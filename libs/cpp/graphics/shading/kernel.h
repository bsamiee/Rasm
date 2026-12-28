#pragma once

// --- [VALUES] --------------------------------------------------------------------------

enum { grid_origin_slot = 30, grid_longest_side = 16384 };

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "primitives.h"

uint3 grid_thread [[thread_position_in_grid]];
constant metal::packed_uint3* constant grid_origin [[buffer(grid_origin_slot)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto grid_index() -> uint3 { return grid_thread + uint3(*grid_origin); }

static inline auto grid_position() -> uint2 { return grid_index().xy; }

static inline auto grid_group(const uint2 group, const uint2 group_size) -> uint2 { return group + uint3(*grid_origin).xy / group_size; }

template <uint Most = grid_longest_side, typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_grid(const uint2 extent, const State initial, const Step step) -> State {
    return fold(Steps<Most>(extent.y), initial, [&](const uint row, const State prior) {
        return fold(Steps<Most>(extent.x), prior, [&](const uint column, const State held) { return step(uint2(column, row), held); });
    });
}

#endif
