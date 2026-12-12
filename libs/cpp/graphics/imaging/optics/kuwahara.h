#pragma once

#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Kuwahara_quadrants_parameters {
    int32_t reach;
} Kuwahara_quadrants_parameters;

typedef struct Kuwahara_sectors_parameters {
    float radius;
    float sharpness;
    float eccentricity;
} Kuwahara_sectors_parameters;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto structure_tensor_of(const float3 across, const float3 down) -> float4 { return float4(metal::dot(across, across), metal::dot(across, down), metal::dot(down, down), 0.0F); }

#endif
