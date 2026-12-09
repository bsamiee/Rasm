#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Gamut_compression_parameters {
    packed_float3 threshold;
    packed_float3 limit;
    float power;
    uint32_t inverted;
} Gamut_compression_parameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto gamut_compression_applied(const float3 color, const device Gamut_compression_parameters& parameters) -> float3 {
    const float achromatic = metal::max3(color.r, color.g, color.b);
    const float reach = metal::abs(achromatic);
    if (reach == 0.0F) {
        return float3(0.0F);
    }
    const float3 distance = metal::copysign(1.0F, achromatic) - color / reach;
    const float3 threshold = float3(parameters.threshold);
    const bool3 in_gamut = distance <= threshold;
    if (metal::all(in_gamut)) {
        return color;
    }
    const float power = parameters.power;
    const float3 scale = (1.0F - threshold) / metal::powr(1.0F - metal::powr((1.0F - threshold) / (float3(parameters.limit) - threshold), power), 1.0F / power);
    const float3 over = metal::max((distance - threshold) / scale, 0.0F);
    const bool inverted = parameters.inverted != 0U;
    const float3 magnitude = inverted ? metal::min(over, 1.0F) : metal::select(over, 1.0F / over, over > 1.0F);
    const float3 raised = metal::powr(magnitude, power);
    const float3 fraction = inverted ? metal::powr(raised / (1.0F - raised), 1.0F / power) : metal::select(over, float3(1.0F), over > 1.0F) / metal::powr(1.0F + raised, 1.0F / power);
    const bool3 unchanged = in_gamut || (inverted && over >= 1.0F);
    return metal::select(metal::fma(threshold + scale * fraction, float3(-reach), float3(achromatic)), color, unchanged);
}
#endif
