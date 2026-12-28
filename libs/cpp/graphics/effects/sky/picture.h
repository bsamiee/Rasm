#pragma once

#include "air.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/light/transport.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "clouds.h"
#include "ephemeris.h"
#include "fog.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/light/sources.h"
#include "stars.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(closed))) effect_sky_role : uint32_t {
    effect_sky_role_picture MEANING("The scene seen through the air, with the sky behind it, or the sky alone where no scene is given"),
    effect_sky_role_scene MEANING("Light of the scene, premultiplied, which the caller gives"),
    effect_sky_role_depth MEANING("Depth of the scene, coded as the view states, which the caller gives. Without it the scene stands before all air and cloud, and painted fog covers it whole"),
    effect_sky_role_cover MEANING("Share of the picture the sky shows in, which the caller gives"),
    effect_sky_role_sky MEANING("The sky behind everything, premultiplied and linear. One the caller gives takes the place of the one drawn"),
    effect_sky_role_air MEANING("Light the air sends from before the scene, linear. None where nothing stands, as the sky holds it there"),
    effect_sky_role_transmission MEANING("Share of the scene's light that passes the air"),
    effect_sky_role_distances MEANING("Mean distance that light comes from in meters, and the mean of its square"),
    effect_sky_role_sunlight MEANING("Share of its light that reaches each surface from the body that shines strongest on the eye, the moon at night"),
    effect_sky_role_air_depth MEANING("Light lost from a height toward an angle"),
    effect_sky_role_air_scattering MEANING("Light the air sends on many times, by height and angle to a body"),
    effect_sky_role_light MEANING("Light of the clear sky in every direction, without the bodies themselves. sky_light reads it"),
    effect_sky_role_stars MEANING("Stars of a catalog, rows of effect_sky_star, which the caller gives. Without them they are drawn at random"),
    effect_sky_role_aurora MEANING("Light of an aurora at the four wavelengths, before the air takes any, as effect_aurora_role_light holds it"),
    effect_sky_role_clouds MEANING("The clouds behind the air in front of them, premultiplied and linear. The fifty roles from here on belong to them")
} effect_sky_role;

#ifndef __METAL_VERSION__

typedef struct effect_sky_scene {
    effect_sky_air air;
    effect_sky_body bodies[effect_sky_most_bodies];
    effect_sky_town towns[effect_sky_most_towns];
    uint32_t count PARAMETER(parameter_unit_one, 0, effect_sky_most_bodies, "Suns and moons in the sky");
    uint32_t town_count PARAMETER(parameter_unit_one, 0, effect_sky_most_towns, "Towns whose light the air takes up");
    uint32_t discs MEANING("1 draws the bodies themselves. 0 leaves them to the lamps of effect_sky_lights_read, so an environment and those lamps light a scene once");
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_sky_most_samples, "Steps along a ray through the air") USUAL(16, 48);
    float exposure PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value of the picture that one candela a square meter takes. 1.27e-5 suits full daylight") USUAL(1.0e-6F, 10.0F);
    shading_camera_view view MEANING("Camera in meters with y up, over the ground of the site at y = 0. Its lens states the whole picture, and an equirectangular one gives every direction at once");
    packed_float4 part MEANING("First pixel and size of the piece of that picture this one holds, all 0 for the whole");
    shading_color_encoding encoding MEANING("Encoding of the finished picture. Every other role is linear");
    float most PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Greatest value the picture holds. 65504 for halves, which can dim the disc of the sun");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time on the clock of the picture, by which the history of the clouds is forgotten");
    uint32_t fog_count PARAMETER(parameter_unit_one, 0, effect_sky_most_fogs, "Painted fogs, laid over the finished picture in their order");
    const effect_cloud_drawing* _Nullable clouds MEANING("Decks of cloud, null for a clear sky");
    const effect_sky_fog* _Nullable fogs;
    const effect_sky_night* _Nullable night MEANING("Stars and the light between them, drawn while no sun is up. Null for none");
} effect_sky_scene;

#endif

typedef struct effect_sky_lens {
    shading_camera_view view;
    packed_float2 corner MEANING("Pixel of the whole picture at the corner of this one");
    packed_float2 pitch MEANING("Pixels of the whole picture along one of this one");
    shading_color_encoding encoding;
    float most MEANING("Greatest value the target holds");
    uint32_t discs;
} effect_sky_lens;

static_assert(sizeof(effect_sky_lens) == 28U + sizeof(shading_camera_view) && alignof(effect_sky_lens) == 4U && __builtin_offsetof(effect_sky_lens, corner) == sizeof(shading_camera_view));

#ifndef __METAL_VERSION__

static_assert(sizeof(effect_sky_scene) == 1040U + sizeof(shading_camera_view) && alignof(effect_sky_scene) == 8U && __builtin_offsetof(effect_sky_scene, view) == 980U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that draw a sky, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for a scene it cannot draw") size_t
    effect_sky_plan(const effect_sky_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING(
    "The bodies as distant lamps at the eye, after the air and before any cloud, in the values and axes of the picture. A row for each body of the scene, dark where it has set. Answers how "
    "many, 0 for a scene that cannot be drawn") uint32_t effect_sky_lights_read(const effect_sky_scene* _Nonnull scene, metal_light* _Nonnull lights);

[[gnu::nothrow]] MEANING(
    "The sky over a place at a time, for a person to bend: air of Earth over its ground, sun and moon where they stand, and an exposure that suits their light. The caller sets the view. A night, "
    "where one is given, is turned to that sky and joined to the scene") effect_sky_scene effect_sky_scene_read(const effect_sky_place* _Nonnull place, effect_sky_night* _Nullable night);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Sky_place {
    float2 at;
    float2 pitch;
    shading_camera_pose camera;

    static auto in(const constant effect_sky_lens& lens, const uint2 position) -> Sky_place {
        const float2 pitch(lens.pitch);
        return {metal::fma(shading::sample_position(position), pitch, float2(lens.corner)) - float2(lens.view.jitter), pitch, lens.view.camera};
    }

    auto ray(const float2 offset = float2(0.0F)) const -> Ray { return world_ray(camera, metal::fma(offset, pitch, at)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Depth>
static inline auto scene_distance(const constant effect_sky_lens& lens, const Ray sight, const Depth depth, const uint2 position, const uint2 size) -> float {
    const uint2 extent = texture_extent(depth);
    const uint2 texel = metal::min(uint2(shading::sample_position(position) * float2(extent) / float2(size)), metal::subsat(extent, uint2(1U)));
    return shading::surface_distance(lens.view, sight, depth, texel);
}

static inline auto finished(const float4 color, const constant effect_sky_lens& lens) -> float4 { return display_encoded(float4(metal::min(color.rgb, lens.most), color.a), lens.encoding); }

#endif
