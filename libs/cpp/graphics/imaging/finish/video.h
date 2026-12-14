#pragma once

#include "../../shading/hash.h"
#include "../../shading/primitives.h"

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

static_assert(sizeof(Video_sync) == 48U && alignof(Video_sync) == 4U);
