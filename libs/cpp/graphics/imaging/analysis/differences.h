#pragma once

#include "graphics/shading/color/spaces.h"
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

enum : uint32_t { imaging_difference_most_reach = 8U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_difference_role : uint32_t {
    imaging_difference_role_first,
    imaging_difference_role_second,
    imaging_difference_role_picture MEANING(
        "Distance of the two colors in Oklab in x, their step in lightness in y, above 0 where the second is lighter, and the coverage of either in w. A scale over x or y colors it")
} imaging_difference_role;

typedef struct imaging_difference {
    metal_packed_float3x2 alignment MEANING("Place in the first picture to place in the second, both from 0 to 1. Outside the second lies nothing");
    shading_color_encoding encoding MEANING("Encoding of both pictures");
    uint32_t reach PARAMETER(
        parameter_unit_pixel, 0U, imaging_difference_most_reach, "Pixels around each place searched for its match in the other picture, so an edge moved by less makes no difference") USUAL(0U, 3U);
} imaging_difference;

static_assert(sizeof(imaging_difference) == 36U && alignof(imaging_difference) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Passes that measure how far two pictures differ at each pixel of the first") size_t
    imaging_difference_plan(const imaging_difference* difference, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif
