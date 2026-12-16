#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "bolt_limit.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Bolt_path {
    float length;
    float thickness;
    float displacement;
    float reach;
    float spread;
    float taper;
    float clock;
    int32_t depth;
    metal_seed_parameters seed;
} Bolt_path;

typedef struct Bolt_field {
    metal_packed_float3x2 frame;
} Bolt_field;

typedef struct Shape_layer {
    metal_packed_float3x2 frame;
    metal_noise_source_parameters gate;
    metal_seed_parameters seed;
    float band;
    float outline_offset;
    float outline_width;
    float roughness;
    uint32_t inverted;
} Shape_layer;

static_assert(sizeof(Bolt_path) == 44U && alignof(Bolt_path) == 4U);
static_assert(sizeof(Bolt_field) == 24U && alignof(Bolt_field) == 4U);
static_assert(sizeof(Shape_layer) == 160U && alignof(Shape_layer) == 4U);
static_assert(__builtin_offsetof(Bolt_path, depth) == 28U && __builtin_offsetof(Bolt_path, seed) == 32U);
static_assert(__builtin_offsetof(Shape_layer, gate) == 24U && __builtin_offsetof(Shape_layer, band) == 140U);
