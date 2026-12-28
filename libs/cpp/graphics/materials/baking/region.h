#pragma once

#ifdef __METAL_VERSION__

#include "graphics/materials/bake.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto extent_of(const constant Material_region& region) -> uint2 { return uint2(region.extent.x, region.extent.y); }

static inline auto mapped_pixel(const constant Material_region& region, const uint2 pixel) -> uint2 { return pixel - uint2(region.first.x, region.first.y) + uint2(region.mapped.x, region.mapped.y); }

static inline auto continued_pixel(const constant Material_region& region, const uint2 pixel) -> uint2 { return pixel + extent_of(region) * uint2(region.continued.x, region.continued.y); }

#endif
