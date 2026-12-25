#include <metal_stdlib>

#include "graphics/imaging/procedural/atmosphere.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/stars.h"
#include "graphics/shading/transport.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto starfield_radiance(constant Starfield_layer& parameters, const metal_table_texture colors, const float2 position, const float fallback_pixel) -> float3 {
    const metal::float3x2 frame = transform(parameters.frame);
    const float2 at = frame * float3(position, 1.0F);
    const float transformed_pixel = noise_footprint(frame);
    const float pixel = transformed_pixel > 0.0F && metal::isfinite(transformed_pixel) ? transformed_pixel : fallback_pixel;
    const uint field = seeded(parameters.stars.population.elements.seed);
    const metal::float3x2 within = transform(parameters.within);
    const Scatter_frame read{within};
    const uint palette_size = colors.get_width();
    const uint star_colors = metal::min(parameters.star_colors, palette_size);
    const auto palette = [&](const uint sample) { return premultiply(colors.read(uint2(sample, 0U))).rgb; };
    const auto tint = [&](const float draw) __attribute__((always_inline)) { return star_palette(star_colors, draw, palette); };
    const auto cloud = [&](const metal_noise_source_parameters source, const uint lane) { return metal::saturate(noise_sample(source, float4(at, 0.0F, 0.0F), branch(field, lane), pixel).value); };
    const bool glowing = parameters.nebula_gain > 0.0F && parameters.nebula_density > 0.0F && star_colors < palette_size;
    const bool dusty = parameters.dust > 0.0F;
    const metal_varying_parameters density = parameters.stars.population.elements.density;
    const bool aligned = (glowing && parameters.nebula_alignment > 0.0F) || (dusty && parameters.dust_alignment > 0.0F);
    const float2 uv = within * float3(at, 1.0F);
    const float body = aligned ? metal::saturate(varied(metal_varying_parameters{density.coverage, 1.0F, density.least}, uv)) : 1.0F;
    const auto envelope = [&](const metal_table_texture mask, const float influence) {
        const float coverage = metal::is_null_texture(mask) ? 1.0F : coverage_read(mask, uv);
        return metal::mix(1.0F, body, influence) * coverage;
    };
    const auto emission = [&] {
        const float weight = envelope(parameters.nebula_mask, parameters.nebula_alignment);
        const auto lit = [&] {
            const float level = cloud(parameters.nebula, 3U);
            const float3 radiance = star_palette(palette_size - star_colors, level, [&](const uint index) { return palette(star_colors + index); });
            return radiance * (smootherstep(metal::saturate(1.0F - parameters.nebula_density), 1.0F, level) * parameters.nebula_gain * metal::fast::powr(weight, parameters.nebula_power));
        };
        return weight > 0.0F ? lit() : float3(0.0F);
    };
    const auto absorption = [&] {
        const float strength = envelope(parameters.dust_mask, parameters.dust_alignment);
        const auto optical_depth = [&] {
            const float level = cloud(parameters.dust_noise, 4U);
            const float band = parameters.dust_band.x < parameters.dust_band.y ? metal::smoothstep(parameters.dust_band.x, parameters.dust_band.y, level) : metal::step(parameters.dust_band.x, level);
            return (parameters.dust * strength * band) * float3(parameters.extinction);
        };
        return strength > 0.0F ? metal::fast::exp(-optical_depth()) : float3(1.0F);
    };
    const float3 stars = star_colors > 0U ? star_field(parameters.stars, at, pixel, read, tint) : float3(0.0F);
    return (stars + (glowing ? emission() : float3(0.0F))) * (dusty ? absorption() : float3(1.0F));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void fog_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Fog_layer& fog [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixel = shading::sample_position(position);
    const float density = varied(fog.density, pixel / float2(texture_extent(output)));
    const auto fogged = [&] {
        const Ray sight = ray(fog.lens, window_of(fog.lens), pixel);
        const float raw = depth.read(position).r;
        const float projection = view_depth(fog.lens, sight.direction);
        const float end = raw >= depth_background_limit ? INFINITY : surface_depth(raw) && projection > 0.0F ? raw / projection : 0.0F;
        const float3 rise = fog.falloff * float3(fog.up);
        const shading::Ray_interval crossed{fog.start, metal::min(end, fog.cutoff)};
        const float even = shading::exponential_depth(fog.extinction * density, metal::dot(rise, sight.origin), metal::dot(rise, sight.direction), crossed);
        const auto textured = [&] {
            const auto frame = transform(fog.frame);
            const float4 point(frame * float3(float2(position), 1.0F), 0.0F, even);
            return even * shading::swung(noise_sample(fog.noise, point, seeded(fog.seed), noise_footprint(frame)).value, fog.variation);
        };
        const float coverage = optical_coverage(fog.variation != 0.0F && even > 0.0F && metal::isfinite(even) ? textured() : even);
        const auto glowing = [&] {
            const float cosine = metal::clamp(metal::dot(sight.direction, float3(fog.sun)), -1.0F, 1.0F);
            return metal::fma(fog.glow, shading::draine(cosine, {fog.forward, 0.0F}) / shading::isotropic_phase, 1.0F);
        };
        const float4 color = ramp_sample(colors, 0U, colors.get_width(), 0.0F, coverage);
        return premultiply(float4(color.rgb * (fog.glow > 0.0F ? glowing() : 1.0F), color.a), coverage);
    };
    output.write(density > 0.0F && fog.extinction > 0.0F ? fogged() : float4(0.0F), position);
}

[[kernel]] void starfield_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal_table_texture colors [[texture(1)]], constant Starfield_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    output.write(float4(starfield_radiance(parameters, colors, float2(position), 1.0F / float(metal::min(extent.x, extent.y))), parameters.dimming), position);
}
