#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"
#include "../../shading/sampling.h"
#include "../../shading/varying.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Coordinate_map_code {
    coordinate_map_code_st_map,
    coordinate_map_code_offsets,
    coordinate_map_code_gradient,
    coordinate_map_code_composed,
    coordinate_map_code_planar,
    coordinate_map_code_reprojection,
    coordinate_map_code_displacement,
    coordinate_map_code_polar,
    coordinate_map_code_shaken
} Coordinate_map_code;

typedef enum Displacement_code { displacement_code_twirl, displacement_code_bulge, displacement_code_wave, displacement_code_turbulence, displacement_code_kaleidoscope } Displacement_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Warped_parameters {
    metal_varying_parameters share;
    uint32_t samples;
    uint32_t reserved;
} Warped_parameters;

typedef struct Warp_sample_parameters {
    packed_float4 gains;
} Warp_sample_parameters;

typedef struct Map_parameters {
    Coordinate_map_code kind;
    metal_sampling_code sampling;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
    int32_t reach;
} Map_parameters;

typedef struct St_map_map_parameters {
    Map_parameters map;
    metal_table_texture coordinates;
} St_map_map_parameters;

typedef struct Offsets_map_parameters {
    Map_parameters map;
    metal_table_texture plane;
    metal_packed_float4x4 gain;
} Offsets_map_parameters;

typedef struct Gradient_map_parameters {
    Map_parameters map;
    metal_table_texture height;
    metal_packed_float3x2 gain;
    metal_table_texture plane;
} Gradient_map_parameters;

typedef struct Planar_map_parameters {
    Map_parameters map;
    metal_packed_float4x4 homography;
} Planar_map_parameters;

typedef struct Reprojection_map_parameters {
    Map_parameters map;
    metal_projection_parameters output;
    metal_projection_parameters input;
    metal_packed_quaternion turn;
    metal_table_texture output_window;
    metal_table_texture input_window;
} Reprojection_map_parameters;

typedef struct Fitted_edges {
    metal_projection_parameters lens;
} Fitted_edges;

typedef struct Displacement_map_parameters {
    Map_parameters map;
    packed_float2 center;
    Displacement_code field;
} Displacement_map_parameters;

typedef struct Polar_map_parameters {
    Map_parameters map;
    uint32_t inverse;
    packed_float2 center;
} Polar_map_parameters;

typedef struct Pose_shake_parameters {
    float rate;
    packed_float2 amplitude;
    float rotation;
    float zoom;
    metal_octaves_parameters octaves;
    metal_seed_parameters seed;
} Pose_shake_parameters;

typedef struct Shaken_map_parameters {
    Map_parameters map;
    Pose_shake_parameters shake;
    float time;
    metal_packed_float3x2 motion;
    metal_packed_float3x2 placed;
} Shaken_map_parameters;

typedef struct Twirl_parameters {
    float angle;
    float radius;
    float falloff;
    int32_t arms;
    float arm_offset;
} Twirl_parameters;

typedef struct Bulge_parameters {
    float amount;
    packed_float2 axes;
    float radius;
} Bulge_parameters;

typedef struct Wave_parameters {
    metal_wave_profile_code profile;
    int32_t count;
    packed_float2 wavelength;
    packed_float2 amplitude;
    packed_float2 amount;
    float direction;
    float spread;
    float shift;
    uint32_t has_rings;
    float turn;
    float radius;
    metal_seed_parameters seed;
} Wave_parameters;

typedef struct Turbulence_parameters {
    metal_noise_source_parameters source;
    packed_float2 amount;
    metal_seed_parameters seed;
} Turbulence_parameters;

typedef struct Kaleidoscope_parameters {
    int32_t count;
    float rotation;
    float zoom;
} Kaleidoscope_parameters;

typedef struct St_map_parameters {
    uint32_t width;
    uint32_t height;
} St_map_parameters;

typedef struct Surface_parameters {
    float scale;
    float time;
    metal_seed_parameters seed;
} Surface_parameters;

typedef struct Surface_raindrops_parameters {
    Surface_parameters surface;
    float density;
    float size;
    float variation;
    float softness;
    float lens;
    float trails;
    float direction;
    float fall;
} Surface_raindrops_parameters;

typedef struct Surface_frosted_parameters {
    Surface_parameters surface;
    metal_octaves_parameters octaves;
} Surface_frosted_parameters;

typedef struct Spread_block {
    int32_t width;
    int32_t height;
    int32_t left;
    int32_t top;
} Spread_block;

static_assert(sizeof(Warped_parameters) == 24U && alignof(Warped_parameters) == 8U);
static_assert(sizeof(Map_parameters) == 20U && alignof(Map_parameters) == 4U);
static_assert(sizeof(St_map_map_parameters) == 32U && alignof(St_map_map_parameters) == 8U);
static_assert(sizeof(Offsets_map_parameters) == 96U && alignof(Offsets_map_parameters) == 8U);
static_assert(sizeof(Gradient_map_parameters) == 64U && alignof(Gradient_map_parameters) == 8U);
static_assert(sizeof(Planar_map_parameters) == 84U && alignof(Planar_map_parameters) == 4U);
static_assert(sizeof(Reprojection_map_parameters) == 232U && alignof(Reprojection_map_parameters) == 8U);
static_assert(sizeof(Fitted_edges) == 88U && alignof(Fitted_edges) == 4U);
static_assert(sizeof(Displacement_map_parameters) == 32U && alignof(Displacement_map_parameters) == 4U);
static_assert(sizeof(Polar_map_parameters) == 32U && alignof(Polar_map_parameters) == 4U);
static_assert(sizeof(Pose_shake_parameters) == 44U && alignof(Pose_shake_parameters) == 4U);
static_assert(sizeof(Shaken_map_parameters) == 116U && alignof(Shaken_map_parameters) == 4U);
static_assert(sizeof(Wave_parameters) == 68U && alignof(Wave_parameters) == 4U);
static_assert(sizeof(Turbulence_parameters) == 124U && alignof(Turbulence_parameters) == 4U);
static_assert(sizeof(Surface_parameters) == 20U && alignof(Surface_parameters) == 4U);
static_assert(sizeof(Surface_raindrops_parameters) == 52U && alignof(Surface_raindrops_parameters) == 4U);
static_assert(sizeof(Surface_frosted_parameters) == 32U && alignof(Surface_frosted_parameters) == 4U);
static_assert(sizeof(Warp_sample_parameters) == 16U && alignof(Warp_sample_parameters) == 4U);
static_assert(sizeof(Twirl_parameters) == 20U && alignof(Twirl_parameters) == 4U);
static_assert(sizeof(Bulge_parameters) == 16U && alignof(Bulge_parameters) == 4U);
static_assert(sizeof(Kaleidoscope_parameters) == 12U && alignof(Kaleidoscope_parameters) == 4U);
static_assert(sizeof(St_map_parameters) == 8U && alignof(St_map_parameters) == 4U);
static_assert(sizeof(Spread_block) == 16U && alignof(Spread_block) == 4U);
static_assert(__builtin_offsetof(Warped_parameters, share) == 0U && __builtin_offsetof(Warped_parameters, samples) == 16U);
static_assert(__builtin_offsetof(St_map_map_parameters, coordinates) == 24U && __builtin_offsetof(Offsets_map_parameters, plane) == 24U);
static_assert(__builtin_offsetof(Gradient_map_parameters, height) == 24U && __builtin_offsetof(Gradient_map_parameters, plane) == 56U);
static_assert(__builtin_offsetof(Reprojection_map_parameters, output_window) == 216U && __builtin_offsetof(Reprojection_map_parameters, input_window) == 224U);
