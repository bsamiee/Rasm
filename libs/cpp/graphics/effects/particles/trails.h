#pragma once

#include "data/parameters/parameter.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/scatter.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) effect_trails {
    float sense PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "How far ahead an agent senses, 0 for one that goes straight on") USUAL(0.002F, 0.05F);
    float angle PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle from its heading to where it senses on either side") USUAL(0.2F, 1.6F);
    float turn PARAMETER(parameter_unit_radian_per_second, 0.0F, __FLT_MAX__, "How quickly it turns to the side that draws it more") USUAL(2.0F, 40.0F);
    float speed PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Way it goes in a second") USUAL(0.01F, 0.2F);
    float hunger PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Weight of its food beside the trails") USUAL(0.0F, 4.0F);
    float deposits PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "What it leaves on its way in a second") USUAL(1.0F, 60.0F);
    float decay PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Rate at which a trail fades") USUAL(0.1F, 5.0F);
    float spreading PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Rate at which a trail runs into what lies around it") USUAL(0.0F, 20.0F);
    float width PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Distance over which it does") USUAL(0.0005F, 0.01F);
    float straying PARAMETER(parameter_unit_per_second, 0.0F, __FLT_MAX__, "Square radians its heading strays by at random in a second") USUAL(0.0F, 5.0F);
} effect_trails;

typedef struct SUBJECT(motion) effect_trails_step {
    effect_trails trails;
    float scale PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Cells one length of the trails takes");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Seconds of the step");
    uint32_t seed;
    uint32_t index MEANING("Number of the step, for draws of its own");
    uint32_t count PARAMETER(parameter_unit_one, 1U, UINT32_MAX, "Number of agents");
} effect_trails_step;

static_assert(sizeof(effect_trails) == 40U && alignof(effect_trails) == 4U);
static_assert(sizeof(effect_trails_step) == 60U && __builtin_offsetof(effect_trails_step, scale) == 40U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(open))) effect_trails_role : uint32_t {
    effect_trails_role_density MEANING("Trail left in each cell, kept from step to step"),
    effect_trails_role_agents MEANING("Position in cells, heading in radians and weight of each agent as four floats, kept with the trail"),
    effect_trails_role_food MEANING("Optional field that draws the agents, over the same periodic domain"),
    effect_trails_role_followed MEANING("First picture read by the starting fields, the others in chain order")
} effect_trails_role;

typedef struct effect_trails_scene {
    effect_trails_step step;
    packed_float2 span MEANING("Width and height in points for the fields that place the agents");
    shading_scatter_settings starts MEANING("Clusters of agents at the start, zero levels for a uniform draw");
    const void* _Nullable fields MEANING("Field chain followed by the starting clusters");
} effect_trails_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Seed the agents on an empty trail or advance both by one step. Returns the bytes of scheduling_plan, 0 on refusal") size_t effect_trails_plan(
    const effect_trails_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
