#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_erosion_storm {
    packed_float2 drift PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Slope of the mean plane downhill, 0 on a floor and (0, 1) on a wall, y down");
    packed_float2 slant PARAMETER(parameter_unit_one,
        -100.0F,
        100.0F,
        "Distance rain and dust cross the surface for each meter they come down to it, right and down. Faces turned toward them receive more, and one turned away nothing") USUAL(-2.0F, 2.0F);
    packed_float2 push PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Slope that would push loose matter and water as hard as the wind does in the open, right and down") USUAL(-1.0F, 1.0F);
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of that distance over its mean, as drops differ. A shelter ends in an edge this soft") USUAL(0.1F, 0.6F);
    float wake PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Slope of the line from the top of an obstacle to where the wind behind it starts to return, 0 for none behind any") USUAL(0.06F, 0.15F);
    float rain PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of water one storm brings to the mean plane") USUAL(0.001F, 0.05F);
    float film PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Depth water stands at as it runs, over the depth that passes in a storm. 1 where it cannot leave, near 0 down a wall") USUAL(0.001F, 0.1F);
    float fall PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of loose matter one storm lets fall on the mean plane") USUAL(0.0F, 0.001F);
    packed_float3 dust COLOR("Color of that matter when dry, linear Rec.709");
    float storms PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Storms alike that follow one another, 0 for none") USUAL(1.0F, 50.0F);
} imaging_erosion_storm;

typedef struct imaging_erosion_ground {
    float scale PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Size of the finest relief that steers water and loose matter, near 2.7 mm for a film of water that levels what is finer, 0 for every texel")
        USUAL(0.001F, 0.01F);
    float travel PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Longest way water is followed at each level of detail, several times that over which it soaks in") USUAL(0.1F, 2.0F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How far water keeps to the steepest way down, a sheet at 0 and single streams at 4");
    float soaking PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of the water that ground all of pores takes in per meter it runs") USUAL(0.0F, 20.0F);
    float drying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of water lost to the air per meter it runs, which ends a thin film before a deep one") USUAL(0.0F, 0.01F);
    float shedding PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of the matter in the water thrown clear with splashing drops per meter it runs, 0 on a floor") USUAL(0.0F, 4.0F);
    float repose PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope at which loose matter comes to rest") USUAL(0.4F, 0.8F);
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Slope past which bare bed crumbles") USUAL(0.8F, 3.0F);
    float capacity PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Volume of matter that a volume of water moving down a unit slope can hold") USUAL(0.001F, 0.1F);
    float abrasion PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of missing load picked up per meter it runs") USUAL(1.0F, 50.0F);
    float settling PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of excess load dropped per meter it runs") USUAL(5.0F, 100.0F);
    packed_float2 dissolving PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of each of two substances one storm dissolves from ground that is all source") USUAL(0.0F, 0.0001F);
} imaging_erosion_ground;

typedef struct Relief_erosion {
    imaging_erosion_storm storm;
    imaging_erosion_ground ground;
} Relief_erosion;

typedef struct imaging_erosion {
    Relief_domain domain;
    Relief_erosion process;
} imaging_erosion;

typedef struct imaging_erosion_levels {
    uint32_t finest MEANING("Halvings of the raster at the level the passes end on, whose size the runoff, the soil and the crust take");
    uint32_t coarsest MEANING("Halvings at the level that runs first");
    float dose MEANING("Storms that pass as water runs a meter, the same at every level");
} imaging_erosion_levels;

typedef enum __attribute__((enum_extensibility(closed))) imaging_erosion_role : uint32_t {
    imaging_erosion_role_levels MEANING("Heights of the surface in meters at every mip level, loose matter included, as imaging_relief_plan gives them"),
    imaging_erosion_role_sky MEANING("Share of open sky in alpha, which lets dust fall. All of it where absent"),
    imaging_erosion_role_supply MEANING("Factor on the rain in red and on what falls in green"),
    imaging_erosion_role_hardness MEANING("Resistance of the bed from 0 to 1 in red, 0 where absent"),
    imaging_erosion_role_pores MEANING("Share of the bed that is open to water in red, all of it where absent"),
    imaging_erosion_role_damp MEANING("Fill of those pores before the first storm in red"),
    imaging_erosion_role_loose MEANING("Depth in meters of the loose matter that lies on the bed in red"),
    imaging_erosion_role_grains MEANING("Color of that matter when dry"),
    imaging_erosion_role_bed MEANING("Color of the bed when dry, which what wears off keeps"),
    imaging_erosion_role_sources MEANING("How far the ground is a source of each of two substances, in red and green"),
    imaging_erosion_role_ground MEANING("Height of the bed, depth of loose matter and depth of water left, in meters. What a request that names no role gets"),
    imaging_erosion_role_runoff MEANING("Water that passes in one storm to the right and down, in cubic meters for each meter of width"),
    imaging_erosion_role_soil MEANING("Color of the loose matter when dry, and the fill of the pores in alpha"),
    imaging_erosion_role_crust MEANING("Depth in meters of each of the two substances where water dried or soaked in, in red and green")
} imaging_erosion_role;

static_assert(sizeof(imaging_erosion_storm) == 60U && sizeof(imaging_erosion_ground) == 52U);
static_assert(sizeof(Relief_erosion) == 112U && alignof(Relief_erosion) == 4U);
static_assert(__builtin_offsetof(imaging_erosion_storm, scatter) == 24U && __builtin_offsetof(imaging_erosion_storm, dust) == 44U && __builtin_offsetof(imaging_erosion_ground, dissolving) == 44U);
static_assert(sizeof(imaging_erosion) == 128U && sizeof(imaging_erosion_levels) == 12U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

[[gnu::nothrow]] MEANING(
    "Levels of detail a storm runs at over a raster. They follow the distances the ground states, never the size of the raster, so a meter of wall wears alike in every picture") imaging_erosion_levels
    imaging_erosion_levels_of(const imaging_erosion* _Nonnull erosion, uint32_t width, uint32_t height);

[[gnu::nothrow]] MEANING("Passes that rain on a height field, wear it, carry what they wore and lay it down. Every grain ends on the ground, past an open edge or thrown clear by shedding") size_t
    imaging_erosion_plan(const imaging_erosion* _Nonnull erosion, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
