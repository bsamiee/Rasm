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
    const float3 scale = (1.0f - threshold) / metal::powr(1.0f - metal::powr((1.0f - threshold) / (float3(parameters.Limit) - threshold), power), 1.0f / power);
    const float achromatic = metal::max3(color.r, color.g, color.b);
    const float reach = metal::abs(achromatic);
    const float3 distance = reach == 0.0f ? float3(0.0f) : (achromatic - color) / reach;
    const float3 over = metal::max((distance - threshold) / scale, 0.0f);
    const float3 raised = metal::powr(over, power);
    const float3 moved = threshold + scale * (parameters.Inverted != 0u ? metal::powr(raised / (1.0f - raised), 1.0f / power) : over / metal::powr(1.0f + raised, 1.0f / power));
    const float ceiling = parameters.Inverted != 0u ? 1.0f : metal::numeric_limits<float>::infinity();
    return achromatic - metal::select(metal::select(moved, distance, over >= ceiling), distance, distance < threshold) * reach;
}
#endif
