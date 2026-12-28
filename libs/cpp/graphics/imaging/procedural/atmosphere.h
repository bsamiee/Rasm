#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/stars.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Fog_layer {
    metal_varying_parameters density;
    shading_camera_view view;
    metal_noise_source_parameters noise;
    metal_packed_float3x2 frame;
    metal_seed_parameters seed;
    float start;
    float extinction;
    float cutoff;
    float variation;
    float falloff;
    packed_float3 up;
    packed_float3 sun;
    float glow;
    float forward;
} Fog_layer;

typedef struct Starfield_layer {
    metal_star_parameters stars;
    metal_noise_source_parameters nebula;
    metal_packed_float3x2 frame;
    metal_packed_float3x2 within;
    uint32_t star_color_count;
    float nebula_density;
    float nebula_gain;
    float nebula_power;
    float dust;
    float dimming;
    metal_noise_source_parameters dust_noise;
    metal_table_texture nebula_mask;
    metal_table_texture dust_mask;
    packed_float2 dust_band;
    packed_float3 extinction;
    float nebula_alignment;
    float dust_alignment;
    uint32_t reserved;
} Starfield_layer;

static_assert(sizeof(Fog_layer) == 392U && alignof(Fog_layer) == 8U);
static_assert(__builtin_offsetof(Fog_layer, density) == 0U && __builtin_offsetof(Fog_layer, view) == 16U);
static_assert(__builtin_offsetof(Fog_layer, variation) == 352U && __builtin_offsetof(Fog_layer, falloff) == 356U);
static_assert(sizeof(Starfield_layer) == 1120U && alignof(Starfield_layer) == 8U);

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/scatter.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Most = metal_star_budget, typename Sky, typename Read, typename Read_cluster, typename Palette>
[[gnu::always_inline]] static inline auto starfield_radiance(
    const Sky& sky, const float2 at, const float pixel, const uint colors, const Read read, const Read_cluster read_cluster, const Palette palette) -> float3 {
    const metal_star_parameters stars = sky.stars;
    const metal_scatter_parameters elements = stars.population.elements;
    const uint field = seeded(elements.seed);
    const uint star_color_count = metal::min(sky.star_color_count, colors);
    const float2 uv = transform(sky.within) * float3(at, 1.0F);
    const bool glowing = sky.nebula_gain > 0.0F && sky.nebula_density > 0.0F && star_color_count < colors;
    const bool dusty = sky.dust > 0.0F;
    const bool aligned = (glowing && sky.nebula_alignment > 0.0F) || (dusty && sky.dust_alignment > 0.0F);
    const auto whole = with<&metal_scatter_parameters::density>(elements, with<&metal_varying_parameters::value>(elements.density, 1.0F));
    const float body = aligned ? metal::saturate(scatter_density(whole, read, at)) : 1.0F;
    const auto cloud = [&](const metal_noise_source_parameters source, const uint lane)
                           __attribute__((always_inline)) { return metal::saturate(noise_sample<float>(source, float4(at, 0.0F, 0.0F), branch(field, lane), pixel)); };
    const auto envelope = [&](const metal_table_texture mask, const float influence) { return metal::mix(1.0F, body, influence) * (metal::is_null_texture(mask) ? 1.0F : coverage_read(mask, uv)); };
    const auto emission = [&] {
        const float weight = envelope(sky.nebula_mask, sky.nebula_alignment);
        const auto lit = [&] {
            const float level = cloud(sky.nebula, 3U);
            const float gathered = smootherstep(metal::saturate(1.0F - sky.nebula_density), 1.0F, level) * sky.nebula_gain * metal::powr(weight, sky.nebula_power);
            return gathered * star_palette(colors - star_color_count, level, [&](const uint index) { return palette(star_color_count + index); });
        };
        return weight > 0.0F ? lit() : float3(0.0F);
    };
    const auto passed = [&] {
        const float strength = envelope(sky.dust_mask, sky.dust_alignment);
        const auto absorbed = [&] {
            const float level = cloud(sky.dust_noise, 4U);
            const float2 band = sky.dust_band;
            return metal::exp(-sky.dust * strength * (band.x < band.y ? metal::smoothstep(band.x, band.y, level) : metal::step(band.x, level)) * float3(sky.extinction));
        };
        return strength > 0.0F ? absorbed() : float3(1.0F);
    };
    const auto tint = [&](const float draw) __attribute__((always_inline)) { return star_palette(star_color_count, draw, palette); };
    const float3 lit = (star_color_count > 0U ? star_field<Most>(stars, at, pixel, read, read_cluster, tint) : float3(0.0F)) + (glowing ? emission() : float3(0.0F));
    return dusty && metal::any(lit != 0.0F) ? lit * passed() : lit;
}
#endif
