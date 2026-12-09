#pragma once

#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Channel_source_code {
    channel_source_code_input_red,
    channel_source_code_input_green,
    channel_source_code_input_blue,
    channel_source_code_input_alpha,
    channel_source_code_source_red,
    channel_source_code_source_green,
    channel_source_code_source_blue,
    channel_source_code_source_alpha,
} Channel_source_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Pull_parameters {
    rasm_metal_table_texture color;
    float alpha;
} Pull_parameters;

typedef struct Pull_illumination_parameters {
    Pull_parameters pull;
    rasm_metal_projection_parameters lens;
} Pull_illumination_parameters;

typedef struct Pull_coverage_parameters {
    Pull_parameters pull;
    rasm_metal_field_program_parameters program;
    float band;
} Pull_coverage_parameters;

typedef struct Matte_parameters {
    rasm_metal_table_texture table;
} Matte_parameters;

typedef struct World_position_parameters {
    rasm_metal_camera_parameters camera;
    rasm_metal_packed_float4x4 axes;
} World_position_parameters;

typedef struct Photon_noise_parameters {
    float shot;
    float read;
    packed_float4 mix;
    packed_float3 luminance;
    rasm_metal_seed_parameters seed;
} Photon_noise_parameters;

typedef struct Grain_parameters {
    rasm_metal_table_texture draws;
    packed_float4 mix;
    float bias;
    packed_float3 luminance;
    float shadows;
    float midtones;
    float highlights;
    float edge;
    float span;
    float width;
    float exposure;
} Grain_parameters;

typedef struct Sharpen_parameters {
    rasm_metal_table_texture laplacian;
    rasm_metal_table_texture rise;
    float amount;
    float scale;
} Sharpen_parameters;

typedef struct Bright_pass_parameters {
    float threshold;
    float knee;
} Bright_pass_parameters;

typedef struct Channels_parameters {
    rasm_metal_table_texture source;
    Channel_source_code red;
    Channel_source_code green;
    Channel_source_code blue;
    Channel_source_code alpha;
} Channels_parameters;

typedef struct Edge_source_luma_parameters {
    packed_float3 luminance;
} Edge_source_luma_parameters;

typedef struct Bokeh_depth_parameters {
    float focus_distance;
    float focus_distance_residual;
    float radius_scale;
    float cap;
} Bokeh_depth_parameters;
