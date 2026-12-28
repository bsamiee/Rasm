#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "fire.h"
#include "froxels.h"
#include "graphics/effects/billows.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/visibility.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/reconstruction/accumulation.h"
#include "graphics/reconstruction/history.h"
#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    effect_volume_most = 64,
    effect_volume_most_filled = 8,
    effect_volume_most_fires = 8,
    effect_volume_most_grids = 16,
    effect_volume_most_lamps = 64,
    effect_volume_most_pictures = 16,
    effect_volume_most_shades = 8,
    effect_volume_most_cells = 64,
    effect_volume_most_noise_cells = 256,
    effect_volume_most_layers = 8,
    effect_volume_most_slices = 256,
    effect_volume_most_shadow_samples = 128
};

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(open))) effect_volume_role : uint32_t {
    effect_volume_role_picture MEANING("The scene seen through its volumes, premultiplied linear light") = 0,
    effect_volume_role_scene MEANING("What lies behind them, premultiplied linear light, which the caller gives") = 1,
    effect_volume_role_depth MEANING("Depth of the scene, coded as the camera states, which cuts shafts and hides what lies beyond. The caller gives it") = 2,
    effect_volume_role_light MEANING("Light of the volumes alone, and the first moment of its distance from the eye in alpha") = 3,
    effect_volume_role_transmission MEANING("Share of the light behind them that passes, and the second moment of that distance in alpha") = 4,
    effect_volume_role_deflection MEANING("Way hot air bends each ray, in radians to the right and up") = 5,
    effect_volume_role_froxel_light MEANING("Light from the eye to the far face of each slice, as Froxels reads it") = 6,
    effect_volume_role_froxel_transmission MEANING("Share that passes up to there, as Froxels reads it") = 7,
    effect_volume_role_froxel_fluence MEANING("Light that arrives from all sides at the far face of each slice, and the share of the first distant lamp in alpha, as Froxel_light reads it") = 8,
    effect_volume_role_froxel_light_state MEANING("Samples, drift and deviation of that light over the frames") = 9,
    effect_volume_role_froxel_transmission_state = 10,
    effect_volume_role_froxel_fluence_state = 11,
    effect_volume_role_glow MEANING("Light of each fire by temperature, a row for each effect_fire_row and volume") = 12,
    effect_volume_role_grid MEANING("Volumes the caller gives, one role for each number a field names from here on") = 13,
    effect_volume_role_lamp MEANING("Pictures and profiles of the lamps and pictures of the masks, one role for each number they name from here on") = effect_volume_role_grid
        + effect_volume_most_grids,
    effect_volume_role_shade MEANING("Depth of the scene drawn from a lamp, one role for each shade from here on") = effect_volume_role_lamp + effect_volume_most_pictures,
    effect_volume_role_sprites MEANING("effect_sprite rows a volume of sprites takes its light from, placed by the camera of the view") = effect_volume_role_shade + effect_volume_most_shades,
    effect_volume_role_sprite_count MEANING("How many there are, where the GPU counted them. Without it the buffer is full"),
    effect_volume_role_whole_depth
    MEANING("Depth of the whole picture at any size, coded as its camera states, which the caller gives for a tile where surfaces cut shafts. Without it the tile's own depth cuts them"),
    effect_volume_role_bent MEANING("The scene as hot air bends it, without the volumes over it, for a host that draws sprites among them, as embers, and lays the light over both")
} effect_volume_role;

// --- [MATTER]

typedef enum __attribute__((enum_extensibility(closed))) effect_volume_form : uint32_t {
    effect_volume_form_filled MEANING("Matter fills the box evenly, or as its grids and noise say"),
    effect_volume_form_flame MEANING("A flame stands on the middle of the floor of the box, up its second axis"),
    effect_volume_form_sprites
    MEANING("Light of the sprites that stand in the box, which falls on the matter around them, as embers light the smoke they fly in. effect_sprites_plan draws them, and nothing of the box shows")
} effect_volume_form;

typedef struct SUBJECT(light) effect_steam {
    float temperature PARAMETER(
        parameter_unit_kelvin, 0.0F, 2000.0F, "Temperature of moist gas where it leaves its source. Hotter gas stays clear for longer. 0 for a density that is drawn as it is given")
        USUAL(300.0F, 530.0F);
    float water PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its mass that is water vapor, 1 for pure steam") USUAL(0.03F, 1.0F);
    float humidity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Water in the air around it over what that air can hold. Drops last longer in damp air") USUAL(0.3F, 1.0F);
    float undiluted PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Density given where no air has mixed in yet, over which any density is the share of that gas");
} effect_steam;

typedef struct SUBJECT(light) effect_volume {
    field_picture density SUPPLIED(
        "Density over the box, in kg/m3 for smoke and as a factor for any other medium. Its slot counts the volumes the caller gives, 0 for none, which leaves the box even");
    field_picture temperature SUPPLIED("Heat in K, which makes the matter glow and the air bend light");
    field_picture burning SUPPLIED("Fuel burned in kg/(m3 s), which the bands of the fire turn to light");
    field_picture color SUPPLIED("Color of smoke or dye from place to place, in place of the tint");
    field_picture origin SUPPLIED("Parcel displacement in meters along the axes of its grid. Noise and billows travel with it");
    field_picture alternate SUPPLIED("Displacement begun again half a period later. The two patterns fade into one another at the time of the first grid");
    effect_volume_form form SUBJECT(form);
    field_placement place SUPPLIED("First corner of its box in the scene, or the root of its flame, and how the box is turned") SUBJECT(form);
    packed_float3 size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Extent of the box. 0 takes the box of the density, or the room the flame needs") SUBJECT(form);
    float amount PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Density of an even box, in kg/m3 for smoke, and a factor on a density given") USUAL(0.0F, 4.0F) SUBJECT(form);
    float feather PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which the faces of the box fade") SUBJECT(form);
    float level PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height up to which the density stays full") SUBJECT(form);
    float falloff PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Thinning above that height. The inverse is the rise that divides density by e") USUAL(0.0F, 0.5F) SUBJECT(form);
    float variation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Swing of the density around its mean by the noise") USUAL(0.0F, 2.0F) SUBJECT(variation);
    field_noise noise MEANING("In meters from the first corner of the box") SUBJECT(variation);
    packed_float3 drift SUPPLIED("Way the noise has travelled through the box in meters, as wind carries it") SUBJECT(motion);
    float turnover SUPPLIED("Seconds for which the noise has turned over, at its own evolution") SUBJECT(motion);
    packed_float3 shear PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Way the noise has travelled further for each meter above that level, which leans and lengthens its strands")
        SUBJECT(motion);
    packed_float3 along PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit direction its strands run in") SUBJECT(variation);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Length of a strand over its width, 1 for round billows") USUAL(1.0F, 20.0F) SUBJECT(variation);
    float calm PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Height above that level over which the variation grows from none, as a bank of fog lies even under its wisps. 0 for the same everywhere")
        SUBJECT(variation);
    float sheet PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Thickness of the thin sheets its matter folds into, as smoke from a wick does. A sheet draws a bright line where it turns edge-on. 0 for billows")
        USUAL(0.0F, 0.01F) SUBJECT(variation);
    uint32_t layers PARAMETER(parameter_unit_one, 1, effect_volume_most_layers, "Sheets that lie side by side across one swing of the noise") USUAL(1, 6) SUBJECT(variation);
    uint32_t noise_cells PARAMETER(parameter_unit_one, 1, effect_volume_most_noise_cells, "Cells along the longest side that hold the noise and the surface billows stand on") USUAL(64, 256)
        SUBJECT(quality);
    effect_billows billows
        MEANING("Billows on what is too dense to see through, down to a pixel where a grid ends at its cells. They ride on the drift, and thin matter stays as it is given. A size of 0 for none");
    shading_medium_settings medium SUBJECT(light);
    packed_float3 tint COLOR("Color of the smoke or dye") SUBJECT(color);
    float dyeing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which that color stains the light that passes. 0 for smoke, which is seen by the light it returns, 1 for ink in water")
        SUBJECT(color);
    float air PARAMETER(parameter_unit_kelvin, 1.0F, 1000.0F, "Temperature of the air around it") USUAL(250.0F, 310.0F) SUBJECT(light);
    effect_fire fire SUBJECT(light);
    effect_flame flame;
    effect_steam vapor MEANING("Moist gas that mixes with the air around it. The density given says how much of it is left, and what shows is the water that condenses, in kg/m3");
    float renewal SUPPLIED("Time in seconds between fresh origins of the first grid. 0 takes one second") SUBJECT(motion);
} effect_volume;

// --- [LIGHT]

typedef struct SUBJECT(light) effect_volume_shade {
    shading_camera_view view MEANING("Camera at the lamp that drew the depth. An equirectangular lens takes in every side at once");
    uint32_t lamp MEANING("Place of that lamp among the lamps, counted from 0");
    float bias PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Depth behind a surface where its shadow starts") USUAL(0.0F, 0.05F);
} effect_volume_shade;

// --- [SCENE]

typedef struct SUBJECT(light) effect_volume_view {
    shading_camera_view camera SUPPLIED("Its lens states the pixels of the finished picture");
    shading_medium_march march MEANING("Steps are shared among the volumes a ray crosses, and the air between them takes none");
    shading_dome_light sky MEANING("Mean light from above and below");
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit direction away from the ground");
    shading_visibility_contact contact MEANING("How surfaces in the picture itself cut shafts. Equal bias and thickness cut none");
    float contact_reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which such a surface throws its shaft, 0 for none");
    effect_froxels froxels MEANING("Distance drawn, 0 for the far side of the volumes, and how its slices are cut");
    uint32_t slices PARAMETER(parameter_unit_one, 1, effect_volume_most_slices, "Slices of the froxels") USUAL(48, 128);
    uint32_t pixels PARAMETER(parameter_unit_pixel, 1, 16384U, "Width of a froxel") USUAL(4, 16);
    uint32_t shadow_samples PARAMETER(parameter_unit_one, 1, effect_volume_most_shadow_samples, "Steps through a volume toward a light") USUAL(4, 32);
    float shadow_growth PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Exponent of distance over those steps") USUAL(1.0F, 3.0F);
    uint32_t cells PARAMETER(parameter_unit_one, 8, effect_volume_most_cells, "Cells along the longest side of a volume that hold the light reaching it from flames") USUAL(24, 48);
    uint32_t stored PARAMETER(
        parameter_unit_one, 0, 1, "1 keeps the depth toward the sky and the first distant lamp in those cells as well, 0 searches both anew at every step, which is exact and slow");
    uint32_t near_samples PARAMETER(
        parameter_unit_one, 0, effect_volume_most_shadow_samples, "Steps at full detail over the nearest two cells before the stored depth takes over, which keep the creases of a plume dark")
        USUAL(2, 8) SUBJECT(quality);
    float refractivity PARAMETER(parameter_unit_one, 0.0F, 0.01F, "Refractive index of the air above 1, which bends light where air is hot. 0 leaves it straight") USUAL(0.0F, 0.0003F);
    float backdrop PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the volumes to what a parallel view shows behind them, over which a bent ray strays") USUAL(0.0F, 20.0F);
    shading_random_seed seed;
    uint32_t frame SUPPLIED("Number that moves every sample, so frames average");
} effect_volume_view;

static_assert(sizeof(effect_volume_role) == 4U && sizeof(effect_volume_form) == 4U && effect_volume_role_bent < 64);
static_assert(sizeof(effect_volume) == sizeof(field_noise) + 1172U && alignof(effect_volume) == 8U);
static_assert(__builtin_offsetof(effect_volume, form) == 768U && __builtin_offsetof(effect_volume, noise) == 832U && __builtin_offsetof(effect_volume, medium) == sizeof(field_noise) + 908U
              && __builtin_offsetof(effect_volume, flame) == sizeof(field_noise) + 1048U);
static_assert(sizeof(effect_volume_shade) == 168U && alignof(effect_volume_shade) == 4U);
static_assert(
    sizeof(effect_volume_view) == 308U && alignof(effect_volume_view) == 4U && __builtin_offsetof(effect_volume_view, contact) == 212U && __builtin_offsetof(effect_volume_view, seed) == 292U);

// --- [HOT_AIR]

MEANING("Greatest angle by which air of this refractivity turns a ray, twice the one below which it mirrors a ray that skims it") static inline float effect_volume_bend_limit(
    const float refractivity) {
    return 2.0F * PRECISE(sqrt)(2.0F * refractivity);
}

MEANING("Pixel whose light arrives along a ray that turned by these angles to the right and up. A parallel view sees it at the distance of its backdrop") static inline packed_float2
effect_volume_bent(const shading_camera_lens lens, const float backdrop, const packed_float2 pixel, const packed_float2 turn) {
    const bool parallel = lens.kind == shading_camera_projection_orthographic;
    const packed_float2 plane = shading_camera_unprojected(lens, pixel);
    const packed_float3 heading = shading_camera_unit_heading(lens, plane);
    const packed_float3 strayed = {parallel ? plane.x + backdrop * turn.x : heading.x + turn.x, parallel ? plane.y + backdrop * turn.y : heading.y + turn.y, heading.z};
    return shading_camera_image_point(lens, strayed);
}

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct SUBJECT(light) effect_volume_scene {
    effect_volume_view view;
    shading_camera_view whole MEANING("Camera of the whole picture where this one is a tile of it, so shafts meet across a border. A lens without pixels for a picture by itself");
    uint32_t volume_count PARAMETER(
        parameter_unit_one, 0, effect_volume_most, "Volumes in the scene, which may overlap. Up to 8 hold matter and the rest are flames of up to 8 kinds, as candles of one kind are measured once");
    const effect_volume* _Nullable volumes;
    const shading_light* _Nullable lamps MEANING("Lamps, screens, softboxes and the sun, as they light a surface. The handles of a picture and a profile hold their numbers among the pictures the "
                                                 "caller gives, counted from 1, 0 for none. "
                                                 "Their own masks stay empty, as those below stand before them all");
    const shading_light_mask* _Nullable masks
        MEANING("Windows, blinds, leaves and dark cards that cut shafts, as a light rig holds them. Each hides every lamp behind it. The handle of a picture holds its "
                "number as that of a lamp does, 0 for a card");
    const effect_volume_shade* _Nullable shades MEANING("Depths of the scene drawn from lamps, which cut shafts into their light, one role for each");
    uint32_t lamp_count PARAMETER(parameter_unit_one, 0, effect_volume_most_lamps, "Lamps, the sun among them");
    uint32_t mask_count PARAMETER(parameter_unit_one, 0, shading_light_most_masks, "Masks");
    uint32_t shade_count PARAMETER(parameter_unit_one, 0, effect_volume_most_shades, "Depths drawn from lamps");
    uint32_t sprite_capacity SUPPLIED("Most sprites the buffer of sprites holds");
    reconstruction_accumulation accumulation MEANING("How froxels average over the frames of a stream. A half life of 0 draws each frame alone");
    reconstruction_froxel_grid previous MEANING("Camera of the frame before, and the reach and growth effect_volume_froxels gave for it");
} effect_volume_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that light and draw volumes, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for a scene it cannot draw") size_t effect_volume_plan(
    const effect_volume_scene* scene, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Slices the froxels of that plan are cut into, which their reader takes") effect_froxels effect_volume_froxels(const effect_volume_scene* scene);

#pragma clang assume_nonnull end

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
