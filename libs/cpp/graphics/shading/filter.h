#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto footprint_taps(const float footprint, const float budget) -> float { return metal::max(1.0F, metal::min(metal::ceil(footprint), metal::floor(budget))); }

static inline auto blur_average(const metal::float2x4 sum) -> float4 { return safe_div(float4(sum[0]), float4(sum[1])); }

#endif
