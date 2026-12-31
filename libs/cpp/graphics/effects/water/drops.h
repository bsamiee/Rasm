#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/weather.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    effect_drops_most = 16384,
    effect_drops_most_strokes = 64,
    effect_drops_beside MEANING("Pixels aside at which the water is read again, to find how far apart neighboring pixels see the scene") = 1
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_drops_role : uint32_t {
    effect_drops_role_picture MEANING("The scene seen through the wet pane"),
    effect_drops_role_scene MEANING("Light of the scene behind what the picture shows of the pane, premultiplied, which the caller gives"),
    effect_drops_role_whole
    MEANING("Light of the scene behind the whole pane at any size, which the caller gives for a tile. Smaller levels make it finer and cheaper. Without it drops show the tile alone"),
    effect_drops_role_form MEANING("Height of the water in millimeters, its slope to the right and down, and micrometers of fog. One the caller gives is drawn as it is, and the pane stands still"),
    effect_drops_role_drops MEANING("Drops on the pane as effect_drop, kept from frame to frame"),
    effect_drops_role_film MEANING("Micrometers of water left behind by running drops, and of fog, kept from frame to frame")
} effect_drops_role;

typedef struct effect_drop {
    packed_float2 at MEANING("Place from the upper left corner of the pane, in meters");
    packed_float2 moved MEANING("Way it went in the last step, in meters");
    float volume MEANING("Cubic meters of water, 0 for no drop");
    float speed MEANING("Speed down the pane, in m/s");
} effect_drop;

typedef struct SUBJECT(form) effect_drops_stroke {
    packed_float2 from PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Start of a stroke across the pane, from its upper left corner");
    packed_float2 to PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "End of it");
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the hand, blade or breath") USUAL(0.01F, 0.5F);
    float wiped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the water and fog it takes away");
    float breathed PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Fog it leaves") USUAL(0.0F, 10.0F);
} effect_drops_stroke;

typedef struct SUBJECT(form) effect_drops {
    packed_float3 facing PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit normal of the wet side, y up. The eye looks out through the pane");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Sides of the pane") USUAL(0.1F, 2.0F);
    packed_float2 contact PARAMETER(parameter_unit_radian, 0.05F, 3.0F, "Angle at which the edge of a drop draws back, and at which it moves on. Far apart on dirty glass, close on waxed")
        USUAL(0.2F, 1.9F);
    float retention PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Hold of the pane over the one ElSherbini and Jacobi measured at these angles (2006, as Langmuir 28, 11819 gives it)") USUAL(0.5F, 1.5F);
    float tension PARAMETER(parameter_unit_newton_per_meter, 0x1p-126F, __FLT_MAX__, "Surface tension, 0.073 for clean water") USUAL(0.001F, 1.0F);
    float viscosity PARAMETER(parameter_unit_pascal_second, 0x1p-126F, __FLT_MAX__, "Resistance to flow, 0.001 for water") USUAL(0.0001F, 100.0F);
    float width PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Width of a drop that strikes over the one the rainfall gives it") USUAL(0.5F, 3.0F);
    float start PARAMETER(parameter_unit_one, 0.0F, 0.8F, "Share of the pane drops cover when it starts") USUAL(0.0F, 0.4F);
    float condensing PARAMETER(parameter_unit_millimeter_per_hour, -10.0F, 10.0F, "Water of the air that settles on the pane as fog, below 0 where a warm pane clears") USUAL(-0.1F, 0.1F);
    float angle PARAMETER(parameter_unit_radian, 0x1p-126F, 3.0F, "Angle the pane spans across, which decides how far a drop turns the scene") USUAL(0.3F, 1.5F);
    uint32_t capacity PARAMETER(parameter_unit_one, 16, effect_drops_most, "Most drops at once") USUAL(1024, 8192);
    uint32_t seed SEED("Draw of the drops");
} effect_drops;

typedef struct effect_drops_frame {
    effect_drops drops;
    packed_float2 pull MEANING("Acceleration along the pane to the right and down, in m/s2");
    packed_float2 blown MEANING("Push of the wind along the pane over the radius of a drop, in m2/s2");
    packed_float4 placed MEANING("Corner of the picture on the pane, then its size, as shares of the pane");
    packed_float4 seen MEANING("The same of the light the drops show");
    float shape MEANING("Volume of a drop over the cube of its half width");
    float slant MEANING("Cotangent of the angle a drop stands at");
    float held MEANING("Force that holds a drop over its half width and the density of water, in m3/s2");
    float drag MEANING("Force against a running drop over its half width, its speed and that density, in m2/s");
    float standing MEANING("Half width of the largest drop that stands, in meters");
    float finest MEANING("Width of the finest drop that strikes, in meters");
    float mean_excess MEANING("Mean width over that, in meters");
    float settled MEANING("Micrometers of fog that settle in this step, below 0 where the air takes more");
    float dried MEANING("Meters of water the air takes in this step");
    float elapsed MEANING("Seconds of this step");
    float cell MEANING("Meters across a cell of drops");
    float pixel MEANING("Meters across a pixel");
    float texel MEANING("Meters across a texel of the film");
    uint32_t across;
    uint32_t down;
    uint32_t arrivals MEANING("Drops that strike in this step");
    uint32_t restarted;
    uint32_t strokes;
    uint32_t key MEANING("Draw of this step");
    shading_color_encoding encoding;
} effect_drops_frame;

static_assert(sizeof(effect_drop) == 24U && alignof(effect_drop) == 4U && sizeof(effect_drops_stroke) == 28U && alignof(effect_drops_stroke) == 4U);
static_assert(sizeof(effect_drops) == 64U && alignof(effect_drops) == 4U && __builtin_offsetof(effect_drops, retention) == 28U);
static_assert(sizeof(effect_drops_frame) == 192U && alignof(effect_drops_frame) == 4U && __builtin_offsetof(effect_drops_frame, across) == 164U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(form) effect_drops_scene {
    double time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Moment of the picture, from the start of the storm");
    const effect_drops_stroke* _Nullable strokes MEANING("Strokes of a hand, a wiper or a breath in that time");
    shading_weather_storm storm MEANING("Weather that strikes the pane. The inner side of a window, drawn over the outer, takes a spell without rain or wind");
    effect_drops drops;
    packed_float4 part PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Upper left corner and sides of what the picture shows of the pane, all 0 for the whole");
    uint32_t stroke_count COUNTS("strokes");
    float elapsed PARAMETER(parameter_unit_second, 0.0F, 0.1F, "Time since the step before. 0 draws the pane as it stands, as every tile of one picture does") USUAL(0.008F, 0.05F);
    shading_color_encoding encoding MEANING("Encoding of the finished picture. The scene is linear");
} effect_drops_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]]
MEANING("Passes that wet a pane, run and join its drops and draw the scene through them, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for a pane it cannot draw") size_t
effect_drops_plan(const effect_drops_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
