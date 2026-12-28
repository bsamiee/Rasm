#pragma once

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

enum { extremum_longest_side = 16384 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_extremum_role : uint32_t { imaging_extremum_role_picture, imaging_extremum_role_extreme } imaging_extremum_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_extremum_shape : uint32_t {
    imaging_extremum_shape_row,
    imaging_extremum_shape_column,
    imaging_extremum_shape_square,
    imaging_extremum_shape_octagon MEANING("Close to round, for the cost of two squares")
} imaging_extremum_shape;

typedef struct imaging_extremum {
    float radius MEANING("Pixels searched to each side. Above 0 takes the greatest value of each lane, which widens what is bright, below 0 the least, which widens what is dark");
    imaging_extremum_shape shape;
} imaging_extremum;

typedef struct imaging_extremum_line {
    float radius MEANING("Reach in steps along the axis. Above 0 takes the greatest value, below 0 the least, and a fraction blends the step it covers in part");
    int32_t across MEANING("Pixels one step moves right, 1, 0 or -1");
    int32_t down MEANING("Pixels one step moves down, 1 or 0");
} imaging_extremum_line;

static_assert(sizeof(imaging_extremum) == 8U && alignof(imaging_extremum) == 4U);
static_assert(sizeof(imaging_extremum_line) == 12U && alignof(imaging_extremum_line) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] MEANING("Passes that give each pixel the greatest or the least value around it") size_t imaging_extremum_plan(
    const imaging_extremum* _Nonnull extremum, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
