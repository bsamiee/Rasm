#include "graphics/imaging/finish/grain.h"
#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Photon_noise_parameters parameters = parameters_of<Photon_noise_parameters>(step);
    const float4 straight = unpremultiply(color, Alpha_association::stored);
    const float4 levels = float4(straight.rgb, metal::dot(float3(parameters.luminance), straight.rgb));
    const float4 draws = float4(parameters.mix) * normal_draws(int4(int2(position), 0, 0), seeded(parameters.seed));
    const float4 noise = draws * metal::sqrt(parameters.shot * metal::max(levels, 0.0F) + parameters.read);
    return premultiply(float4(straight.rgb + noise.xyz + noise.w, straight.a), Alpha_association::stored);
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Grain_parameters parameters = parameters_of<Grain_parameters>(step);
    const float level = metal::max(metal::dot(float3(parameters.luminance), unpremultiply(color, Alpha_association::stored).rgb), 0.0F);
    const float2 passed = metal::smoothstep(0.0F, 1.0F, (level - float2(0.0F, parameters.onset)) * float2(parameters.slopes));
    const float weight = parameters.shadows * (1.0F - passed.x) + parameters.midtones * (passed.x - passed.y) + parameters.highlights * passed.y;
    const float4 exponents = float4(parameters.mix) * parameters.draws.read(position);
    const float3 gain = metal::mix(float3(1.0F), metal::exp(exponents.xyz + (exponents.w - parameters.bias)), weight);
    return float4(color.rgb * gain, color.a);
}
