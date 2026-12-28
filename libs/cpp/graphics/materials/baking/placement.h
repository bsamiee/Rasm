#pragma once

#ifdef __METAL_VERSION__

#include "graphics/materials/bake.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto placed(const Surface_location at, const material_placement placement) -> Surface_location {
    return {rotated(placement.turn, at.point) + float3(placement.origin), rotated(placement.turn, at.dx), rotated(placement.turn, at.dy)};
}

static inline auto planar(const float3 point, const float width) -> Surface_location { return {point, float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)}; }

#endif
