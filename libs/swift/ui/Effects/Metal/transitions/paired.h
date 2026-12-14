#pragma once

#include "graphics/effects/pair.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto paired_colors(const shader_paired_transition_uniforms stored, const float4 tint, const float4 ground) -> shader_paired_transition_uniforms {
    return {stored.parameters,
        stored.timing,
        stored.from_rect,
        stored.to_rect,
        tint,
        ground,
        stored.field_size,
        stored.progress,
        stored.taps,
        stored.field,
        stored.seed,
        stored.invert,
        stored.pixel_formats};
}

static inline auto paired_linear(const float4 color) -> float4 { return float4(display_decoded(color.rgb, 1U), color.a); }
