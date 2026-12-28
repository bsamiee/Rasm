#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { sky_profile_threads = 256, sky_coarse_stride = 4, sky_sweep_texels = 1U << 14U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_sky_role : uint32_t {
    imaging_sky_role_picture,
    imaging_sky_role_matte MEANING("Likely sky in red, from a network or a drawn stroke, at any size. It decides wherever it is certain, and the picture finds the edge"),
    imaging_sky_role_profile MEANING("Colors of the sky, 4 texels in a row. One kept from a frame holds a clip steady"),
    imaging_sky_role_sky MEANING("Coverage of the sky at the size of the picture")
} imaging_sky_role;

typedef struct imaging_sky {
    float band PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Share of the height, from the top, that the colors of the sky are read from. A matte has them read from all it marks");
    float retention PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its strength a sky keeps from one side of the picture to the other, behind wires and branches");
} imaging_sky;

typedef struct Sky_profile {
    float band;
} Sky_profile;

typedef struct Sky_sweep {
    uint32_t axis;
    float retention;
} Sky_sweep;

static_assert(sizeof(imaging_sky) == 8U && alignof(imaging_sky) == 4U);
static_assert(sizeof(Sky_profile) == 4U && alignof(Sky_profile) == 4U);
static_assert(sizeof(Sky_sweep) == 8U && alignof(Sky_sweep) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] MEANING("Passes that find the sky of a picture, with or without a matte that marks it, down to its edge") size_t
    imaging_sky_plan(const imaging_sky* _Nonnull sky, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
