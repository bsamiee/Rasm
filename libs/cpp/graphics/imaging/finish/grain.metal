#include "graphics/imaging/finish/grain.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Photon_noise_parameters parameters = parameters_of<Photon_noise_parameters>(step);
    const float4 straight = unpremultiply_translucent(color);
    const float4 levels = float4(straight.rgb, metal::dot(float3(parameters.luminance), straight.rgb));
    const float4 draws = float4(parameters.mix) * normal_draws(int4(int2(position), 0, 0), seeded(parameters.seed));
    const float4 noise = draws * metal::fast::sqrt(parameters.shot * metal::max(levels, 0.0F) + parameters.read);
    const float3 change = noise.xyz + noise.w;
    return metal::all(change == 0.0F) ? color : premultiply_translucent(float4(straight.rgb + change, straight.a));
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Grain_parameters parameters = parameters_of<Grain_parameters>(step);
    const float level = metal::max(metal::dot(float3(parameters.luminance), unpremultiply_translucent(color).rgb), 0.0F);
    const float2 passed = metal::smoothstep(0.0F, 1.0F, (level - float2(0.0F, parameters.onset)) * float2(parameters.slopes));
    const float3 zones = float3(1.0F - passed.x, passed.x - passed.y, passed.y);
    const float weight = metal::dot(zones, float3(parameters.shadows, parameters.midtones, parameters.highlights));
    const auto exposed = [&] {
        const float4 exponents = float4(parameters.mix) * parameters.draws.read(position);
        const float3 gain = metal::fast::exp(exponents.xyz + (exponents.w - parameters.bias));
        return float4(color.rgb * metal::mix(float3(1.0F), gain, weight), color.a);
    };
    return weight == 0.0F ? color : exposed();
}
