#pragma once

#include "../../shading/lines.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Surface_print {
    packed_float4 style;
    packed_float4 paper;
    packed_float4 ink;
    packed_float2 cross;
    packed_float3 luminance;
    metal_surface_mark_code mark;
    uint32_t has_normals;
    metal_print_projection projection;
} Surface_print;

typedef struct Isoline_band {
    packed_float4 style;
    packed_float4 ink;
    packed_float2 range;
    float origin;
    uint32_t channel;
    float index_width;
} Isoline_band;

static_assert(sizeof(Surface_print) == 88U && alignof(Surface_print) == 4U);
static_assert(sizeof(Isoline_band) == 52U && alignof(Isoline_band) == 4U);
