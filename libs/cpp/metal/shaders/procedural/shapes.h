#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum BoltLimit {
    BoltLimitForks = 3,
    BoltLimitLevels = 5,
} BoltLimit;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct BoltPath {
    float Length;
    float Thickness;
    float Displacement;
    float Reach;
    float Spread;
    float Taper;
    float Clock;
    int32_t Depth;
    SeedParameters Seed;
} BoltPath;

typedef struct BoltField {
    packed_float3x2 Frame;
} BoltField;

typedef struct ShapeLayer {
    packed_float3x2 Frame;
    NoiseSourceParameters Gate;
    SeedParameters Seed;
    float Band;
    float OutlineOffset;
    float OutlineWidth;
    float Roughness;
    uint32_t Inverted;
} ShapeLayer;
