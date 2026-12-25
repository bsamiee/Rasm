#include <metal_stdlib>

#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_paint_colors(constant vector_view& view [[buffer(0)]],
    const device vector_paint* const paints [[buffer(7)]],
    const device vector_stop* const stops [[buffer(8)]],
    const device vector_mesh_point* const points [[buffer(9)]],
    device packed_float4* const hulls [[buffer(10)]],
    device vector_ramp_stop* const mixed_stops [[buffer(11)]],
    device vector_mesh_point* const mixed_points [[buffer(12)]],
    const uint index [[thread_position_in_grid]]) {
    const vector_paint paint = paints[index];
    const Paint_blend blend{view.encoding, paint.interpolation};
    const auto entered = [&](const packed_float4 color) { return packed_float4(blend.entered(float4(color))); };
    const bool ramp = paint.kind == vector_paint_kind_linear || paint.kind == vector_paint_kind_radial || paint.kind == vector_paint_kind_conic;
    fold(Steps<vector_stop_limit>(ramp ? paint.count : 0U), float4(0.0F), [&](const uint step, const float4 held) {
        const vector_stop stop = stops[paint.first + step];
        device vector_ramp_stop* const mixed = mixed_stops + paint.first + step;
        const float4 color(entered(stop.color));
        const float4 before = step > 0U ? held + (stop.position - mixed[-1].position) * blend.between(float4(mixed[-1].color), color, 0.5F) : held;
        *mixed = {packed_float4(color), packed_float4(before), stop.position};
        return before;
    });
    const bool mesh = paint.kind == vector_paint_kind_mesh;
    each(Steps<vector_mesh_point_limit>(mesh ? paint.count : 0U), [&](const uint step) {
        const vector_mesh_point point = points[paint.first + step];
        mixed_points[paint.first + step] = {point.position, point.leading, point.top, point.trailing, point.bottom, entered(point.color)};
    });
    const uint2 patches = mesh_patches(paint);
    const Hull_levels levels = Hull_levels::of(mesh ? metal::min(patches.x * patches.y, uint(vector_patch_limit)) : 0U);
    device packed_float4* const own = hulls + uint(vector_hulls_a_point) * paint.first;
    each(Steps<vector_patch_limit>(levels.counts[0]), [&](const uint step) { own[step] = packed_float4(mesh_patch(paint, points, uint2(step % patches.x, step / patches.x)).hull()); });
    each(Steps<2U>(), [&](const uint below) {
        constexpr uint children = vector_hull_children;
        const device packed_float4* const held = own + levels.starts[below];
        each(Steps<vector_patch_limit / children>(levels.counts[below + 1U]), [&](const uint node) {
            own[levels.starts[below + 1U] + node] = packed_float4(
                fold(Steps<children>(levels.counts[below] - children * node), float4(float2(INFINITY), float2(-INFINITY)), [&](const uint child, const float4 box) {
                    const float4 part(held[children * node + child]);
                    return float4(metal::min(box.xy, part.xy), metal::max(box.zw, part.zw));
                }));
        });
    });
}
