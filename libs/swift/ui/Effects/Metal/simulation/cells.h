#pragma once

#include <metal_stdlib>

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cell_at(const float2 point, const float cell_size, const uint2 grid) -> uint2 {
    const float2 local = point / cell_size;
    const float2 bounded = metal::clamp(metal::select(float2(0.0F), local, metal::isfinite(local)), 0.0F, metal::nextafter(float2(metal::numeric_limits<uint>::max()), float2(0.0F)));
    return metal::min(uint2(bounded), grid - 1U);
}
