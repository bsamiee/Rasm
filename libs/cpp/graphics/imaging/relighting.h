#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { relighting_most_rays = 64, relighting_most_taps = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) Relighting_lamp {
    metal_light light MEANING("The lamp in meters of the world, as it lights any surface. Its picture, profile and masks stay resident with the caller, and a spectrum counts by its color alone");
    float range PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance at which the light of a lamp that is not distant has faded out, 0 for never");
    float shadow_distance PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance over which a shadow is searched, 0 for none");
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light kept for edges that turn away");
    uint32_t reserved;
} Relighting_lamp;

typedef struct SUBJECT(light) Relighting {
    shading_camera_view view;
    packed_float3 level
        MEANING("What a white matte surface turned to the full light shows in the scene as it was taken, a pi-th of the light that falls on it. Albedo is found by it where none is bound");
    float retained PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the old light that stays with its shadows. 1 adds the lamps to the scene, 0 evens the old light out first");
    packed_float3 ambient PARAMETER(
        parameter_unit_one, 0.0F, __FLT_MAX__, "Light from every side once the old light is evened out, as a share of level in each channel, so a dim blue one turns noon into dusk") USUAL(0.0F, 1.0F);
    float bounce PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factor on the light that comes from other surfaces, where a picture of it is bound") USUAL(0.0F, 1.0F);
    packed_float3 sky PARAMETER(parameter_unit_one,
        -1.0F,
        1.0F,
        "Direction to the middle of the sky, as long as the share of the light from every side it sends. At length 1 a wall keeps half of that light and a ceiling none");
    float discontinuity PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance between surfaces that hide one another");
    float shadow_bias PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance behind a surface where its shadow starts");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the surfaces under the new lamps");
    uint32_t lamps PARAMETER(parameter_unit_one, 0, metal_most_lamps, "Lamps bound");
    uint32_t rays PARAMETER(parameter_unit_one, 0, relighting_most_rays, "Rays spread over a lamp that has a size, which soften the edge of its shadow. 0 counts as 1, toward its middle") USUAL(1, 16);
} Relighting;

typedef struct SUBJECT(light) Present_light {
    float reach PARAMETER(parameter_unit_short_side, 0.0F, 2.0F, "Distance over which places of one hue are compared. The brightest of them count as fully lit") USUAL(0.1F, 0.6F);
    float likeness PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Difference of hue and chroma over lightness at which two places stop counting as one substance") USUAL(0.03F, 0.12F);
    uint32_t taps PARAMETER(parameter_unit_one, 0, relighting_most_taps, "Places compared for each pixel, 0 to leave the light unestimated") USUAL(32, 128);
} Present_light;

static_assert(sizeof(Relighting_lamp) == 120U && alignof(Relighting_lamp) == 8U && __builtin_offsetof(Relighting_lamp, range) == 104U);
static_assert(sizeof(Relighting) == 224U && alignof(Relighting) == 4U && __builtin_offsetof(Relighting, level) == 160U);
static_assert(sizeof(Present_light) == 12U && alignof(Present_light) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) relighting_role : uint32_t {
    relighting_role_scene MEANING("Linear light with coverage in alpha"),
    relighting_role_depth MEANING("Distance of each pixel, in the coding the record states"),
    relighting_role_normals MEANING("Unit vectors in the world. Left out, the slope of the depth gives them"),
    relighting_role_albedo MEANING("Share of light each surface returns. Left out, the scene over its present light gives it"),
    relighting_role_light
    MEANING("Light already on the scene, as a share of the full light in each channel, 1 where nothing shades it. Left out, it is estimated, and a caller that asks for it gets the estimate"),
    relighting_role_hidden MEANING("Share of the light from every side that other surfaces hide, in red"),
    relighting_role_open MEANING("Unit direction that light still arrives from on the whole, with coverage in alpha. Left out, the way each surface faces"),
    relighting_role_bounced MEANING("Light that arrives from other surfaces, as a white matte one would show it"),
    relighting_role_picture
} relighting_role;

typedef struct Relit_scene {
    Relighting relighting;
    Present_light present MEANING("How the light already there is estimated where the caller supplies none. Two paints of one hue read as light and shade");
    const Relighting_lamp* _Nullable lamps;
} Relit_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Lamp by the light that falls on a surface facing it: a distant one of half that angle, else a ball of that radius, a meter from the surface. None is smaller than the sun, as a point has no "
        "radiance") static inline metal_light
imaging_irradiance_lamp(const metal_light_shape shape, const packed_float3 center, const float size, const packed_float3 irradiance) {
    const float smallest = 0.00465F;
    const float widest = 1.5F;
    const bool distant = shape == metal_light_shape_distant;
    const float held = size < smallest ? smallest : distant && size > widest ? widest : size;
    const float radius = distant ? __builtin_sinf(held) : held;
    const float spread = 3.14159265F * radius * radius;
    const metal_light lamp = {
        .shape = distant ? shape : metal_light_shape_sphere,
        .center = center,
        .angular_radius = distant ? held : 0.0F,
        .across = {radius, 0.0F, 0.0F},
        .radiance = {irradiance.x / spread, irradiance.y / spread, irradiance.z / spread},
    };
    return lamp;
}

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]]
MEANING("Passes that light a scene again from its depth. It starts from the scene and its depth, with normals, albedo, present light, occlusion and bounced light where the caller holds them")
size_t imaging_relight_plan(const Relit_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SUBSTANCES]

static inline auto substance(const float3 color) -> float3 {
    const float3 lab = rgb_to_oklab(metal::max(color, 0.0F));
    return float3(lab.x, lab.yz / metal::max(lab.x, 1e-3F));
}

static inline auto same_substance(const float3 first, const float3 second, const float likeness) -> float { return gaussian_weight(metal::length_squared(first.yz - second.yz), likeness); }

// --- [SURFACES]

template <typename Depth>
[[gnu::always_inline]] static inline auto depth_normal(const Depth depth, const shading_camera_view view, const uint2 pixel, const uint2 extent, const float3 facing) -> float3 {
    const auto place = [&](const int2 at) {
        const float meters = metal::all(at >= 0 && at < int2(extent)) ? depth(uint2(at)) : INFINITY;
        return metal::isfinite(meters) ? float4(world_point(view, shading::sample_position(uint2(at)), meters), 1.0F) : float4(0.0F);
    };
    const float3 center = place(int2(pixel)).xyz;
    const auto step = [&](const int2 way) { return safe_normalize(shading::surface_delta(place, pixel, center, way)); };
    const float3 crossed = safe_normalize(metal::cross(step(int2(0, 1)), step(int2(1, 0))));
    return metal::all(crossed == 0.0F) ? facing : metal::faceforward(-crossed, facing, crossed);
}

#endif
