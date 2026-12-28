#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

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
    packed_float2 extent MEANING("Width and height in pixels");
} effect_poured_step;

static_assert(sizeof(effect_poured) == 32U && alignof(effect_poured) == 4U);
static_assert(sizeof(effect_poured_step) == 80U && __builtin_offsetof(effect_poured_step, spawn) == 32U && __builtin_offsetof(effect_poured_step, cell) == 56U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) effect_poured_role : uint32_t {
    effect_poured_role_outline MEANING("Signed distance to the liquid surface in points, negative inside"),
    effect_poured_role_particles MEANING("Position and velocity of each particle in shorter sides as four floats. Supply them to draw without stepping"),
    effect_poured_role_container MEANING("Optional signed distance to the wall in shorter sides, positive outside the container")
} effect_poured_role;

typedef struct SUBJECT(motion) effect_poured_scene {
    effect_poured liquid;
    packed_float4 spawn MEANING("Corner and size of the starting region in shorter sides of the picture");
    float span PARAMETER(parameter_unit_drawing, 0x1p-126F, __FLT_MAX__, "Points in one length of the liquid");
    float cell PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Side of a cell in points, at least one pixel");
    float pixel PARAMETER(parameter_unit_drawing, 0x1p-126F, __FLT_MAX__, "Points of a pixel");
    float interval PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Seconds advanced in this step");
    float before PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Seconds before the last step at which to draw the surface");
    uint32_t seed;
    uint32_t count PARAMETER(parameter_unit_one, 1, INT32_MAX / effect_poured_mass, "Number of particles whose mass fits in one cell");
    uint32_t substeps PARAMETER(parameter_unit_one, 1, 64, "Times the liquid moves within one step");
} effect_poured_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Seed or advance the liquid and draw its outline. Ask for particles alone to advance unseen. Returns the bytes of scheduling_plan, 0 on refusal") size_t effect_poured_plan(
    const effect_poured_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
