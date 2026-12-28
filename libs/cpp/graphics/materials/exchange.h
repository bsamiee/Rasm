#pragma once

#include "graphics/shading/surfaces/exchange.h"
#include "texel.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_exchange {
    packed_float3 matte MEANING("Color of the body, without the light that passes through it");
    float metalness;
    packed_float3 body MEANING("Color of the body with the clear part in it");
    float roughness MEANING("Roughness of the one highlight that stands for the core, the haze, the coat over both and the relief a texel hides");
    packed_float3 metal;
    float index MEANING("Refractive index of the body");
    packed_float3 reflectance MEANING("Reflectance of the body seen head on");
    float opacity;
    packed_float3 attenuation MEANING("Color light has after one depth of the clear body");
    float transmission;
    packed_float3 passing MEANING("Color of the light a thin sheet lets through");
    float passed MEANING("Share of the light a thin sheet lets through");
    packed_float3 sheen;
    float sheen_roughness;
    packed_float3 emission MEANING("Candela per square meter that leave the surface, through its coat");
    float visibility;
    packed_float2 stretch MEANING("Moment of the slopes of the one highlight, its length the strength and half its angle the direction, y down");
    packed_float2 slope;
    packed_float2 coat_slope;
    float coat MEANING("Share of the surface the coat covers");
    float coat_index;
    float coat_roughness;
    float depth MEANING("Meters over which light takes the attenuation, 0 for a clear body without color of its own");
    float thickness;
    float dispersion;
    float film;
    float film_thickness MEANING("Micrometers");
    float film_index;
    float retroreflection;
    float height MEANING("Meters to the outermost surface");
} material_exchange;

typedef struct material_exchange_share {
    float metalness;
    float transmission;
    float subsurface;
    float passed;
    float coat;
    float darkening;
    float trapped;
} material_exchange_share;

typedef struct material_exchange_tint {
    float matte;
    float body;
    float metal;
    float veil MEANING("Share of the light the coat lets back out");
} material_exchange_tint;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline material_exchange_tint material_exchange_tinted(const material_exchange_share share, const float pigment, const float scattered, const float clear, const float metal, const float coat) {
    const float matte = surface_body_reflect(pigment, scattered, share.subsurface, share.passed);
    const float body = matte + (clear - matte) * share.transmission;
    const float veil = surface_coat_veil(body + (metal - body) * share.metalness, coat, share.coat, share.darkening, share.trapped);
    const material_exchange_tint tint = {matte * veil, body * veil, metal * veil, veil};
    return tint;
}

static inline packed_float2 material_exchange_leaning(const packed_float2 moment, const float whole) {
    const float share = whole > 0.0F ? 1.0F / whole : 0.0F;
    const float length = __builtin_sqrtf(moment.x * moment.x + moment.y * moment.y) * share;
    const float kept = length > 0.9999F ? share * 0.9999F / length : share;
    const packed_float2 leaning = {moment.x * kept, moment.y * kept};
    return leaning;
}

static inline material_highlight material_exchange_highlight(const metal_surface_properties surface) {
    const float haze = (surface.haze[0] + surface.haze[1] + surface.haze[2]) / 3.0F * surface.haze[3];
    const float within = haze * surface.haze_within;
    const material_highlight core = {surface.roughness, {surface.anisotropy[0], surface.anisotropy[1]}};
    const material_highlight broad = {surface.haze_roughness, {surface.haze_anisotropy[0], surface.haze_anisotropy[1]}};
    return material_highlight_joined(core, broad, within < 1.0F ? (haze - within) / (1.0F - within) : 0.0F);
}

MEANING("Surface as a file holds it that knows one body, one metal, one highlight and one coat, as glTF and USD Preview Surface do") static inline material_exchange material_exchanged(
    const material_texel texel) {
    const metal_surface_properties surface = texel.surface;
    const packed_float4 white = {1.0F, 1.0F, 1.0F, 1.0F};
    const packed_float4 none = {0.0F, 0.0F, 0.0F, 0.0F};
    const packed_float4 haze = {surface.haze[0], surface.haze[1], surface.haze[2], surface.haze[3]};
    const packed_float3 returned = surface_color(white, none, 0.0F, haze, surface.haze_within);
    const material_exchange_share share = {
        .metalness = surface.conductor[3],
        .transmission = surface.transmission[3],
        .subsurface = surface.subsurface[3],
        .passed = surface_sheet_pass(surface.thin_wall, surface.subsurface[3], surface.subsurface_radius[3]),
        .coat = surface.coat[3],
        .darkening = surface.coat_darkening,
        .trapped = surface_coat_trap(surface.coat_ior),
    };
    const float deep = surface.transmission_depth > 0.0F && surface.thin_wall < 1.0F ? 1.0F : 0.0F;
    const float weight = surface.base[3];
    const material_exchange_tint red = material_exchange_tinted(
        share, surface.base[0] * weight * returned.x, surface.subsurface[0], __builtin_fmaxf(surface.transmission[0], deep), surface.conductor[0] * surface.conductor_weight, surface.coat[0]);
    const material_exchange_tint green = material_exchange_tinted(
        share, surface.base[1] * weight * returned.y, surface.subsurface[1], __builtin_fmaxf(surface.transmission[1], deep), surface.conductor[1] * surface.conductor_weight, surface.coat[1]);
    const material_exchange_tint blue = material_exchange_tinted(
        share, surface.base[2] * weight * returned.z, surface.subsurface[2], __builtin_fmaxf(surface.transmission[2], deep), surface.conductor[2] * surface.conductor_weight, surface.coat[2]);
    const float facing = surface.specular[3] * surface_index_reflect(surface_index_cover(surface.ior, share.coat, surface.coat_ior));
    const float coat_roughness = surface_roughness_spread(surface.coat_roughness, texel.coat_slope_variance, 0.0F, 0.0F);
    const material_highlight highlight = material_exchange_highlight(surface);
    const float roughness = surface_roughness_spread(highlight.roughness, texel.slope_variance, share.coat, coat_roughness);
    const float own = highlight.roughness * highlight.roughness * (highlight.roughness * highlight.roughness);
    const packed_float2 moment = {highlight.moment.x * own + texel.slope_covariance.x, highlight.moment.y * own + texel.slope_covariance.y};
    const packed_float3 filter = {1.0F - share.coat + share.coat * surface.coat[0], 1.0F - share.coat + share.coat * surface.coat[1], 1.0F - share.coat + share.coat * surface.coat[2]};
    const material_exchange held = {
        .matte = {red.matte, green.matte, blue.matte},
        .metalness = share.metalness,
        .body = {red.body, green.body, blue.body},
        .roughness = roughness,
        .metal = {red.metal, green.metal, blue.metal},
        .index = surface.ior,
        .reflectance =
            {__builtin_fminf(surface.specular[0] * facing, 1.0F) * red.veil,
                __builtin_fminf(surface.specular[1] * facing, 1.0F) * green.veil,
                __builtin_fminf(surface.specular[2] * facing, 1.0F) * blue.veil},
        .opacity = surface.opacity,
        .attenuation = {surface.transmission[0], surface.transmission[1], surface.transmission[2]},
        .transmission = share.transmission,
        .passing = {surface.subsurface[0] * filter.x, surface.subsurface[1] * filter.y, surface.subsurface[2] * filter.z},
        .passed = share.passed,
        .sheen = {surface.fuzz[0] * surface.fuzz[3], surface.fuzz[1] * surface.fuzz[3], surface.fuzz[2] * surface.fuzz[3]},
        .sheen_roughness = surface_fuzz_sheen(surface.fuzz_roughness),
        .emission = {surface.emission[0] * surface.emission[3] * filter.x, surface.emission[1] * surface.emission[3] * filter.y, surface.emission[2] * surface.emission[3] * filter.z},
        .visibility = texel.visibility,
        .stretch = material_exchange_leaning(moment, roughness * roughness * (roughness * roughness)),
        .slope = texel.slope,
        .coat_slope = texel.coat_slope,
        .coat = share.coat,
        .coat_index = surface.coat_ior,
        .coat_roughness = coat_roughness,
        .depth = surface.transmission_depth,
        .thickness = surface.thickness > 0.0F ? surface.thickness : surface.transmission_depth,
        .dispersion = surface.dispersion,
        .film = surface.film_weight,
        .film_thickness = surface.film_thickness,
        .film_index = surface.film_ior,
        .retroreflection = surface.retroreflection,
        .height = texel.coat_height,
    };
    return held;
}
