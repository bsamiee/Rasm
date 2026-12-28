#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "region.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto placed(const Surface_location at, const constant Material_region& region) -> Surface_location {
    return {rotated(region.turn, at.point) + float3(region.origin), rotated(region.turn, at.dx), rotated(region.turn, at.dy)};
}

static inline auto planar(const float3 point, const float width) -> Surface_location { return {point, float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)}; }

static inline auto period_of(const constant Material_region& region) -> Pattern_period {
    const float2 length = region.texel * metal::select(float2(0.0F), float2(extent_of(region)), wraps(region.domain, metal_wrap_mode_code_periodic));
    return {length, region.stretch};
}

#endif
