#pragma once

#include "../../shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Spread_block {
    int32_t width;
    int32_t height;
    int32_t left;
    int32_t top;
} Spread_block;

typedef struct Bloom_downsample {
    uint32_t weighted;
} Bloom_downsample;

typedef struct Bloom_merge {
    float weight;
    packed_float3 tint;
} Bloom_merge;

typedef struct Ghost_copies {
    int32_t count;
    float first;
    float last;
    float modulation;
    float shift;
} Ghost_copies;

typedef struct Spread_veiling_parameters {
    float degrees_per_pixel;
    Spread_block block;
} Spread_veiling_parameters;

typedef struct Bright_pass_parameters {
    float threshold;
    float knee;
} Bright_pass_parameters;

static_assert(sizeof(Spread_block) == 16U && alignof(Spread_block) == 4U);
static_assert(sizeof(Spread_veiling_parameters) == 20U && alignof(Spread_veiling_parameters) == 4U);
static_assert(sizeof(Bloom_downsample) == 4U && alignof(Bloom_downsample) == 4U);
static_assert(sizeof(Bloom_merge) == 16U && alignof(Bloom_merge) == 4U);
static_assert(sizeof(Ghost_copies) == 20U && alignof(Ghost_copies) == 4U);
static_assert(sizeof(Bright_pass_parameters) == 8U && alignof(Bright_pass_parameters) == 4U);
static_assert(__builtin_offsetof(Spread_veiling_parameters, block) == 4U);

#ifdef __METAL_VERSION__

// --- [GEOMETRY] ------------------------------------------------------------------------

static inline auto spread_extent(const Spread_block block) -> int2 { return int2(block.width, block.height); }

static inline auto spread_position(const Spread_block block, const uint2 pixel) -> int2 { return int2(pixel) + int2(block.left, block.top); }

static inline auto spread_center(const int2 extent) -> int2 { return extent / 2; }

#endif
