#include "metal/shaders/procedural/textures.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto vortex_shaped(constant NoiseLayer& parameters, const float2 point) -> float4 {
    const float radius = metal::length(point);
    const float azimuth = metal::atan2(point.y, point.x) / (2.0F * M_PI_F);
    const float angular = period_product(azimuth, float(parameters.Arms));
    const float twist = period_product(parameters.Twist / (2.0F * M_PI_F), 1.0F - radius / parameters.Radius);
    const float turns = angular + twist + parameters.Turns;
    const float reach = metal::min(radius, parameters.Radius);
    return float4(reach * metal::cospi(2.0F * turns), reach * metal::sinpi(2.0F * turns), reach * parameters.Tunnel, 0.0F);
}

inline auto warped(constant NoiseLayer& parameters, const float4 at, const uint field) -> float4 {
    const float2 drawn = float2(noise_sample(parameters.WarpBasis, at, branch(field, 1U)).Value, noise_sample(parameters.WarpBasis, at, branch(field, 2U)).Value);
    return at + float4(2.0F * parameters.Warp * (drawn - 0.5F), 0.0F, 0.0F);
}

inline auto envelope_rim(constant NoiseLayer& parameters, const float2 point) -> float {
    const float edge = metal::max(1.0F - metal::length(point / float2(parameters.Envelope)), 0.0F);
    return 1.0F - edge * edge;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void noise_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                            constant NoiseLayer& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.Seed);
    const float2 point = transform(parameters.Frame) * float3(float2(position), 1.0F);
    const float4 shaped = parameters.HasVortexShape != 0 ? vortex_shaped(parameters, point) : float4(point, 0.0F, 0.0F);
    const float level = noise_sample(parameters.Noise, parameters.Warp == 0.0F ? shaped : warped(parameters, shaped, field), branch(field, 0U)).Value;
    const float4 color = ramp_sample(colors, 0U, parameters.Colors, 0.0F, level - (parameters.HasEnvelope != 0 ? envelope_rim(parameters, point) : 0.0F));
    const uint glow = colors.get_width() - parameters.Colors;
    const float3 light = glow > 0U ? ramp_sample(colors, parameters.Colors, glow, 0.0F, color.a).rgb : color.rgb;
    const float opacity = parameters.HasExtinction != 0 ? optical_coverage(parameters.Extinction * color.a) : color.a;
    output.write(float4(light * opacity, opacity), position);
}
