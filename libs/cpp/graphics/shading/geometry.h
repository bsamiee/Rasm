#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "color.h"
#include "hash.h"
#include "sampling.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_ray {
    packed_float3 origin;
    float minimum_distance;
    packed_float3 direction;
    float maximum_distance;
} metal_ray;

typedef struct metal_plane {
    packed_float3 origin;
    float offset;
    packed_float3 across;
    float scale_across;
    packed_float3 up;
    float scale_up;
} metal_plane;

static_assert(sizeof(metal_ray) == 32U && alignof(metal_ray) == 4U);
static_assert(__builtin_offsetof(metal_ray, origin) == 0U && __builtin_offsetof(metal_ray, direction) == 16U);
static_assert(sizeof(metal_plane) == 48U && alignof(metal_plane) == 4U);
static_assert(__builtin_offsetof(metal_plane, origin) == 0U && __builtin_offsetof(metal_plane, across) == 16U && __builtin_offsetof(metal_plane, up) == 32U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

struct Ray_segment {
    float3 origin;
    float3 direction;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto unit(const float3 vector) -> float3 { return safe_normalize(vector); }

static inline auto with_coverage(const float4 color, const float coverage) -> float4 { return premultiply(color, metal::saturate(coverage)); }

// --- [PROJECTIONS]

static inline auto inside_extent(const float2 pixel, const uint2 size) -> bool { return metal::all(pixel >= 0.0F) && metal::all(pixel < float2(size)); }

static inline auto clip_to_ndc(const float2 pixel, const float2 size) -> float2 { return pixel / size * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F); }

static inline auto ndc_to_pixel(const float2 ndc, const float2 size) -> float2 { return (ndc * float2(0.5F, -0.5F) + 0.5F) * size; }

static inline auto on_screen(const float4 clip, const uint2 size) -> float4 { return float4(ndc_to_pixel(clip.xy / clip.w, float2(size)), clip.z / clip.w, clip.w); }

static inline auto project_point(const metal::float4x4 projection, const uint2 size, const float3 world) -> float4 { return on_screen(projection * float4(world, 1.0F), size); }

static inline auto unproject_point(const metal::float4x4 inverse, const uint2 size, const float3 pixel) -> float3 {
    const float4 world = inverse * float4(clip_to_ndc(pixel.xy, float2(size)), pixel.z, 1.0F);
    return world.xyz / world.w;
}

static inline auto screen_ray(const metal::float4x4 inverse, const uint2 size, const float2 pixel) -> Ray_segment {
    const float2 ndc = clip_to_ndc(pixel, float2(size));
    const float4 near = inverse[0] * ndc.x + inverse[1] * ndc.y + inverse[3];
    const float4 depth = inverse[2];
    const float3 direction = metal::fma(-near.xyz, float3(depth.w), depth.xyz * near.w);
    return {near.xyz / near.w, unit(direction)};
}

static inline auto view_depth_along(const float3 origin, const float3 forward, const float3 point) -> float { return metal::dot(point - origin, forward); }

static inline auto scene_depth(const metal::float4x4 projection, const float4 world) -> float {
    const float2 clip = projection[0].zw * world.x + projection[1].zw * world.y + projection[2].zw * world.z + projection[3].zw;
    return world.w > 0.0F && clip.y > 0.0F && metal::isfinite(clip.x) ? clip.x / clip.y : INFINITY;
}

static inline auto positive_depth_along(const float3 origin, const float3 forward, const float4 point) -> float {
    const float depth = view_depth_along(origin, forward, point.xyz);
    return point.w > 0.0F && metal::isfinite(depth) ? metal::max(depth, FLT_MIN) : INFINITY;
}

// --- [SURFACES]

static inline auto plane_uv(const float3 origin, const float3 across_axis, const float3 up_axis, const float3 point) -> float2 {
    const float3 offset = point - origin;
    return float2(metal::dot(offset, across_axis), metal::dot(offset, up_axis));
}

static inline auto plane_hit(const float3 origin, const float3 across_axis, const float3 up_axis, const Ray_segment ray) -> float {
    const float3 normal = unit(metal::cross(unit(across_axis), unit(up_axis)));
    const float denominator = metal::dot(normal, ray.direction);
    return metal::abs(denominator) > FLT_EPSILON * metal::length(ray.direction) ? metal::dot(normal, origin - ray.origin) / denominator : INFINITY;
}

static inline auto across(const float3 normal) -> float3 { return unit(metal::cross(metal::abs(normal.z) < 0.875F ? float3(0.0F, 0.0F, 1.0F) : float3(0.0F, 1.0F, 0.0F), normal)); }

static inline auto basis(const float3 direction, const float3 preferred = float3(0.0F)) -> metal::float3x3 {
    const float3 axis = unit(direction);
    const float3 guide = unit(preferred);
    const float3 projected = safe_normalize(metal::cross(metal::cross(axis, guide), axis), FLT_EPSILON * FLT_EPSILON);
    const float3 tangent = metal::any(projected != 0.0F) ? projected : across(axis);
    return metal::float3x3(tangent, metal::cross(axis, tangent), axis);
}

static inline auto lifted(const float3 point, const float3 normal, const float bias) -> float3 {
    const float magnitude = metal::max3(metal::abs(point.x), metal::abs(point.y), metal::abs(point.z));
    return point + normal * metal::max(bias, 8.0F * FLT_EPSILON * magnitude);
}

static inline auto surface_delta(const metal::texture2d<float, metal::access::read> positions, const uint2 position, const float3 center, const int2 offset) -> float3 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float4 next = clamped(positions, int2(position) + offset);
    const float4 previous = clamped(positions, int2(position) - offset);
    const float3 forward = next.xyz - center;
    const float3 backward = center - previous.xyz;
    const float2 squared(metal::length_squared(forward), metal::length_squared(backward));
    const float2 span = metal::select(float2(INFINITY), squared, float2(next.w, previous.w) > 0.0F && squared > 0.0F);
    return metal::isfinite(metal::min(span.x, span.y)) ? (span.x <= span.y ? forward : backward) : float3(0.0F);
}

// --- [SAMPLES]

static inline auto cap_direction(const float2 bearing, const float offset) -> float3 { return float3(bearing * metal::sqrt(metal::max(0.0F, offset * (2.0F - offset))), 1.0F - offset); }

static inline auto cone_offset(const metal::float3x3 frame, const float offset, const float azimuth) -> float3 {
    const float turn = 2.0F * azimuth;
    return frame * cap_direction(float2(metal::fast::cospi(turn), metal::fast::sinpi(turn)), offset);
}

static inline auto cone_sample(const metal::float3x3 frame, const float cosine, const float azimuth) -> float3 { return cone_offset(frame, 1.0F - cosine, azimuth); }

static inline auto progressive_sample(const uint index, const float2 scramble) -> float2 {
    const uint2 sequence(index * 0x9E3779B9U, metal::reverse_bits(index));
    return metal::fract(scramble + unit_draws(sequence));
}

static inline auto random_pixel(const uint2 position, const uint sequence) -> float2 { return unit_draws(int4(int2(position), 0, 0), sequence).xy; }

}

#endif
