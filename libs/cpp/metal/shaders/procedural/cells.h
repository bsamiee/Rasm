#pragma once

#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum SeparationCode {
    SeparationCodeMono,
    SeparationCodeProcess,
} SeparationCode;

typedef enum GlyphColoringCode {
    GlyphColoringCodeInput,
    GlyphColoringCodeText,
    GlyphColoringCodePerCell,
} GlyphColoringCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct MosaicSites {
    float Pitch;
    NoiseSourceParameters Cells;
    SeedParameters Seed;
} MosaicSites;

typedef struct HalftonePlates {
    packed_float3x2 Cyan;
    packed_float3x2 Magenta;
    packed_float3x2 Yellow;
    packed_float3x2 Key;
    packed_float3 Luminance;
    float CrossOnset;
    SpotFunctionCode Spot;
    SeparationCode Separation;
} HalftonePlates;

typedef struct GlyphTiles {
    packed_float3 Luminance;
    GlyphColoringCode Coloring;
    float Saturation;
    float Jitter;
    uint32_t Columns;
    SeedParameters Seed;
} GlyphTiles;
