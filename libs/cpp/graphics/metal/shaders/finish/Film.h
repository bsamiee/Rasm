#pragma once

#include "metal/shaders/procedural/particles.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct MarkParameters {
    float Likelihood;
    float White;
    SeedParameters Seed;
} MarkParameters;

typedef struct SpotParameters {
    MarkParameters Mark;
    CellParameters Cells;
} SpotParameters;

typedef struct DamageMarks {
    SpotParameters Specks;
    SpotParameters Dirt;
    SpotParameters Blotches;
    MarkParameters Scratches;
    float ScratchCount;
    float ScratchWidth;
    float ScratchDrift;
    MarkParameters Hairs;
    float HairShare;
    float HairWidth;
    float HairLength;
    float HairCurl;
    float HairDrift;
    OctavesParameters StrandOctaves;
    OctavesParameters SiteOctaves;
    float SiteExponent;
    float SiteRandomness;
} DamageMarks;

typedef struct FlickerGain {
    float Depth;
    float Position;
    OctavesParameters Octaves;
    SeedParameters Seed;
} FlickerGain;
