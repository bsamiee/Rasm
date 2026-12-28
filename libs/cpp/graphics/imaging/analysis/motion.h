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

enum { imaging_flow_most_steps = 32, imaging_flow_most_halvings = 4, imaging_motion_layer_limit = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FLOW]

typedef enum __attribute__((enum_extensibility(closed))) imaging_flow_role : uint32_t {
    imaging_flow_role_first MEANING("The earlier picture, in linear light"),
    imaging_flow_role_second MEANING("The later picture"),
    imaging_flow_role_forward
    MEANING("Motion of the first picture. Found here it leads to the second, in pixels of its own size with confidence in the third lane, below 0 all over where the two are two shots"),
    imaging_flow_role_backward MEANING("Motion of the second picture. Found here it leads back to the first"),
    imaging_flow_role_picture MEANING("The frame between them")
} imaging_flow_role;

typedef struct SUBJECT(motion) Imaging_flow {
    float contrast PARAMETER(parameter_unit_one, 0.0001F, 1.0F, "Lightness step a pixel below which a patch takes the motion around it") USUAL(0.002F, 0.05F);
    float outlier PARAMETER(parameter_unit_one, 0.0001F, 1.0F, "Lightness error at which a texel loses half its say, as where a surface comes into view") USUAL(0.05F, 0.2F);
    float reach PARAMETER(parameter_unit_short_side, 0.0F, 16.0F, "Farthest a point moves from one picture to the other") USUAL(0.01F, 0.5F);
    float tolerance PARAMETER(parameter_unit_pixel, 0.0001F, 1024.0F, "Distance the two directions may disagree by and still be trusted, in the pixels of the motion") USUAL(0.25F, 2.0F);
    float relative PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its length a vector may disagree by on top") USUAL(0.0F, 0.2F);
    float cut PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the textured picture that has to agree for both to be one shot, 0 to find no cut") USUAL(0.1F, 0.5F);
    uint32_t steps PARAMETER(parameter_unit_one, 1, imaging_flow_most_steps, "Refinements of each vector") USUAL(3, 6);
    uint32_t halvings PARAMETER(
        parameter_unit_one, 0, imaging_flow_most_halvings, "Halvings of the pictures at which their motion is found. 1 takes a quarter of the time and memory, and motion follows edges to two pixels")
        USUAL(0, 2);
} Imaging_flow;

typedef struct SUBJECT(motion) Imaging_frame_between {
    Imaging_flow flow MEANING("How motion is found where the caller holds none. Its reach also bounds how far a motion the caller holds is followed");
    motion_field forward MEANING("What the caller's motion of the first picture means, its moment counted from that picture. Held alone, it moves the second picture too");
    motion_field backward MEANING("The same of the second picture");
    float interval PARAMETER(parameter_unit_second, 0x1p-20F, 1.0e+6F, "Time from the first picture to the second") USUAL(0.004F, 0.1F);
    float moment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that time after which the frame stands");
} Imaging_frame_between;

// --- [LAYERS]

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

#pragma clang assume_nonnull end
#endif

static_assert(sizeof(Imaging_flow) == 32U && alignof(Imaging_flow) == 4U);
static_assert(sizeof(Imaging_frame_between) == 104U && alignof(Imaging_frame_between) == 4U && __builtin_offsetof(Imaging_frame_between, interval) == 96U);
static_assert(sizeof(imaging_motion_layer) == 56U && alignof(imaging_motion_layer) == 4U && __builtin_offsetof(imaging_motion_layer, share) == 48U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Imaging_flow imaging_flow_footage = {.contrast = 0.004F, .outlier = 0.12F, .reach = 0.12F, .tolerance = 0.5F, .relative = 0.02F, .cut = 0.25F, .steps = 3U};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that find the motion between two pictures, each way") size_t imaging_flow_plan(
    const Imaging_flow* flow, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that show the frame at a moment between two pictures, along the motion the caller holds or the one found here") size_t imaging_frame_between_plan(
    const Imaging_frame_between* between, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that joins the motions of one shot, as a clip, a renderer, a fluid and a stroke give them, into one every reader takes") size_t imaging_motion_layers_plan(
    const imaging_motion_stack* stack, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif
