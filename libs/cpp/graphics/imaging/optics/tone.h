#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Tone_stops {
    float density;
    int32_t slices;
} Tone_stops;

typedef struct Local_tone_parameters {
    float highlights;
    float shadows;
    float detail;
    float scale;
    float pivot;
    float base_mix;
} Local_tone_parameters;

static_assert(sizeof(Tone_stops) == 8U && alignof(Tone_stops) == 4U);
static_assert(sizeof(Local_tone_parameters) == 24U && alignof(Local_tone_parameters) == 4U);
