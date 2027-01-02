#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"

#include "air.h"
#include "clouds.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/light/transport.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/effects/volumes/lit_scene.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/climate.h"

#include "ephemeris.h"
#include "fog.h"
#include "stars.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(open))) effect_sky_role : uint32_t {
    effect_sky_role_picture MEANING("The scene seen through the air, with the sky behind it, or the sky alone where no scene is given") = 0,
    effect_sky_role_scene MEANING("Light of the scene, premultiplied, which the caller gives") = 1,
    effect_sky_role_depth MEANING("Depth of the scene, coded as the view states, which the caller gives. Without it the scene stands before all air and cloud, and painted fog covers it whole") = 2,
    effect_sky_role_cover MEANING("Share of the picture the sky shows in, which the caller gives") = 3,
    effect_sky_role_sky MEANING("The sky behind everything, premultiplied and linear. One the caller gives takes the place of the one drawn") = 4,
    effect_sky_role_air MEANING("Light the air sends from before the scene, linear. None where nothing stands, as the sky holds it there") = 5,
    effect_sky_role_transmission MEANING("Share of the scene's light that passes the air") = 6,
    effect_sky_role_distances MEANING("Mean distance that light comes from in meters, and the mean of its square") = 7,
    effect_sky_role_sunlight MEANING("Share that reaches each surface past the clouds of the lamp effect_sky_lights_read gives for the body that shines strongest on the eye, the moon at night. "
                                     "The level takes it where that lies before the surfaces or none stand. Alpha is the rain that falls there from the clouds, in millimeters an hour") = 8,
    effect_sky_role_air_depth MEANING("Light lost from a height toward an angle") = 9,
    effect_sky_role_air_scattering MEANING("Light the air sends on many times, by height and angle to a body") = 10,
    effect_sky_role_light MEANING("Light of the clear sky in every direction, without the bodies themselves. sky_light reads it") = 11,
    effect_sky_role_stars MEANING("Stars of a catalog, rows of effect_sky_star, which the caller gives. Without them they are drawn at random") = 12,
    effect_sky_role_aurora MEANING("Light of an aurora at the four wavelengths, before the air takes any, as effect_aurora_role_light holds it") = 13,
    effect_sky_role_faces
    MEANING("Picture of the disc of the first body from the front with north up, as a factor on its light, which the caller gives. One role for each body of the scene follows in their order") = 14,
    effect_sky_role_galaxy MEANING("Picture of the Milky Way over the whole sphere, its center in the middle and longitude growing to the left, as a factor on its light, which the caller gives. "
                                   "Without it the band is smooth") = effect_sky_role_faces
        + effect_sky_most_bodies,
    effect_sky_role_clouds MEANING("The clouds behind the air in front of them, premultiplied and linear") = effect_sky_role_galaxy + 1,
    effect_sky_role_cloud_textures
        MEANING("First of the eight textures that decks, fogs and the fields they follow name by number, counted from 1, which the caller gives. The following roles hold what the clouds prepare") =
            effect_sky_role_clouds
        + 1,
    effect_sky_role_lights MEANING("shading_light rows of effect_sky_lights_read, dimmed by the clouds that stand between each body and the eye") = effect_sky_role_cloud_textures
        + effect_cloud_most_textures + 3 * effect_cloud_most_decks + 3,
    effect_sky_role_shade
        MEANING("Depth of the scene drawn from a body, which the caller gives with effect_sky_scene.shade. Buildings and hills then cut shafts into the light of the air and shade the ground") =
            effect_sky_role_lights
        + 1,
    effect_sky_role_radiance MEANING("Linear sky in world axes without the lamps, with cloud and fog. Equal-area octahedral RGBA32Float with sampling weights in alpha and every mip level. The side "
                                     "is the largest power of two up to the requested width") = effect_sky_role_shade
        + 1,
    effect_sky_role_curtains MEANING("Light of the curtains over the whole sphere for the radiance map, as effect_aurora_role_sphere holds it") = effect_sky_role_radiance + 1
} effect_sky_role;

#ifndef __METAL_VERSION__

typedef struct effect_sky_scene {
    effect_sky_air air;
    effect_sky_body bodies[effect_sky_most_bodies];
    effect_sky_town towns[effect_sky_most_towns];
    uint32_t count PARAMETER(parameter_unit_one, 0, effect_sky_most_bodies, "Suns and moons in the sky") COUNTS("bodies");
    uint32_t town_count PARAMETER(parameter_unit_one, 0, effect_sky_most_towns, "Towns whose light the air takes up") COUNTS("towns");
    uint32_t discs MEANING("1 draws the bodies themselves. 0 leaves them to the lamps of effect_sky_lights_read, so an environment and those lamps light a scene once");
    uint32_t samples PARAMETER(parameter_unit_one, 1, effect_sky_most_samples, "Steps along a ray through the air") USUAL(16, 48);
    float exposure PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Value of the picture that one candela a square meter takes. 1.27e-5 suits full daylight") USUAL(1.0e-6F, 10.0F);
    shading_camera_view view
        MEANING("Camera in meters with y up, over the ground of the site at y = 0. An equirectangular lens gives every direction at once, and shading_camera_part gives the view of a piece");
    shading_color_encoding encoding MEANING("Encoding of the finished picture. Every other role is linear");
    float most PARAMETER(parameter_unit_one, 0x1p-126F, INFINITY, "Greatest value the picture holds. 65504 for halves, which can dim the disc of the sun");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time on the clock of the picture, by which wind carries the clouds and they grow");
    float level PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height of open ground or water, which sunlight is told for beside the surfaces of the scene");
    uint32_t fog_count PARAMETER(parameter_unit_one, 0, effect_sky_most_fogs, "Painted fogs, laid over the finished picture in their order") COUNTS("fogs");
    const effect_cloud_drawing* _Nullable clouds MEANING("Decks of cloud, null for a clear sky");
    const effect_sky_fog* _Nullable COUNTED_BY(fog_count) fogs;
    const effect_sky_night* _Nullable night MEANING("Stars and the light between them, drawn while no sun is up. Null for none");
    const effect_volume_shade* _Nullable shade
        MEANING("Camera that drew the depth of effect_sky_role_shade, its lamp the place of the body it looks from. Null for none. Shafts want as many samples as streets they cross");
} effect_sky_scene;

#endif

typedef struct effect_sky_lens {
    shading_camera_view view;
    shading_color_encoding encoding;
    float most MEANING("Greatest value the target holds");
    uint32_t discs;
    uint32_t octahedral;
    float level MEANING("Height of open ground or water");
} effect_sky_lens;

static_assert(sizeof(effect_sky_lens) == 20U + sizeof(shading_camera_view) && alignof(effect_sky_lens) == 4U && __builtin_offsetof(effect_sky_lens, encoding) == sizeof(shading_camera_view));

#ifndef __METAL_VERSION__

static_assert(sizeof(effect_sky_scene) == 1000U + sizeof(shading_camera_view) && alignof(effect_sky_scene) == 8U && __builtin_offsetof(effect_sky_scene, view) == 944U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that draw a sky, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for a scene it cannot draw") size_t effect_sky_plan(
    const effect_sky_scene* _Nonnull scene, SCHEDULING_OUTPUT);

[[gnu::nothrow]]
MEANING("Distant lamps at the eye after the air and before any cloud, in the values and axes of the picture. Writes one row per body in scene order, dark where it has set. Returns the number "
        "written, or 0 without writing for an invalid scene, missing storage or capacity below the body count") uint32_t
effect_sky_lights_read(const effect_sky_scene* _Nonnull scene, shading_light* _Nullable COUNTED_BY(capacity) lights __attribute__((noescape)), size_t capacity);

[[gnu::nothrow]]
MEANING("The sky over a place at a time, for a person to bend: air of Earth over its ground, sun and moon where they stand, and an exposure that suits their light. The caller sets the view. A night, "
        "where one is given, is turned to that sky and joined to the scene. Monthly haze follows the nearest station, using the measured presets when none are supplied") effect_sky_scene
effect_sky_scene_read(const effect_sky_place* _Nonnull place, effect_sky_night* _Nullable night, const shading_haze* _Nullable COUNTED_BY(count) stations, size_t count);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sky_ray(constant effect_sky_lens& lens, const float2 pixel) -> Ray {
    const float2 uv = pixel / extent_of(lens.view.camera.lens);
    return lens.octahedral != 0U ? Ray{float3(0.0F, lens.view.camera.view_to_world.rows[3].y, 0.0F), graphics::shading::octahedral_direction(graphics::shading::octahedral_wrapped(uv))}
                                 : world_ray(lens.view, pixel);
}

template <typename Depth>
static inline auto scene_distance(const constant effect_sky_lens& lens, const Ray sight, const Depth depth, const uint2 position, const uint2 size) -> float {
    return graphics::shading::surface_distance(lens.view, sight, depth, texel_under(graphics::shading::sample_position(position) / float2(size), texture_extent(depth)));
}

static inline auto finished(const float4 color, const constant effect_sky_lens& lens) -> float4 { return display_encoded(float4(metal::min(color.rgb, lens.most), color.a), lens.encoding); }

#endif
