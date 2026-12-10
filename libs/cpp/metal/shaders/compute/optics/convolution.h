#pragma once

#include "metal/shaders/shared/sampling.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Convolution {
    uint32_t width;
    uint32_t height;
    int32_t origin_x;
    int32_t origin_y;
    rasm_metal_wrap_mode_code across;
    rasm_metal_wrap_mode_code down;
} Convolution;

static_assert(sizeof(Convolution) == 24, "Convolution size must be 24 bytes");
