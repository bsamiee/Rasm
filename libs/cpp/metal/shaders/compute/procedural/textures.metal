#include "metal/shaders/compute/procedural/textures.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto vortex_shaped(constant Noise_layer& parameters, const float2 point) -> float4 {
    const float radius = metal::length(point);
    const float azimuth = metal::atan2(point.y, point.x) / (2.0F * M_PI_F);
    const float angular = period_product(azimuth, float(parameters.arms));
    const float twist = period_product(parameters.twist / (2.0F * M_PI_F), 1.0F - radius / parameters.radius);
    const float turns = angular + twist + parameters.turns;
    const float reach = metal::min(radius, parameters.radius);
    return float4(reach * metal::cospi(2.0F * turns), reach * metal::sinpi(2.0F * turns), reach * parameters.tunnel, 0.0F);
}

inline auto warped(constant Noise_layer& parameters, const float4 at, const uint field) -> float4 {
    const float2 drawn = float2(noise_sample(parameters.warp_basis, at, branch(field, 1U)).value, noise_sample(parameters.warp_basis, at, branch(field, 2U)).value);
    return at + float4(2.0F * parameters.warp * (drawn - 0.5F), 0.0F, 0.0F);
}

inline auto envelope_rim(constant Noise_layer& parameters, const float2 point) -> float {
    const float edge = metal::max(1.0F - metal::length(point / float2(parameters.envelope)), 0.0F);
    return 1.0F - edge * edge;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void noise_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                            constant Noise_layer& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.seed);
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const float4 shaped = parameters.has_vortex_shape != 0 ? vortex_shaped(parameters, point) : float4(point, 0.0F, 0.0F);
    const float level = noise_sample(parameters.noise, parameters.warp == 0.0F ? shaped : warped(parameters, shaped, field), branch(field, 0U)).value;
    const float4 color = ramp_sample(colors, 0U, parameters.colors, 0.0F, level - (parameters.has_envelope != 0 ? envelope_rim(parameters, point) : 0.0F));
    const uint glow = colors.get_width() - parameters.colors;
    const float3 light = glow > 0U ? ramp_sample(colors, parameters.colors, glow, 0.0F, color.a).rgb : color.rgb;
    const float opacity = parameters.has_extinction != 0 ? optical_coverage(parameters.extinction * color.a) : color.a;
    output.write(float4(light * opacity, opacity), position);
}
