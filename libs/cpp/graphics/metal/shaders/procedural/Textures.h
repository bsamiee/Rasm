#pragma once

#include <Hash.h>
#include <Noise.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct NoiseLayer {
    NoiseSourceParameters Noise;
    NoiseSourceParameters WarpBasis;
    packed_float3x2 Frame;
    SeedParameters Seed;
    uint32_t Colors;
    float Warp;
    uint32_t HasVortexShape;
    int32_t Arms;
    float Twist;
    float Radius;
    float Tunnel;
    float Turns;
    uint32_t HasEnvelope;
    packed_float2 Envelope;
    uint32_t HasExtinction;
    float Extinction;
} NoiseLayer;
