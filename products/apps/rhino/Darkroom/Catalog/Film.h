#pragma once

#include <Hash.h>
#include <Noise.h>

#include "Particles.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct MarkTerms {
    float Likelihood;
    float White;
    SeedTerms Seed;
} MarkTerms;

typedef struct SpotTerms {
    MarkTerms Mark;
    CellTerms Cells;
} SpotTerms;

typedef struct DamageMarks {
    SpotTerms Specks;
    SpotTerms Dirt;
    SpotTerms Blotches;
    MarkTerms Scratches;
    float ScratchCount;
    float ScratchWidth;
    float ScratchDrift;
    MarkTerms Hairs;
    float HairShare;
    float HairWidth;
    float HairLength;
    float HairCurl;
    float HairDrift;
    OctavesTerms StrandOctaves;
    OctavesTerms SiteOctaves;
    float SiteExponent;
    float SiteRandomness;
} DamageMarks;

typedef struct FlickerGain {
    float Depth;
    float Position;
    OctavesTerms Octaves;
    SeedTerms Seed;
} FlickerGain;
