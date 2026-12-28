#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto combine_curvatures(const float2 relief, const float2 mesh) -> float2 {
    const float2 spans(relief.x - relief.y, mesh.x - mesh.y);
    const float narrowing = safe_div(spans.x * spans.y, spans.x + spans.y + metal::length(spans));
    return relief + mesh + float2(-narrowing, narrowing);
}

#endif
