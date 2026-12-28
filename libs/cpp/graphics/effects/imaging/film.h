#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/effect.h"
#include "graphics/imaging/film/grain.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto drawn(const Picture_grain record, const Site at) -> float4 { return at.shown(apply_picture_grain(at.linear(at.color), uint2(metal::max(at.texel(), 0.0F)), record)); }

#endif
