#pragma once

#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Bloom_downsample {
    uint32_t weighted;
} Bloom_downsample;

typedef struct Bloom_merge {
    float fine;
    float coarse;
} Bloom_merge;

typedef struct Ghost_copies {
    int32_t pass;
    int32_t iterations;
    float modulation;
} Ghost_copies;

typedef struct Tone_stops {
    float spacing;
    int32_t slices;
} Tone_stops;

typedef struct Edge_fold {
    uint32_t strongest;
    uint32_t first;
} Edge_fold;

typedef struct Edge_seeds {
    float threshold;
} Edge_seeds;

typedef struct Outline_disparity {
    uint32_t orthographic;
} Outline_disparity;

typedef struct Outline_claim {
    uint32_t first;
} Outline_claim;

typedef struct Jump_flood {
    int32_t step;
} Jump_flood;

typedef struct Local_tone_parameters {
    float highlights;
    float shadows;
    float detail;
    int32_t pitch;
    float middle_gray;
} Local_tone_parameters;

typedef struct Kuwahara_quadrants_parameters {
    int32_t reach;
} Kuwahara_quadrants_parameters;

typedef struct Kuwahara_sectors_parameters {
    float radius;
    float sharpness;
    float eccentricity;
} Kuwahara_sectors_parameters;

typedef struct Edge_response_parameters {
    uint32_t strongest;
    float gain;
} Edge_response_parameters;

typedef struct Lines_parameters {
    float width;
    float floor;
} Lines_parameters;

typedef struct Outlines_parameters {
    float alignment;
    uint32_t first;
    float pixels;
    uint32_t has_taper;
    float near;
    uint32_t has_world;
    float meters;
    rasm_metal_camera_parameters camera;
} Outlines_parameters;

typedef struct Outlines_identity_parameters {
    uint32_t first;
} Outlines_identity_parameters;

typedef struct Outlines_crease_parameters {
    uint32_t first;
    float cosine;
} Outlines_crease_parameters;

typedef struct Outlines_silhouette_parameters {
    uint32_t first;
    float step_squared;
} Outlines_silhouette_parameters;

typedef struct Spread_block {
    int32_t width;
    int32_t height;
    int32_t left;
    int32_t top;
} Spread_block;

typedef struct Spread_veiling_parameters {
    float degrees_per_pixel;
    Spread_block block;
} Spread_veiling_parameters;

typedef struct Diffraction_iris_parameters {
    rasm_metal_iris_parameters iris;
    int32_t side;
    rasm_metal_table_texture rule;
} Diffraction_iris_parameters;

typedef struct Diffraction_lines {
    float airy;
    float circumradius;
    Spread_block block;
    rasm_metal_table_texture matching;
} Diffraction_lines;

typedef struct Spectral_gain {
    int32_t width;
    int32_t height;
    float exponent;
    float scale;
    float coverage;
} Spectral_gain;
