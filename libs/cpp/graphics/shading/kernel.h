#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { grid_origin_slot = 30, grid_longest_side = 16384 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_grid_origin {
    uint32_t x;
    uint32_t y;
} metal_grid_origin;

static_assert(sizeof(metal_grid_origin) == 8U && alignof(metal_grid_origin) == 4U);

#ifdef __METAL_VERSION__

uint3 grid_thread [[thread_position_in_grid]];
constant metal::packed_uint3* constant grid_origin [[buffer(grid_origin_slot)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto grid_index() -> uint3 { return grid_thread + uint3(*grid_origin); }

static inline auto grid_position() -> uint2 { return grid_index().xy; }

static inline auto grid_group(const uint2 group, const uint2 group_size) -> uint2 { return group + uint3(*grid_origin).xy / group_size; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#define INSTANTIATE(name, stage, form, ...) template [[host_name(name)]] [[stage]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

#endif
