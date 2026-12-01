#pragma once

#include <Hash.h>
#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct PhosphorMaskTerms {
    float Gap;
    packed_float2 Period;
    packed_float2 Shift;
} PhosphorMaskTerms;

typedef struct RasterTerms {
    int32_t Lines;
    uint32_t Interlaced;
    int64_t Count;
    packed_float2 Beam;
    PhosphorMaskTerms Mask;
    float Pitch;
    float Strength;
    float Depth;
} RasterTerms;

typedef struct SnowTerms {
    int32_t Lines;
    float Length;
    float Amount;
    float Density;
    float Hum;
    float HumPhase;
    packed_float3 Luma;
    SeedTerms Seed;
} SnowTerms;

typedef struct CrossColorTerms {
    TableTexture Lowpass;
    float Subcarrier;
    float Phase;
    float Advance;
    int32_t Lines;
    uint32_t Alternates;
    uint32_t Odd;
    float Amount;
} CrossColorTerms;
