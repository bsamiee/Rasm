#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/geometry.h"
#include "graphics/shading/sampling.h"
#include "viewport.h"

namespace viewport {

// --- [TYPES] ---------------------------------------------------------------------------

struct Mip_grid {
    uint2 base;
    uint level;

    auto extent() const -> uint2 { return metal::max(uint2(1U), base >> level); }

    auto cell(const uint2 at) const -> uint2 { return metal::min(at >> level, extent() - 1U); }

    auto bounds(const uint2 at) const -> uint4 {
        const uint2 end = at + 1U;
        return uint4(at << level, metal::select(end << level, base, end == extent()));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto project(const shader_view_camera view, const uint2 size, const float3 world) -> float4 { return shading::project_point(view.projection, size, world); }

static inline auto unproject(const shader_view_camera view, const uint2 size, const float3 pixel) -> float3 { return shading::unproject_point(view.inverse, size, pixel); }

static inline auto view_ray(const shader_view_camera view, const uint2 size, const float2 pixel) -> shading::Ray_segment { return shading::screen_ray(view.inverse, size, pixel); }

static inline auto view_depth(const shader_view_camera view, const float3 p) -> float { return shading::view_depth_along(view.origin, view.forward, p); }

static inline auto positive_depth(const shader_view_camera view, const float4 p) -> float { return shading::positive_depth_along(view.origin, view.forward, p); }

static inline auto surface_distance(const shader_view_camera view, const uint2 size, const uint2 at, const float depth) -> float {
    return depth < 1.0F ? metal::max(view_depth(view, unproject(view, size, float3(shading::sample_position(at), depth))), FLT_MIN) : INFINITY;
}

static inline auto brought_forward(const float4 clip, const float bias) -> float4 { return float4(clip.xy, metal::fma(-bias, clip.w, clip.z), clip.w); }

static inline auto plane_uv(const shader_view_plane surface, const float3 point) -> float2 { return shading::plane_uv(surface.origin, surface.across, surface.up, point); }

static inline auto plane_hit(const shader_view_plane surface, const shading::Ray_segment ray) -> float { return shading::plane_hit(surface.origin, surface.across, surface.up, ray); }

}

#endif
