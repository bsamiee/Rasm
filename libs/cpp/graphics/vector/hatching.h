#pragma once

#include <stddef.h>
#include <stdint.h>

#include "drawings.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/hatch.h"
#include "graphics/shading/parameter.h"
#include "paths.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_hatch {
    hatch_family family MEANING("Direction, spacing and dashes of the lines. The stroke that draws them states their width, taper and tone");
    float gap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of each gap between two lines, as a share of the spacing") USUAL(0.0F, 0.41F);
    float turn PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Deviation of the angle from line to line") USUAL(0.0F, 0.028F);
    float drift PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Deviation of a slow turn that builds over ten lines") USUAL(0.0F, 0.044F);
    float starts PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the start of a line from the edge of the area, as a share of its length") USUAL(0.0F, 0.07F);
    float ends PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the end of a line from the edge of the area, as a share of its length") USUAL(0.0F, 0.11F);
    packed_float2 clearance PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance by which a line stops short of the edge at its start and at its end");
    packed_float2 clearance_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of each distance from line to line, as a share of it. Without it the tips draw a second outline")
        USUAL(0.0F, 0.42F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of the arc a line bends into, as a share of its length") USUAL(0.0F, 0.012F);
    float same_side PARAMETER(parameter_unit_one, 0.5F, 1.0F, "Share of the lines that bend to one side") USUAL(0.7F, 1.0F);
    uint32_t seed SEED("Which lines stray, and how");
} vector_hatch;

static_assert(sizeof(vector_hatch) == sizeof(hatch_family) + 48U && alignof(vector_hatch) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Covers an area with ruled families and returns the bytes that takes. Storage of that size, aligned to 8 bytes, starts with the vector_paths made. Every line is a path that "
                         "ends on the outline, one contour for each of its dashes, and a dot is a contour without length. Dashes count from the origin of the family, so they line up from row to "
                         "row and from area to area. All lines run one way") size_t
    vector_paths_hatch(
        const vector_hatch* _Nullable hatches, size_t count, const vector_paths* area, vector_fill_rule rule, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
