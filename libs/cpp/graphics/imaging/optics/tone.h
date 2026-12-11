#pragma once

#include "graphics/shading/primitives.h"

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
} Local_tone_parameters;
