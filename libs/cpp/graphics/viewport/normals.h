#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_normal_most_samples = 256U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct viewport_normal_fit {
    metal_depth_view camera;
    float reach PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Distance around a point whose positions its normal is fitted to. It spans the gaps and the noise of a scan, and rounds a corner by as much")
        USUAL(0.005F, 0.5F);
    uint32_t samples PARAMETER(parameter_unit_one, 1U, viewport_normal_most_samples, "Positions read around the point") USUAL(16U, 64U);
} viewport_normal_fit;

static_assert(sizeof(viewport_normal_fit) == 184U && alignof(viewport_normal_fit) == 4U);
