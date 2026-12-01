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
                          constant FogLayer& terms [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const Optional<Ray> sight = ray(terms.Lens, window_of(terms.Lens), float2(position) + 0.5f);
    const float path = extinction_path(depth.read(position).r / -sight.Value.Direction.z, terms.Start, terms.Attenuation, terms.Cutoff);
    const float4 point = float4(transform(terms.Frame) * float3(float2(position), 1.0f), 0.0f, path);
    const float density = terms.Variation == 0.0f || metal::isinf(path) ? 1.0f : metal::max(1.0f + terms.Variation * (2.0f * noise_sample(terms.Noise, point, seeded(terms.Seed)).Value - 1.0f), 0.0f);
    const float coverage = sight.HasValue ? extinction(path, density) : 0.0f;
    const float4 medium = ramp_sample(colors, 0u, colors.get_width(), 0.0f, coverage);
    const float opacity = coverage * medium.a;
    output.write(float4(medium.rgb * opacity, opacity), position);
}

[[kernel]] void starfield_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                                constant StarfieldLayer& terms [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(terms.Seed);
    const float2 point = transform(terms.Frame) * float3(float2(position), 1.0f);
    const NoiseSample star = basis_sample(terms.Stars, float4(point / terms.StarScale, 0.0f, 0.0f), branch(field, 2u));
    const float4 draw = white(4, star.Site, branch(field, 4u));
    const float steady = terms.Twinkle == 0.0f ? 1.0f : 1.0f - terms.Twinkle * basis_sample(terms.Glint, star.Site + float4(0.0f, 0.0f, 0.0f, terms.TwinklePhase), branch(field, 1u)).Value;
    const float3 shine =
        draw.y * metal::saturate(1.0f - star.Value * (terms.StarScale / terms.StarRadius)) * steady * metal::exp2(terms.StarExposure) * ramp_sample(colors, 0u, terms.StarColors, 0.0f, draw.x).rgb;
    const float level = terms.NebulaDensity == 0.0f ? 0.0f : noise_sample(terms.Nebula, float4(point, 0.0f, 0.0f), branch(field, 3u)).Value;
    const float4 cloud = ramp_sample(colors, terms.StarColors, colors.get_width() - terms.StarColors, 0.0f, level);
    const float3 nebula = terms.NebulaDensity == 0.0f ? float3(0.0f) : smootherstep(1.0f - terms.NebulaDensity, 1.0f, level) * cloud.a * metal::exp2(terms.NebulaExposure) * cloud.rgb;
    output.write(float4(shine + nebula, 1.0f), position);
}
