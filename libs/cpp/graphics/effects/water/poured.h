#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_poured_mass = 512 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) effect_poured {
    packed_float2 gravity PARAMETER(parameter_unit_drawing, -__FLT_MAX__, __FLT_MAX__, "Speed a free fall gains in a second, right and down") USUAL(-2.0F, 2.0F);
    float rest PARAMETER(parameter_unit_one, 0x1p-10F, __FLT_MAX__, "Particles to a cell at rest") USUAL(1.0F, 8.0F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "How strongly a cell pushes out the particles past those at rest") USUAL(1e-6F, 1e-3F);
    float viscosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the flow around it a particle takes on in a step") USUAL(0.01F, 0.5F);
    float restitution PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its speed it keeps as it leaves a wall");
    float fastest PARAMETER(parameter_unit_drawing, 0x1p-10F, __FLT_MAX__, "Most it moves in a second") USUAL(0.1F, 2.0F);
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the particles at rest at which its surface lies");
} effect_poured;

typedef struct effect_poured_step {
    effect_poured liquid MEANING("Lengths in shorter sides of the picture");
    packed_float4 spawn MEANING("Corner of the region it is poured into, then its size");
    uint32_t cells MEANING("Cells across, then down")[2];
    float cell MEANING("Side of a cell");
    float interval MEANING("Seconds of the step, or by which the particles lie past the moment drawn");
    float pixel MEANING("Points of a pixel");
    uint32_t seed;
} effect_poured_step;

static_assert(sizeof(effect_poured) == 32U && alignof(effect_poured) == 4U);
static_assert(sizeof(effect_poured_step) == 72U && __builtin_offsetof(effect_poured_step, spawn) == 32U && __builtin_offsetof(effect_poured_step, cell) == 56U);
