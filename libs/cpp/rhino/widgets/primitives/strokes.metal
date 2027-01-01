#include <metal_stdlib>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/vector/paints.h"
#include "rhino/widgets/drawing/uniforms.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

struct Stroke_fragment {
    float4 position [[position]];
    float3 first [[flat]];
    float3 last [[flat]];
    float4 cuts [[flat]];
    float2 local [[center_no_perspective]];
    float2 axis [[flat]];
    float2 depths [[flat]];
    float2 alongs [[flat]];
    float span [[flat]];
    uint ends [[flat]];
};

struct Burst_point {
    float4 position [[position]];
    float size [[point_size]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto screen_of(const float4 clip, const float2 half_viewport) -> float2 { return clip.xy / clip.w * half_viewport; }

auto stroke_radius(constant rhino::widgets::Stroke_uniforms& uniforms, const float along) -> float {
    const float at = safe_div(along, uniforms.total, 0.0F);
    const float peak = uniforms.taper_position;
    const bool rising = at < peak;
    const float2 widths = rising ? float2(uniforms.width, uniforms.taper_width) : float2(uniforms.taper_width, uniforms.end_width);
    const float progress = safe_div(rising ? at : at - peak, rising ? peak : 1.0F - peak, float(rising));
    return 0.5F * metal::mix(widths.x, widths.y, metal::saturate(progress));
}

auto bisector_of(const float2 incoming, const float2 outgoing) -> float2 {
    const float2 middle = incoming + outgoing;
    return safe_normalize(metal::length_squared(middle) > FLT_MIN ? middle : float2(-incoming.y, incoming.x));
}

auto stroke_coverage(const Stroke_fragment sample, constant rhino::widgets::Stroke_uniforms& uniforms, const device rhino::widgets::Dash_gap* const gaps) -> float2 {
    const float2 local = sample.local;
    const float2 end_local = local - float2(sample.span, 0.0F);
    const metal::float2x2 frame = rotation(sample.axis);
    const float along = metal::mix(sample.alongs.x, sample.alongs.y, safe_div(local.x, sample.span));
    const float radius = stroke_radius(uniforms, metal::clamp(along, sample.alongs.x, sample.alongs.y));
    const bool at_start = -local.x > end_local.x;
    const bool dashed = uniforms.dash_cycle > 0.0F;
    const bool flat = dashed && (sample.ends & uint(at_start ? rhino::widgets::Stroke_ends::start : rhino::widgets::Stroke_ends::finish)) != 0U;
    const float beyond = metal::max(-local.x, end_local.x);
    const Shape_contour side{metal::abs(local.y) - radius, frame[1], 2.0F * radius};
    const Shape_contour body = flat || beyond <= 0.0F ? side : Shape_contour::around(at_start ? local : end_local, radius).turned(frame);
    const auto cut = [&](const float reach) { return flat ? Shape_contour{beyond - reach, frame[0]}.area() : 1.0F; };
    const float core = cut(0.0F) * body.area();
    const float2 areas(core, uniforms.spread > 0.0F ? cut(uniforms.spread) * body.grown(uniforms.spread).area() : core);
    const auto pattern = [&] {
        const float phase = metal::fract(along / uniforms.dash_cycle);
        const float2 pad(0.0F, uniforms.spread);
        const float2 extent = radius + pad;
        const float2 dot = metal::sqrt(metal::max(extent * extent - local.y * local.y, 0.0F));
        const float window = (metal::abs(sample.axis.x) + metal::abs(sample.axis.y)) / uniforms.dash_cycle;
        const float2 extent_px = (phase + float2(-0.5F, 0.5F) * window) * uniforms.dash_cycle;
        const bool wraps = extent_px.x <= 0.0F || extent_px.y >= uniforms.dash_cycle;
        const uint first = wraps ? 0U : partition_point(0U, uniforms.dash_count, [&](const uint index) { return gaps[index].ends.y < extent_px.x; });
        const uint last = wraps ? uniforms.dash_count : partition_point(first, uniforms.dash_count, [&](const uint index) { return gaps[index].ends.x <= extent_px.y; });
        const float2 blocked = fold(Steps<~0U>(last - first), float2(0.0F), [&](const uint index, const float2 held) {
            const rhino::widgets::Dash_gap gap = gaps[first + index];
            const float2 from = gap.ends.x + metal::mix(pad, dot, gap.dots.x);
            const float2 to = gap.ends.y - metal::mix(pad, dot, gap.dots.y);
            return held + periodic_area(from / uniforms.dash_cycle, metal::max(to - from, 0.0F) / uniforms.dash_cycle, phase, window);
        });
        return areas * metal::saturate(1.0F - blocked);
    };
    return dashed ? pattern() : areas;
}

auto stroke_coord(const Stroke_fragment sample) -> float3 {
    const float at = metal::saturate(safe_div(sample.local.x, sample.span, 0.0F));
    const float2 weights = float2(1.0F - at, at) * sample.depths.yx;
    return metal::mix(sample.first, sample.last, safe_div(weights.y, weights.x + weights.y));
}

auto stroke_corner(const uint corner,
    const rhino::widgets::Stroke_point start,
    const rhino::widgets::Stroke_point finish,
    const float4 before,
    const float4 after,
    const uint ends,
    constant rhino::widgets::Stroke_uniforms& uniforms) -> Stroke_fragment {
    const auto screen = [&](const float4 clip) { return screen_of(clip, uniforms.half_viewport); };
    const float2 from = screen(start.clip);
    const float2 to = screen(finish.clip);
    const float2 chord = to - from;
    const float span = metal::length(chord);
    const float2 axis = safe_div(chord, float2(span));
    const float2 normal = float2(-axis.y, axis.x);
    const uint opens = ends & uint(rhino::widgets::Stroke_ends::start);
    const uint closes = ends & uint(rhino::widgets::Stroke_ends::finish);
    const auto local = [&](const float2 direction) { return float2(metal::dot(direction, axis), metal::dot(direction, normal)); };
    const float2 opening = opens != 0U ? float2(0.0F) : local(bisector_of(safe_normalize(from - screen(before)), axis));
    const float2 closing = closes != 0U ? float2(0.0F) : local(bisector_of(axis, safe_normalize(screen(after) - to)));
    const bool tail = corner >= 2U;
    const float side = (corner & 1U) != 0U ? 1.0F : -1.0F;
    const rhino::widgets::Stroke_point anchor = tail ? finish : start;
    const float taper = uniforms.total * uniforms.taper_position;
    const float shoulder = taper > start.along && taper < finish.along ? uniforms.taper_width * 0.5F : 0.0F;
    const float reach = metal::max(stroke_radius(uniforms, anchor.along), shoulder) + uniforms.spread + 1.0F;
    const float2 offset = ((tail ? axis : -axis) + normal * side) * reach;
    return Stroke_fragment{
        anchor.clip + float4(offset / uniforms.half_viewport * anchor.clip.w, 0.0F, 0.0F),
        float3(start.coord),
        float3(finish.coord),
        float4(opening, closing),
        float2(tail ? span + reach : -reach, side * reach),
        axis,
        float2(start.clip.w, finish.clip.w),
        float2(start.along, finish.along),
        span,
        opens | closes
    };
}

auto clip_span(const float4 range, const float4 planes) -> float4 {
    const float2 distances = planes.xy;
    const bool2 cut = distances < 0.0F;
    const float crossing = safe_div(distances.x, distances.x - distances.y);
    const float2 trimmed(metal::max(range.x, crossing), metal::min(range.y, crossing));
    const bool2 ends = (distances <= 0.0F) & (planes.zw < 0.0F);
    return float4(metal::all(cut) ? float2(1.0F, 0.0F) : metal::select(range.xy, trimmed, cut), metal::select(range.zw, float2(1.0F), ends));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto rhino_widget_stroke_vertex(const uint corner [[vertex_id]],
    const uint segment [[instance_id]],
    constant rhino::widgets::Stroke_point* const points [[buffer(0)]],
    constant rhino::widgets::Stroke_uniforms& uniforms [[buffer(1)]]) -> Stroke_fragment {
    const rhino::widgets::Stroke_point start = points[segment + 1U];
    const rhino::widgets::Stroke_point finish = points[segment + 2U];
    const uint opens = segment == 0U ? uint(uniforms.ends) & uint(rhino::widgets::Stroke_ends::start) : 0U;
    const uint closes = segment + 4U == uniforms.count ? uint(uniforms.ends) & uint(rhino::widgets::Stroke_ends::finish) : 0U;
    return stroke_corner(corner, start, finish, points[segment].clip, points[segment + 3U].clip, opens | closes, uniforms);
}

[[vertex]] auto rhino_widget_path_vertex(const uint corner [[vertex_id]],
    const uint segment [[instance_id]],
    const device float4* const points [[buffer(0)]],
    constant rhino::widgets::Stroke_uniforms& uniforms [[buffer(1)]],
    constant rhino::widgets::Path_uniforms& path [[buffer(2)]],
    const device float* const phases [[buffer(3)]]) -> Stroke_fragment {
    const float4 first = points[segment + 1U];
    const float4 last = points[segment + 2U];
    const auto place = [](const float4 point) { return float4(point.xyz, 1.0F); };
    const metal::float4x4 quad(place(first), place(last), place(points[segment]), place(points[segment + 3U]));
    const metal::float4x4 projection = transform(path.projection);
    const metal::float4x4 clip = metal::transpose(projection * quad);
    const float4 depth = clip_span(clip_span(float4(0.0F, 1.0F, 0.0F, 0.0F), clip[2]), clip[3] - clip[2]);
    const float4 span = fold(
        Steps<rhino::widgets::path_most_planes>(path.plane_count),
        depth,
        [&](const uint index, const float4 held) {
            const float4 plane = float4(path.planes[index].equation);
            const float2 distances = -float2(metal::dot(plane, quad[0]), metal::dot(plane, quad[1]));
            const float2 adjacent = metal::any(distances <= 0.0F) ? -float2(metal::dot(plane, quad[2]), metal::dot(plane, quad[3])) : float2(0.0F);
            return clip_span(held, float4(distances, adjacent));
        },
        [](const float4 held) { return held.x < held.y; });
    const auto draw = [&] {
        const metal::float4x4 biased = transform(path.biased);
        const auto screen = [&](const float4 point) { return screen_of(point, uniforms.half_viewport); };
        const auto at = [&](const float t) { return t <= 0.0F ? first : t >= 1.0F ? last : metal::mix(first, last, t); };
        const auto node = [&](const float t) {
            const float4 point = at(t);
            const float3 coord =
                uniforms.gradient == vector_paint_kind_radial ? (point.xyz - float4(path.radial).xyz) * path.radial.w : float3(metal::mix(path.interval.x, path.interval.y, point.w), 0.0F, 0.0F);
            const auto phase = [&] {
                return t <= depth.x   ? phases[segment]
                       : t >= depth.y ? phases[segment + 1U]
                                      : phases[segment] + metal::distance(screen(projection * place(at(depth.x))), screen(projection * place(point)));
            };
            return rhino::widgets::Stroke_point{biased * place(point), packed_float3(coord), path.measured != 0U ? phase() : 0.0F};
        };
        const auto start = node(span.x);
        const auto finish = node(span.y);
        const float4 before = biased * quad[2];
        const float4 after = biased * quad[3];
        const auto joint = [&](const float4 from, const float4 to) { return metal::length_squared(screen(from) - screen(to)) > FLT_MIN; };
        const uint opens = span.x > 0.0F || span.z > 0.0F || !joint(before, start.clip) ? uint(rhino::widgets::Stroke_ends::start) : 0U;
        const uint closes = span.y < 1.0F || span.w > 0.0F || !joint(finish.clip, after) ? uint(rhino::widgets::Stroke_ends::finish) : 0U;
        return stroke_corner(corner, start, finish, before, after, opens | closes, uniforms);
    };
    return span.x < span.y ? draw() : Stroke_fragment{};
}

[[fragment]] auto rhino_widget_stroke_fragment(const Stroke_fragment sample [[stage_in]],
    constant rhino::widgets::Stroke_uniforms& uniforms [[buffer(0)]],
    const device vector_ramp_stop* const stops [[buffer(1)]],
    const device rhino::widgets::Dash_gap* const gaps [[buffer(2)]]) -> float4 {
    const auto range = [&] {
        const float3 coord = stroke_coord(sample);
        const float at = uniforms.turns * (uniforms.gradient == vector_paint_kind_radial ? metal::length(coord) : coord.x);
        return at + float2(-0.5F, 0.5F) * metal::fwidth(at);
    };
    const float2 interval = uniforms.stop_count > 0U ? range() : float2(0.0F);
    const float2 end_local = sample.local - float2(sample.span, 0.0F);
    const bool owns = metal::dot(sample.local, sample.cuts.xy) >= 0.0F && ((sample.ends & uint(rhino::widgets::Stroke_ends::finish)) != 0U || metal::dot(end_local, sample.cuts.zw) < 0.0F);
    const float2 coverage = owns ? stroke_coverage(sample, uniforms, gaps) : float2(0.0F);
    const auto graded = [&] {
        return Paint_ramp{{{shading_color_primaries_rec709, shading_color_transfer_srgb}, shading_color_mixing_encoded}, stops, uniforms.stop_count, uniforms.across}.average(interval);
    };
    return source_over(uniforms.halo * coverage.y, coverage.x > 0.0F ? coverage.x * (uniforms.stop_count > 0U ? graded() : uniforms.color) : float4(0.0F));
}

[[vertex]] auto rhino_widget_burst_vertex(const uint index [[vertex_id]], constant rhino::widgets::Burst_uniforms& uniforms [[buffer(0)]]) -> Burst_point {
    const float2 draw = unit_draws(index, uniforms.seed).xy;
    const float speed = metal::sqrt(draw.y);
    const float elapsed = uniforms.progress;
    const float2 offset = bearing(draw.x * math_tau) * speed * elapsed * (2.0F - elapsed) - float2(0.0F, elapsed * elapsed);
    return Burst_point{float4(uniforms.center + uniforms.extent * offset, 0.0F, 1.0F), (1.0F + (1.0F - elapsed) * speed * uniforms.swelling) * uniforms.point_size};
}

[[fragment]] auto rhino_widget_burst_fragment(const float2 point [[point_coord]], constant rhino::widgets::Burst_uniforms& uniforms [[buffer(0)]]) -> float4 {
    return uniforms.color * (1.0F - smootherstep(uniforms.solid, 1.0F, 2.0F * metal::distance(point, float2(0.5F))));
}

[[vertex]] auto rhino_widget_surface_vertex(const uint index [[vertex_id]], const device rhino::widgets::Surface_corner* const corners [[buffer(0)]]) -> rhino::widgets::Surface_fragment {
    const rhino::widgets::Surface_corner corner = corners[index];
    return rhino::widgets::Surface_fragment{float4(corner.clip), float2(corner.plane)};
}

[[fragment]] auto rhino_widget_letters_fragment(const rhino::widgets::Surface_fragment sample [[stage_in]], const metal::texture2d<float> letters [[texture(0)]]) -> float4 {
    constexpr metal::sampler filtered(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_zero);
    return letters.sample(filtered, sample.plane);
}
