#include <metal_stdlib>

#include "graphics/shading/fields/paths.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void nearest_probe(
    device field_nearest* output [[buffer(0)]], const device packed_float3* points [[buffer(1)]], const device field_tree* tree [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const Path_tree paths{tree};
    const float3 point(points[index]);
    output[index] = paths.answer(point, paths.nearest(point, Path_search{}, Path_place::beyond(INFINITY)));
}
