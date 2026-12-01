#pragma once

#include <Hash.h>
#include <Noise.h>
#include <ShaderTypes.h>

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
    SeedTerms Seed;
} BoltPath;

typedef struct BoltField {
    packed_float3x2 Frame;
} BoltField;

typedef struct ShapeLayer {
    packed_float3x2 Frame;
    NoiseSourceTerms Gate;
    SeedTerms Seed;
    float Band;
    float OutlineOffset;
    float OutlineWidth;
    float Roughness;
    uint32_t Inverted;
} ShapeLayer;
