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

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_foreground_role : uint32_t {
    imaging_foreground_role_picture,
    imaging_foreground_role_matte MEANING("Share of each pixel the subject covers, in red"),
    imaging_foreground_role_subject MEANING("Colors of the subject everywhere, without what lay behind it"),
    imaging_foreground_role_backdrop MEANING("Colors of what lay behind it"),
    imaging_foreground_role_cutout MEANING("The subject under its matte, premultiplied")
} imaging_foreground_role;

typedef struct SUBJECT(quality) imaging_foreground {
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight that keeps colors even where the matte is flat") USUAL(0.001F, 0.02F);
    float edge_weight PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Added weight for each unit the matte changes between neighbors") USUAL(0.5F, 2.0F);
    uint32_t sweeps PARAMETER(parameter_unit_one, 1, 64, "Rounds at each size, three times as many at the coarse ones") USUAL(1, 4);
} imaging_foreground;

typedef struct Foreground_estimate {
    float smoothness MEANING("Weight that keeps colors even where the matte is flat");
    float edge_weight MEANING("Added weight for each unit the matte changes between neighbors");
    uint32_t refined MEANING("0 on the coarsest level, which has no estimate to start from");
} Foreground_estimate;

static_assert(sizeof(Foreground_estimate) == 12U && alignof(Foreground_estimate) == 4U);
static_assert(sizeof(imaging_foreground) == 12U && alignof(imaging_foreground) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_foreground_plan(
    const imaging_foreground* _Nonnull foreground, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
