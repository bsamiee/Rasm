#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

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

typedef struct effect_trails_step {
    effect_trails trails;
    float scale MEANING("Cells one length of the trails takes");
    float interval MEANING("Seconds of the step");
    uint32_t seed;
    uint32_t index MEANING("Number of the step, for draws of its own");
} effect_trails_step;

static_assert(sizeof(effect_trails) == 40U && alignof(effect_trails) == 4U);
static_assert(sizeof(effect_trails_step) == 56U && __builtin_offsetof(effect_trails_step, scale) == 40U);
