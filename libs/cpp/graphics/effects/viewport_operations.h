#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/geometry.h"
#include "viewport.h"

#pragma METAL fp math_mode(relaxed)

namespace viewport {

struct Ray {
    float3 origin;
    float3 direction;
};

static inline auto unit(const float3 v) -> float3 { return shading::unit(v); }

static inline auto sample_position(const uint2 p) -> float2 { return shading::sample_position(p); }

static inline auto inside(const float2 pixel, const uint2 size) -> bool { return shading::inside_extent(pixel, size); }

static inline auto clip_to_ndc(const float2 pixel, const float2 size) -> float2 { return shading::clip_to_ndc(pixel, size); }

static inline auto ndc_to_pixel(const float2 ndc, const float2 size) -> float2 { return shading::ndc_to_pixel(ndc, size); }

static inline auto on_screen(const float4 clip, const uint2 size) -> float4 { return shading::on_screen(clip, size); }

static inline auto project(const shader_view_camera view, const uint2 size, const float3 world) -> float4 { return shading::project_point(view.projection, size, world); }

static inline auto unproject(const shader_view_camera view, const uint2 size, const float3 pixel) -> float3 { return shading::unproject_point(view.inverse, size, pixel); }

static inline auto view_ray(const shader_view_camera view, const uint2 size, const float2 pixel) -> Ray {
    const shading::Ray_segment segment = shading::screen_ray(view.inverse, size, pixel);
    return {segment.origin, segment.direction};
}

static inline auto view_depth(const shader_view_camera view, const float3 p) -> float { return shading::view_depth_along(view.origin, view.forward, p); }

static inline auto scene_depth(const metal::float4x4 projection, const float4 world) -> float { return shading::scene_depth(projection, world); }

static inline auto positive_depth(const shader_view_camera view, const float4 p) -> float { return shading::positive_depth_along(view.origin, view.forward, p); }

static inline auto plane_uv(const shader_view_plane surface, const float3 point) -> float2 { return shading::plane_uv(surface.origin, surface.across, surface.up, point); }

static inline auto plane_hit(const shader_view_plane surface, const Ray ray) -> float {
    return shading::plane_hit(surface.origin, surface.across, surface.up, shading::Ray_segment{ray.origin, ray.direction});
}

static inline auto across(const float3 normal) -> float3 { return shading::across(normal); }

static inline auto with_coverage(const float4 color, const float coverage) -> float4 { return shading::with_coverage(color, coverage); }

static inline auto surface_delta(const metal::texture2d<float, metal::access::read> positions, const uint2 p, const float3 center, const int2 offset) -> float3 {
    return shading::surface_delta(positions, p, center, offset);
}

static inline auto random_pixel(const uint2 p, const uint sequence) -> float2 { return shading::random_pixel(p, sequence); }

}

#endif
