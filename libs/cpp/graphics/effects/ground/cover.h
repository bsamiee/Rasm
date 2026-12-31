#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/storm.h"
#include "graphics/shading/weather.h"

#include "weather.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_ground_cover_group = 32, effect_ground_cover_most_patches = 1U << 16U, effect_ground_cover_most_plants = 64, effect_ground_cover_cycle = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_ground_cover_role : uint32_t {
    effect_ground_cover_role_picture MEANING("Linear light of the scene, which plants are drawn over"),
    effect_ground_cover_role_depth MEANING("Depth buffer of the scene in the clip space it states, which the caller gives and plants write into"),
    effect_ground_cover_role_terrain MEANING("Height of the ground across the field in meters, in red. Without it the ground lies at 0"),
    effect_ground_cover_role_density MEANING("Share of the plants that stand at each place of the field, in red. Without it all of them"),
    effect_ground_cover_role_sunlight MEANING("Share of the sun's light that reaches each place of the picture, as the sky's picture gives it. Without it nothing stands in its way")
} effect_ground_cover_role;

typedef struct SUBJECT(form) effect_ground_plant {
    packed_float3 colors REFLECTANCE("Share of light a blade sends back at its root, a third and two thirds of its height, and at its tip")[4];
    packed_float3 passed TINT("Light that comes through a blade, over the light it sends back") USUAL(0.0F, 1.5F);
    packed_float3 head_color REFLECTANCE("Share of light its seed head sends back");
    packed_float2 height PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Shortest and tallest plant") USUAL(0.02F, 1.5F);
    packed_float2 lean PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Least and most sideways reach for each meter of height") USUAL(0.0F, 0.6F);
    float droop PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height a tip loses for each meter it bends") USUAL(0.0F, 0.5F);
    float most_droop PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest such loss as a share of the height");
    float half_width PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Half the width of a blade at its root") USUAL(0.001F, 0.01F);
    float flexibility PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Sideways reach for each meter of height in a wind of 10 m/s") USUAL(0.1F, 2.0F);
    float yielding PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Sideways reach for each meter of height under a kilogram of water or snow on a square meter") USUAL(0.0F, 1.0F);
    float head PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the height its seed head takes. 0 for none") USUAL(0.0F, 0.4F);
    float head_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Half the width of that head") USUAL(0.002F, 0.02F);
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sun a dry blade mirrors") USUAL(0.0F, 0.1F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Largest change of brightness from plant to plant") USUAL(0.0F, 0.3F);
    float share SHARE("Plants of this kind among all");
} effect_ground_plant;

typedef struct SUBJECT(form) effect_ground_cover {
    packed_float2 corner PARAMETER(parameter_unit_meter, -1.0e6F, 1.0e6F, "Least corner of the field along x and z");
    packed_float2 area PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Sides of the field along x and z") USUAL(1.0F, 200.0F);
    float density PARAMETER(parameter_unit_per_square_meter, 0.0F, 1.0e6F, "Plants on a square meter") USUAL(50.0F, 20000.0F);
    float clump PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Size of the clumps plants gather in") USUAL(0.0F, 2.0F);
    float clustering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of plants the gaps between clumps lose");
    float cut PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height at which it was mown. Higher than the plants for none") USUAL(0.02F, 0.2F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the plants around it keep from a root") USUAL(0.2F, 0.9F);
    float distance PARAMETER(parameter_unit_meter, 0x1p-126F, INFINITY, "Distance at which plants are fewest and widest") USUAL(10.0F, 200.0F);
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of plants left out at that distance");
    float widening PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Growth in width there, which makes up for plants left out") USUAL(1.0F, 4.0F);
    float alignment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 grows plants straight up, 1 away from the slope");
    packed_float2 taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width a third and two thirds up a blade over that at its root") USUAL(0.2F, 1.0F);
    uint32_t seed SEED("Draw of the places, sizes and headings");
} effect_ground_cover;

#ifndef __METAL_VERSION__

typedef struct SUBJECT(form) effect_ground_cover_scene {
    double time PARAMETER(parameter_unit_second, -__DBL_MAX__, __DBL_MAX__, "Moment of the picture, from the start of the storm");
    const effect_ground_plant* _Nullable plants MEANING("Kinds that grow together, by share");
    scheduling_comparison comparison MEANING("Test a plant passes against the depth buffer, less for one that grows with distance");
    shading_weather_storm storm;
    effect_ground_cover cover;
    effect_ground_snow snow MEANING("Snow that lies on the plants as on the ground beneath them");
    uint32_t plant_count COUNTS("plants");
    packed_float4x4 clip MEANING("World to the clip space of the picture and its depth");
    packed_float3 eye MEANING("Place of the eye in the world, in meters");
    effect_ground_light light;
} effect_ground_cover_scene;

static_assert(sizeof(effect_ground_cover_scene) == 840U && __builtin_offsetof(effect_ground_cover_scene, storm) == 20U);

#endif

typedef struct effect_ground_cover_frame {
    effect_ground_cover cover;
    packed_float3 snow_color;
    uint32_t plant_count;
    packed_float4x4 clip;
    packed_float3 eye;
    effect_ground_light light;
    effect_storm_wind wind;
    float load MEANING("Kilograms of water or snow a square meter of plants carries");
    float snowed MEANING("Share of the light side of a blade that snow hides");
    float wet MEANING("Share of a blade that water covers");
    float moment MEANING("Seconds into the cycle blades flutter through");
    float reach MEANING("Farthest a plant grows and bends out of its patch, in meters");
    uint32_t across;
    uint32_t down;
    uint32_t blades MEANING("Places for a plant in one patch");
    uint32_t rows MEANING("Rows those places stand in");
    uint32_t first MEANING("First patch of this draw");
    uint32_t end;
} effect_ground_cover_frame;

static_assert(sizeof(effect_ground_plant) == 128U && alignof(effect_ground_plant) == 4U && __builtin_offsetof(effect_ground_plant, height) == 72U);
static_assert(sizeof(effect_ground_cover) == 64U && alignof(effect_ground_cover) == 4U && __builtin_offsetof(effect_ground_cover, density) == 16U);
static_assert(sizeof(effect_ground_cover_frame) == 312U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

[[gnu::nothrow]] MEANING("Draws that plant a field over a scene, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for a field it cannot plant") size_t effect_ground_cover_plan(
    const effect_ground_cover_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
