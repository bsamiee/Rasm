#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Match_observations {
    uint32_t round;
    uint32_t seed;
    uint32_t bins;
} Match_observations;

typedef struct Match_iteration {
    uint32_t round;
    uint32_t seed;
} Match_iteration;

typedef struct Match_strength {
    float strength;
} Match_strength;

static_assert(sizeof(Match_observations) == 12U && alignof(Match_observations) == 4U);
static_assert(sizeof(Match_iteration) == 8U && alignof(Match_iteration) == 4U);
static_assert(sizeof(Match_strength) == 4U && alignof(Match_strength) == 4U);
