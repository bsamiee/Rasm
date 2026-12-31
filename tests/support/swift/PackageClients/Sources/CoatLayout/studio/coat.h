#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "studio/grain.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct studio_coat {
    studio_grain grain MEANING("What it is made of");
    simd_half4 tint COLOR("Color of the coat");
} studio_coat;
