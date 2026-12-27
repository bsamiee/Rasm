#pragma once

#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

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
    const auto mapped = [&] {
        const float3 threshold = float3(parameters.threshold);
        const float3 scale = float3(parameters.scale);
        const bool inverse = parameters.inverted != 0U;
        const float3 distance = metal::copysign(1.0F, achromatic) - color / reach;
        const float3 over = metal::max((distance - threshold) / scale, 0.0F);
        const bool3 active = distance > threshold && (!inverse || over < 1.0F);
        const auto bent = [&] {
            const float3 unit = metal::select(float3(0.0F), metal::min(over, 1.0F), active);
            const float3 argument = inverse ? unit : unit / metal::max(over, 1.0F);
            const float3 denominator = metal::fma(float3(inverse ? -1.0F : 1.0F), metal::powr(argument, parameters.power), float3(1.0F));
            const float3 shaped = unit * metal::powr(denominator, -1.0F / parameters.power);
            return metal::select(color, metal::fma(metal::fma(scale, shaped, threshold), float3(-reach), float3(achromatic)), active);
        };
        return metal::any(active) ? bent() : color;
    };
    return reach > 0.0F ? mapped() : float3(0.0F);
}
#endif
