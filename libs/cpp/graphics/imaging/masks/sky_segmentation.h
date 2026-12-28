#pragma once

#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { sky_profile_threads = 256, sky_coarse_stride = 4, sky_sweep_texels = 1U << 14U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Sky_profile {
    float band;
} Sky_profile;

typedef struct Sky_sweep {
    uint32_t axis;
    float retention;
} Sky_sweep;

static_assert(sizeof(Sky_profile) == 4U && alignof(Sky_profile) == 4U);
static_assert(sizeof(Sky_sweep) == 8U && alignof(Sky_sweep) == 4U);
