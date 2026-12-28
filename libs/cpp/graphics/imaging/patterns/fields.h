#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/imaging/masks/selection.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/preparation.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(open))) imaging_field_role : uint32_t {
    imaging_field_role_picture MEANING("The field over the whole picture or a window of it, as its numbers stand, none held between 0 and 1"),
    imaging_field_role_followed MEANING("First picture its fields read. The others take the roles after it, by their number in the chain")
} imaging_field_role;

typedef struct imaging_field_picture {
    imaging_canvas canvas MEANING("Size of the whole picture and the time its fields are read at. A site counts from its top left corner, right and down");
    packed_float4 window PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Part of the whole that is drawn, as shares of it. A width or height of 0 draws all of it") LANES("left", "top", "width", "height");
    metal_wrap_mode_code across MEANING("Periodic where the right side of the whole meets its left, so that a pattern closes there");
    metal_wrap_mode_code down MEANING("Periodic where its bottom meets its top");
    field_texel holds;
    field_lane lane MEANING("Lane whose moments it holds");
    uint32_t levels PARAMETER(parameter_unit_one, 0, 15, "Mip levels, each averaged by the fields themselves over the texels it spans, 0 or 1 for a full-size picture alone");
    const void* fields MEANING("Chain whose first result is drawn, as field_graph_lower writes it");
} imaging_field_picture;

static_assert(sizeof(imaging_field_picture) == 64U && __builtin_offsetof(imaging_field_picture, across) == 32U && __builtin_offsetof(imaging_field_picture, fields) == 56U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Pass that draws a field over a picture, averaged over each texel") size_t imaging_field_plan(
    const imaging_field_picture* picture, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
