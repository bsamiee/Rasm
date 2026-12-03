#pragma once

#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct GamutCompressionParameters {
    packed_float3 Threshold;
    packed_float3 Limit;
    float Power;
    uint32_t Inverted;
} GamutCompressionParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto gamut_compression_applied(const float3 color, const device GamutCompressionParameters& parameters) -> float3 {
    const float3 threshold = float3(parameters.Threshold);
    const float power = parameters.Power;
    const float3 scale = (1.0F - threshold) / metal::powr(1.0F - metal::powr((1.0F - threshold) / (float3(parameters.Limit) - threshold), power), 1.0F / power);
    const float achromatic = metal::max3(color.r, color.g, color.b);
    const float reach = metal::abs(achromatic);
    const float3 distance = reach == 0.0F ? float3(0.0F) : (achromatic - color) / reach;
    const float3 over = metal::max((distance - threshold) / scale, 0.0F);
    const float3 raised = metal::powr(over, power);
    const float3 moved = threshold + scale * (parameters.Inverted != 0U ? metal::powr(raised / (1.0F - raised), 1.0F / power) : over / metal::powr(1.0F + raised, 1.0F / power));
    const float ceiling = parameters.Inverted != 0U ? 1.0F : metal::numeric_limits<float>::infinity();
    return achromatic - metal::select(metal::select(moved, distance, over >= ceiling), distance, distance < threshold) * reach;
}
#endif
