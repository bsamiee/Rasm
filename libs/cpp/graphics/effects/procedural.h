#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "coverage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_alpha_outline {
    shader_varying width;
    float reach;
    float alignment;
    float range;
} shader_alpha_outline;

static_assert(sizeof(shader_alpha_outline) == 80U && alignof(shader_alpha_outline) == 16U);
