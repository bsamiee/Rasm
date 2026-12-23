#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

uint2 dispatch_thread [[thread_position_in_grid]];

#ifdef IMAGING_REGIONS
constant metal_grid_origin* constant dispatch_origin [[buffer(1)]];
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto grid_position(const uint2 local, const metal_grid_origin origin) -> uint2 { return metal::addsat(local, uint2(origin.x, origin.y)); }

static inline auto grid_position(const uint2 local) -> uint2 {
#ifdef IMAGING_REGIONS
    return grid_position(local, *dispatch_origin);
#else
    return local;
#endif
}

static inline auto grid_position(const metal_grid_origin origin) -> uint2 { return grid_position(dispatch_thread, origin); }

static inline auto grid_position() -> uint2 { return grid_position(dispatch_thread); }

static inline auto grid_position(const uint3 local) -> uint3 { return uint3(grid_position(local.xy), local.z); }

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_grid(const uint2 extent, const State initial, const Step step) -> State {
    return fold(0U, extent.y, 1U, initial, [&](const uint row, const State prior) {
        return fold(0U, extent.x, 1U, prior, [&](const uint column, const State held) { return step(uint2(column, row), held); });
    });
}

#endif
