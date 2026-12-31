#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/random/hash.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_aurora_curtain_limit = 16, effect_aurora_sample_limit = 512, effect_aurora_reading_limit = 8, effect_aurora_lowest = 80000, effect_aurora_highest = 600000 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) effect_aurora_electrons {
    float flux PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, __FLT_MAX__, "Energy they bring down, which sets the light") USUAL(0.001F, 0.1F);
    float energy PARAMETER(
        parameter_unit_one, 0.1F, 100.0F, "Energy of one of them in keV, which sets how deep they reach. 1 ends the curtain at 137 km, 5 at 107 km and 20 at 94 km, where its hem turns violet")
        USUAL(0.1F, 20.0F);
} effect_aurora_electrons;

typedef struct SUBJECT(motion) effect_aurora_sway {
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far the curtain sways, over the distance from one fold to the next") USUAL(0.0F, 0.5F);
    float length PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Distance from one fold to the next") USUAL(2000.0F, 300000.0F);
    float life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which the folds pass from one shape to another, 0 to hold them still") USUAL(1.0F, 300.0F);
} effect_aurora_sway;

typedef struct SUBJECT(form) effect_aurora_curtains {
    float thickness PARAMETER(parameter_unit_meter, 1.0F, 1.0e+6F, "Thickness of a curtain at half its light wherever its way states no width") USUAL(100.0F, 5000.0F);
    uint32_t count PARAMETER(parameter_unit_one, 1, effect_aurora_curtain_limit, "Curtains side by side along the way") USUAL(1, 5);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance from one of them to the next") USUAL(5000.0F, 50000.0F);
    effect_aurora_electrons fast MEANING("Electrons that reach deep and glow green");
    effect_aurora_electrons slow MEANING("Electrons that stop high up and glow red");
    effect_aurora_sway folds MEANING("Wide folds");
    effect_aurora_sway curls MEANING("Narrow curls along the folds");
    float ray_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the gaps between rays lose") USUAL(0.0F, 0.9F);
    float ray_length PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Distance from one ray to the next along the curtain") USUAL(300.0F, 5000.0F);
    float ray_speed PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Speed at which the rays run along it") USUAL(-10000.0F, 10000.0F);
} effect_aurora_curtains;

typedef struct effect_aurora_drawing {
    shading_camera_view view;
    effect_aurora_curtains curtains;
    packed_float4 light MEANING("Value of the picture at 0.45, 0.51, 0.57 and 0.63 um for each megarayleigh of green, of red and of nitrogen")[3];
    packed_float4 area;
    packed_float3 phases MEANING("Shapes the folds and the curls have passed through, and the distances the rays have run");
    packed_float2 lean MEANING("Meters the lines of the magnetic field move along x and z for each meter they rise");
    float radius;
    uint32_t samples;
    shading_random_seed seed;
    shading_color_encoding source;
    shading_color_encoding destination;
} effect_aurora_drawing;

static_assert(sizeof(effect_aurora_curtains) == 64U && alignof(effect_aurora_curtains) == 4U && __builtin_offsetof(effect_aurora_curtains, folds) == 28U);
static_assert(sizeof(effect_aurora_drawing) == 336U && alignof(effect_aurora_drawing) == 4U && __builtin_offsetof(effect_aurora_drawing, light) == 224U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(light) effect_aurora {
    const field_waypoint* _Nullable way
        MEANING("Places a curtain hangs over, in meters along x and z of the scene, as seen from above. The pressure is the share of the light there. Several ways hang "
                "several curtains, and none leaves it to the painted current");
    uint32_t way_count;
    effect_aurora_curtains curtains;
    packed_float3 green TINT("Factor on the green light of oxygen, brightest from 100 to 150 km");
    packed_float3 red TINT("Factor on the red light of oxygen, above 200 km");
    packed_float3 nitrogen TINT("Factor on the violet and pink light of nitrogen");
    double seconds MEANING("Time of the picture");
    shading_random_seed seed;
    packed_float3 axis PARAMETER(
        parameter_unit_one, -INFINITY, INFINITY, "Direction up along the lines of the magnetic field, which the rays follow. All 0 for straight up. 12° off it where aurora is common")
        USUAL(-1.0F, 1.0F);
    packed_float4 area PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Middle of the painted current along x and z, then half its size along each") USUAL(-1.0e+6F, 1.0e+6F);
    float radius PARAMETER(parameter_unit_meter, 1.0e+5F, 1.0e+9F, "Distance from the middle of the planet to its ground. 6.36e6 on Earth");
    float exposure PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Value of the picture that one candela a square meter takes. A bright curtain gives 0.02") USUAL(1.0F, 100.0F);
    uint32_t samples PARAMETER(parameter_unit_one, 8, effect_aurora_sample_limit, "Most steps along a ray. Clear sky takes few of them") USUAL(48, 192);
    uint32_t resolution PARAMETER(parameter_unit_one, 256, 8192, "Texels along each side of the map of the sky the curtains are held in. 2048 holds 0.08° in every direction") USUAL(512, 4096);
    shading_camera_view view SUPPLIED("Camera with y up");
    shading_color_encoding source MEANING("How the picture is stored");
    shading_color_encoding destination MEANING("How the result is stored");
} effect_aurora;

typedef enum __attribute__((enum_extensibility(closed))) effect_aurora_role : uint32_t {
    effect_aurora_role_scene MEANING("Picture the light is added to, none for the light alone"),
    effect_aurora_role_depth MEANING("Depth of the scene. Only what lies behind everything shows the curtains"),
    effect_aurora_role_current MEANING("Share of the electrons over the area, in red, which a brush or a field fills"),
    effect_aurora_role_energy MEANING("Share of their energy over the area, in red"),
    effect_aurora_role_heights MEANING("Light below a height for each energy: green, red and nitrogen in kilorayleighs for each mW/m2"),
    effect_aurora_role_footprint
    MEANING("The curtains 100 km up as the eye sees them there, every texel an equal part of the sky: share of the electrons, share of their energy, kilometers to the nearest one, and its breadth in "
            "kilometers"),
    effect_aurora_role_light MEANING("Light of the curtains at 0.45, 0.51, 0.57 and 0.63 um as the exposure states, before the air takes any"),
    effect_aurora_role_picture MEANING("The picture in that light"),
    effect_aurora_role_sphere MEANING("The same four wavelengths over the whole sky in equal-area octahedral coordinates, without the scene")
} effect_aurora_role;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t effect_aurora_plan(
    const effect_aurora* _Nonnull aurora, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
