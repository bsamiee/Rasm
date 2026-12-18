#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/sampling.h"
#include "viewport.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

namespace viewport {

struct Ray {
    float3 origin;
    float3 direction;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto unit(const float3 v) -> float3 { return v * metal::fast::rsqrt(metal::length_squared(v) + FLT_MIN); }

static inline auto sample_position(const uint2 p) -> float2 { return float2(p) + 0.5F; }

static inline auto inside(const float2 pixel, const uint2 size) -> bool { return metal::all(pixel >= 0.0F) && metal::all(pixel < float2(size)); }

static inline auto clip_to_ndc(const float2 pixel, const float2 size) -> float2 { return pixel / size * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F); }

static inline auto ndc_to_pixel(const float2 ndc, const float2 size) -> float2 { return (ndc * float2(0.5F, -0.5F) + 0.5F) * size; }

static inline auto on_screen(const float4 clip, const uint2 size) -> float4 { return float4(ndc_to_pixel(clip.xy / clip.w, float2(size)), clip.z / clip.w, clip.w); }

static inline auto project(const shader_view_camera view, const uint2 size, const float3 world) -> float4 { return on_screen(view.projection * float4(world, 1.0F), size); }

static inline auto unproject(const shader_view_camera view, const uint2 size, const float3 pixel) -> float3 {
    const float4 world = view.inverse * float4(clip_to_ndc(pixel.xy, float2(size)), pixel.z, 1.0F);
    return world.xyz / world.w;
}

static inline auto view_ray(const shader_view_camera view, const uint2 size, const float2 pixel) -> Ray {
    const float2 ndc = clip_to_ndc(pixel, float2(size));
    const float4 near = view.inverse[0] * ndc.x + view.inverse[1] * ndc.y + view.inverse[3];
    const float4 middle = near + 0.5F * view.inverse[2];
    const float3 start = near.xyz / near.w;
    return {start, unit(middle.xyz / middle.w - start)};
}

static inline auto view_depth(const shader_view_camera view, const float3 p) -> float { return metal::dot(p - view.origin, view.forward); }

static inline auto scene_depth(const metal::float4x4 projection, const float4 world) -> float {
    const float2 clip = projection[0].zw * world.x + projection[1].zw * world.y + projection[2].zw * world.z + projection[3].zw;
    return world.w > 0.0F && clip.y > 0.0F && metal::isfinite(clip.x) ? clip.x / clip.y : INFINITY;
}

static inline auto positive_depth(const shader_view_camera view, const float4 p) -> float {
    const float depth = view_depth(view, p.xyz);
    return p.w > 0.0F && metal::isfinite(depth) ? metal::max(depth, FLT_MIN) : INFINITY;
}

static inline auto plane_uv(const shader_view_plane surface, const float3 point) -> float2 {
    const float3 offset = point - surface.origin;
    return float2(metal::dot(offset, surface.across), metal::dot(offset, surface.up));
}

static inline auto plane_hit(const shader_view_plane surface, const Ray ray) -> float {
    const float3 normal = metal::cross(surface.across, surface.up);
    const float denominator = metal::dot(normal, ray.direction);
    return metal::abs(denominator) > 1e-7F ? metal::dot(normal, surface.origin - ray.origin) / denominator : INFINITY;
}

static inline auto across(const float3 normal) -> float3 { return unit(metal::cross(metal::abs(normal.z) < 0.875F ? float3(0.0F, 0.0F, 1.0F) : float3(0.0F, 1.0F, 0.0F), normal)); }

static inline auto with_coverage(const float4 color, const float coverage) -> float4 { return premultiply(color, metal::saturate(coverage)); }

static inline auto surface_delta(const metal::texture2d<float, metal::access::read> positions, const uint2 p, const float3 center, const int2 offset) -> float3 {
#pragma METAL fp math_mode(safe)
    const float4 next = clamped(positions, int2(p) + offset);
    const float4 previous = clamped(positions, int2(p) - offset);
    const float3 forward = next.xyz - center;
    const float3 backward = center - previous.xyz;
    const auto span = [](const float3 delta, const float coverage) {
        const float distance = metal::length_squared(delta);
        return coverage > 0.0F && distance > 0.0F ? distance : INFINITY;
    };
    const float front = span(forward, next.w);
    const float back = span(backward, previous.w);
    return metal::isfinite(metal::min(front, back)) ? (front <= back ? forward : backward) : float3(0.0F);
}

static inline auto random_pixel(const uint2 p, const uint sequence) -> float2 { return unit_draws(int4(int2(p), 0, 0), sequence).xy; }

}

#endif
