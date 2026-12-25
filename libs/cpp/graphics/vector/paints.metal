#include <metal_stdlib>

#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_paint_colors(constant vector_view& view [[buffer(0)]],
    const device vector_paint* const paints [[buffer(7)]],
    const device vector_stop* const stops [[buffer(8)]],
    const device vector_mesh_point* const points [[buffer(9)]],
    device packed_float4* const hulls [[buffer(10)]],
    device vector_stop* const mixed_stops [[buffer(11)]],
    device vector_mesh_point* const mixed_points [[buffer(12)]],
    const uint index [[thread_position_in_grid]]) {
    const vector_paint paint = paints[index];
    const Paint_blend blend{view.encoding, paint.interpolation};
    const auto entered = [&](const packed_float4 color) { return packed_float4(blend.entered(float4(color))); };
    const bool ramp = paint.kind == vector_paint_kind_linear || paint.kind == vector_paint_kind_radial || paint.kind == vector_paint_kind_conic;
    each(Steps<vector_stop_limit>(ramp ? paint.count : 0U), [&](const uint step) {
        const vector_stop stop = stops[paint.first + step];
        mixed_stops[paint.first + step] = {entered(stop.color), stop.position};
    });
    const bool mesh = paint.kind == vector_paint_kind_mesh;
    each(Steps<vector_mesh_point_limit>(mesh ? paint.count : 0U), [&](const uint step) {
        const vector_mesh_point point = points[paint.first + step];
        mixed_points[paint.first + step] = {point.position, point.leading, point.top, point.trailing, point.bottom, entered(point.color)};
    });
    const uint2 patches = mesh_patches(paint);
    each(Steps<vector_patch_limit>(mesh ? patches.x * patches.y : 0U), [&](const uint step) {
        const uint2 cell(step % patches.x, step / patches.x);
        hulls[paint.first + cell.y * paint.columns + cell.x] = packed_float4(mesh_patch(paint, points, cell).hull());
    });
}
