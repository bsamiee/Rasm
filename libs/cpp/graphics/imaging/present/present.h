#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Present_uniforms {
    float opacity;
    uint32_t flipped;
    uint32_t software_linear;
    packed_float3 half_plane;
} Present_uniforms;

static_assert(sizeof(Present_uniforms) == 24U && alignof(Present_uniforms) == 4U);
