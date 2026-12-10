#include "metal/shaders/compute/procedural/atmosphere.h"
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
                          constant Fog_layer& parameters [[buffer(0)]],
                          const uint2 position [[thread_position_in_grid]]) {
    const Optional<Ray> sight = ray(parameters.lens, window_of(parameters.lens), float2(position) + 0.5F);
    const float distance = depth.read(position).r / view_depth(parameters.lens, sight.value.direction);
    const float path = sight.has_value && distance > parameters.start && distance <= parameters.cutoff ? (distance - parameters.start) / parameters.attenuation : 0.0F;
    if (path == 0.0F) {
        output.write(float4(0.0F), position);
        return;
    }
    float density = 1.0F;
    if (parameters.variation != 0.0F && !metal::isinf(path)) {
        const float4 point = float4(transform(parameters.frame) * float3(float2(position), 1.0F), 0.0F, path);
        density = metal::max(1.0F + parameters.variation * (2.0F * noise_sample(parameters.noise, point, seeded(parameters.seed)).value - 1.0F), 0.0F);
    }
    const float coverage = metal::isinf(path) ? 1.0F : optical_coverage(path * density);
    const float4 medium = ramp_sample(colors, 0U, colors.get_width(), 0.0F, coverage);
    const float opacity = coverage * medium.a;
    output.write(float4(medium.rgb * opacity, opacity), position);
}

[[kernel]] void starfield_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> colors [[texture(1)]],
                                constant Starfield_layer& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.seed);
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const Noise_sample star = basis_sample(parameters.stars, float4(point / parameters.star_scale, 0.0F, 0.0F), branch(field, 2U));
    const float4 draw = white(4, star.site, branch(field, 4U));
    const float steady =
        parameters.twinkle == 0.0F ? 1.0F : 1.0F - parameters.twinkle * basis_sample(parameters.glint, star.site + float4(0.0F, 0.0F, 0.0F, parameters.twinkle_phase), branch(field, 1U)).value;
    const float3 shine = draw.y * metal::saturate(1.0F - star.value * (parameters.star_scale / parameters.star_radius)) * steady * metal::exp2(parameters.star_exposure)
                         * ramp_sample(colors, 0U, parameters.star_colors, 0.0F, draw.x).rgb;
    float3 nebula = float3(0.0F);
    if (parameters.nebula_density > 0.0F && parameters.star_colors < colors.get_width()) {
        const float level = noise_sample(parameters.nebula, float4(point, 0.0F, 0.0F), branch(field, 3U)).value;
        const float4 cloud = ramp_sample(colors, parameters.star_colors, colors.get_width() - parameters.star_colors, 0.0F, level);
        nebula = smootherstep(1.0F - parameters.nebula_density, 1.0F, level) * cloud.a * metal::exp2(parameters.nebula_exposure) * cloud.rgb;
    }
    output.write(float4(shine + nebula, 1.0F), position);
}
