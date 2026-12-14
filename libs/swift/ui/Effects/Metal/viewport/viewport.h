#pragma once

#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

namespace viewport {

using namespace metal;

struct Camera {
    float4x4 projection;
    float4x4 inverse;
    float3 forward;
    float3 origin;
};

struct Ray {
    float3 origin;
    float3 direction;
};

struct Plane {
    float3 origin;
    float3 across;
    float3 up;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto load_matrix(const constant float4* const columns) -> float4x4 { return float4x4(columns[0], columns[1], columns[2], columns[3]); }

static inline auto camera(const constant float4* const uniforms) -> Camera { return {load_matrix(uniforms), load_matrix(uniforms + 4), uniforms[8].xyz, uniforms[9].xyz}; }

static inline auto plane(const constant float4* const uniforms) -> Plane { return {uniforms[0].xyz, uniforms[1].xyz, uniforms[2].xyz}; }

static inline auto unit(const float3 v) -> float3 { return v * fast::rsqrt(length_squared(v) + FLT_MIN); }

static inline auto sample_position(const uint2 p) -> float2 { return float2(p) + 0.5F; }

static inline auto inside(const float2 pixel, const uint2 size) -> bool { return all(pixel >= 0.0F) && all(pixel < float2(size)); }

static inline auto clip_to_ndc(const float2 pixel, const float2 size) -> float2 { return pixel / size * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F); }

static inline auto ndc_to_pixel(const float2 ndc, const float2 size) -> float2 { return (ndc * float2(0.5F, -0.5F) + 0.5F) * size; }

static inline auto on_screen(const float4 clip, const uint2 size) -> float4 { return float4(ndc_to_pixel(clip.xy / clip.w, float2(size)), clip.z / clip.w, clip.w); }

static inline auto project(const Camera view, const uint2 size, const float3 world) -> float4 { return on_screen(view.projection * float4(world, 1.0F), size); }

static inline auto unproject(const Camera view, const uint2 size, const float3 pixel) -> float3 {
    const float4 world = view.inverse * float4(clip_to_ndc(pixel.xy, float2(size)), pixel.z, 1.0F);
    return world.xyz / world.w;
}

static inline auto view_ray(const Camera view, const uint2 size, const float2 pixel) -> Ray {
    const float2 ndc = clip_to_ndc(pixel, float2(size));
    const float4 near = view.inverse[0] * ndc.x + view.inverse[1] * ndc.y + view.inverse[3];
    const float4 middle = near + 0.5F * view.inverse[2];
    const float3 start = near.xyz / near.w;
    return {start, unit(middle.xyz / middle.w - start)};
}

static inline auto view_depth(const Camera view, const float3 p) -> float { return dot(p - view.origin, view.forward); }

static inline auto scene_depth(const float4x4 projection, const float4 world) -> float {
    const float2 clip = projection[0].zw * world.x + projection[1].zw * world.y + projection[2].zw * world.z + projection[3].zw;
    return world.w > 0.0F && clip.y > 0.0F && isfinite(clip.x) ? clip.x / clip.y : INFINITY;
}

static inline auto positive_depth(const Camera view, const float4 p) -> float {
    const float depth = view_depth(view, p.xyz);
    return p.w > 0.0F && isfinite(depth) ? max(depth, FLT_MIN) : INFINITY;
}

static inline auto plane_uv(const Plane surface, const float3 point) -> float2 {
    const float3 offset = point - surface.origin;
    return float2(dot(offset, surface.across), dot(offset, surface.up));
}

static inline auto plane_hit(const Plane surface, const Ray ray) -> float {
    const float3 normal = cross(surface.across, surface.up);
    const float denominator = dot(normal, ray.direction);
    return abs(denominator) > 1e-7F ? dot(normal, surface.origin - ray.origin) / denominator : INFINITY;
}

static inline auto across(const float3 normal) -> float3 { return unit(cross(abs(normal.z) < 0.875F ? float3(0.0F, 0.0F, 1.0F) : float3(0.0F, 1.0F, 0.0F), normal)); }

static inline auto with_coverage(const float4 color, const float coverage) -> float4 { return premultiply(color, saturate(coverage)); }

static inline auto luminance(const float4 premultiplied) -> float { return rec709_luma(unpremultiply(premultiplied).rgb); }

static inline auto surface_delta(const texture2d<float, access::read> positions, const uint2 p, const float3 center, const int2 offset) -> float3 {
    const float4 next = clamped(positions, int2(p) + offset);
    const float4 previous = clamped(positions, int2(p) - offset);
    const float3 forward = next.xyz - center;
    const float3 backward = center - previous.xyz;
    const auto span = [](const float3 delta, const float coverage) {
        const float distance = length_squared(delta);
        return coverage > 0.0F && distance > 0.0F ? distance : INFINITY;
    };
    const float front = span(forward, next.w);
    const float back = span(backward, previous.w);
    return isfinite(min(front, back)) ? (front <= back ? forward : backward) : float3(0.0F);
}

static inline auto random_pixel(const uint2 p, const uint sequence) -> float2 { return unit_draws(int4(int2(p), 0, 0), sequence).xy; }

}
