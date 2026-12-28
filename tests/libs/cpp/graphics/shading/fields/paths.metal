#include <metal_stdlib>

#include "graphics/shading/fields/paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Block {
    const device uchar* first;

    auto rows(const field_waypoint_rows) const -> const device uchar* { return first; }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void nearest_probe(device field_nearest* output [[buffer(0)]],
    const device field_tree* tree [[buffer(1)]],
    const device packed_float3* points [[buffer(2)]],
    constant packed_float2& search [[buffer(3)]],
    uint index [[thread_position_in_grid]]) {
    const Path_tree paths{tree};
    const float3 point(points[index]);
    output[index] = paths.answer(point, paths.nearest(point, Path_search{search.x, search.y, float3(0.0F)}, Path_place::beyond(search.x)));
}

[[kernel]] void stroke_probe(device packed_float4* output [[buffer(0)]],
    const device uchar* tree [[buffer(1)]],
    const device packed_float3* points [[buffer(2)]],
    constant packed_float2& period [[buffer(3)]],
    constant field_stroke_reading& reading [[buffer(4)]],
    uint index [[thread_position_in_grid]]) {
    const field_stroke stroke{{}, 1.0F, INFINITY, 0.5F, period, reading, 0U, 0U};
    output[index] = packed_float4(stroke(Field_site({float3(points[index]), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)}), Block{tree}).value);
}
