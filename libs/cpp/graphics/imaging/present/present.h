#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Present_half_plane {
    packed_float2 start;
    packed_float2 end;
} Present_half_plane;

typedef struct Present_uniforms {
    float opacity;
    uint32_t flipped;
    uint32_t software_linear;
    Present_half_plane half_plane;
} Present_uniforms;

static_assert(sizeof(Present_half_plane) == 16U && alignof(Present_half_plane) == 4U);
static_assert(sizeof(Present_uniforms) == 28U && alignof(Present_uniforms) == 4U);
