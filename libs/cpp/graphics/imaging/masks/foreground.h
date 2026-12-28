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

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_foreground_role : uint32_t {
    imaging_foreground_role_picture MEANING("Linear light"),
    imaging_foreground_role_matte MEANING("Share of each pixel the subject covers, in red, at any size. A rough one from a network, a key or a stroke serves where the picture decides its edge"),
    imaging_foreground_role_subject MEANING("Colors of the subject everywhere, without what lay behind it"),
    imaging_foreground_role_backdrop MEANING("Colors of what lay behind it"),
    imaging_foreground_role_cutout MEANING("The subject under its coverage, premultiplied. A caller that lights it again hands it back, with the backdrop, for the composed picture"),
    imaging_foreground_role_coverage MEANING("The matte down to single hairs. With a half life the stream of the run keeps it for the next frame"),
    imaging_foreground_role_motion MEANING("Motion that carries the coverage of the frame before. Without it a clip stands still"),
    imaging_foreground_role_scene MEANING("Picture that takes the place of the backdrop, premultiplied, at any size"),
    imaging_foreground_role_composed MEANING("The subject before that scene")
} imaging_foreground_role;

typedef struct SUBJECT(quality) imaging_foreground {
    float smoothness PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Weight that keeps colors even where the matte is flat") USUAL(0.001F, 0.02F);
    float edge_weight PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Added weight for each unit the matte changes between neighbors") USUAL(0.5F, 2.0F);
    uint32_t sweeps PARAMETER(parameter_unit_one, 1, 64, "Rounds at each size, three times as many at the coarse ones") USUAL(1, 4);
    uint32_t behind PARAMETER(parameter_unit_one, 0U, 1U, "Whether the matte marks what lies behind the subject, as that of a sky does");
    float reach PARAMETER(
        parameter_unit_short_side, 0.0F, 0.25F, "Distance from the edge of the matte within which the colors of the picture decide, as far as loose hair stands out. 0 keeps the matte as it is")
        USUAL(0.01F, 0.06F);
    float tolerance PARAMETER(parameter_unit_one, 0.0001F, 1.0F, "Step of light, as a share of the light around it, that subject and backdrop each hold within themselves") USUAL(0.01F, 0.1F);
    float subject PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the backdrop up to which a pixel is all subject") USUAL(0.0F, 0.3F);
    float backdrop PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the backdrop from which a pixel is nothing else") USUAL(0.7F, 1.0F);
    float half_life PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time in which a clip forgets half of the coverage of earlier frames, which steadies the edge. 0 takes each frame alone")
        USUAL(0.0F, 0.2F);
    float interval SUPPLIED("Seconds since the frame before. 0 takes each frame alone, whatever the half life");
    float spill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light of the backdrop taken off the subject along its edge, which gets as much of the scene's in its place") USUAL(0.0F, 0.6F);
    float spread PARAMETER(parameter_unit_short_side, 0.0F, 0.25F, "Distance over which that light reaches into the subject") USUAL(0.005F, 0.05F);
    shading_motion_field motion SUPPLIED("What the picture of motion holds");
} imaging_foreground;

static_assert(sizeof(imaging_foreground) == 48U + sizeof(shading_motion_field) && alignof(imaging_foreground) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]]
MEANING("Passes that part a picture into its subject and what lies behind, from a rough matte down to single hairs, and lay the subject before another scene") size_t imaging_foreground_plan(
    const imaging_foreground* _Nonnull foreground, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
