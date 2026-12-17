#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Match_apply {
    float strength;
    float tone;
    float color;
    float neutral_protection;
    float skin_protection;
} Match_apply;

static_assert(sizeof(Match_apply) == 20U && alignof(Match_apply) == 4U);
