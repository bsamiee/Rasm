#include <metal_stdlib>

#include "drawings.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "paints.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_films(metal::texture2d<float, metal::access::read> first [[texture(0)]],
    metal::texture2d<float, metal::access::read> next [[texture(1)]],
    metal::texture2d<float, metal::access::write> films [[texture(2)]],
    constant vector_window& window [[buffer(0)]],
    constant uint& inks [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const uint2 at = pixel + uint2(window.place[0], window.place[1]);
    const float4 a = first.read(pixel);
    const float4 b = next.read(pixel);
    const float4 tint = window.first_ink == 0U ? float4(a.a - a.rgb, b.a - b.r) : float4(a.a - a.gb, b.a - b.rg);
    const float4 result = metal::select(float4(0.0F), metal::saturate(tint), window.first_ink + uint4(0U, 1U, 2U, 3U) < inks);
    metal::all(at < uint2(films.get_width(), films.get_height())) ? films.write(result, at) : void();
}

[[kernel]] void vector_ramps(const device uchar* const drawing [[buffer(0)]],
    device vector_ramp_stop* const mixed_stops [[buffer(1)]],
    device vector_mesh_point* const mixed_points [[buffer(2)]],
    device vector_color_site* const mixed_sites [[buffer(3)]]) {
    const uint2 at = grid_position();
    const Drawing_block block{drawing};
    const device vector_block& held = block.header();
    const device vector_stop* const stops = block.rows<vector_stop>(held.stops);
    const device vector_mesh_point* const points = block.rows<vector_mesh_point>(held.mesh_points);
    const vector_paint paint = block.paints()[at.x];
    const Paint_blend blend{held.encoding, paint.mixing};
    const auto entered = [&](const packed_float4 color) { return packed_float4(blend.entered(float4(color))); };
    const uint first = at.y * uint(vector_ramp_window);
    const uint batch = metal::min(metal::subsat(paint.count, first), uint(vector_ramp_window));
    const uint count = vector_paint_has_ramp(paint.kind) ? batch : 0U;
    each(Steps<vector_ramp_window>(paint.kind == vector_paint_kind_freeform ? batch : 0U), [&](const uint index) {
        const uint step = first + index;
        const vector_color_site site = block.rows<vector_color_site>(held.sites)[paint.source + step];
        mixed_sites[paint.first + step] = {site.start, site.end, entered(site.color), entered(site.end_color), site.spread};
    });
    const vector_ramp_stop previous = first > 0U && count > 0U ? mixed_stops[paint.first + first - 1U] : vector_ramp_stop{};
    const auto entered_at = [&](const uint step) { return float4(entered(stops[paint.source + step].color)); };
    fold(Steps<vector_ramp_window>(count), previous, [&](const uint index, const vector_ramp_stop prior) {
        const uint step = first + index;
        const vector_stop stop = stops[paint.source + step];
        const float4 color = entered_at(step);
        const auto through = [&] {
            const float2 spans(step > 0U ? stop.position - stops[paint.source + step - 1U].position : 0.0F, step + 1U < paint.count ? stops[paint.source + step + 1U].position - stop.position : 0.0F);
            const float4 before = spans.x > 0.0F ? (color - entered_at(step - 1U)) / spans.x : float4(0.0F);
            const float4 after = spans.y > 0.0F ? (entered_at(step + 1U) - color) / spans.y : float4(0.0F);
            const float2 share = float2(spans.x + 2.0F * spans.y, 2.0F * spans.x + spans.y) / (3.0F * (spans.x + spans.y));
            const float4 joined = metal::select(float4(0.0F), before * after / (share.x * after + share.y * before), before * after > 0.0F);
            return metal::all(spans > 0.0F) ? joined : before + after;
        };
        const float4 slope = paint.smoothness > 0.0F ? through() : float4(0.0F);
        const float power = stop.midpoint > 0.0F ? -1.0F / metal::log2(stop.midpoint) : 1.0F;
        const vector_ramp_stop own{packed_float4(color), packed_float4(0.0F), packed_float4(slope), stop.position, power};
        const float4 sum = step > 0U ? float4(prior.before) + (stop.position - prior.position) * Ramp_piece{prior, own, paint.smoothness}.mean(blend, float2(0.0F, 1.0F)) : float4(0.0F);
        const vector_ramp_stop mixed = with<&vector_ramp_stop::before>(own, packed_float4(sum));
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
