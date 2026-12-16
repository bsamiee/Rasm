#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Gamut_compression_parameters {
    packed_float3 threshold;
    packed_float3 scale;
    float power;
    uint32_t inverted;
} Gamut_compression_parameters;

static_assert(sizeof(Gamut_compression_parameters) == 32U && alignof(Gamut_compression_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto gamut_check_applied(const float3 color) -> float3 {
    const float least = metal::min3(color.r, color.g, color.b);
    const float peak = metal::max(metal::max3(color.r, color.g, color.b), -least);
    return least < 0.0F ? float3(peak, 0.0F, peak) : color;
}

inline auto gamut_compression_applied(const float3 color, const Gamut_compression_parameters parameters) -> float3 {
    const float achromatic = metal::max3(color.r, color.g, color.b);
    const float reach = metal::abs(achromatic);
    const float3 threshold = float3(parameters.threshold);
    const float3 distance = reach > 0.0F ? metal::copysign(1.0F, achromatic) - color / reach : float3(0.0F);
    const bool3 in_gamut = distance <= threshold;
    const auto compressed = [&] {
        const float3 scale = float3(parameters.scale);
        const bool inverted = parameters.inverted != 0U;
        const float3 over = metal::max((distance - threshold) / scale, 0.0F);
        const float3 bounded = metal::min(over, 1.0F);
        const float3 raised = metal::fast::powr(inverted ? bounded : 1.0F / metal::max(over, 1.0F) * bounded, parameters.power);
        const float3 base = inverted ? metal::select(1.0F - raised, float3(1.0F), over >= 1.0F) : 1.0F + raised;
        const float3 fraction = bounded * metal::fast::powr(base, -1.0F / parameters.power);
        return metal::select(metal::fma(metal::fma(scale, fraction, threshold), float3(-reach), float3(achromatic)), color, in_gamut || (inverted && over >= 1.0F));
    };
    return reach == 0.0F ? float3(0.0F) : metal::all(in_gamut) ? color : compressed();
}
#endif
