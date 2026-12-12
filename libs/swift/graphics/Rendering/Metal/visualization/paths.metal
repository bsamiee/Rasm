#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "pigment.h"
#include "visualization.h"

using namespace metal;

// --- [MODELS] --------------------------------------------------------------------------

struct Path_vertex {
    float4 position [[position]];
    float2 at;
    uint index [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto path_tip(const float2 at, const float2 end, const float2 prior, const float2 shape) -> float {
    const float2 delta = end - prior;
    const float2 tangent = delta * fast::rsqrt(length_squared(delta) + FLT_MIN);
    const float2 local = at - end + tangent * shape.x;
    const float2 across = float2(-tangent.y, tangent.x);
    return field_triangle(float2(dot(local, across), -dot(local, tangent)), shape, 0.5F, 0.0F).distance;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto path_strip_vertex(const device float4* const paths [[buffer(0)]], const constant float2& extent [[buffer(1)]], const uint corner [[vertex_id]], const uint index [[instance_id]])
    -> Path_vertex {
    const float4 bounds = paths[index * 7U];
    const float2 uv = float2(corner & 1U, corner >> 1U);
    const float2 at = bounds.xy + uv * bounds.zw;
    const float2 device_position = at / extent * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F);
    return {float4(device_position, 0.0F, 1.0F), at, index};
}

[[fragment]] auto stroke_draw(const Path_vertex input [[stage_in]], const device float4* const paths [[buffer(0)]], const device float4* const vertices [[buffer(2)]]) -> float4 {
    const device float4* const path = paths + input.index * 7U;
    const uint2 limits = as_type<uint2>(path[1].xy);
    const float4 style = path[2];
    const float4 tint = path[3];
    const float4 highlight = path[4];
    const bool link = style.x < 0.0F;
    const bool dry = style.y < 0.0F;
    const float length = vertices[limits.y - 1U].w;
    const float visible = link ? length : length * saturate(style.x);
    const auto measures = [&](const auto& self, const uint index, const float4 held) -> float4 {
        const auto segment = [&]() {
            const float4 start = vertices[index];
            const float4 end = vertices[index + 1U];
            const float fraction = saturate((visible - start.w) / max(end.w - start.w, FLT_MIN));
            const float4 tip = mix(start, end, fraction);
            const float2 offset = tip.xy - start.xy;
            const float t = saturate(dot(input.at - start.xy, offset) / max(length_squared(offset), FLT_MIN));
            const float d = field_capsule(input.at, start.xy, tip.xy, start.z, tip.z).distance;
            const float along = mix(start.w, tip.w, t);
            const float pulse = abs(fract((along - style.w) / max(style.y, FLT_MIN) + 0.5F) - 0.5F) * style.y;
            const float pulse_distance = max(d, pulse - style.z * 0.5F);
            const float pressure = mix(start.z, tip.z, t);
            return float4(min(held.xy, float2(d, pulse_distance)), d < held.x ? pressure : held.z, 0.0F);
        };
        return index + 1U < limits.y && vertices[index].w < visible ? self(self, index + 1U, segment()) : held;
    };
    const auto dot_stroke = [&]() {
        const float3 pen = vertices[limits.x].xyz;
        return float4(fast::length(input.at - pen.xy) - pen.z, INFINITY, pen.z, 0.0F);
    };
    const float4 distances = limits.y == limits.x + 1U && style.x > 0.0F ? dot_stroke() : measures(measures, limits.x, float4(INFINITY, INFINITY, 0.0F, 0.0F));
    const auto arrow = [&]() {
        const float4 end = vertices[limits.y - 1U];
        const float4 prior = vertices[limits.y - 2U];
        return path_tip(input.at, end.xy, prior.xy, float2(path[1].w, path[1].z));
    };
    const float tip = link && limits.y > limits.x + 1U && path[1].z > 0.0F && path[1].w > 0.0F ? arrow() : INFINITY;
    const float deposit = dry ? dry_deposit(input.at, distances.z / style.z, highlight.xy, path[5], path[6], as_type<uint>(style.w)) : 1.0F;
    const float4 base = premultiply(tint, sdf_aa_fill(min(distances.x, tip), 1.0F) * deposit);
    const float4 active = premultiply(highlight, link && style.z > 0.0F ? sdf_aa_fill(distances.y, 1.0F) : 0.0F);
    return blend_normal_premul(base, active);
}
