#pragma once

#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Depth_relight {
    metal_camera_parameters camera;
    float discontinuity;
    float shadow_bias;
    float roughness;
    float prior_illumination;
    uint32_t lights;
    uint32_t has_normals;
    uint32_t has_albedo;
    uint32_t reserved;
} Depth_relight;

typedef struct Camera_blur {
    float discontinuity;
    float shutter;
    float reach;
    uint32_t taps;
    uint32_t tile;
} Camera_blur;

typedef struct Camera_velocity {
    metal_camera_parameters current;
    metal_camera_parameters previous;
    Camera_blur blur;
} Camera_velocity;

static_assert(sizeof(Depth_relight) == 184U && alignof(Depth_relight) == 4U);
static_assert(sizeof(Camera_blur) == 20U && alignof(Camera_blur) == 4U);
static_assert(sizeof(Camera_velocity) == 324U && alignof(Camera_velocity) == 4U);
