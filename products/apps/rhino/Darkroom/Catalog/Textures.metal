#include <Grading.h>
#include <Hash.h>
#include <Noise.h>
#include <ShaderTypes.h>

#include "Textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto vortex_shaped(constant NoiseLayer& terms, const float2 point) -> float4 {
    const float radius = metal::length(point);
    const float turns = metal::fract((metal::atan2(point.y, point.x) * float(terms.Arms) + terms.Twist * (1.0f - radius / terms.Radius)) / (2.0f * M_PI_F) + terms.Turns);
    const float reach = metal::min(radius, terms.Radius);
    return float4(reach * metal::cospi(2.0f * turns), reach * metal::sinpi(2.0f * turns), reach * terms.Tunnel, 0.0f);
}

inline auto warped(constant NoiseLayer& terms, const float4 at, const uint field) -> float4 {
    const float2 drawn = float2(noise_sample(terms.WarpBasis, at, branch(field, 1u)).Value, noise_sample(terms.WarpBasis, at, branch(field, 2u)).Value);
    return at + float4(2.0f * terms.Warp * (drawn - 0.5f), 0.0f, 0.0f);
}

inline auto envelope_rim(constant NoiseLayer& terms, const float2 point) -> float {
    const float edge = metal::max(1.0f - metal::length(point / float2(terms.Envelope)), 0.0f);
    return 1.0f - edge * edge;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void noise_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                            constant NoiseLayer& terms [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(terms.Seed);
    const float2 point = transform(terms.Frame) * float3(float2(position), 1.0f);
    const float4 shaped = terms.HasVortexShape != 0 ? vortex_shaped(terms, point) : float4(point, 0.0f, 0.0f);
    const float level = noise_sample(terms.Noise, terms.Warp == 0.0f ? shaped : warped(terms, shaped, field), branch(field, 0u)).Value;
    const float4 color = ramp_sample(colors, 0u, terms.Colors, 0.0f, level - (terms.HasEnvelope != 0 ? envelope_rim(terms, point) : 0.0f));
    const uint glow = colors.get_width() - terms.Colors;
    const float3 light = glow > 0u ? ramp_sample(colors, terms.Colors, glow, 0.0f, color.a).rgb : color.rgb;
    const float opacity = terms.HasExtinction != 0 ? 1.0f - metal::exp(-terms.Extinction * color.a) : color.a;
    output.write(float4(light * opacity, opacity), position);
}
