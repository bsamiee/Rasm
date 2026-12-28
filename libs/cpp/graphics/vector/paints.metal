#include <metal_stdlib>

#include "drawings.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "paints.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_ramps(const device uchar* const drawing [[buffer(0)]], device vector_ramp_stop* const mixed_stops [[buffer(1)]], device vector_mesh_point* const mixed_points [[buffer(2)]]) {
    const uint2 at = grid_position();
    const Drawing_block block{drawing};
    const device vector_block& held = block.header();
    const device vector_stop* const stops = block.rows<vector_stop>(held.stops);
    const device vector_mesh_point* const points = block.rows<vector_mesh_point>(held.mesh_points);
    const vector_paint paint = block.paints()[at.x];
    const Paint_blend blend{held.encoding, paint.interpolation};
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
    each(Steps<vector_mesh_point_limit>(paint.kind == vector_paint_kind_mesh ? paint.count : 0U), [&](const uint step) {
        const vector_mesh_point point = points[paint.source + step];
        mixed_points[paint.first + step] = {point.position, point.leading, point.top, point.trailing, point.bottom, entered(point.color)};
    });
}

[[kernel]] void vector_mesh_boxes_over(const device uchar* const drawing [[buffer(0)]], device packed_float4* const boxes [[buffer(1)]], constant uint& level [[buffer(2)]]) {
    constexpr uint children = vector_box_children;
    constexpr uint side = vector_patch_side;
    constexpr uint patch_level = 2U;
    const uint2 at = grid_position();
    const Drawing_block block{drawing};
    const vector_paint paint = block.paints()[at.y];
    const uint patches = paint.kind == vector_paint_kind_mesh ? vector_mesh_patches(paint.count, paint.columns) : 0U;
    device packed_float4* const own = boxes + size_t(vector_boxes_a_point) * paint.first;
    const Patch_boxes tree = Patch_boxes::over(own, patches);
    const auto joined = [&](const uint above, const uint node) {
        const uint first = children * node;
        const float4 box = fold(Steps<children>(vector_mesh_boxes(patches, above - 1U) - first), float4(float2(INFINITY), float2(-INFINITY)), [&](const uint child, const float4 held) {
            const float4 part(own[tree.starts[above - 1U] + first + child]);
            return float4(metal::min(held.xy, part.xy), metal::max(held.zw, part.zw));
        });
        own[tree.starts[above] + node] = packed_float4(box);
    };
    const auto cut = [&] {
        const Bicubic_patch patch = Gradient_mesh{block.rows<vector_mesh_point>(block.header().mesh_points) + paint.source, paint.columns, patches, paint.smoothness}.patch(at.x);
        each(Steps<side * side>(), [&](const uint cell) {
            const float2 low = float2(cell % side, cell / side) / float(side);
            own[side * side * at.x + cell] = packed_float4(patch.box(low, low + 1.0F / float(side)));
        });
        each(Steps<side>(), [&](const uint row) { joined(1U, side * at.x + row); });
        joined(patch_level, at.x);
    };
    at.x < vector_mesh_boxes(patches, level) ? level == patch_level ? cut() : joined(level, at.x) : void();
}
