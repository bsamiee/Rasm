#pragma once

#include "graphics/shading/motion_blur.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { relight_most_lights = 256, reprojection_tile_lanes = 32 };

enum { reprojection_constant_depth_buffer, reprojection_constant_depth_picture };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relight_lamp {
    packed_float3 place MEANING("Meters in the world, or the direction toward a lamp without a range");
    float range MEANING("Meters to which the lamp shines, 0 for light from one direction");
    packed_float3 radiance;
    float angular_radius MEANING("Half the angle the lamp fills, in radians");
    float shadow_distance MEANING("Meters a shadow is searched, 0 for none");
    float rim MEANING("Share of the light kept for edges that turn away");
} Relight_lamp;

typedef struct Depth_relight {
    metal_depth_view view;
    float discontinuity MEANING("Meters between surfaces that hide one another");
    float shadow_bias MEANING("Meters behind a surface where its shadow starts");
    float roughness;
    float prior_illumination MEANING("Light already in the picture, which albedo is divided by where none is bound");
    uint32_t lights PARAMETER("1", 0, relight_most_lights, "Lamps bound");
    uint32_t has_normals;
    uint32_t has_albedo;
} Depth_relight;

typedef struct Camera_blur {
    metal_depth_coding depth;
    float discontinuity MEANING("Meters between surfaces that hide one another");
    metal_motion_blur motion;
} Camera_blur;

typedef struct Camera_velocity {
    metal_depth_view current;
    metal_camera_parameters previous;
} Camera_velocity;

static_assert(sizeof(Relight_lamp) == 40U && alignof(Relight_lamp) == 4U);
static_assert(sizeof(Depth_relight) == 204U && alignof(Depth_relight) == 4U);
static_assert(sizeof(Camera_blur) == 64U && alignof(Camera_blur) == 4U);
static_assert(sizeof(Camera_velocity) == 328U && alignof(Camera_velocity) == 4U);
