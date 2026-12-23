#pragma once

#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { tone_max_slices = 128U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Tone_stops {
    float density;
    int32_t slices;
} Tone_stops;

typedef struct Tone_splat {
    int32_t pitch;
    int32_t slices;
} Tone_splat;

typedef struct Tone_blur {
    uint32_t taps;
    uint32_t vertical;
} Tone_blur;

typedef struct Local_tone_parameters {
    float highlights;
    float shadows;
    float detail;
    float scale;
    float pivot;
    float base_mix;
} Local_tone_parameters;

static_assert(sizeof(Tone_stops) == 8U && alignof(Tone_stops) == 4U);
static_assert(sizeof(Tone_splat) == 8U && alignof(Tone_splat) == 4U);
static_assert(sizeof(Tone_blur) == 8U && alignof(Tone_blur) == 4U);
static_assert(sizeof(Local_tone_parameters) == 24U && alignof(Local_tone_parameters) == 4U);
