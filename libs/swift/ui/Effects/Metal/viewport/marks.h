#pragma once

#include <metal_stdlib>

#include "graphics/shading/fields.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace viewport {

static inline auto periodic_distance(const float level) -> float { return metal::abs(level - metal::round(level)); }

static inline auto line_coverage(const float distance, const float footprint, const float width) -> float {
    const float scale = metal::max(footprint, FLT_MIN);
    return sdf_aa_stroke(distance / scale, width, 1.0F);
}

static inline auto isoline(const float level, const float footprint, const float width, const float index_step) -> float {
    const float minor = line_coverage(periodic_distance(level), footprint, width);
    const float major = line_coverage(periodic_distance(level / index_step) * index_step, footprint, 1.8F * width);
    const float resolved = 1.0F - metal::smoothstep(0.35F, 0.75F, footprint);
    return metal::max(minor * resolved, major * (1.0F - metal::smoothstep(0.35F, 0.75F, footprint / index_step))) * metal::step(1e-7F, footprint);
}

}
