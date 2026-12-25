#pragma once

#ifndef __METAL_VERSION__
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Noise {
    float roughness;
    uint32_t octaves;
} Noise;
