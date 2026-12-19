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

#endif
