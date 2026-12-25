#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "visualization/pigment.h"
#include "visualization/visualization.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Stroke_vertex {
    float4 position [[position]];
    float4 ends [[flat]];
    float4 span [[flat]];
    float2 local;
    uint path [[flat]];
    bool resolving [[flat]];
};

struct Stroke_coverage {
    float4 color [[color(0)]];
    half4 marks [[color(1)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto path_tip(const float2 at, const float2 end, const float2 prior, const float2 shape, const float apex) -> float {
    const float2 delta = end - prior;
    const float2 tangent = delta * metal::fast::rsqrt(metal::length_squared(delta) + FLT_MIN);
    const float2 local = at - end;
    const float2 across = float2(-tangent.y, tangent.x);
    return field_triangle(float2(metal::dot(local, across) + shape.x * apex, metal::dot(local, tangent) + shape.y), shape, apex, 0.0F).distance;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto stroke_vertex(const device float4* const paths [[buffer(0)]],
    const constant float2& extent [[buffer(1)]],
    const device float4* const vertices [[buffer(2)]],
    const device uint2* const pieces [[buffer(3)]],
    const uint corner [[vertex_id]],
    const uint index [[instance_id]]) -> Stroke_vertex {
    const uint2 piece = pieces[index];
    const device float4* const path = paths + piece.x * 7U;
    const float2 side = strip_corner(corner);
    const auto resolve = [&]() {
        const float2 at = path[0].xy + side * path[0].zw;
        return Stroke_vertex{visualization_clip(at, extent), float4(0.0F), float4(0.0F), at, piece.x, true};
    };
    const auto capsule = [&]() {
        const uint last = as_type<uint>(path[1].y) - 1U;
        const float progress = path[2].x;
        const float visible = vertices[last].w * (progress < 0.0F ? 1.0F : metal::saturate(progress));
        const float4 start = vertices[piece.y];
        const float4 end = vertices[metal::min(piece.y + 1U, last)];
        const float4 tip = metal::mix(start, end, metal::saturate((visible - start.w) / metal::max(end.w - start.w, FLT_MIN)));
        const float2 offset = tip.xy - start.xy;
        const float travel = metal::fast::length(offset);
        const float2 along = travel > 0.0F ? offset / travel : float2(1.0F, 0.0F);
        const float reach = metal::max(start.z, tip.z) + 1.0F;
        const float2 at = metal::mix(start.xy - along * reach, tip.xy + along * reach, side.x) + float2(-along.y, along.x) * (reach * (2.0F * side.y - 1.0F));
        const bool drawn = piece.y == last ? progress > 0.0F : start.w < visible;
        return Stroke_vertex{drawn ? visualization_clip(at, extent) : float4(2.0F, 2.0F, 0.0F, 1.0F), float4(start.xy, tip.xy), float4(start.zw, tip.zw), at, piece.x, false};
    };
    return piece.y == ~0U ? resolve() : capsule();
}

[[fragment]] auto stroke_draw(const Stroke_vertex input [[stage_in]],
    const Stroke_coverage held,
    const device float4* const paths [[buffer(0)]],
    const device float4* const vertices [[buffer(2)]],
    const metal::texture2d<float> substrate [[texture(0), function_constant(has_dry_substrate)]],
    const constant float4& substrate_bounds [[buffer(3), function_constant(has_dry_substrate)]],
    const constant float2& substrate_height [[buffer(4), function_constant(has_dry_substrate)]]) -> Stroke_coverage {
    const device float4* const path = paths + input.path * 7U;
    const float4 style = path[2];
    const float4 highlight = path[4];
    const bool link = style.x < 0.0F;
    const bool dry = style.y < 0.0F;
    const auto accumulate = [&]() {
        const float2 offset = input.ends.zw - input.ends.xy;
        const float squared = metal::length_squared(offset);
        const float t = squared > 0.0F ? metal::saturate(metal::dot(input.local - input.ends.xy, offset) / squared) : 0.0F;
        const float distance =
            squared > 0.0F ? field_capsule(input.local, input.ends.xy, input.ends.zw, input.span.x, input.span.z).distance : metal::fast::length(input.local - input.ends.xy) - input.span.x;
        const float coverage = field_coverage(distance, 1.0F);
        const auto flowing = [&]() {
            const float along = metal::mix(input.span.y, input.span.w, t);
            const float pulse = metal::abs(metal::fract((along - style.w) / metal::max(style.y, FLT_MIN) + 0.5F) - 0.5F) * style.y;
            const float pulse_distance = pulse - style.z * 0.5F;
            const float feather = path[5].x;
            return metal::min(coverage, feather > 0.0F ? field_coverage(pulse_distance, feather) : float(pulse_distance < 0.0F));
        };
        const auto deposit = [&]() {
            const float2 page = input.local + path[6].xy;
            const float tooth = has_dry_substrate ? dry_tooth(page, substrate, substrate_bounds, substrate_height) : 0.0F;
            const float threshold = dry_threshold(page, highlight.xy, path[5], path[6], as_type<uint>(style.w), tooth);
            return coverage * dry_contact(metal::mix(input.span.x, input.span.z, t) / style.z, threshold, path[5], path[6].w);
        };
        const float2 marks = float2(dry && coverage > 0.0F ? deposit() : dry ? 0.0F : coverage, link && style.z > 0.0F ? flowing() : 0.0F);
        return Stroke_coverage{held.color, half4(metal::max(held.marks.xy, half2(marks)), held.marks.zw)};
    };
    const auto resolve = [&]() {
        const uint2 limits = as_type<uint2>(path[1].xy);
        const auto arrow = [&]() { return field_coverage(path_tip(input.local, vertices[limits.y - 1U].xy, vertices[limits.y - 2U].xy, path[1].wz, path[5].y), 1.0F); };
        const float tip = link && limits.y > limits.x + 1U && path[1].z > 0.0F && path[1].w > 0.0F ? arrow() : 0.0F;
        const float4 base = premultiply(path[3], metal::max(float(held.marks.x), tip));
        return Stroke_coverage{blend_normal_premul(held.color, blend_normal_premul(base, premultiply(highlight, link ? float(held.marks.y) : 0.0F))), half4(0.0H)};
    };
    return input.resolving ? resolve() : accumulate();
}
