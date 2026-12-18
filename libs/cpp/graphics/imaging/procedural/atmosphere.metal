#include <metal_stdlib>

#include "graphics/imaging/procedural/atmosphere.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/stars.h"
#include "graphics/shading/varying.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void fog_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Fog_layer& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 pixel = float2(position) + 0.5F;
    const float2 uv = pixel / float2(texture_extent(output));
    const float density = metal::max(varied(parameters.density, uv), 0.0F);
    const auto fogged = [&] {
        const Ray sight = ray(parameters.lens, window_of(parameters.lens), pixel);
        const float raw = depth.read(position).r;
        const float distance = surface_depth(raw) ? raw / view_depth(parameters.lens, sight.direction) : raw >= depth_background_limit || metal::isinf(raw) ? INFINITY : 0.0F;
        const auto attenuated = [&] {
            const float path = fog_path(parameters, sight, distance) * density;
            const auto modulated = [&] {
                const float4 point = float4(transform(parameters.frame) * float3(float2(position), 1.0F), 0.0F, path);
                const float level = noise_sample(parameters.noise, point, seeded(parameters.seed)).value;
                return path * metal::max(1.0F + parameters.variation * (2.0F * level - 1.0F), 0.0F);
            };
            const float coverage = metal::isinf(path) ? 1.0F : optical_coverage(parameters.variation == 0.0F ? path : modulated());
            const float4 color = ramp_sample(colors, 0U, colors.get_width(), 0.0F, coverage);
            const float light = parameters.glow > 0.0F ? fog_light(parameters, sight.direction) : 1.0F;
            return premultiply(float4(color.rgb * light, color.a), coverage);
        };
        return distance > parameters.start && distance <= parameters.cutoff ? attenuated() : float4(0.0F);
    };
    output.write(density > 0.0F && parameters.extinction > 0.0F ? fogged() : float4(0.0F), position);
}

[[kernel]] void starfield_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    constant Starfield_layer& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint field = seeded(parameters.stars.elements.seed);
    const float2 extent = float2(texture_extent(output));
    const float2 at = transform(parameters.frame) * float3(float2(position), 1.0F);
    const auto read = [within = transform(parameters.within)](const metal_varying_parameters number, const float2 site)
                          __attribute__((always_inline)) { return varied(number, within * float3(site, 1.0F)); };
    const auto tint = [&](const float draw) { return ramp_sample(colors, 0U, parameters.star_colors, 0.0F, draw).rgb; };
    const auto cloud = [&](const uint lane) { return noise_sample(parameters.nebula, float4(at, 0.0F, 0.0F), branch(field, lane)).value; };
    const bool glowing = parameters.nebula_gain > 0.0F && parameters.nebula_density > 0.0F;
    const bool dusty = parameters.dust > 0.0F;
    const metal_varying_parameters density = parameters.stars.elements.density;
    const float body = glowing || dusty ? read(metal_varying_parameters{density.coverage, 1.0F, density.least}, at) : 0.0F;
    const auto clouded = [&]() -> float3 {
        const float level = cloud(3U);
        const float4 glow = ramp_sample(colors, parameters.star_colors, colors.get_width() - parameters.star_colors, 0.0F, level);
        return smootherstep(1.0F - parameters.nebula_density, 1.0F, level) * glow.a * parameters.nebula_gain * body * body * glow.rgb;
    };
    const float3 nebula = glowing && body > 0.0F ? clouded() : float3(0.0F);
    const float3 passed = dusty && body > 0.0F ? metal::fast::exp(-parameters.dust * body * metal::smoothstep(0.42F, 0.68F, cloud(4U)) * float3(0.8F, 1.0F, 1.3F)) : float3(1.0F);
    output.write(float4((star_light(parameters.stars, at, 1.0F / metal::min(extent.x, extent.y), read, tint) + nebula) * passed, parameters.dimming), position);
}
