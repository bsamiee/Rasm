#pragma once

#include "graphics/shading/color/transfers.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Imaging_transfer {
    shading_transfer curve;
    uint32_t inverted MEANING("1 turns codes into light, 0 light into codes");
} Imaging_transfer;

static_assert(sizeof(Imaging_transfer) == 236U && alignof(Imaging_transfer) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline Log_curve_parameters agx_log_curve(void) {
    const float below = 10.0F;
    const float above = 15.0F;
    const float slope = 1.0F / (below + above);
#ifdef __METAL_VERSION__
    const float black = 0.18F * metal::exp2(-below);
    const float offset = -slope * metal::log2(black);
#else
    const float black = 0.18F * __builtin_exp2f(-below);
    const float offset = -slope * __builtin_log2f(black);
#endif
    const float toe = slope / (black * 0x1.62E430p-1F);
    const Log_curve_parameters curve = {
        .log2_slope = {slope, slope, slope},
        .log_side_offset = {offset, offset, offset},
        .linear_side_slope = {1.0F, 1.0F, 1.0F},
        .linear_side_offset = {0.0F, 0.0F, 0.0F},
        .has_camera = 1U,
        .linear_side_break = {black, black, black},
        .linear_slope = {toe, toe, toe},
    };
    return curve;
}

#ifdef __METAL_VERSION__
inline auto transferred(const float3 color, const Imaging_transfer step) -> float3 { return transfer_applied(color, step.curve, step.inverted != 0U); }
#endif
