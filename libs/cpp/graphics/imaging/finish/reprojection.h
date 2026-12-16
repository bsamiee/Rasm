#pragma once

#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct shader_depth_range {
    float discontinuity;
    float clear;
    float direction;
} shader_depth_range;

typedef struct shader_relight {
    shader_depth_range depth;
    float shadow_bias;
    float roughness;
    float prior_illumination;
    uint32_t lights;
} shader_relight;

typedef struct Depth_relight {
    metal_camera_parameters camera;
    shader_relight lighting;
    uint32_t has_normals;
    uint32_t has_albedo;
} Depth_relight;

typedef struct Camera_blur_settings {
    shader_depth_range depth;
    float shutter;
    float reach;
    uint32_t taps;
    uint32_t tile;
} Camera_blur_settings;

typedef struct Camera_velocity {
    metal_camera_parameters current;
    metal_camera_parameters previous;
    Camera_blur_settings blur;
} Camera_velocity;

typedef struct Camera_motion_maximum {
    Camera_blur_settings blur;
} Camera_motion_maximum;

typedef struct Camera_motion_blur {
    Camera_blur_settings blur;
} Camera_motion_blur;

static_assert(sizeof(shader_depth_range) == 12U && alignof(shader_depth_range) == 4U);
static_assert(sizeof(shader_relight) == 28U && alignof(shader_relight) == 4U);
static_assert(sizeof(Depth_relight) == 188U && alignof(Depth_relight) == 4U);
static_assert(sizeof(Camera_blur_settings) == 28U && alignof(Camera_blur_settings) == 4U);
static_assert(sizeof(Camera_velocity) == 332U && alignof(Camera_velocity) == 4U);
