#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Reduction {
    reduction_mean,
    reduction_minimum,
    reduction_maximum,
} Reduction;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Sample_region {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
} Sample_region;

typedef struct Luminance_samples {
    packed_float3 weights;
    Sample_region region;
    float floor;
    float uncovered;
    uint32_t greatest;
    uint32_t logarithmic;
    uint32_t stored;
} Luminance_samples;

typedef struct Color_samples {
    Sample_region region;
    uint32_t stored;
} Color_samples;

typedef struct Statistic_texel {
    Reduction reduced;
} Statistic_texel;

typedef struct Metering_samples {
    Sample_region center;
    float border;
    float floor;
} Metering_samples;

typedef struct Clipping_samples {
    float level;
    uint32_t above;
} Clipping_samples;

typedef struct Lighting_levels {
    packed_float3 weights;
    float floor;
} Lighting_levels;

typedef struct Lighting_gradients {
    uint32_t steepest;
} Lighting_gradients;

typedef struct Lighting_band {
    float floor;
    int32_t low;
    int32_t high;
    uint32_t placed;
    uint32_t lifted;
} Lighting_band;

typedef struct Histogram_parameters {
    packed_float3 luminance;
    int32_t bins_per_stop;
    int32_t top_stop;
    uint32_t bins;
} Histogram_parameters;

typedef struct Waveform_parameters {
    int32_t width;
    int32_t height;
    packed_float3 luminance;
} Waveform_parameters;

typedef struct Vectorscope_parameters {
    int32_t width;
    int32_t height;
    rasm_metal_packed_float4x4 to_ypbpr;
    float reach;
} Vectorscope_parameters;

typedef struct Chromaticity_parameters {
    int32_t width;
    int32_t height;
    rasm_metal_packed_float4x4 to_xyz;
} Chromaticity_parameters;

typedef struct Chart_patches {
    rasm_metal_packed_float4x4 homography;
    int32_t columns;
    int32_t taps_across;
    int32_t taps_down;
    packed_float2 sides;
} Chart_patches;
