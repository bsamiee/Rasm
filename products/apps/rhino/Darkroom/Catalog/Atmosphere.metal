#include <Fields.h>
#include <Grading.h>
#include <Hash.h>
#include <Noise.h>
#include <Projections.h>
#include <ShaderTypes.h>

#include "Atmosphere.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void fog_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                          metal::texture2d<float, metal::access::read> depth [[texture(2)]],
                          constant FogLayer& parameters [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const Optional<Ray> sight = ray(parameters.Lens, window_of(parameters.Lens), float2(position) + 0.5f);
    const float path = extinction_path(depth.read(position).r / -sight.Value.Direction.z, parameters.Start, parameters.Attenuation, parameters.Cutoff);
    const float4 point = float4(transform(parameters.Frame) * float3(float2(position), 1.0f), 0.0f, path);
    const float density = parameters.Variation == 0.0f || metal::isinf(path)
                              ? 1.0f
                              : metal::max(1.0f + parameters.Variation * (2.0f * noise_sample(parameters.Noise, point, seeded(parameters.Seed)).Value - 1.0f), 0.0f);
    const float coverage = sight.HasValue ? extinction(path, density) : 0.0f;
    const float4 medium = ramp_sample(colors, 0u, colors.get_width(), 0.0f, coverage);
    const float opacity = coverage * medium.a;
    output.write(float4(medium.rgb * opacity, opacity), position);
}

[[kernel]] void starfield_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                                constant StarfieldLayer& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.Seed);
    const float2 point = transform(parameters.Frame) * float3(float2(position), 1.0f);
    const NoiseSample star = basis_sample(parameters.Stars, float4(point / parameters.StarScale, 0.0f, 0.0f), branch(field, 2u));
    const float4 draw = white(4, star.Site, branch(field, 4u));
    const float steady =
        parameters.Twinkle == 0.0f ? 1.0f : 1.0f - parameters.Twinkle * basis_sample(parameters.Glint, star.Site + float4(0.0f, 0.0f, 0.0f, parameters.TwinklePhase), branch(field, 1u)).Value;
    const float3 shine = draw.y * metal::saturate(1.0f - star.Value * (parameters.StarScale / parameters.StarRadius)) * steady * metal::exp2(parameters.StarExposure)
                         * ramp_sample(colors, 0u, parameters.StarColors, 0.0f, draw.x).rgb;
    const float level = parameters.NebulaDensity == 0.0f ? 0.0f : noise_sample(parameters.Nebula, float4(point, 0.0f, 0.0f), branch(field, 3u)).Value;
    const float4 cloud = ramp_sample(colors, parameters.StarColors, colors.get_width() - parameters.StarColors, 0.0f, level);
    const float3 nebula = parameters.NebulaDensity == 0.0f ? float3(0.0f) : smootherstep(1.0f - parameters.NebulaDensity, 1.0f, level) * cloud.a * metal::exp2(parameters.NebulaExposure) * cloud.rgb;
    output.write(float4(shine + nebula, 1.0f), position);
}
