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

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto fog_path(constant Fog_layer& fog, const Ray sight, const float distance, const float density) -> float {
#pragma METAL fp math_mode(safe)
    const float length = distance - fog.start;
    const float3 height_axis = fog.falloff * float3(fog.up);
    const float slope = metal::dot(height_axis, sight.direction);
    const float steepness = metal::abs(slope);
    const float change = steepness > 0.0F ? steepness * length : 0.0F;
    const float log_area = change > metal::sqrt(FLT_EPSILON) ? metal::precise::log(optical_coverage(change)) - metal::precise::log(steepness)
                                                             : metal::precise::log(length) + metal::precise::log(metal::fma(-0.5F, change, 1.0F));
    const float height = metal::fma(slope, slope < 0.0F ? distance : fog.start, metal::dot(height_axis, sight.origin));
    return metal::precise::exp(metal::precise::log(fog.extinction) + metal::precise::log(density) + log_area - height);
}

inline auto fog_light(constant Fog_layer& fog, const float3 direction) -> float {
    const float cosine = metal::clamp(metal::dot(direction, float3(fog.sun)), -1.0F, 1.0F);
    const float asymmetry = metal::min(metal::abs(fog.forward), 1.0F - FLT_EPSILON);
    const float margin = 1.0F - asymmetry;
    const float axis = metal::fma(2.0F * asymmetry, 1.0F - metal::copysign(1.0F, fog.forward) * cosine, margin * margin);
    return metal::fma(fog.glow, margin * (1.0F + asymmetry) / (axis * metal::sqrt(axis)), 1.0F);
}

}

static inline auto starfield_radiance(constant Starfield_layer& parameters, const metal_table_texture colors, const float2 position, const float fallback_pixel) -> float3 {
    const metal::float3x2 frame = transform(parameters.frame);
    const float2 at = frame * float3(position, 1.0F);
    const float transformed_pixel = noise_footprint(frame);
    const float pixel = transformed_pixel > 0.0F && metal::isfinite(transformed_pixel) ? transformed_pixel : fallback_pixel;
    const uint field = seeded(parameters.stars.elements.seed);
    const metal::float3x2 within = transform(parameters.within);
    const auto read = [within](const metal_varying_parameters number, const float2 site) __attribute__((always_inline)) { return varied(number, within * float3(site, 1.0F)); };
    const uint palette_size = colors.get_width();
    const uint star_colors = metal::min(parameters.star_colors, palette_size);
    const auto palette = [&](const uint sample) { return premultiply(colors.read(uint2(sample, 0U))).rgb; };
    const auto tint = [&](const float draw) __attribute__((always_inline)) { return star_palette(star_colors, draw, palette); };
    const auto cloud = [&](const metal_noise_source_parameters source, const uint lane) { return metal::saturate(noise_sample(source, float4(at, 0.0F, 0.0F), branch(field, lane), pixel).value); };
    const bool glowing = parameters.nebula_gain > 0.0F && parameters.nebula_density > 0.0F && star_colors < palette_size;
    const bool dusty = parameters.dust > 0.0F;
    const metal_varying_parameters density = parameters.stars.elements.density;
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
    const float3 stars =
        star_colors > 0U ? star_light(parameters.stars, at, pixel, read, tint, parameters.jitter, parameters.variation, parameters.spike_rotation, parameters.spike_width) : float3(0.0F);
    return (stars + (glowing ? emission() : float3(0.0F))) * (dusty ? absorption() : float3(1.0F));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void fog_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Fog_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixel = shading::sample_position(position);
    const float density = varied(parameters.density, pixel / float2(texture_extent(output)));
    const auto fogged = [&] {
        const Ray sight = ray(parameters.lens, window_of(parameters.lens), pixel);
        const float raw = depth.read(position).r;
        const float projection = view_depth(parameters.lens, sight.direction);
        const float end = raw >= depth_background_limit ? INFINITY : surface_depth(raw) && projection > 0.0F ? raw / projection : 0.0F;
        const float distance = metal::min(end, parameters.cutoff);
        const auto scatter = [&] {
            const float path = fog_path(parameters, sight, distance, density);
            const auto modulated = [&] {
                const auto frame = transform(parameters.frame);
                const float4 point(frame * float3(float2(position), 1.0F), 0.0F, path);
                const float level = noise_sample(parameters.noise, point, seeded(parameters.seed), noise_footprint(frame)).value;
                return path * metal::max(metal::fma(parameters.variation, 2.0F * level - 1.0F, 1.0F), 0.0F);
            };
            const float coverage = optical_coverage(parameters.variation != 0.0F && path > 0.0F && metal::isfinite(path) ? modulated() : path);
            const float4 color = ramp_sample(colors, 0U, colors.get_width(), 0.0F, coverage);
            const float light = parameters.glow > 0.0F ? fog_light(parameters, sight.direction) : 1.0F;
            return premultiply(float4(color.rgb * light, color.a), coverage);
        };
        return distance > parameters.start ? scatter() : float4(0.0F);
    };
    output.write(density > 0.0F && parameters.extinction > 0.0F ? fogged() : float4(0.0F), position);
}

[[kernel]] void starfield_layer(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal_table_texture colors [[texture(1)]], constant Starfield_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    output.write(float4(starfield_radiance(parameters, colors, float2(position), 1.0F / float(metal::min(extent.x, extent.y))), parameters.dimming), position);
}
