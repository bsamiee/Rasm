#pragma once

#include "texel.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float material_open_pbr_body(const float matte, const float weight, const float conductor, const float metal) {
    return metal <= 0.0F ? matte : matte * weight + (conductor - matte * weight) * metal;
}

static inline float material_open_pbr_density(const float passed, const float cloudiness) {
    const float share = __builtin_fminf(__builtin_fmaxf(cloudiness, 0.0F), 1.0F);
    return share * -__builtin_logf(__builtin_fmaxf(passed, __FLT_MIN__));
}

MEANING("Surface in the terms of OpenPBR, which knows no slopes a texel hides, no pooled coat and no scattering beyond one. Split keeps metal and body apart for a texel that holds both. The haze "
        "stays a highlight of its own") static inline material_texel
material_open_pbr(const material_texel texel, const bool split) {
    const metal_surface_properties surface = texel.surface;
    const float metal = surface.conductor.w;
    const float weight = surface.base.w;
    const material_highlight core = {surface.roughness, {surface.anisotropy.x, surface.anisotropy.y}};
    const material_highlight haze = {surface.haze_roughness, {surface.haze_anisotropy.x, surface.haze_anisotropy.y}};
    const material_highlight coat = {surface.coat_roughness, {surface.coat_anisotropy.x, surface.coat_anisotropy.y}};
    const material_highlight sharp = material_highlight_resolved(core, texel.slope_variance, texel.slope_covariance);
    const material_highlight broad = material_highlight_resolved(haze, texel.slope_variance, texel.slope_covariance);
    const material_highlight outer = material_highlight_resolved(coat, texel.coat_slope_variance, texel.coat_slope_covariance);

    const bool bounded = surface.transmission_depth > 0.0F;
    const packed_float3 density = {
        material_open_pbr_density(surface.transmission.x, surface.scattering.x),
        material_open_pbr_density(surface.transmission.y, surface.scattering.y),
        material_open_pbr_density(surface.transmission.z, surface.scattering.z),
    };
    const float strongest = __builtin_fmaxf(1.0F, __builtin_fmaxf(density.x, __builtin_fmaxf(density.y, density.z)));
    const float reach = bounded ? 1.0F / strongest : 0.0F;
    const float cleared = bounded ? reach : 1.0F;
    const float pooled = texel.coat_height - texel.height;
    const float layers = surface.coat_thickness > 0.0F && pooled > 0.0F ? pooled / surface.coat_thickness : 1.0F;

    material_texel held = texel;
    held.surface.roughness = sharp.roughness;
    held.surface.anisotropy.x = sharp.moment.x;
    held.surface.anisotropy.y = sharp.moment.y;
    held.surface.haze_roughness = broad.roughness;
    held.surface.haze_anisotropy.x = broad.moment.x;
    held.surface.haze_anisotropy.y = broad.moment.y;
    held.surface.coat_roughness = outer.roughness;
    held.surface.coat_anisotropy.x = outer.moment.x;
    held.surface.coat_anisotropy.y = outer.moment.y;
    held.surface.transmission.x = __builtin_powf(surface.transmission.x, cleared);
    held.surface.transmission.y = __builtin_powf(surface.transmission.y, cleared);
    held.surface.transmission.z = __builtin_powf(surface.transmission.z, cleared);
    held.surface.transmission_depth = surface.transmission_depth * reach;
    held.surface.scattering.x = density.x * reach;
    held.surface.scattering.y = density.y * reach;
    held.surface.scattering.z = density.z * reach;
    held.surface.coat.x = __builtin_powf(surface.coat.x, layers);
    held.surface.coat.y = __builtin_powf(surface.coat.y, layers);
    held.surface.coat.z = __builtin_powf(surface.coat.z, layers);
    held.surface.base.x = split ? surface.base.x : material_open_pbr_body(surface.base.x, weight, surface.conductor.x, metal);
    held.surface.base.y = split ? surface.base.y : material_open_pbr_body(surface.base.y, weight, surface.conductor.y, metal);
    held.surface.base.z = split ? surface.base.z : material_open_pbr_body(surface.base.z, weight, surface.conductor.z, metal);
    held.surface.base.w = split || metal <= 0.0F ? weight : 1.0F;
    const float shown = split ? 0.0F : metal;
    held.surface.specular.x = surface.specular.x + (surface.edge.x - surface.specular.x) * shown;
    held.surface.specular.y = surface.specular.y + (surface.edge.y - surface.specular.y) * shown;
    held.surface.specular.z = surface.specular.z + (surface.edge.z - surface.specular.z) * shown;
    held.surface.specular.w = surface.specular.w + (surface.conductor_weight - surface.specular.w) * shown;
    held.slope_variance = 0.0F;
    held.slope_covariance.x = 0.0F;
    held.slope_covariance.y = 0.0F;
    held.coat_slope_variance = 0.0F;
    held.coat_slope_covariance.x = 0.0F;
    held.coat_slope_covariance.y = 0.0F;
    return held;
}
