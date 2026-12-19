#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/primitives.h"

uint2 dispatch_thread [[thread_position_in_grid]];

#ifdef IMAGING_REGIONS
constant metal_grid_origin* constant dispatch_origin [[buffer(1)]];
#endif

static inline auto grid_position(const metal_grid_origin origin) -> uint2 { return dispatch_thread + uint2(origin.x, origin.y); }

static inline auto grid_position() -> uint2 {
#ifdef IMAGING_REGIONS
    return grid_position(*dispatch_origin);
#else
    return dispatch_thread;
#endif
}

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_grid(const uint2 extent, const State initial, const Step step) -> State {
    return fold(0U, extent.y, 1U, initial, [&](const uint row, const State prior) {
        return fold(0U, extent.x, 1U, prior, [&](const uint column, const State held) { return step(uint2(column, row), held); });
    });
}

#endif
