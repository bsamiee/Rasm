#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Noise {
    uint32_t octaves;
    float roughness;
} Noise;
