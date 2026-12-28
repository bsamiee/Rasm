#pragma once

#include <stddef.h>
#include <stdint.h>

#include "drawings.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "paths.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_area {
    packed_float2 middle MEANING("Center of the area");
    packed_float2 along MEANING("Unit direction in which it spreads farthest, 1, 0 where it spreads alike in all");
    packed_float2 size MEANING("Length and width of the rectangle with the same spread");
    float covered MEANING("Square units of the paths, holes left out. 0 for a path that encloses nothing");
} vector_area;

static_assert(sizeof(vector_area) == 28U && alignof(vector_area) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Writes the edges of the area each path encloses as a field_tree and returns the bytes that takes, in the units of the paths. Edges buried in the area of their own path "
                         "are left out, holes count as outside, and source is the path. Paths may touch, but an edge in the area of another path stays. An edge leaves its curve by flatness at "
                         "most, 0 for the finest a tree holds. areas receives a row for each path") size_t
    vector_paths_areas(const vector_paths* paths, vector_fill_rule rule, float flatness, vector_area* _Nullable areas, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
