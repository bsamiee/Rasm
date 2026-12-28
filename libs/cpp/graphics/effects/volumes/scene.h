#pragma once

#include "fire.h"
#include "froxels.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/parameter.h"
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
    effect_volume_most = 8,
    effect_volume_most_grids = 16,
    effect_volume_most_lamps = 64,
    effect_volume_most_masks = 64,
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

typedef enum effect_volume_role : uint32_t {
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
    effect_volume_role_lamp MEANING("Pictures and profiles of the lamps and pictures of the masks, one role for each number a lamp or a mask names from here on") = effect_volume_role_grid
        + effect_volume_most_grids,
    effect_volume_role_shade MEANING("Depth of the scene drawn from a lamp, one role for each number a lamp names from here on") = effect_volume_role_lamp + effect_volume_most_pictures
} effect_volume_role;

// --- [MATTER]

typedef enum __attribute__((enum_extensibility(closed))) effect_volume_form : uint32_t {
    effect_volume_form_filled MEANING("Matter fills the box evenly, or as its grids and noise say"),
    effect_volume_form_flame MEANING("A flame stands on the middle of the floor of the box, up its second axis")
} effect_volume_form;

typedef struct effect_volume {
    field_picture density MEANING("Density over the box, in kg/m3 for smoke and as a factor for any other medium. Its slot counts the volumes the caller gives, 0 for none, which leaves the box even");
    field_picture temperature MEANING("Heat in K, which makes the matter glow and the air bend light");
    field_picture burning MEANING("Fuel burned in kg/(m3 s), which the bands of the fire turn to light");
    field_picture color MEANING("Color of smoke or dye from place to place, in place of the tint");
    effect_volume_form form SUBJECT(form);
    field_placement place MEANING("First corner of its box in the scene, or the root of its flame, and how the box is turned") SUBJECT(form);
    packed_float3 size PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Extent of the box. 0 takes the box of the density, or the room the flame needs") SUBJECT(form);
    float amount PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Density of an even box, in kg/m3 for smoke, and a factor on a density given") USUAL(0.0F, 4.0F) SUBJECT(form);
    float feather PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which the faces of the box fade") SUBJECT(form);
    float base PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Height up to which the density stays full") SUBJECT(form);
    float falloff PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Thinning above that height. The inverse is the rise that divides density by e") USUAL(0.0F, 0.5F) SUBJECT(form);
    float variation PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Swing of the density around its mean by the noise") USUAL(0.0F, 2.0F) SUBJECT(variation);
    metal_noise_source_parameters noise SUBJECT(variation);
    packed_float3 drift PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Way the noise has travelled through the box, as wind carries it") SUBJECT(motion);
    float turnover PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Place of the noise along its fourth dimension, which turns it over in time") SUBJECT(motion);
    packed_float3 shear PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Way the noise has travelled further for each meter above the base, which leans and lengthens its strands") SUBJECT(motion);
    packed_float3 along MEANING("Unit direction its strands run in") SUBJECT(variation);
    float stretch PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Length of a strand over its width, 1 for round billows") USUAL(1.0F, 20.0F) SUBJECT(variation);
    float calm PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Height above the base over which the variation grows from none, as a bank of fog lies even under its wisps. 0 for the same everywhere")
        SUBJECT(variation);
    float sheet PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Thickness of the thin sheets its matter folds into, as smoke from a wick does. A sheet draws a bright line where it turns edge-on. 0 for billows")
        USUAL(0.0F, 0.01F) SUBJECT(variation);
    uint32_t layers PARAMETER(parameter_unit_one, 1, effect_volume_most_layers, "Sheets that lie side by side across one swing of the noise") USUAL(1, 6) SUBJECT(variation);
    metal_seed_parameters seed SUBJECT(variation);
    uint32_t noise_cells PARAMETER(parameter_unit_one, 1, effect_volume_most_noise_cells, "Cells along the longest side that hold the noise") USUAL(64, 256) SUBJECT(quality);
    metal_medium_parameters medium SUBJECT(light);
    packed_float3 tint COLOR("Color of the smoke or dye") SUBJECT(color);
    float dyeing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which that color stains the light that passes. 0 for smoke, which is seen by the light it returns, 1 for ink in water")
        SUBJECT(color);
    float air PARAMETER(parameter_unit_kelvin, 1.0F, 1000.0F, "Temperature of the air around it") USUAL(250.0F, 310.0F) SUBJECT(light);
    effect_fire fire SUBJECT(light);
    effect_flame flame;
    uint32_t reserved;
} effect_volume;

// --- [LIGHT]

typedef struct effect_volume_mask {
    light_mask mask MEANING("A window, a blind or leaves that stand in the scene and cut shafts. Its picture stays null here and is named below");
    uint32_t picture MEANING("Number of its picture among those the caller gives, counted from 1");
    uint32_t reserved;
} effect_volume_mask;

typedef struct effect_volume_lamp {
    metal_light light MEANING("A lamp, a screen, a softbox or the sun, as it lights a surface. Its picture, profile and masks stay null here and are named below");
    uint32_t picture MEANING("Number of the picture its face shows among those the caller gives, counted from 1. 0 for an even face");
    uint32_t profile MEANING("Number of the profile of a luminaire, counted from 1. 0 for the beam its focus states");
    uint32_t mask MEANING("Number of the first of its masks in the scene, counted from 1. The light states how many follow, 0 for none");
    uint32_t shade MEANING("Number of the depth of the scene drawn from the lamp, counted from 1, which cuts shafts into its light. 0 for none");
    shading_camera_view view MEANING("Camera at the lamp that drew that depth. An equirectangular lens takes in every side at once");
    float bias PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Depth behind a surface where its shadow starts") USUAL(0.0F, 0.05F);
    uint32_t reserved;
} effect_volume_lamp;

// --- [SCENE]

typedef struct effect_volume_view {
    shading_camera_view camera MEANING("Its lens states the pixels of the finished picture");
    metal_march_parameters march MEANING("Steps are shared among the volumes a ray crosses, and the air between them takes none");
    metal_dome_light sky MEANING("Mean light from above and below");
    packed_float3 up MEANING("Unit direction away from the ground");
    metal_contact_parameters contact MEANING("How surfaces in the picture itself cut shafts. Equal bias and thickness cut none");
    float contact_reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which such a surface throws its shaft, 0 for none");
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Farthest distance drawn, 0 for the far side of the volumes");
    uint32_t shadow_samples PARAMETER(parameter_unit_one, 1, effect_volume_most_shadow_samples, "Steps through a volume toward a light") USUAL(4, 32);
    float shadow_growth PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Exponent of distance over those steps") USUAL(1.0F, 3.0F);
    uint32_t cells PARAMETER(parameter_unit_one, 8, effect_volume_most_cells, "Cells along the longest side of a volume that hold the light reaching it from flames") USUAL(24, 48);
    uint32_t stored MEANING("1 keeps the depth toward the sky and the first distant lamp in those cells as well, 0 searches both anew at every step, which is exact and slow");
    uint32_t near_samples PARAMETER(
        parameter_unit_one, 0, effect_volume_most_shadow_samples, "Steps at full detail over the nearest two cells before the stored depth takes over, which keep the creases of a plume dark")
        USUAL(2, 8) SUBJECT(quality);
    uint32_t slices PARAMETER(parameter_unit_one, 1, effect_volume_most_slices, "Slices of the froxels") USUAL(48, 128);
    uint32_t pixels PARAMETER(parameter_unit_pixel, 1, 64, "Width of a froxel") USUAL(4, 16);
    float slice_growth PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Exponent of distance over the slices") USUAL(1.0F, 3.0F);
    float refractivity PARAMETER(parameter_unit_one, 0.0F, 0.01F, "Refractive index of the air above 1, which bends light where air is hot. 0 leaves it straight") USUAL(0.0F, 0.0003F);
    float backdrop PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from the volumes to what a parallel view shows behind them, over which a bent ray strays") USUAL(0.0F, 20.0F);
    metal_seed_parameters seed;
    uint32_t frame MEANING("Number that moves every sample, so frames average");
} effect_volume_view;

static_assert(sizeof(effect_volume_role) == 4U && sizeof(effect_volume_form) == 4U && +effect_volume_role_shade + +effect_volume_most_shades <= 64);
static_assert(sizeof(effect_volume) == 1024U && alignof(effect_volume) == 8U);
static_assert(__builtin_offsetof(effect_volume, form) == 512U && __builtin_offsetof(effect_volume, noise) == 576U && __builtin_offsetof(effect_volume, medium) == 776U
              && __builtin_offsetof(effect_volume, flame) == 916U);
static_assert(sizeof(effect_volume_mask) == 56U && alignof(effect_volume_mask) == 8U && __builtin_offsetof(effect_volume_mask, picture) == 48U);
static_assert(sizeof(effect_volume_lamp) == 288U && alignof(effect_volume_lamp) == 8U && __builtin_offsetof(effect_volume_lamp, view) == 120U);
static_assert(
    sizeof(effect_volume_view) == 308U && alignof(effect_volume_view) == 4U && __builtin_offsetof(effect_volume_view, contact) == 212U && __builtin_offsetof(effect_volume_view, seed) == 292U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct effect_volume_scene {
    effect_volume_view view;
    uint32_t volume_count PARAMETER(parameter_unit_one, 0, effect_volume_most, "Volumes in the scene, which may overlap");
    const effect_volume* _Nullable volumes;
    const effect_volume_lamp* _Nullable lamps;
    const effect_volume_mask* _Nullable masks;
    uint32_t lamp_count PARAMETER(parameter_unit_one, 0, effect_volume_most_lamps, "Lamps, the sun among them");
    uint32_t mask_count PARAMETER(parameter_unit_one, 0, effect_volume_most_masks, "Masks, those of one lamp in a row");
    metal_accumulation accumulation MEANING("How froxels average over the frames of a stream. A half life of 0 draws each frame alone");
    Froxel_grid previous MEANING("Camera of the frame before, and the reach and growth effect_volume_froxels gave for it");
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
