#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "domain.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_erosion_constant_crossings, imaging_erosion_constant_arrivals, imaging_erosion_constant_ending };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) imaging_erosion_storm {
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction that is up, to the right, down and out of a face drawn flat, (0, 0, 1) on a floor, 0 for the way each texel stands");
    packed_float2 slant PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Way rain crosses a face for each meter it comes closer, right and down, on an object that of a wall it meets")
        USUAL(-2.0F, 2.0F);
    packed_float2 push PARAMETER(
        parameter_unit_meter, -100.0F, 100.0F, "Loose matter one storm blows over a line, as its depth over the meter before it, right and down, on an object as seen from above") USUAL(-0.5F, 0.5F);
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the slant over its mean, as drops differ. A shelter ends in an edge this soft") USUAL(0.1F, 0.6F);
    float wake PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Slope of the line from the top of an obstacle to where the wind behind it starts to return, 0 for none behind any") USUAL(0.06F, 0.15F);
    float rain PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Depth of water one storm brings to a face drawn flat, or to open ground where each texel stands its own way and takes its share by the slant")
        USUAL(0.001F, 0.05F);
    float film PARAMETER(parameter_unit_per_meter, 0.0F, 1.0F, "Depth water runs at over what a storm sends past a meter of width. Zero leaves the relief exposed") USUAL(0.002F, 0.05F);
    float fall PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of loose matter one storm lets fall on the mean plane") USUAL(0.0F, 0.001F);
    packed_float3 dust COLOR("Color of that matter when dry, linear Rec.709");
    float storms PARAMETER(parameter_unit_one, 0.0F, 0x1p24F, "Storms alike that follow one another, 0 for none, up to the last count at which each additional storm can be distinguished")
        USUAL(1.0F, 1000.0F);
    float behind PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of them that come from behind an upright face and miss it, 0 where each is stated as it meets one and 0.595 where they come from every side alike, as those of a year around a house");
} imaging_erosion_storm;

typedef struct SUBJECT(relief) imaging_erosion_ground {
    float scale PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Finest relief that steers water and loose matter, 2.7 mm for water, which levels what is finer, 0 for every texel") USUAL(0.001F, 0.01F);
    float travel PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Way water and wind are followed at each level of detail, several times that over which water soaks in") USUAL(0.1F, 5.0F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How far water keeps to the steepest way down and cuts deeper where it ran together, a sheet at 0 and single streams at 4");
    float soaking PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of the water that ground all of pores takes in per meter it runs") USUAL(0.0F, 20.0F);
    float drying PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of water the air takes in one storm, which ends a thin film before a deep one") USUAL(0.0F, 0.005F);
    float shedding PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of its matter water throws clear with drops per meter it runs down an upright face") USUAL(0.0F, 6.0F);
    float repose PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope at which loose matter comes to rest. Below 1 it slides off a wall, over 1 it clings") USUAL(0.4F, 1.4F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope past which bare bed crumbles") USUAL(0.8F, 3.0F);
    float selectivity PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Power of its hardness by which the bed resists, 0 giving way alike and 4.5 from loose earth to marble") USUAL(0.0F, 6.0F);
    float beating PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of loose earth that a meter of rain knocks off where it strikes") USUAL(0.001F, 0.02F);
    float rounding PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth to which weather loosens the bed. An edge is met from both sides and wears faster within it") USUAL(0.0F, 0.02F);
    float capacity PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Volume of matter that a volume of water moving down a unit slope can hold") USUAL(0.001F, 0.5F);
    float abrasion PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of missing load that water picks from loose earth per meter it runs") USUAL(0.1F, 10.0F);
    float settling PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share by which water and wind take up or drop what their load wants or is over by, per meter they run") USUAL(1.0F, 100.0F);
    packed_float2 dissolving PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of each of two substances one storm dissolves from ground that is all source") USUAL(0.0F, 0.0001F);
    packed_float2 fixing PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of each that stains the ground per meter it runs. The rest dries where the water ends, as a rim") USUAL(0.0F, 10.0F);
    packed_float2 redissolving PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of what each left dry that the next storm takes up again as readily as from its source, all of a salt and none of rust");
    float clinging PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of water a face that looks down holds until it dries, 0.03 mm on glass and 0.06 to 0.1 on plastics. What is over it lets go")
        USUAL(0.00003F, 0.0001F);
#ifdef __METAL_VERSION__
    MEANING("Share of loose earth's loss that a bed gives up, over the hardness 0.1 of such earth") auto yielding(const float hardness) const -> float {
        return metal::powr(1.0F + 100.0F * hardness * hardness, -0.5F * selectivity);
    }
#endif
} imaging_erosion_ground;

typedef struct imaging_relief_erosion {
    imaging_erosion_storm storm;
    imaging_erosion_ground ground;
} imaging_relief_erosion;

typedef struct imaging_erosion {
    imaging_relief_domain domain;
    imaging_relief_erosion process;
    uint32_t continuations MEANING("Rows of continuations, 0 for none");
    packed_float2 reach PARAMETER(parameter_unit_meter,
        0.0F,
        __FLT_MAX__,
        "Distance until 1/e of a source remains in water. A positive reach carries that lane's coverage once over the exposure. Zero uses depth per storm and the ground's fixing rate");
} imaging_erosion;

typedef struct imaging_relief_crossing {
    packed_float4 matter MEANING("Color of the grains water and slides bring to a texel, weighed by their depth");
    packed_float3 depths MEANING("Loose matter, water and what the water carries");
    packed_float2 dissolved;
} imaging_relief_crossing;

typedef enum __attribute__((enum_extensibility(closed))) imaging_erosion_role : uint32_t {
    imaging_erosion_role_levels MEANING("Heights of the surface in meters at every mip level, loose matter included, as imaging_relief_plan gives them"),
    imaging_erosion_role_sky MEANING("Share of open sky in alpha, which lets dust fall. All of it where absent"),
    imaging_erosion_role_supply MEANING("Factor on the rain in red, over what the same face takes with nothing around it, and on what falls in green"),
    imaging_erosion_role_hardness MEANING("Hardness of the bed, Mohs over 10 in red, that of loose earth where absent"),
    imaging_erosion_role_pores MEANING("Share of the bed that is open to water in red, all of it where absent"),
    imaging_erosion_role_damp MEANING("Fill of those pores before the first storm in red"),
    imaging_erosion_role_loose MEANING("Depth in meters of the loose matter that lies on the bed in red"),
    imaging_erosion_role_grains MEANING("Color of that matter when dry"),
    imaging_erosion_role_bed MEANING("Color of the bed when dry, which what wears off keeps"),
    imaging_erosion_role_sources MEANING("How far the ground is a source of each of two substances, in red and green"),
    imaging_erosion_role_facing MEANING("Unit gravity to the right and down, then the outward normal against up, and in alpha the rain that splashes up from below. An upright wall where absent"),
    imaging_erosion_role_positions MEANING("Points of a mesh in meters, which tell how wide the texels of each chart are and how the wind crosses it. As the domain says where absent"),
    imaging_erosion_role_charts MEANING("Number of the chart each texel lies in or past, 0 where none lies. Water that runs off a chart where nothing goes on is gone"),
    imaging_erosion_role_continuations MEANING("Rows of imaging_continuation for texels past each chart. A texel of a coarser level takes the one nearest its middle, up to its own width away. What "
                                               "leaves a chart there lands in the next"),
    imaging_erosion_role_ground MEANING("Height of the bed and depths of loose matter and water left, in meters, then the first lane of the crust. What a request that names no role gets"),
    imaging_erosion_role_runoff MEANING("Water that passes in one storm to the right and down, in cubic meters for each meter of width, and in blue what lets go there and falls"),
    imaging_erosion_role_soil MEANING("Color of the loose matter when dry, and the fill of the pores in alpha"),
    imaging_erosion_role_crust MEANING("What remains where water dried or soaked in, in red and green. Each lane gives coverage for a positive reach, otherwise depth in meters")
} imaging_erosion_role;

static_assert(sizeof(imaging_relief_crossing) == 36U && alignof(imaging_relief_crossing) == 4U);
static_assert(sizeof(imaging_erosion_storm) == 68U && sizeof(imaging_erosion_ground) == 84U && sizeof(imaging_erosion) == 180U && alignof(imaging_erosion) == 4U);
static_assert(__builtin_offsetof(imaging_erosion_storm, scatter) == 28U && __builtin_offsetof(imaging_erosion_storm, dust) == 48U && __builtin_offsetof(imaging_erosion_ground, dissolving) == 56U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that rain and blow on a height field, wear it, carry what they wore and lay it down, a meter of ground alike in every picture. Water fills a hollow and "
                         "runs on over the lowest place of its rim. What it carries settles where it slackens, and is gone past an open edge, by shedding and with drops off an underside. "
                         "What lands of them comes back in the supply. A dune that goes far takes a longer travel, as wind moves a small share of the slope of rest at each step") size_t
imaging_erosion_plan(const imaging_erosion* _Nonnull erosion, SCHEDULING_OUTPUT);

#ifdef __cplusplus
}
#endif
#endif
