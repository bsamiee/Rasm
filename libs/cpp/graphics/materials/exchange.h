#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/surfaces/properties.h"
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
    const float matte = shading_surface_body_reflect(pigment, scattered, share.subsurface, share.passed);
    const float body = matte + (clear - matte) * share.transmission;
    const float veil = shading_surface_coat_veil(body + (metal - body) * share.metalness, coat, share.coat, share.darkening, share.trapped);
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

static inline material_highlight material_exchange_stated(const float roughness, const simd_float2 moment) {
    const material_highlight stated = {roughness, {moment.x, moment.y}};
    return stated;
}

static inline material_highlight material_exchange_highlight(const shading_surface_properties surface) {
    const float faced = (surface.haze.x + surface.haze.y + surface.haze.z) / 3.0F * surface.haze.w * (1.0F - surface.haze_within);
    return material_highlight_joined(material_exchange_stated(surface.roughness, surface.anisotropy), material_exchange_stated(surface.haze_roughness, surface.haze_anisotropy), faced);
}

MEANING("Share of its color a body sends back with the haze from inside it, 1 where that haze is white or absent. Light that passes through takes none of it") static inline packed_float3
material_exchange_returned(const shading_surface_properties surface) {
    const packed_float4 white = {1.0F, 1.0F, 1.0F, 1.0F};
    const packed_float4 none = {0.0F, 0.0F, 0.0F, 0.0F};
    const packed_float4 haze = {surface.haze.x, surface.haze.y, surface.haze.z, surface.haze.w};
    return shading_surface_color(white, none, 0.0F, haze, surface.haze_within);
}

MEANING("Color under daylight up to white, for files that cannot excite a pigment under their own lamps") static inline shading_surface_properties material_exchange_fluorescence(
    const shading_surface_properties surface, const packed_float3 glow) {
    shading_surface_properties held = surface;
    const float weight = surface.base.w;
    const simd_float4 base = {
        __builtin_fminf(surface.base.x * weight + glow.x, 1.0F),
        __builtin_fminf(surface.base.y * weight + glow.y, 1.0F),
        __builtin_fminf(surface.base.z * weight + glow.z, 1.0F),
        1.0F,
    };
    const simd_float4 scattered = {
        __builtin_fminf(surface.subsurface.x + glow.x, 1.0F),
        __builtin_fminf(surface.subsurface.y + glow.y, 1.0F),
        __builtin_fminf(surface.subsurface.z + glow.z, 1.0F),
        surface.subsurface.w,
    };
    held.base = base;
    held.subsurface = scattered;
    held.fluorescence.w = 0.0F;
    return glow.x + glow.y + glow.z > 0.0F ? held : surface;
}

MEANING("Optical depth of the share of a body that turns light aside or absorbs it, where the whole of it leaves light the color passed") static inline float material_exchange_density(
    const float passed, const float taken) {
    const float share = __builtin_fminf(__builtin_fmaxf(taken, 0.0F), 1.0F);
    return share * -__builtin_logf(__builtin_fmaxf(passed, __FLT_MIN__));
}

MEANING("Share of the light that crosses a clear body on its way straight on, 1 where nothing turns it aside or no thickness is known") static inline float material_exchange_straight(
    const shading_surface_properties surface) {
    const float turned = (material_exchange_density(surface.transmission.x, surface.scattering.x) + material_exchange_density(surface.transmission.y, surface.scattering.y)
                             + material_exchange_density(surface.transmission.z, surface.scattering.z))
                         / 3.0F;
    const float depths = surface.transmission_depth > 0.0F && surface.thin_wall < 1.0F ? surface.thickness / surface.transmission_depth : 0.0F;
    return __builtin_expf((surface.scattering.w - 1.0F) * turned * depths);
}

MEANING("Surface as a file holds it that knows one body, one metal, one highlight and one coat, as glTF and USD Preview Surface do. Light a clear body turns aside is that of the body, as such a file "
        "scatters none") static inline material_exchange
material_exchanged(const material_texel texel, const packed_float3 glow) {
    const shading_surface_properties surface = material_exchange_fluorescence(texel.surface, glow);
    const packed_float3 returned = material_exchange_returned(surface);
    const material_exchange_share share = {
        .metalness = surface.conductor.w,
        .transmission = surface.transmission.w * material_exchange_straight(surface),
        .subsurface = surface.subsurface.w,
        .passed = shading_surface_sheet_pass(surface.thin_wall, surface.subsurface.w, surface.subsurface_radius.w),
        .coat = surface.coat.w,
        .darkening = surface.coat_darkening,
        .trapped = shading_surface_coat_trap(surface.coat_ior),
    };
    const float deep = surface.transmission_depth > 0.0F && surface.thin_wall < 1.0F ? 1.0F : 0.0F;
    const float weight = surface.base.w;
    const material_exchange_tint red = material_exchange_tinted(
        share, surface.base.x * weight * returned.x, surface.subsurface.x * returned.x, __builtin_fmaxf(surface.transmission.x, deep), surface.conductor.x * surface.conductor_weight, surface.coat.x);
    const material_exchange_tint green = material_exchange_tinted(
        share, surface.base.y * weight * returned.y, surface.subsurface.y * returned.y, __builtin_fmaxf(surface.transmission.y, deep), surface.conductor.y * surface.conductor_weight, surface.coat.y);
    const material_exchange_tint blue = material_exchange_tinted(
        share, surface.base.z * weight * returned.z, surface.subsurface.z * returned.z, __builtin_fmaxf(surface.transmission.z, deep), surface.conductor.z * surface.conductor_weight, surface.coat.z);
    const float facing = surface.specular.w * shading_surface_index_reflect(shading_surface_index_cover(surface.ior, share.coat, surface.coat_ior));
    const float coat_roughness = shading_surface_roughness_spread(surface.coat_roughness, texel.coat_slope_variance, 0.0F, 0.0F);
    const material_highlight highlight = material_exchange_highlight(surface);
    const float roughness = shading_surface_roughness_spread(highlight.roughness, texel.slope_variance, share.coat, coat_roughness);
    const float own = highlight.roughness * highlight.roughness * (highlight.roughness * highlight.roughness);
    const packed_float2 moment = {highlight.moment.x * own + texel.slope_covariance.x, highlight.moment.y * own + texel.slope_covariance.y};
    const packed_float3 filter = {1.0F - share.coat + share.coat * surface.coat.x, 1.0F - share.coat + share.coat * surface.coat.y, 1.0F - share.coat + share.coat * surface.coat.z};
    const material_exchange held = {
        .matte = {red.matte, green.matte, blue.matte},
        .metalness = share.metalness,
        .body = {red.body, green.body, blue.body},
        .roughness = roughness,
        .metal = {red.metal, green.metal, blue.metal},
        .index = surface.ior,
        .reflectance =
            {__builtin_fminf(surface.specular.x * facing, 1.0F) * red.veil,
                __builtin_fminf(surface.specular.y * facing, 1.0F) * green.veil,
                __builtin_fminf(surface.specular.z * facing, 1.0F) * blue.veil},
        .opacity = surface.opacity,
        .attenuation =
            {__builtin_expf(-material_exchange_density(surface.transmission.x, 1.0F - surface.scattering.x)),
                __builtin_expf(-material_exchange_density(surface.transmission.y, 1.0F - surface.scattering.y)),
                __builtin_expf(-material_exchange_density(surface.transmission.z, 1.0F - surface.scattering.z))},
        .transmission = share.transmission,
        .passing = {surface.subsurface.x * filter.x, surface.subsurface.y * filter.y, surface.subsurface.z * filter.z},
        .passed = share.passed,
        .sheen = {surface.fuzz.x * surface.fuzz.w, surface.fuzz.y * surface.fuzz.w, surface.fuzz.z * surface.fuzz.w},
        .sheen_roughness = shading_surface_fuzz_sheen(surface.fuzz_roughness),
        .emission = {surface.emission.x * surface.emission.w * filter.x, surface.emission.y * surface.emission.w * filter.y, surface.emission.z * surface.emission.w * filter.z},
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

MEANING("Surface as a set of pictures holds it that has none for some of its layers. Its color, its one highlight and its slope take in the light of the taken surface, which leaves out each layer "
        "with a picture of its own. The coat's highlight and slope count by its share of what the surface reflects head on. Joined takes the haze into that highlight too") static inline material_texel
material_layers_taken(const material_texel texel, const shading_surface_properties taken, const bool joined, const packed_float3 glow) {
    material_texel alone = texel;
    alone.surface = taken;
    const material_exchange seen = material_exchanged(alone, glow);
    const packed_float3 faced = {
        seen.reflectance.x + (seen.metal.x - seen.reflectance.x) * seen.metalness,
        seen.reflectance.y + (seen.metal.y - seen.reflectance.y) * seen.metalness,
        seen.reflectance.z + (seen.metal.z - seen.reflectance.z) * seen.metalness,
    };
    const float over = taken.coat.w * shading_surface_index_reflect(taken.coat_ior);
    const float under = __builtin_fmaxf(faced.x, __builtin_fmaxf(faced.y, faced.z));
    const float share = over > 0.0F ? over / (over + under) : 0.0F;
    const material_highlight core = material_exchange_stated(taken.roughness, taken.anisotropy);
    const material_highlight wide = material_exchange_highlight(taken);
    const material_highlight outer = material_exchange_stated(taken.coat_roughness, taken.coat_anisotropy);
    const material_highlight one = material_highlight_joined(joined ? wide : core, outer, share);

    const simd_float4 body = {seen.body.x, seen.body.y, seen.body.z, 1.0F};
    const simd_float4 metal = {seen.metal.x, seen.metal.y, seen.metal.z, seen.metalness};
    const simd_float2 moment = {one.moment.x, one.moment.y};
    const simd_float4 haze = {taken.haze.x, taken.haze.y, taken.haze.z, joined ? 0.0F : taken.haze.w};
    const packed_float2 slope = {texel.slope.x + (texel.coat_slope.x - texel.slope.x) * share, texel.slope.y + (texel.coat_slope.y - texel.slope.y) * share};
    const packed_float2 covariance = {
        texel.slope_covariance.x + (texel.coat_slope_covariance.x - texel.slope_covariance.x) * share,
        texel.slope_covariance.y + (texel.coat_slope_covariance.y - texel.slope_covariance.y) * share,
    };

    material_texel held = texel;
    held.surface.base = body;
    held.surface.fluorescence.w = taken.fluorescence.w > 0.0F ? 0.0F : texel.surface.fluorescence.w;
    held.surface.conductor = metal;
    held.surface.conductor_weight = 1.0F;
    held.surface.roughness = one.roughness;
    held.surface.anisotropy = moment;
    held.surface.haze = haze;
    held.surface.haze_within = 0.0F;
    held.slope = slope;
    held.slope_variance = texel.slope_variance + (texel.coat_slope_variance - texel.slope_variance) * share;
    held.slope_covariance = covariance;
    return held;
}

MEANING("Surface in the terms of OpenPBR, which knows no relief a texel hides, no coat that pools, no light scattered more than once and no flash inside a body. Split keeps metal and body apart for "
        "a texel that holds both, and otherwise one color stands for the two. The haze on the face stays a highlight of its own") static inline material_texel
material_open_pbr(const material_texel texel, const bool split, const packed_float3 glow) {
    const shading_surface_properties surface = material_exchange_fluorescence(texel.surface, glow);
    const packed_float3 returned = material_exchange_returned(surface);
    const material_highlight core = material_highlight_resolved(material_exchange_stated(surface.roughness, surface.anisotropy), texel.slope_variance, texel.slope_covariance);
    const material_highlight haze = material_highlight_resolved(material_exchange_stated(surface.haze_roughness, surface.haze_anisotropy), texel.slope_variance, texel.slope_covariance);
    const material_highlight outer = material_highlight_resolved(material_exchange_stated(surface.coat_roughness, surface.coat_anisotropy), texel.coat_slope_variance, texel.coat_slope_covariance);

    const float metal = split ? 0.0F : surface.conductor.w;
    const float body = metal > 0.0F ? (1.0F - metal) * surface.base.w : 1.0F;
    const simd_float4 seen = {
        surface.base.x * returned.x * body + surface.conductor.x * metal,
        surface.base.y * returned.y * body + surface.conductor.y * metal,
        surface.base.z * returned.z * body + surface.conductor.z * metal,
        metal > 0.0F ? 1.0F : surface.base.w,
    };
    const simd_float4 both = {seen.x, seen.y, seen.z, surface.conductor.w};
    const simd_float4 specular = {
        surface.specular.x + (surface.edge.x - surface.specular.x) * metal,
        surface.specular.y + (surface.edge.y - surface.specular.y) * metal,
        surface.specular.z + (surface.edge.z - surface.specular.z) * metal,
        surface.specular.w + (surface.conductor_weight - surface.specular.w) * metal,
    };
    const simd_float4 subsurface = {surface.subsurface.x * returned.x, surface.subsurface.y * returned.y, surface.subsurface.z * returned.z, surface.subsurface.w};

    const bool bounded = surface.transmission_depth > 0.0F;
    const packed_float3 density = {
        material_exchange_density(surface.transmission.x, surface.scattering.x),
        material_exchange_density(surface.transmission.y, surface.scattering.y),
        material_exchange_density(surface.transmission.z, surface.scattering.z),
    };
    const float strongest = __builtin_fmaxf(1.0F, __builtin_fmaxf(density.x, __builtin_fmaxf(density.y, density.z)));
    const float reach = bounded ? 1.0F / strongest : 0.0F;
    const packed_float3 cleared = {
        __builtin_expf(-material_exchange_density(surface.transmission.x, reach)),
        __builtin_expf(-material_exchange_density(surface.transmission.y, reach)),
        __builtin_expf(-material_exchange_density(surface.transmission.z, reach)),
    };
    const simd_float4 passed = {cleared.x, cleared.y, cleared.z, surface.transmission.w};
    const simd_float4 scattered = {density.x * reach, density.y * reach, density.z * reach, surface.scattering.w};

    const float pooled = texel.coat_height - texel.height;
    const float layers = surface.coat_thickness > 0.0F && pooled > 0.0F ? pooled / surface.coat_thickness : 1.0F;
    const packed_float3 tint = {__builtin_powf(surface.coat.x, layers), __builtin_powf(surface.coat.y, layers), __builtin_powf(surface.coat.z, layers)};
    const simd_float4 coat = {tint.x, tint.y, tint.z, surface.coat.w};
    const simd_float2 core_moment = {core.moment.x, core.moment.y};
    const simd_float2 haze_moment = {haze.moment.x, haze.moment.y};
    const simd_float2 coat_moment = {outer.moment.x, outer.moment.y};
    const simd_float4 faced = {surface.haze.x, surface.haze.y, surface.haze.z, surface.haze.w * (1.0F - surface.haze_within)};
    const packed_float2 even = {0.0F, 0.0F};

    material_texel held = texel;
    held.surface.base = seen;
    held.surface.fluorescence.w = 0.0F;
    held.surface.conductor = split ? surface.conductor : both;
    held.surface.conductor_weight = split ? surface.conductor_weight : 1.0F;
    held.surface.specular = specular;
    held.surface.roughness = core.roughness;
    held.surface.anisotropy = core_moment;
    held.surface.haze = faced;
    held.surface.haze_roughness = haze.roughness;
    held.surface.haze_anisotropy = haze_moment;
    held.surface.haze_within = 0.0F;
    held.surface.transmission = bounded ? passed : surface.transmission;
    held.surface.transmission_depth = surface.transmission_depth * reach;
    held.surface.scattering = scattered;
    held.surface.subsurface = subsurface;
    held.surface.coat = coat;
    held.surface.coat_roughness = outer.roughness;
    held.surface.coat_anisotropy = coat_moment;
    held.slope_variance = 0.0F;
    held.slope_covariance = even;
    held.coat_slope_variance = 0.0F;
    held.coat_slope_covariance = even;
    return held;
}
