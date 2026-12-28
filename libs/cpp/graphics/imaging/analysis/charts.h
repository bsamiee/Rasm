#pragma once

#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { chart_patch_taps = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Chart_patches {
    metal_packed_float4x4 homography;
    int32_t columns;
    int32_t taps_across;
    int32_t taps_down;
    packed_float2 sides;
} Chart_patches;

static_assert(sizeof(Chart_patches) == 84U && alignof(Chart_patches) == 4U);
