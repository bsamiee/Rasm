#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct PresentUniforms {
    float Opacity;
    uint32_t Flipped;
    uint32_t SoftwareLinear;
} PresentUniforms;
