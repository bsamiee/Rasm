#pragma once

#include <metal_stdlib>

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cell_at(const float2 point, const float cell_size, const uint2 grid) -> uint2 {
    const float2 local = point / cell_size;
    return uint2(metal::clamp(metal::select(float2(0.0F), local, metal::isfinite(local)), 0.0F, float2(grid - 1U)));
}
