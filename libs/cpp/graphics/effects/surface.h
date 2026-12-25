#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/surface_location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto traced(const metal::texture2d<float, metal::access::read> positions, const metal::texture2d<uint, metal::access::read> charts, const uint2 pixel, const shader_surface_finish finish)
    -> Traced_location {
    const auto place = surface_steps(positions, pixel, positions.read(pixel), same_chart(charts, pixel));
    const auto geometry = place.geometry * float3(finish.projected_scale);
    const auto turn = metal_packed_quaternion(safe_normalize(finish.projection));
    const auto pattern = Surface_location{rotated(turn, geometry.point) + finish.origin.xyz, rotated(turn, geometry.dx), rotated(turn, geometry.dy)};
    return {pattern, geometry, place.source, place.coverage, place.neighbor};
}

static inline auto material_plane(const float3 origin, const float scale, const uint2 pixel) -> Traced_location {
    const Surface_location at{origin + float3((float2(pixel) + 0.5F) * scale, 0.0F), float3(scale, 0.0F, 0.0F), float3(0.0F, scale, 0.0F)};
    return {at, at, float4(0.0F, 0.0F, 0.0F, 1.0F), 1.0F, int2(1)};
}

#endif
