#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_widget_surface_vertex {
    packed_float4 clip;
    packed_float3 world;
    packed_float2 plane;
} rhino_widget_surface_vertex;

static_assert(sizeof(rhino_widget_surface_vertex) == 36U && alignof(rhino_widget_surface_vertex) == 4U);

#ifdef __METAL_VERSION__

struct Surface_fragment {
    float4 position [[position]];
    float2 plane [[user(locn0)]];
};

#endif

#ifndef __METAL_VERSION__
}
#endif
