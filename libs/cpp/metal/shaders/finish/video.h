#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Video_sync {
    float interlace;
    float jitter;
    float wrinkle;
    float wrinkle_band;
    float switching;
    float switch_band;
    float crest;
    float bounce;
    int32_t lines;
    rasm_metal_seed_parameters seed;
} Video_sync;
