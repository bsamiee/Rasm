#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_normal_most_samples = 256U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_normal_role : uint32_t { viewport_normal_role_picture = viewport_surface_roles } viewport_normal_role;

typedef struct viewport_normal_fit {
    shading_camera_view camera;
    float reach PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Distance around a point whose positions its normal is fitted to. It spans the gaps and the noise of a scan, and rounds a corner by as much")
        USUAL(0.005F, 0.5F);
    uint32_t samples PARAMETER(parameter_unit_one, 1U, viewport_normal_most_samples, "Positions read around the point") USUAL(16U, 64U);
} viewport_normal_fit;

static_assert(sizeof(viewport_normal_fit) == 168U && alignof(viewport_normal_fit) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that give every pixel of a surface a normal, kept where it has one and fitted to the positions around it where it has none") size_t
    viewport_normal_plan(const viewport_normal_fit* _Nonnull fit, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
