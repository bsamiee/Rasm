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

static inline auto plane_uv(const shader_view_plane surface, const float3 point) -> float2 { return shading::plane_uv(surface.origin, surface.across, surface.up, point); }

static inline auto plane_hit(const shader_view_plane surface, const shading::Ray_segment ray) -> float { return shading::plane_hit(surface.origin, surface.across, surface.up, ray); }

static inline auto reduced_depth(const metal::texture2d<float, metal::access::read> source, const uint2 at) -> float {
    const uint4 bounds = Mip_grid{texture_extent(source), 1U}.bounds(at);
    const uint2 span = bounds.zw - bounds.xy;
    const auto horizontal = [&](const uint y) {
        const auto [left, right] = source.block_read<2, 1>(int2(uint2(bounds.x, y)));
        const float pair = metal::min(left.r, right.r);
        return span.x > 2U ? metal::min(pair, source.read(uint2(bounds.z - 1U, y)).r) : pair;
    };
    const auto vertical = [&] {
        const auto [top, bottom] = source.block_read<1, 2>(int2(bounds.xy));
        const float pair = metal::min(top.r, bottom.r);
        return span.y > 2U ? metal::min(pair, source.read(uint2(bounds.x, bounds.w - 1U)).r) : pair;
    };
    return span.x > 1U   ? fold(bounds.y, bounds.w, 1U, float(INFINITY), [&](const uint y, const float held) { return metal::min(held, horizontal(y)); })
           : span.y > 1U ? vertical()
                         : source.read(bounds.xy).r;
}

}

#endif
