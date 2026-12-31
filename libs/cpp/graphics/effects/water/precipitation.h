#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/effects/exposure.h"
#include "graphics/effects/storm.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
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
    effect_precipitation_most_doublings = 14,
    effect_precipitation_most_sheets = 8,
    effect_precipitation_most_lamps = 64,
    effect_precipitation_most_sources = 64,
    effect_precipitation_most_visits = 2048,
    effect_precipitation_widest_window = 6,
    effect_precipitation_cycle = 64
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_precipitation_role : uint32_t {
    effect_precipitation_role_picture MEANING("The scene with what falls between it and the eye"),
    effect_precipitation_role_scene MEANING("Light of the scene, premultiplied, which the caller gives. Without it the rain is drawn alone over nothing"),
    effect_precipitation_role_depth MEANING("Depth of the scene, coded as the view states. Without it the scene is a flat backdrop at the farthest distance"),
    effect_precipitation_role_whole
    MEANING("Light of the whole picture at any size, which the caller gives for a tile. Smaller levels make it finer and cheaper. Without it drops show the tile alone"),
    effect_precipitation_role_cover MEANING("Share of the rain that shows at each place, in red, which the caller gives"),
    effect_precipitation_role_shelter MEANING("Depth seen along the fall from above, coded as the shelter view states. What lies behind it stays dry"),
    effect_precipitation_role_surroundings MEANING("Light around the scene past the edges of the picture, as shading_light_environment.radiance holds it"),
    effect_precipitation_role_crystal MEANING("Ice share of a crystal grown on a sheet, for flakes close enough to see its branches")
} effect_precipitation_role;

typedef enum __attribute__((enum_extensibility(closed))) effect_precipitation_kind : uint32_t {
    effect_precipitation_kind_drop,
    effect_precipitation_kind_flake,
    effect_precipitation_kind_graupel MEANING("Flakes grown over with frozen droplets into small, round pellets")
} effect_precipitation_kind;

typedef struct SUBJECT(form) effect_precipitation_streak {
    float longest PARAMETER(parameter_unit_meter, 0.0F, 10000.0F, "Length at which a streak is cut. The greatest leaves all that a drop falls while the shutter is open") USUAL(0.05F, 1.0F);
    float tail_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of a streak where the exposure begins over that where it ends");
    float tail_opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cover where the exposure begins");
    float head_opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cover where it ends");
    float falloff PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Power by which cover grows from one to the other") USUAL(0.01F, 16.0F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius over which the rim fades");
} effect_precipitation_streak;

typedef struct SUBJECT(motion) effect_precipitation {
    effect_precipitation_streak streak;
    float count PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Drops for each one that the rainfall holds") USUAL(0.25F, 4.0F);
    float width PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Width of a drop over the one the rainfall gives it") USUAL(0.5F, 3.0F);
    float pace PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Speed of a drop over the one its width gives it") USUAL(0.25F, 1.5F);
    float sway PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Sideways swing of a flake as it falls") USUAL(0.0F, 0.05F);
    float rimed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the snow that falls as graupel, flakes grown over with frozen droplets into small, round pellets");
    float curtains PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the rainfall from place to place, which the wind carries past as curtains") USUAL(0.0F, 0.6F);
    float ringing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the light of a drop swings as its shape rings, which beads a streak under a lamp") USUAL(0.0F, 0.6F);
    packed_float3 tint TINT("Factor on the light it sends on");
    float light PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Light it sends on over what reaches it") USUAL(-1.0F, 3.0F);
    float nearest PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Distance of the first drops") USUAL(0.5F, 5.0F);
    float farthest PARAMETER(parameter_unit_meter, 0.05F, 10000.0F, "Distance past which drops are a veil and none is drawn by itself") USUAL(20.0F, 200.0F);
    float shutter PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time the picture is exposed, over which a drop is drawn as a streak") USUAL(0.001F, 0.04F);
    float aperture PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the opening of the lens, which spreads drops away from the focus into discs. 0 for a pinhole") USUAL(0.0F, 0.05F);
    float focus PARAMETER(parameter_unit_meter, 0x1p-126F, INFINITY, "Distance the lens is focused at") USUAL(1.0F, 100.0F);
    uint32_t sheets PARAMETER(parameter_unit_one, 1, effect_precipitation_most_sheets, "Sheets that hold the drops of each doubling of the distance") USUAL(2, 4);
    effect_flash flash;
} effect_precipitation;

typedef struct effect_precipitation_population {
    int32_t cells MEANING("Cell the eye stands in, sideways, along the fall and in depth, for the sheets across x, y and z")[3][3];
    float place MEANING("Its place in that cell, from 0 to 1")[3][3];
    packed_float3 velocity MEANING("Mean velocity past the eye, in m/s");
    packed_float2 slant MEANING("Meters crossed along x and z for each meter fallen");
    packed_float2 cell MEANING("Meters across a cell of an upright sheet, sideways and along the fall");
    float side MEANING("Meters across a cell of a level sheet");
    float start MEANING("Meters to the first of its sheets");
    float pitch MEANING("Meters from one sheet to the next");
    packed_float2 widths MEANING("Narrowest and widest drop when melted, in meters");
    float slope MEANING("Rate at which wider ones grow rare, in 1/m");
    float share MEANING("Share of cells that hold a drop");
    float stands_for MEANING("Drops each drawn one stands for");
    float temperature MEANING("Air its crystals grew in, in K");
    effect_precipitation_kind kind;
    uint32_t key;
} effect_precipitation_population;

#ifndef __METAL_VERSION__

typedef struct SUBJECT(form) effect_precipitation_scene {
    double time PARAMETER(parameter_unit_second, -__FLT_MAX__, __FLT_MAX__, "Moment at the middle of the exposure, from the start of the storm. The same moment gives the same drops");
    const shading_light* _Nullable lamps
        MEANING("Lamps and suns that light the drops, beside what the picture shows. Their pictures, profiles and masks are bound by resource ID and address, and none has a spectrum");
    shading_light_environment surroundings MEANING("Turn and gain of the light past the edges of the picture");
    shading_weather_storm storm;
    effect_precipitation look;
    packed_float3 travel PARAMETER(parameter_unit_meter_per_second, -1000.0F, 1000.0F, "Velocity of the eye. Snow streams toward a moving car");
    shading_camera_view view MEANING("Camera of the picture drawn, with y up, in meters");
    shading_camera_view whole MEANING("Camera of the whole picture where this one is a tile of it, so drops fall alike on both sides of a border. A lens without pixels for a picture by itself");
    shading_camera_view shelter MEANING("Camera that looks along the fall, its lens sized to the picture of its depth");
    uint32_t lamp_count COUNTS("lamps");
    shading_color_encoding encoding MEANING("Encoding of the finished picture. The scene is linear");
} effect_precipitation_scene;

static_assert(sizeof(effect_precipitation_scene) == 1248U && __builtin_offsetof(effect_precipitation_scene, view) == 760U);

#endif

typedef struct effect_precipitation_frame {
    shading_light_environment surroundings;
    effect_precipitation look;
    shading_camera_view view;
    shading_camera_view whole MEANING("Camera over which gusts and the light of drops lie");
    shading_camera_view shelter;
    shading_camera_view seen MEANING("Camera of the picture whose light drops show");
    uint32_t lamp_count;
    shading_color_encoding encoding;
    effect_storm_wind wind;
    float carried MEANING("Seconds over which a gust has moved a drop off its course");
    float mist MEANING("Light lost to droplets along a meter");
    float veil MEANING("Light lost along a meter past the farthest drop");
    float frozen MEANING("Share of that veil which is snow");
    float moment MEANING("Seconds into the cycle flakes tumble through");
    uint32_t populations;
} effect_precipitation_frame;

static_assert(sizeof(effect_precipitation_streak) == 24U && alignof(effect_precipitation_streak) == 4U);
static_assert(sizeof(effect_precipitation) == 104U && alignof(effect_precipitation) == 4U && __builtin_offsetof(effect_precipitation, tint) == 52U);
static_assert(sizeof(effect_precipitation_population) == 144U && alignof(effect_precipitation_population) == 4U && __builtin_offsetof(effect_precipitation_population, velocity) == 72U);
static_assert(sizeof(effect_precipitation_frame) == 904U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Width of what falls from the width of the water in it. Graupel weighs near 300 kg/m3") static inline float effect_precipitation_width(
    const effect_precipitation_kind kind, const float melted) {
    switch (kind) {
    case effect_precipitation_kind_drop:
        return melted;
    case effect_precipitation_kind_flake:
        return shading_weather_flake_width(melted);
    case effect_precipitation_kind_graupel:
        return 1.49F * melted;
    }
    return melted;
}

#ifndef __METAL_VERSION__

[[gnu::nothrow]]
MEANING("Passes that draw rain, sleet or snow over a scene, in the form of scheduling_plan. Answers the bytes the plan takes, 0 for weather it cannot draw") size_t effect_precipitation_plan(
    const effect_precipitation_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
