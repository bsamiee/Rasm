#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"

#include "paths.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#else
#include <stddef.h>
#include <stdint.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_level_limit = 1U << 12U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_contour_counts {
    uint32_t curve_count MEANING("Curves the levels take, those of loops left out among them, and vector_none past 32 bits. Beyond their room nothing is written and the other counts are 0");
    uint32_t path_count MEANING("Paths the curves join into. Beyond their room nothing is written and the counts below are 0");
    uint32_t verb_count;
    uint32_t point_count;
} vector_contour_counts;

static_assert(sizeof(vector_contour_counts) == 16U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(form) vector_contours {
    packed_float3x2 frame MEANING("Pixels of the field to units of the paths");
    packed_float4 channels MEANING("Weight of each channel of the field in the value traced");
    const float* levels MEANING("Values to trace, ascending. With slopes they mirror about 0, as the middles of rows at 0 and their edges at 0.5 do");
    uint32_t level_count PARAMETER(parameter_unit_one, 1U, vector_level_limit, "Values to trace");
    float period PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Values this far apart are the same, as those of an angle, a phase or a height within its interval, and neighboring pixels lie less than half of it apart. The levels span less than it. 0 "
        "where all values differ");
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Straight lines at 0, curves along the field's own level at 1");
    uint32_t curve_capacity PARAMETER(parameter_unit_one, 1U, vector_curve_limit, "Curves there is room for");
    uint32_t path_capacity PARAMETER(parameter_unit_one, 1U, vector_curve_limit, "Paths there is room for");
    float least_loop PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length under which a closed line is left out, told from the pixels it crosses");
} vector_contours;

typedef enum __attribute__((enum_extensibility(closed))) vector_contours_role : uint32_t {
    vector_contours_role_field MEANING("The picture traced, of the size requested. A pixel that is not finite holds no line"),
    vector_contours_role_slopes
    MEANING("Change of the field to the next pixel on the right and below, in red and green, for rows solved along a form. A pixel whose slope points against its neighbor's "
            "is read with both negated, and no line passes a corner whose blue in the field is 2"),
    vector_contours_role_paths MEANING("One vector_path for each line, in reading order of the pixels where lines begin. Closed lines end in vector_verb_close"),
    vector_contours_role_verbs,
    vector_contours_role_points,
    vector_contours_role_levels MEANING("For each path the place of its value among the levels"),
    vector_contours_role_counts MEANING("One vector_contour_counts")
} vector_contours_role;

static_assert(sizeof(vector_contours) == 72U);
static_assert(offsetof(vector_contours, levels) == 40U && offsetof(vector_contours, period) == 52U && offsetof(vector_contours, path_capacity) == 64U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Traces the lines on which a field takes a value and joins them into vector_paths. A line follows one side of its level, with the higher values on its right as seen in the "
                         "picture, and one along solved rows runs either way. It ends at the border of the field, at a missing pixel and where a wrapped field turns about a point") size_t
vector_contours_plan(const vector_contours* contours, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Width as a share of the full stroke and white or black ink at a level line. The slope points uphill and light toward its source") static inline auto vector_contour_light(
    const float2 slope, const float2 light, const float minimum) -> float2 {
    const float cosine = -metal::dot(safe_normalize(slope), safe_normalize(light));
    return float2(metal::max(minimum, metal::abs(cosine)), float(cosine >= 0.0F));
}

#endif

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
