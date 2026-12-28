#include <metal_stdlib>

#include "drawings.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "paints.h"
#include "tiles.h"
#include "windows.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_paint_colors(constant vector_view& view [[buffer(0)]],
    const device vector_paint* const paints [[buffer(7)]],
    const device vector_stop* const stops [[buffer(8)]],
    const device vector_mesh_point* const points [[buffer(9)]],
    device packed_float4* const hulls [[buffer(10)]],
    device vector_ramp_stop* const mixed_stops [[buffer(11)]],
    device vector_mesh_point* const mixed_points [[buffer(12)]]) {
    const uint2 at = grid_position();
    const vector_paint paint = paints[at.x];
    const Paint_blend blend{view.encoding, paint.interpolation};
    const auto entered = [&](const packed_float4 color) { return packed_float4(blend.entered(float4(color))); };
    const uint first = at.y * uint(vector_ramp_window);
    const uint count = vector_paint_has_ramp(paint.kind) ? metal::min(metal::subsat(paint.count, first), uint(vector_ramp_window)) : 0U;
    const vector_ramp_stop previous = first > 0U && count > 0U ? mixed_stops[paint.first + first - 1U] : vector_ramp_stop{};
    fold(Steps<vector_ramp_window>(count), previous, [&](const uint index, const vector_ramp_stop prior) {
        const uint step = first + index;
        const vector_stop stop = stops[paint.source + step];
        const float4 color(entered(stop.color));
        const float4 sum = step > 0U ? float4(prior.before) + (stop.position - prior.position) * blend.average(float4(prior.color), color, float2(0.0F, 1.0F)) : float4(0.0F);
        const vector_ramp_stop mixed{packed_float4(color), packed_float4(sum), stop.position};
        mixed_stops[paint.first + step] = mixed;
        return mixed;
    });
    const bool mesh = paint.kind == vector_paint_kind_mesh;
    each(Steps<vector_mesh_point_limit>(mesh ? paint.count : 0U), [&](const uint step) {
        const vector_mesh_point point = points[paint.source + step];
        mixed_points[paint.first + step] = {point.position, point.leading, point.top, point.trailing, point.bottom, entered(point.color)};
    });
    const uint2 patches = mesh_patches(paint);
    const Hull_levels levels = Hull_levels::of(mesh ? metal::min(patches.x * patches.y, uint(vector_patch_limit)) : 0U);
    device packed_float4* const own = hulls + (mesh ? size_t(vector_hulls_a_point) * paint.first : 0U);
    each(Steps<vector_patch_limit>(levels.counts[0]), [&](const uint step) { own[step] = packed_float4(mesh_patch(paint, mixed_points, uint2(step % patches.x, step / patches.x)).hull()); });
    each(Steps<2U>(), [&](const uint below) {
        constexpr uint children = vector_hull_children;
        const device packed_float4* const held = own + levels.starts[below];
        each(Steps<vector_patch_limit / children>(levels.counts[below + 1U]), [&](const uint node) {
            own[levels.starts[below + 1U] + node] =
                packed_float4(fold(Steps<children>(levels.counts[below] - children * node), float4(float2(INFINITY), float2(-INFINITY)), [&](const uint child, const float4 box) {
                    const float4 part(held[children * node + child]);
                    return float4(metal::min(box.xy, part.xy), metal::max(box.zw, part.zw));
                }));
        });
    });
}

[[kernel]] void vector_mesh_colors(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    constant vector_layer_request& request [[buffer(6)]],
    const device vector_paint* const paints [[buffer(7)]],
    const device vector_mesh_point* const points [[buffer(9)]],
    const device packed_float4* const hulls [[buffer(10)]],
    device uint* const areas [[buffer(11)]]) {
    const uint2 pixel = request.origin + grid_position();
    const vector_placement placement = placements[request.shape];
    const vector_shape shape = shapes[request.shape];
    const vector_tile tile = tiles[outline_tile(placement, pixel / view.tile_size)];
    const vector_paint paint = paints[shape.paint];
    const Paint_coordinates place{scene_projection(view), transform(paint.frame)};
    device uint* const color = areas + mesh_offset(view, placement, pixel);
    const float4 before = request.round == 0U ? float4(0.0F, 0.0F, 0.0F, INFINITY) : layer_value(color);
    const bool inked = tile.count > 0U || winding_filled(tile.backdrop, shape.fill_rule);
    write_layer(color, inked ? mesh_color<vector_hull_children>(paint, points, hulls, shading::sample_position(pixel), place, request.round, before) : float4(0.0F));
}
