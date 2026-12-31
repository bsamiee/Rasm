#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_color_offset_role : uint32_t {
    imaging_color_offset_role_picture MEANING("Linear light, premultiplied"),
    imaging_color_offset_role_radius
    MEANING("Radius of the blur at each place in pixels, in red, below 0 in front of the focus, as imaging_defocus_plan makes it. What has the lesser one hides the rest"),
    imaging_color_offset_role_motion MEANING("Picture of motion, of any size"),
    imaging_color_offset_role_share MEANING("Share of its way each place goes, from 0 to 1 in red, of any size. All of it where absent"),
    imaging_color_offset_role_shown
} imaging_color_offset_role;

typedef struct SUBJECT(motion) imaging_color_offset {
    packed_float3 offsets PARAMETER(parameter_unit_one, -16.0F, 16.0F, "Where each color of a point lies along its way, 0 at the point itself and 1 at the end of the way")
        LANES("red", "green", "blue") USUAL(-1.0F, 1.0F);
    float direction PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Way of a point behind the focus, from the right toward the bottom. A point in front of it goes the other way")
        USUAL(-3.1415927F, 3.1415927F);
    float focus PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Length of that way in radii of the blur, so what is sharp keeps its colors together") USUAL(0.0F, 2.0F);
    float trail PARAMETER(parameter_unit_second, -1000.0F, 1000.0F, "Seconds of its own motion a point goes besides. Below 0 it goes back to where it came from") USUAL(-0.1F, 0.1F);
    float limit PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Farthest a color lies from its point, at most 2,048 pixels") USUAL(0.005F, 0.05F);
    shading_motion_field motion SUPPLIED("How the picture of motion states it");
    shading_kernel_origin origin SUPPLIED("First pixel of the picture in the whole one, for a part of it");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture, 0 where the picture is all of it");
} imaging_color_offset;

static_assert(sizeof(imaging_color_offset) == 76U && alignof(imaging_color_offset) == 4U && __builtin_offsetof(imaging_color_offset, motion) == 28U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that lay the colors of a picture apart by how far each place is out of focus and by how it moves, the nearer over the farther") size_t imaging_color_offset_plan(
    const imaging_color_offset* _Nonnull offset, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
