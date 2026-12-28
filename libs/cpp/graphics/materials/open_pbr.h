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
    const float metal = surface.conductor[3];
    const float weight = surface.base[3];
    const material_highlight core = {surface.roughness, {surface.anisotropy[0], surface.anisotropy[1]}};
    const material_highlight haze = {surface.haze_roughness, {surface.haze_anisotropy[0], surface.haze_anisotropy[1]}};
    const material_highlight coat = {surface.coat_roughness, {surface.coat_anisotropy[0], surface.coat_anisotropy[1]}};
    const material_highlight sharp = material_highlight_resolved(core, texel.slope_variance, texel.slope_covariance);
    const material_highlight broad = material_highlight_resolved(haze, texel.slope_variance, texel.slope_covariance);
    const material_highlight outer = material_highlight_resolved(coat, texel.coat_slope_variance, texel.coat_slope_covariance);

    const bool bounded = surface.transmission_depth > 0.0F;
    const packed_float3 density = {
        material_open_pbr_density(surface.transmission[0], surface.scattering[0]),
        material_open_pbr_density(surface.transmission[1], surface.scattering[1]),
        material_open_pbr_density(surface.transmission[2], surface.scattering[2]),
    };
    const float strongest = __builtin_fmaxf(1.0F, __builtin_fmaxf(density.x, __builtin_fmaxf(density.y, density.z)));
    const float reach = bounded ? 1.0F / strongest : 0.0F;
    const float cleared = bounded ? reach : 1.0F;
    const float pooled = texel.coat_height - texel.height;
    const float layers = surface.coat_thickness > 0.0F && pooled > 0.0F ? pooled / surface.coat_thickness : 1.0F;

    material_texel held = texel;
    held.surface.roughness = sharp.roughness;
    held.surface.anisotropy[0] = sharp.moment.x;
    held.surface.anisotropy[1] = sharp.moment.y;
    held.surface.haze_roughness = broad.roughness;
    held.surface.haze_anisotropy[0] = broad.moment.x;
    held.surface.haze_anisotropy[1] = broad.moment.y;
    held.surface.coat_roughness = outer.roughness;
    held.surface.coat_anisotropy[0] = outer.moment.x;
    held.surface.coat_anisotropy[1] = outer.moment.y;
    held.surface.transmission[0] = __builtin_powf(surface.transmission[0], cleared);
    held.surface.transmission[1] = __builtin_powf(surface.transmission[1], cleared);
    held.surface.transmission[2] = __builtin_powf(surface.transmission[2], cleared);
    held.surface.transmission_depth = surface.transmission_depth * reach;
    held.surface.scattering[0] = density.x * reach;
    held.surface.scattering[1] = density.y * reach;
    held.surface.scattering[2] = density.z * reach;
    held.surface.coat[0] = __builtin_powf(surface.coat[0], layers);
    held.surface.coat[1] = __builtin_powf(surface.coat[1], layers);
    held.surface.coat[2] = __builtin_powf(surface.coat[2], layers);
    held.surface.base[0] = split ? surface.base[0] : material_open_pbr_body(surface.base[0], weight, surface.conductor[0], metal);
    held.surface.base[1] = split ? surface.base[1] : material_open_pbr_body(surface.base[1], weight, surface.conductor[1], metal);
    held.surface.base[2] = split ? surface.base[2] : material_open_pbr_body(surface.base[2], weight, surface.conductor[2], metal);
    held.surface.base[3] = split || metal <= 0.0F ? weight : 1.0F;
    const float shown = split ? 0.0F : metal;
    held.surface.specular[0] = surface.specular[0] + (surface.edge.x - surface.specular[0]) * shown;
    held.surface.specular[1] = surface.specular[1] + (surface.edge.y - surface.specular[1]) * shown;
    held.surface.specular[2] = surface.specular[2] + (surface.edge.z - surface.specular[2]) * shown;
    held.surface.specular[3] = surface.specular[3] + (surface.conductor_weight - surface.specular[3]) * shown;
    held.slope_variance = 0.0F;
    held.slope_covariance.x = 0.0F;
    held.slope_covariance.y = 0.0F;
    held.coat_slope_variance = 0.0F;
    held.coat_slope_covariance.x = 0.0F;
    held.coat_slope_covariance.y = 0.0F;
    return held;
}
