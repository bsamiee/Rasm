#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/pixel_format.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_grid_origin_slot = 30, shading_grid_common_side = 16384, shading_grid_longest_side = imaging_pixel_maximum_texture_side };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shading_kernel_origin {
    uint32_t x MEANING("Columns from the left edge of the grid");
    uint32_t y MEANING("Rows from the top edge of the grid");
} shading_kernel_origin;

static_assert(sizeof(shading_kernel_origin) == 8U && alignof(shading_kernel_origin) == 4U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

uint3 grid_thread [[thread_position_in_grid]];
constant metal::packed_uint3* constant grid_origin [[buffer(shading_grid_origin_slot)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto grid_index() -> uint3 { return grid_thread + uint3(*grid_origin); }

static inline auto grid_position() -> uint2 { return grid_index().xy; }

static inline auto grid_group(const uint2 group, const uint2 group_size) -> uint2 { return group + uint3(*grid_origin).xy / group_size; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

#define INSTANTIATE(name, stage, form, ...) template [[host_name(name)]] [[stage]] decltype(form<__VA_ARGS__>) form<__VA_ARGS__>

#endif
