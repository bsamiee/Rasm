#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "properties.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_surface_tile_slope = sizeof(shading_surface_properties) / sizeof(float), shading_surface_tile_lanes = shading_surface_tile_slope + 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shading_surface_tile {
    packed_float2 origin MEANING("Place of its first corner on the surface it lies on, right and down");
    packed_float2 extent MEANING("Size of one repeat, in the lengths of that surface");
    uint32_t columns MEANING("Cells from the left edge to the right");
    uint32_t rows MEANING("Cells from the top to the bottom");
    uint32_t lanes
        MEANING("Lanes that vary. Their numbers follow the record, 32 bits each: the place of a float in shading_surface_properties, then shading_surface_tile_slope for the rise to the right and one "
                "more for the rise down. A lane numbered shading_surface_tile_lanes leaves the given surface unchanged. The cells follow, row by row, a half for each lane");
    float steepest PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Greatest rise in the tile, by which a host knows how far a clear body bends the view before it draws");
} shading_surface_tile;

static_assert(sizeof(shading_surface_tile) == 32U && alignof(shading_surface_tile) == 4U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Tiled_surface {
    shading_surface_properties surface;
    float2 slope;
};

static_assert(__builtin_offsetof(Tiled_surface, slope) == shading_surface_tile_slope * sizeof(float));

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Surface at a place, every lane the tile leaves out as it was given") [[gnu::always_inline]] static inline auto tiled(
    const thread shading_surface_properties& surface, const device shading_surface_tile* const tile, const float2 place) -> Tiled_surface {
    Tiled_surface made{surface, float2(0.0F)};
    thread auto* const values = reinterpret_cast<thread float*>(&made);
    const device auto* const numbers = reinterpret_cast<const device uint*>(tile + 1);
    const device auto* const cells = reinterpret_cast<const device half*>(numbers + tile->lanes);
    const uint2 grid(tile->columns, tile->rows);
    const float2 at = metal::fract((place - float2(tile->origin)) / float2(tile->extent)) * float2(grid) + float2(grid) - 0.5F;
    const uint2 cell = uint2(at);
    const uint2 low = metal::select(cell, cell - grid, cell >= grid);
    const uint2 high = metal::select(low + 1U, uint2(0U), low + 1U == grid);
    const float2 share = metal::fract(at);
    const float2 rest = 1.0F - share;
    const uint4 corners = tile->lanes * (uint4(low.yy, high.yy) * grid.x + uint4(low.x, high.x, low.x, high.x));
    const float4 weights = float4(rest.x, share.x, rest.x, share.x) * float4(rest.yy, share.yy);
    each(Steps<shading_surface_tile_lanes>(tile->lanes), [&](const uint lane) {
        const uint number = numbers[lane];
        const uint target = metal::min(number, uint(shading_surface_tile_lanes) - 1U);
        const auto read = [&](const uint corner) { return cells[corner + lane]; };
        values[target] = number == target ? metal::dot(weights, float4(half4(read(corners.x), read(corners.y), read(corners.z), read(corners.w)))) : values[target];
    });
    return made;
}

#endif
