#include "metal/shaders/procedural/atmosphere.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void fog_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                          metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                          metal::texture2d<float, metal::access::read> depth [[texture(2)]],
                          constant FogLayer& parameters [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const Optional<Ray> sight = ray(parameters.Lens, window_of(parameters.Lens), float2(position) + 0.5F);
    const float path =
        sight.HasValue ? extinction_path(depth.read(position).r / view_depth(parameters.Lens, sight.Value.Direction), parameters.Start, parameters.Attenuation, parameters.Cutoff) : 0.0F;
    if (path == 0.0F) {
        output.write(float4(0.0F), position);
        return;
    }
    float density = 1.0F;
    if (parameters.Variation != 0.0F && !metal::isinf(path)) {
        const float4 point = float4(transform(parameters.Frame) * float3(float2(position), 1.0F), 0.0F, path);
        density = metal::max(1.0F + parameters.Variation * (2.0F * noise_sample(parameters.Noise, point, seeded(parameters.Seed)).Value - 1.0F), 0.0F);
    }
    const float coverage = extinction(path, density);
    const float4 medium = ramp_sample(colors, 0U, colors.get_width(), 0.0F, coverage);
    const float opacity = coverage * medium.a;
    output.write(float4(medium.rgb * opacity, opacity), position);
}

[[kernel]] void starfield_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                                constant StarfieldLayer& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.Seed);
    const float2 point = transform(parameters.Frame) * float3(float2(position), 1.0F);
    const NoiseSample star = basis_sample(parameters.Stars, float4(point / parameters.StarScale, 0.0F, 0.0F), branch(field, 2U));
    const float4 draw = white(4, star.Site, branch(field, 4U));
    const float steady =
        parameters.Twinkle == 0.0F ? 1.0F : 1.0F - parameters.Twinkle * basis_sample(parameters.Glint, star.Site + float4(0.0F, 0.0F, 0.0F, parameters.TwinklePhase), branch(field, 1U)).Value;
    const float3 shine = draw.y * metal::saturate(1.0F - star.Value * (parameters.StarScale / parameters.StarRadius)) * steady * metal::exp2(parameters.StarExposure)
                         * ramp_sample(colors, 0U, parameters.StarColors, 0.0F, draw.x).rgb;
    float3 nebula = float3(0.0F);
    if (parameters.NebulaDensity > 0.0F && parameters.StarColors < colors.get_width()) {
        const float level = noise_sample(parameters.Nebula, float4(point, 0.0F, 0.0F), branch(field, 3U)).Value;
        const float4 cloud = ramp_sample(colors, parameters.StarColors, colors.get_width() - parameters.StarColors, 0.0F, level);
        nebula = smootherstep(1.0F - parameters.NebulaDensity, 1.0F, level) * cloud.a * metal::exp2(parameters.NebulaExposure) * cloud.rgb;
    }
    output.write(float4(shine + nebula, 1.0F), position);
}
