#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/vector/bezier.h"
#include "rhino/interactive/scene/effects.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

struct Stroke_fragment {
    float4 position [[position]];
    float3 first [[flat]];
    float3 last [[flat]];
    float4 cuts [[flat]];
    float2 local [[center_no_perspective]];
    float2 depths [[flat]];
    float2 alongs [[flat]];
    float span [[flat]];
    uint ends [[flat]];
};

struct Dust {
    float4 position [[position]];
    float size [[point_size]];
};

struct Sample {
    float4 position [[position]];
    float2 plane [[user(locn0)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto stroke_radius(constant Stroke_uniforms& uniforms, const float along) -> float {
    const float at = safe_div(along, uniforms.total, 0.0F);
    const float peak = uniforms.taper_position;
    const bool rising = at < peak;
    const float2 widths = rising ? float2(uniforms.width, uniforms.taper_width) : float2(uniforms.taper_width, uniforms.end_width);
    const float progress = safe_div(rising ? at : at - peak, rising ? peak : 1.0F - peak, float(rising));
    return 0.5F * metal::mix(widths.x, widths.y, metal::saturate(progress));
}

static inline auto bisector_of(const float2 incoming, const float2 outgoing) -> float2 {
    const float2 middle = incoming + outgoing;
    return safe_normalize(metal::length_squared(middle) > FLT_MIN ? middle : float2(-incoming.y, incoming.x));
}

static inline auto stroke_coverage(const Stroke_fragment sample, constant Stroke_uniforms& uniforms, const device Dash_gap* const gaps) -> float2 {
    const float axial = sample.local.x;
    const float2 end_local = sample.local - float2(sample.span, 0.0F);
    const float along = metal::mix(sample.alongs.x, sample.alongs.y, safe_div(axial, sample.span));
    const float radius = stroke_radius(uniforms, metal::clamp(along, sample.alongs.x, sample.alongs.y));
    const uint end = -axial > end_local.x ? uint(stroke_ends_start) : uint(stroke_ends_finish);
    const bool flat = uniforms.cap == stroke_cap_flat && (sample.ends & end) != 0U;
    const float beyond = metal::max(-axial, end_local.x);
    const float body = flat ? metal::max(metal::abs(sample.local.y) - radius, beyond) : metal::length(float2(metal::max(beyond, 0.0F), sample.local.y)) - radius;
    const float aa = metal::max(metal::fwidth(body), 1.0F);
    const float2 pad(0.0F, uniforms.spread);
    const float2 coverage = metal::saturate(0.5F - (body - pad) / aa);
    const auto dashed = [&] {
        const float cycle = uniforms.dash_cycle;
        const float phase = folded(metal_wrap_mode_code_periodic, along, cycle, 0.0F).x / cycle;
        const float window = metal::max(1.0F, metal::fwidth(along)) / cycle;
        const float2 extent = radius + pad;
        const float2 dot = metal::sqrt(metal::max(extent * extent - sample.local.y * sample.local.y, 0.0F));
        const auto blocked = [&](const uint index, const float2 prior) {
            const Dash_gap gap = gaps[index];
            const float2 from = (gap.ends.x + metal::mix(pad, dot, gap.dots.x)) / cycle;
            const float2 to = (gap.ends.y - metal::mix(pad, dot, gap.dots.y)) / cycle;
            const float2 width = metal::max(to - from, 0.0F);
            const auto area = [&](const float at) { return metal::floor(at) * width + metal::clamp(metal::fract(at) - from, 0.0F, width); };
            return prior + (area(phase + 0.5F * window) - area(phase - 0.5F * window));
        };
        return metal::min(coverage, metal::saturate(1.0F - fold(Steps<stroke_most_gaps>(uniforms.dash_count), float2(0.0F), blocked) / window));
    };
    const bool owns = metal::dot(sample.local, sample.cuts.xy) >= 0.0F && ((sample.ends & uint(stroke_ends_finish)) != 0U || metal::dot(end_local, sample.cuts.zw) < 0.0F);
    return float(owns) * (uniforms.dash_cycle > 0.0F ? dashed() : coverage);
}

static inline auto stroke_coord(const Stroke_fragment sample) -> float3 {
    const float at = metal::saturate(safe_div(sample.local.x, sample.span, 0.0F));
    const float2 weights = float2(1.0F - at, at) * sample.depths.yx;
    return metal::mix(sample.first, sample.last, safe_div(weights.y, weights.x + weights.y));
}

static inline auto gradient_coordinate(const Gradient_mode mode, const float3 coord) -> float { return mode == gradient_mode_radial ? metal::length(coord) : coord.x; }

static inline auto repeated_position(const float along, const float repeat) -> float {
    return metal::abs(repeat) > 1.0F ? folded(repeat > 0.0F ? metal_wrap_mode_code_mirror : metal_wrap_mode_code_periodic, along * metal::abs(repeat), 1.0F, 0.0F).x : along;
}

static inline auto sample_stops(const device Gradient_stop* const stops, const uint count, const float at) -> float4 {
    const uint index = partition_point(0U, count, [&](const uint middle) { return stops[middle].position < at; });
    const Gradient_stop upper = stops[metal::min(index, count - 1U)];
    const auto interpolated = [&] {
        const Gradient_stop lower = stops[index - 1U];
        return metal::mix(float4(lower.color), float4(upper.color), safe_div(at - lower.position, upper.position - lower.position));
    };
    return index > 0U && index < count ? interpolated() : float4(upper.color);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [STROKES]

[[vertex]] auto stroke(const uint corner [[vertex_id]], const uint segment [[instance_id]], constant Stroke_point* const points [[buffer(0)]], constant Stroke_uniforms& uniforms [[buffer(1)]])
    -> Stroke_fragment {
    const Stroke_point start = points[segment + 1U];
    const Stroke_point finish = points[segment + 2U];
    const auto screen = [&](const Stroke_point point) { return point.clip.xy / point.clip.w * uniforms.port; };
    const float2 from = screen(start);
    const float2 to = screen(finish);
    const float2 chord = to - from;
    const float span = metal::length(chord);
    const float2 axis = safe_div(chord, float2(span));
    const float2 normal = float2(-axis.y, axis.x);
    const uint opens = segment == 0U ? uint(uniforms.ends) & uint(stroke_ends_start) : 0U;
    const uint closes = segment + 4U == uniforms.count ? uint(uniforms.ends) & uint(stroke_ends_finish) : 0U;
    const auto local = [&](const float2 direction) { return float2(metal::dot(direction, axis), metal::dot(direction, normal)); };
    const float2 opening = opens != 0U ? float2(0.0F) : local(bisector_of(safe_normalize(from - screen(points[segment])), axis));
    const float2 closing = closes != 0U ? float2(0.0F) : local(bisector_of(axis, safe_normalize(screen(points[segment + 3U]) - to)));
    const bool tail = corner >= 2U;
    const float side = (corner & 1U) != 0U ? 1.0F : -1.0F;
    const Stroke_point anchor = tail ? finish : start;
    const float taper = uniforms.total * uniforms.taper_position;
    const float shoulder = taper > start.along && taper < finish.along ? uniforms.taper_width * 0.5F : 0.0F;
    const float reach = metal::max(stroke_radius(uniforms, anchor.along), shoulder) + uniforms.spread + 1.0F;
    const float2 offset = ((tail ? axis : -axis) + normal * side) * reach;
    return Stroke_fragment{
        anchor.clip + float4(offset / uniforms.port * anchor.clip.w, 0.0F, 0.0F),
        float3(start.coord),
        float3(finish.coord),
        float4(opening, closing),
        float2(tail ? span + reach : -reach, side * reach),
        float2(start.clip.w, finish.clip.w),
        float2(start.along, finish.along),
        span,
        opens | closes
    };
}

[[fragment]] auto ink(const Stroke_fragment sample [[stage_in]], constant Stroke_uniforms& uniforms [[buffer(0)]], const device Dash_gap* const gaps [[buffer(2)]]) -> float4 {
    const float2 coverage = stroke_coverage(sample, uniforms, gaps);
    return blend_normal_premul(uniforms.halo * coverage.y, uniforms.color * coverage.x);
}

[[fragment]] auto gradient(
    const Stroke_fragment sample [[stage_in]], constant Stroke_uniforms& uniforms [[buffer(0)]], const device Gradient_stop* const stops [[buffer(1)]], const device Dash_gap* const gaps [[buffer(2)]])
    -> float4 {
    const float2 coverage = stroke_coverage(sample, uniforms, gaps);
    const auto shaded = [&] {
        const float position = repeated_position(gradient_coordinate(uniforms.mode, stroke_coord(sample)), uniforms.repeat);
        return (uniforms.stop_count > 0U ? sample_stops(stops, uniforms.stop_count, position) : uniforms.color) * coverage.x;
    };
    return blend_normal_premul(uniforms.halo * coverage.y, coverage.x > 0.0F ? shaded() : float4(0.0F));
}

// --- [BURSTS]

[[vertex]] auto scatter(const uint index [[vertex_id]], constant Burst_uniforms& uniforms [[buffer(0)]]) -> Dust {
    const float2 draw = unit_draws(pcg(uint3(index, uniforms.seed, 0U))).xy;
    const float speed = metal::sqrt(draw.y);
    const float elapsed = uniforms.progress;
    const float2 offset = bearing(draw.x * math_tau) * speed * elapsed * (2.0F - elapsed) - float2(0.0F, elapsed * elapsed);
    return Dust{float4(uniforms.center + uniforms.extent * offset, 0.0F, 1.0F), (1.0F + (1.0F - elapsed) * 3.0F * speed) * uniforms.weight};
}

[[fragment]] auto dust(const float2 point [[point_coord]], constant float4& color [[buffer(0)]]) -> float4 {
    return color * (1.0F - metal::smoothstep(0.15F, 0.5F, metal::distance(point, float2(0.5F))));
}

// --- [SURFACES]

[[vertex]] auto project(const uint index [[vertex_id]], constant Surface_vertex* const corners [[buffer(0)]]) -> Sample {
    const Surface_vertex corner = corners[index];
    return Sample{float4(corner.clip), float2(corner.plane)};
}

[[fragment]] auto magnified(const Sample sample [[stage_in]],
    const metal::texture2d<float> image [[texture(0)]],
    const metal::texture2d<float> annotations [[texture(1)]],
    constant Inset_uniforms& uniforms [[buffer(0)]],
    const device uint32_t* const outline [[buffer(1)]]) -> float4 {
    const float diameter = 2.0F * uniforms.radius;
    const float rim_width = uniforms.width + 2.0F * uniforms.spread;
    const auto inset_distance = [&] {
        constexpr uint most_arcs = metal::numeric_limits<ushort>::max();
        const float2 step = float2(diameter) / float(metal::numeric_limits<short>::max());
        return Quadratic_arc::signed_distance(Steps<most_arcs>{uniforms.clip_count}, sample.plane + uniforms.radius, rim_width + 1.0F, [&](const uint index) {
            const auto point = [&](const uint corner) { return float2(as_type<ushort2>(outline[3U * index + corner])) * step; };
            return Quadratic_arc{point(0U), point(1U), point(2U)};
        });
    };
    const float distance = uniforms.clip_count != 0U ? inset_distance() : metal::length(sample.plane) - uniforms.radius;
    const float edge = distance + 0.5F * rim_width;
    const float aa = metal::max(metal::fwidth(edge), 1.0F);
    const float fill = field_coverage(edge, aa);
    const auto interior = [&] {
        constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_zero);
        constexpr metal::sampler nearest(metal::filter::nearest, metal::address::clamp_to_zero);
        constexpr metal_wrap_mode_code outside = metal_wrap_mode_code_black;
        const auto associated = [&](const metal::texture2d<float> texture, const float2 uv) {
            return bilinear(texture, uv * float2(texture_extent(texture)), outside, outside, float2(0.0F), [](const float4 color) { return premultiply(color); });
        };
        const float2 uv = uniforms.center + sample.plane * uniforms.texel;
        const bool point_sample = uniforms.nearest != 0U;
        const bool straight = uniforms.opaque == 0U && uniforms.associated_alpha == 0U;
        const float4 color = point_sample ? image.sample(nearest, uv) : straight ? associated(image, uv) : image.sample(linear, uv);
        const auto opaque = [&] {
            const float2 border = metal::saturate(metal::min(uv, 1.0F - uv) * float2(texture_extent(image)) + 0.5F);
            const float alpha = point_sample ? float(metal::all(uv >= 0.0F && uv < 1.0F)) : border.x * border.y;
            return float4(point_sample ? color.rgb * alpha : color.rgb, alpha);
        };
        const float4 picture = uniforms.opaque != 0U ? opaque() : straight && point_sample ? premultiply(color) : color;
        const float4 tinted = blend_normal_premul(picture, uniforms.wash);
        const auto lettered = [&] {
            const float2 direction = float2(1.0F, uniforms.annotations == inset_annotations_bottom_up ? -1.0F : 1.0F);
            return blend_normal_premul(tinted, associated(annotations, 0.5F + sample.plane * direction / diameter));
        };
        const auto ruled = [&] {
            const float2 delta = metal::abs(sample.plane - float2(0.0F, uniforms.baseline));
            const float end = delta.x - uniforms.ruler;
            const float rule = metal::min(metal::max(end, delta.y - uniforms.weight), metal::max(metal::abs(end) - uniforms.weight, delta.y - 3.0F * uniforms.weight));
            const float4 scale = blend_normal_premul(uniforms.halo * field_coverage(rule - uniforms.spread, 1.0F), uniforms.ink * field_coverage(rule, 1.0F));
            return blend_normal_premul(tinted, scale);
        };
        return (uniforms.annotations != inset_annotations_none ? lettered() : uniforms.ruler > 0.0F ? ruled() : tinted) * fill;
    };
    const float4 frame = blend_normal_premul(uniforms.halo * field_stroke(edge, rim_width, aa), uniforms.rim * field_stroke(edge, uniforms.width, aa));
    return uniforms.opacity * blend_normal_premul(fill > 0.0F ? interior() : float4(0.0F), frame);
}
