#pragma once

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Histogram_accumulate {
    packed_float3 luminance;
    float bins_per_stop;
    uint32_t bins;
    float floor;
    float reference;
    float origin;
    float linear_span;
    metal_pixel_alpha alpha;
} Histogram_accumulate;

typedef struct Waveform_parameters {
    int32_t width;
    int32_t height;
    packed_float3 luminance;
} Waveform_parameters;

typedef struct Plane_scope {
    int32_t width;
    int32_t height;
    metal_packed_float4x4 to_plane MEANING("Red, green, blue and 1 to a place on the plot, right and down from 0 to 1 after division by the last component");
} Plane_scope;

static_assert(sizeof(Histogram_accumulate) == 40U && alignof(Histogram_accumulate) == 4U);
static_assert(sizeof(Waveform_parameters) == 20U && alignof(Waveform_parameters) == 4U);
static_assert(sizeof(Plane_scope) == 72U && alignof(Plane_scope) == 4U);
