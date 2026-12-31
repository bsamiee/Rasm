#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/motion.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_stipple_constant_stretches };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) imaging_stipple {
    packed_float3 ink COLOR("Linear color of a dot");
    float inking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of a dot");
    packed_float3 paper COLOR("Linear color between dots");
    float covering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of that paper, 0 for one ink of several");
    packed_float3 luminance SUPPLIED("Share of red, green and blue in the light a dot stands against, one of them alone for a plate of one ink");
    uint32_t dots PARAMETER(parameter_unit_one, 1.0F, 16777216.0F, "Dots that share the darkness of the picture") USUAL(1000.0F, 200000.0F);
    uint32_t rounds PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Times every dot moves to the middle of the darkness nearest to it. In a frame that goes on from the last one they move once")
        USUAL(4.0F, 24.0F);
    float least_radius PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Radius no dot is smaller than") USUAL(0.0F, 0.001F);
    float greatest_radius PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Radius of a dot on black, which no dot passes") USUAL(5.0e-4F, 0.01F);
    float carrying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which the area of a dot is the darkness it stands for, which keeps a flat tone flat. 0 sizes it by the tone under its middle");
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which dots start at random and not evenly over the darkness");
    float relaxation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of the way each round moves a dot, over 1 to go past the middle and settle in fewer rounds") USUAL(0.5F, 1.6F);
    float power PARAMETER(parameter_unit_one,
        0.0F,
        16.0F,
        "Exponent on darkness by which dots gather. At 1 darkness is all distance, at 0 dots lie evenly and it is all size, and above 1 they crowd in the shadows. The ink stays as dark as the "
        "picture") USUAL(0.3F, 1.5F);
    float faint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness under which the paper stays bare") USUAL(0.0F, 0.1F);
    float stretch PARAMETER(parameter_unit_one, 1.0F, __FLT_MAX__, "Length over width along the form in the light, or at every tone when dark stretch is zero") USUAL(1.0F, 4.0F);
    float uniformity PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Distance over which the direction of form is averaged") USUAL(0.001F, 0.02F);
    uint32_t seed SEED("Draw of the places dots start from");
    float interval SUPPLIED("Seconds since the frame before, for dots that stay on what moves");
    shading_motion_field motion SUPPLIED("What the picture of motion holds");
    float dark_stretch PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Length over width on black, from 1 for a dot. Zero uses one stretch and keeps the original placement") USUAL(0.0F, 12.0F);
    float stretch_power PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Exponent on darkness between the two lengths. Above 1 delays the change into shadow. Zero uses 1") USUAL(0.25F, 4.0F);
    float joining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How closely tips meet when dark stretch is set. At 0 the gaps stretch with the marks, at 1 spacing is equal in all directions");
} imaging_stipple;

typedef enum __attribute__((enum_extensibility(closed))) imaging_stipple_role : uint32_t {
    imaging_stipple_role_finished,
    imaging_stipple_role_picture,
    imaging_stipple_role_sites MEANING("A texel for each dot: its place in pixels from the top left, below 0 where there is none, and the pixels of full darkness it stood for before its last move"),
    imaging_stipple_role_start MEANING("Sites to begin from in place of those of the last frame"),
    imaging_stipple_role_form MEANING("Direction of form as a structure tensor, for dots drawn out along another form than that of the picture"),
    imaging_stipple_role_stamp MEANING("Ink in red over a square of any resolution, drawn to the right and stretched along the form"),
    imaging_stipple_role_motion MEANING("Motion that carries the dots of the frame before, which the stream of the run keeps. Without a stream every frame sets them anew")
} imaging_stipple_role;

static_assert(sizeof(imaging_stipple) == 108U + sizeof(shading_motion_field) && alignof(imaging_stipple) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_stipple_plan(
    const imaging_stipple* _Nonnull stipple, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
