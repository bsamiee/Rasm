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
    float3 coord;
    float distance [[center_no_perspective]];
};

struct Dust {
    float4 position [[position]];
    float size [[point_size]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto dash_visible(const float distance, const float dash_on, const float dash_cycle) -> bool {
    return dash_cycle <= 0.0F || folded(metal_wrap_mode_code_periodic, distance, dash_cycle, 0.0F).x <= dash_on;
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

[[vertex]] auto stroke(const uint index [[vertex_id]], const device Stroke_vertex* const lines [[buffer(0)]]) -> Stroke_fragment {
    const Stroke_vertex node = lines[index];
    return Stroke_fragment{node.clip, float3(node.coord), node.distance};
}

[[fragment]] auto ink(const Stroke_fragment sample [[stage_in]], constant Stroke_uniforms& uniforms [[buffer(0)]]) -> float4 {
    return dash_visible(sample.distance, uniforms.dash_on, uniforms.dash_cycle) ? float4(uniforms.color) : float4(0.0F);
}

[[fragment]] auto gradient(const Stroke_fragment sample [[stage_in]], const device Gradient_stop* const stops [[buffer(0)]], constant Stroke_uniforms& uniforms [[buffer(1)]]) -> float4 {
    const auto shaded = [&] { return sample_stops(stops, uniforms.stop_count, repeated_position(gradient_coordinate(uniforms.mode, sample.coord), uniforms.repeat)); };
    return dash_visible(sample.distance, uniforms.dash_on, uniforms.dash_cycle) ? shaded() : float4(0.0F);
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
