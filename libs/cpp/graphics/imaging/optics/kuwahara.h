#pragma once

#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Kuwahara_quadrants_parameters {
    int32_t reach;
} Kuwahara_quadrants_parameters;

typedef struct Kuwahara_sectors_parameters {
    float radius;
    float sharpness;
    float eccentricity;
} Kuwahara_sectors_parameters;
