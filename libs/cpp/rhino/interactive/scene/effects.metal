#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "graphics/vector/vector.h"
#include "rhino/interactive/scene/effects.hpp"

// --- [MODELS] --------------------------------------------------------------------------

struct Sample {
    float4 position [[position]];
    float3 world [[user(locn1)]];
    float2 plane [[user(locn0)]];
};

struct Stroke_fragment {
    float4 position [[position]];
    float2 local [[center_no_perspective]];
    float3 first [[flat]];
    float3 last [[flat]];
    float4 cuts [[flat]];
    float2 depths [[flat]];
    float2 alongs [[flat]];
    float span [[flat]];
    uint ends [[flat]];
};

struct Dust {
    float4 position [[position]];
    float size [[point_size]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto stroke_radius(constant Stroke_uniforms& uniforms, const float along) -> float {
    const float at = safe_div(along, uniforms.total, 0.0F);
    const float peak = uniforms.taper_position;
    const float rising = metal::mix(uniforms.width, uniforms.taper_width, metal::saturate(safe_div(at, peak, 1.0F)));
    const float falling = metal::mix(uniforms.taper_width, uniforms.end_width, metal::saturate(safe_div(at - peak, 1.0F - peak, 0.0F)));
    return 0.5F * (at < peak ? rising : falling);
}

static inline auto bisector_of(const float2 incoming, const float2 outgoing) -> float2 {
    const float2 middle = incoming + outgoing;
    return safe_normalize(metal::length_squared(middle) > FLT_MIN ? middle : float2(-incoming.y, incoming.x));
}

static inline auto dash_distance(const float along, const float dash_on, const float dash_cycle) -> float {
    const float phase = folded(metal_wrap_mode_code_periodic, along, dash_cycle, 0.0F).x;
    return phase <= dash_on ? -metal::min(phase, dash_on - phase) : metal::min(phase - dash_on, dash_cycle - phase);
}

static inline auto stroke_coverage(const Stroke_fragment sample, constant Stroke_uniforms& uniforms) -> float2 {
    const float axial = sample.local.x;
    const float along = metal::mix(sample.alongs.x, sample.alongs.y, safe_div(axial, sample.span, 0.0F));
    const float radius = stroke_radius(uniforms, metal::clamp(along, sample.alongs.x, sample.alongs.y));
    const float outside = metal::max(-axial, axial - sample.span);
    const bool leading = 2.0F * axial < sample.span;
    const uint end = leading ? uint(stroke_ends_start) : uint(stroke_ends_finish);
    const bool flat = uniforms.cap == stroke_cap_flat && (sample.ends & end) != 0U;
    const float beyond = leading ? -axial : axial - sample.span;
    const float body = flat ? metal::max(metal::abs(sample.local.y) - radius, beyond) : metal::length(float2(metal::max(outside, 0.0F), sample.local.y)) - radius;
    const float distance = uniforms.dash_cycle > 0.0F ? metal::max(body, dash_distance(along, uniforms.dash_on, uniforms.dash_cycle)) : body;
    const bool kept = metal::dot(sample.local, sample.cuts.xy) >= 0.0F && metal::dot(sample.local - float2(sample.span, 0.0F), sample.cuts.zw) <= 0.0F;
    return kept ? float2(sdf_aa_fill(distance, 1.0F), sdf_aa_fill(distance - uniforms.spread, 1.0F)) : float2(0.0F);
}

static inline auto stroke_coord(const Stroke_fragment sample) -> float3 {
    const float at = metal::saturate(safe_div(sample.local.x, sample.span, 0.0F));
    const float head = (1.0F - at) / sample.depths.x;
    const float tail = at / sample.depths.y;
    return metal::mix(sample.first, sample.last, safe_div(tail, head + tail, 0.0F));
}

static inline auto gradient_coordinate(const Gradient_mode mode, const float3 coord) -> float { return mode == gradient_mode_radial ? metal::length(coord) : coord.x; }

static inline auto repeated_position(const float along, const float repeat) -> float {
    return metal::abs(repeat) > 1.0F ? folded(repeat > 0.0F ? metal_wrap_mode_code_mirror : metal_wrap_mode_code_periodic, along * metal::abs(repeat), 1.0F, 0.0F).x : along;
}

static inline auto sample_stops(const device Gradient_stop* const stops, const uint count, const float at) -> float4 {
    const uint index = partition_point(0U, count, [&](const uint middle) { return stops[middle].position < at; });
    const uint upper_index = metal::min(index, count - 1U);
    const Gradient_stop lower = stops[metal::max(upper_index, 1U) - 1U];
    const Gradient_stop upper = stops[upper_index];
    return index == 0U || index == count ? float4(upper.color) : metal::mix(float4(lower.color), float4(upper.color), safe_div(at - lower.position, upper.position - lower.position, 0.0F));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto project(const uint index [[vertex_id]], constant Surface_vertex* const corners [[buffer(0)]]) -> Sample {
    const Surface_vertex corner = corners[index];
    return Sample{float4(corner.clip), float3(corner.world), float2(corner.plane)};
}

[[vertex]] auto stroke(const uint corner [[vertex_id]],
    const uint segment [[instance_id]],
    constant Stroke_point* const points [[buffer(0)]],
    constant Stroke_uniforms& uniforms [[buffer(1)]]) -> Stroke_fragment {
    const Stroke_point start = points[segment + 1U];
    const Stroke_point finish = points[segment + 2U];
    const auto screen = [&](const Stroke_point point) { return point.clip.xy / point.clip.w * uniforms.port; };
    const float2 from = screen(start);
    const float2 to = screen(finish);
    const float span = metal::distance(from, to);
    const float2 axis = safe_normalize(to - from);
    const float2 normal = float2(-axis.y, axis.x);
    const uint opens = segment == 0U ? uint(uniforms.ends) & uint(stroke_ends_start) : 0U;
    const uint closes = segment + 4U == uniforms.count ? uint(uniforms.ends) & uint(stroke_ends_finish) : 0U;
    const auto local = [&](const float2 direction, const uint free) { return free != 0U ? float2(0.0F) : float2(metal::dot(direction, axis), metal::dot(direction, normal)); };
    const float2 opening = local(bisector_of(safe_normalize(from - screen(points[segment])), axis), opens);
    const float2 closing = local(bisector_of(axis, safe_normalize(screen(points[segment + 3U]) - to)), closes);
    const bool tail = corner >= 2U;
    const float side = (corner & 1U) != 0U ? 1.0F : -1.0F;
    const Stroke_point anchor = tail ? finish : start;
    const float reach = stroke_radius(uniforms, anchor.along) + uniforms.spread + 1.0F;
    const float2 offset = ((tail ? axis : -axis) + normal * side) * reach;
    return Stroke_fragment{
        anchor.clip + float4(offset / uniforms.port * anchor.clip.w, 0.0F, 0.0F),
        float2(tail ? span + reach : -reach, side * reach),
        float3(start.coord),
        float3(finish.coord),
        float4(opening, closing),
        float2(start.clip.w, finish.clip.w),
        float2(start.along, finish.along),
        span,
        opens | closes
    };
}

[[fragment]] auto ink(const Stroke_fragment sample [[stage_in]], constant Stroke_uniforms& uniforms [[buffer(0)]]) -> float4 {
    const float2 coverage = stroke_coverage(sample, uniforms);
    return blend_normal_premul(uniforms.halo * coverage.y, uniforms.color * coverage.x);
}

[[fragment]] auto gradient(const Stroke_fragment sample [[stage_in]], constant Stroke_uniforms& uniforms [[buffer(0)]], const device Gradient_stop* const stops [[buffer(1)]]) -> float4 {
    const float2 coverage = stroke_coverage(sample, uniforms);
    const float4 shaded = sample_stops(stops, uniforms.stop_count, repeated_position(gradient_coordinate(uniforms.mode, stroke_coord(sample)), uniforms.repeat));
    return blend_normal_premul(uniforms.halo * coverage.y, shaded * coverage.x);
}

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

[[fragment]] auto magnified(
    const Sample sample [[stage_in]],
    const metal::texture2d<float> image [[texture(0)]],
    const metal::texture2d<float> annotations [[texture(1)]],
    constant Inset_uniforms& uniforms [[buffer(0)]],
    const device uint32_t* const outline [[buffer(1)]])
    -> float4 {
    constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_zero);
    constexpr metal::sampler nearest(metal::filter::nearest, metal::address::clamp_to_zero);
    const float2 uv = uniforms.center + sample.plane * uniforms.texel;
    const bool straight = uniforms.opaque == 0U && uniforms.associated_alpha == 0U;
    const auto input = [&] {
        const float4 color = uniforms.nearest != 0U ? image.sample(nearest, uv) : image.sample(linear, uv);
        return uniforms.opaque != 0U ? float4(color.rgb, 1.0F) : straight ? premultiply(color) : color;
    };
    const auto filtered = [&] {
        return bilinear(image, uv * float2(texture_extent(image)), metal_wrap_mode_code_black, metal_wrap_mode_code_black, float2(0.0F), [](const float4 color) { return premultiply(color); });
    };
    const float4 picture = straight && uniforms.nearest == 0U ? filtered() : input();
    const float4 tinted = blend_normal_premul(picture, uniforms.wash);
    const auto lettered = [&] {
        const float2 direction = float2(1.0F, uniforms.annotations == inset_annotations_bottom_up ? -1.0F : 1.0F);
        const float2 at = float2(0.5F) + sample.plane * direction / (2.0F * uniforms.radius);
        return blend_normal_premul(tinted, bilinear(annotations, at * float2(texture_extent(annotations)), metal_wrap_mode_code_black,
            metal_wrap_mode_code_black, float2(0.0F), [](const float4 color) { return premultiply(color); }));
    };
    const float2 delta = metal::abs(sample.plane - float2(0.0F, uniforms.baseline));
    const float end = delta.x - uniforms.ruler;
    const float rule = metal::min(metal::max(end, delta.y - uniforms.weight), metal::max(metal::abs(end) - uniforms.weight, delta.y - 3.0F * uniforms.weight));
    const float4 scale = blend_normal_premul(uniforms.halo * sdf_aa_fill(rule - uniforms.spread, 1.0F), uniforms.ink * sdf_aa_fill(rule, 1.0F));
    const float4 shown = uniforms.annotations != inset_annotations_none ? lettered() : uniforms.ruler > 0.0F ? blend_normal_premul(tinted, scale) : tinted;
    const auto inset_distance = [&] {
        const vector_clip clip = {
            .bounds = float4(float2(-uniforms.radius), float2(2.0F * uniforms.radius)),
            .molecule_offset = 0U,
            .quad_count = uniforms.clip_count,
            .opacity = 1.0F,
            .fill_rule = vector_fill_rule_non_zero
        };
        return vector_signed_distance(vector_field(clip, outline, sample.plane, uniforms.width + 2.0F * uniforms.spread + 1.0F), clip.fill_rule);
    };
    const float distance = uniforms.clip_count != 0U ? inset_distance() : metal::length(sample.plane) - uniforms.radius;
    const float edge = distance + uniforms.spread + 0.5F * uniforms.width;
    const float4 frame = blend_normal_premul(uniforms.halo * sdf_aa_stroke(edge, uniforms.width + 2.0F * uniforms.spread, 1.0F), uniforms.rim * sdf_aa_stroke(edge, uniforms.width, 1.0F));
    return uniforms.opacity * blend_normal_premul(shown * sdf_aa_fill(edge, 1.0F), frame);
}
