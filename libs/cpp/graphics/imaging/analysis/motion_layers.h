#pragma once

#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_motion_layer_limit = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_motion_join : uint32_t {
    imaging_motion_join_over MEANING("Takes the place of the motion below, as far as it is trusted"),
    imaging_motion_join_added MEANING("Moves on top of the motion below, as smoke drifts through a picture that pans")
} imaging_motion_join;

typedef struct SUBJECT(motion) imaging_motion_layer {
    motion_field field MEANING("What its picture of motion means");
    packed_float2 corner MEANING("Left and top of that picture on the frame, in shares of its width and height");
    packed_float2 extent MEANING("Width and height of that picture on the frame, 1 for all of it. Nothing outside moves");
    float share PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of its motion taken, below 0 to run against it") USUAL(-1.0F, 2.0F);
    imaging_motion_join join;
} imaging_motion_layer;

static_assert(sizeof(imaging_motion_layer) == 56U && alignof(imaging_motion_layer) == 4U && __builtin_offsetof(imaging_motion_layer, share) == 48U);

#ifndef __METAL_VERSION__

typedef enum imaging_motion_role : uint32_t {
    imaging_motion_role_joined MEANING("One motion of the whole frame, which motion_field_displacement reads over the seconds of the stack"),
    imaging_motion_role_layer MEANING("Picture of motion of the lowest layer, of any size. The others take the roles after it, in their order")
} imaging_motion_role;

#pragma clang assume_nonnull begin

typedef struct SUBJECT(motion) imaging_motion_stack {
    const imaging_motion_layer* _Nullable layers MEANING("The lowest first");
    uint32_t count PARAMETER(parameter_unit_one, 1, imaging_motion_layer_limit, "Layers");
    float seconds PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time the joined motion covers, below 0 to lead back") USUAL(-0.1F, 0.1F);
} imaging_motion_stack;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Pass that joins the motions of one shot, as a clip, a renderer, a fluid and a stroke give them, into one every reader takes") size_t imaging_motion_layers_plan(
    const imaging_motion_stack* stack, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif
