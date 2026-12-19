#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/procedural/atmosphere.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/stars.h"
#include "graphics/shading/varying.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void fog_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Fog_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixel = float2(position) + 0.5F;
    const float2 uv = pixel / float2(texture_extent(output));
    const float density = metal::max(varied(parameters.density, uv), 0.0F);
    const auto fogged = [&] {
        const Ray sight = ray(parameters.lens, window_of(parameters.lens), pixel);
        const float raw = depth.read(position).r;
        const float projection = view_depth(parameters.lens, sight.direction);
        const float distance = surface_depth(raw) && projection > 0.0F ? raw / projection : raw >= depth_background_limit ? INFINITY : 0.0F;
        const auto attenuated = [&] {
            const float path = fog_path(parameters, sight, distance) * density;
            const auto modulated = [&] {
                const float4 point = float4(transform(parameters.frame) * float3(float2(position), 1.0F), 0.0F, path);
                const float level = noise_sample(parameters.noise, point, seeded(parameters.seed)).value;
                return path * metal::max(1.0F + parameters.variation * (2.0F * level - 1.0F), 0.0F);
            };
            const float coverage = metal::isinf(path) ? 1.0F : optical_coverage(parameters.variation > 0.0F && path > 0.0F ? modulated() : path);
            const float4 color = ramp_sample(colors, 0U, colors.get_width(), 0.0F, coverage);
            const float light = parameters.glow > 0.0F ? fog_light(parameters, sight.direction) : 1.0F;
            return premultiply(float4(color.rgb * light, color.a), coverage);
        };
        return distance > parameters.start && distance <= parameters.cutoff ? attenuated() : float4(0.0F);
    };
    output.write(density > 0.0F && parameters.extinction > 0.0F ? fogged() : float4(0.0F), position);
}

static inline auto starfield_radiance(constant Starfield_layer& parameters, const metal_table_texture colors, const float2 position, const float fallback_pixel) -> float3 {
    const metal::float3x2 frame = transform(parameters.frame);
    const float2 at = frame * float3(position, 1.0F);
    const auto footprint = [&] {
        const float2 widths(metal::length_squared(frame[0]), metal::length_squared(frame[1]));
        const float skew = 2.0F * metal::dot(frame[0], frame[1]);
        return metal::sqrt(0.5F * (widths.x + widths.y + metal::length(float2(widths.x - widths.y, skew))));
    };
    const float transformed_pixel = footprint();
    const float pixel = transformed_pixel > 0.0F && metal::isfinite(transformed_pixel) ? transformed_pixel : fallback_pixel;
    const uint field = seeded(parameters.stars.elements.seed);
    const metal::float3x2 within = transform(parameters.within);
    const auto read = [within](const metal_varying_parameters number, const float2 site) __attribute__((always_inline)) { return varied(number, within * float3(site, 1.0F)); };
    const uint palette_size = colors.get_width();
    const uint star_colors = metal::min(parameters.star_colors, palette_size);
    const auto tint = [&](const float draw) __attribute__((always_inline)) { return ramp_sample(colors, 0U, star_colors, 0.0F, draw).rgb; };
    const auto cloud = [&](const metal_noise_source_parameters source, const uint lane) { return noise_sample(source, float4(at, 0.0F, 0.0F), branch(field, lane)).value; };
    const bool glowing = parameters.nebula_gain > 0.0F && parameters.nebula_density > 0.0F && star_colors < palette_size;
    const bool dusty = parameters.dust > 0.0F;
    const metal_varying_parameters density = parameters.stars.elements.density;
    const bool aligned = (glowing && parameters.nebula_alignment > 0.0F) || (dusty && parameters.dust_alignment > 0.0F);
    const float body = aligned ? metal::saturate(read(metal_varying_parameters{density.coverage, 1.0F, density.least}, at)) : 1.0F;
    const auto envelope = [&](const metal_table_texture mask, const float influence) {
        const float coverage = metal::is_null_texture(mask) ? 1.0F : coverage_read(mask, within * float3(at, 1.0F));
        return metal::mix(1.0F, body, influence) * coverage;
    };
    const float cloud_density = glowing ? envelope(parameters.nebula_mask, parameters.nebula_alignment) : 0.0F;
    const float dust_density = dusty ? envelope(parameters.dust_mask, parameters.dust_alignment) : 0.0F;
    const auto emission = [&] {
        const float level = cloud(parameters.nebula, 3U);
        const float4 hue = ramp_sample(colors, star_colors, palette_size - star_colors, 0.0F, level);
        const float intensity = smootherstep(1.0F - parameters.nebula_density, 1.0F, level) * hue.a * parameters.nebula_gain;
        return hue.rgb * intensity * metal::fast::powr(cloud_density, parameters.nebula_power);
    };
    const auto absorption = [&] {
        const float level = cloud(parameters.dust_noise, 4U);
        const float band = parameters.dust_band.x < parameters.dust_band.y ? metal::smoothstep(parameters.dust_band.x, parameters.dust_band.y, level) : metal::step(parameters.dust_band.x, level);
        return metal::fast::exp(-(parameters.dust * dust_density * band) * float3(parameters.extinction));
    };
    const float3 stars =
        star_colors > 0U ? star_light(parameters.stars, at, pixel, read, tint, parameters.jitter, parameters.variation, parameters.spike_rotation, parameters.spike_width) : float3(0.0F);
    const float3 nebula = cloud_density > 0.0F ? emission() : float3(0.0F);
    return (stars + nebula) * (dust_density > 0.0F ? absorption() : float3(1.0F));
}

[[kernel]] void starfield_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal_table_texture colors [[texture(1)]], constant Starfield_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    output.write(float4(starfield_radiance(parameters, colors, float2(position), 1.0F / float(metal::min(extent.x, extent.y))), parameters.dimming), position);
}
