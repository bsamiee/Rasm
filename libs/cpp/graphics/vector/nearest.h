#pragma once

#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/vectors.h"
#include "paths.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_nearest_request {
    metal_packed_float3x2 frame MEANING("Points asked about to pixels of the traced arcs. A grid takes its place alone, in whole pixels");
    float reach MEANING("Pixels at which a distance ends");
    uint32_t shape_count MEANING("Shapes the arcs belong to, numbered from the lowest");
    uint32_t merged MEANING("1 where an edge buried in another of the shapes does not count, 0 where every shape keeps its own edge");
    uint32_t hit_count MEANING("Rows written for each point, from the topmost shape down. source holds the shape, field_none past the last");
} vector_nearest_request;

typedef struct vector_distance_atlas {
    simd_uint2 tile MEANING("Texels of one tile, which holds one outline with y up");
    uint32_t columns;
    float reach MEANING("Texels from an edge at which distance ends");
} vector_distance_atlas;

static_assert(sizeof(vector_distance_atlas) == 16U && alignof(vector_distance_atlas) == 8U);
static_assert(sizeof(vector_nearest_request) == 40U && alignof(vector_nearest_request) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Bytes of the tree over traced arcs, 0 where they need more than field_tree_leaf_limit leaves") size_t
    vector_outline_tree_size(const vector_arc* _Nullable arcs, uint32_t arc_count);

[[gnu::nothrow]] MEANING("Writes the tree vector_outline_edges reads and the one it cuts, whose bytes begin alike") void vector_outline_tree_write(
    const vector_arc* _Nullable arcs, uint32_t arc_count, field_tree* _Nonnull tree);

#ifdef __cplusplus
}
#endif
#endif
