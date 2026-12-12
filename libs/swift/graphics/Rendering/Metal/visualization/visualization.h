#pragma once

#include <metal_stdlib>

#include "graphics/shading/sampling.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Visualization_ramp {
    const constant float4* colors;

    auto read(const uint2 at) const -> float4 { return colors[at.x]; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto visualization_ramp(const constant float4* const colors, const uint count, const float value) -> float4 { return ramp_sample(Visualization_ramp{colors}, 0U, count, 0.0F, value); }

static inline auto viz_size(const metal::texture2d<float, metal::access::write> output) -> float2 { return float2(output.get_width(), output.get_height()); }
