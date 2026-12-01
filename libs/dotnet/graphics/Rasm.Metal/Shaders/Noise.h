#pragma once

#include <Hash.h>
#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum NoiseBasisCode {
    NoiseBasisCodePerlin,
    NoiseBasisCodeVoronoi,
    NoiseBasisCodeGabor,
    NoiseBasisCodeMagic,
    NoiseBasisCodeWave,
    NoiseBasisCodeWhite,
} NoiseBasisCode;

typedef enum FractalCode {
    FractalCodeFbm,
    FractalCodeMultifractal,
    FractalCodeHeteroTerrain,
    FractalCodeHybridMultifractal,
    FractalCodeRidgedMultifractal,
} FractalCode;

typedef enum VoronoiFeatureCode {
    VoronoiFeatureCodeF1,
    VoronoiFeatureCodeF2,
    VoronoiFeatureCodeDistanceToEdge,
    VoronoiFeatureCodeNSphereRadius,
} VoronoiFeatureCode;

typedef enum WaveFormCode {
    WaveFormCodeBands,
    WaveFormCodeRings,
} WaveFormCode;

typedef enum WaveProfileCode {
    WaveProfileCodeSine,
    WaveProfileCodeSaw,
    WaveProfileCodeTriangle,
    WaveProfileCodeSquare,
} WaveProfileCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct OctavesTerms {
    float Detail;
    float Roughness;
    float Lacunarity;
} OctavesTerms;

typedef struct NoiseSourceTerms {
    float ScaleX;
    float ScaleY;
    float DriftX;
    float DriftY;
    float Evolution;
    OctavesTerms Octaves;
    float Distortion;
    float First;
    float Second;
    float Third;
    NoiseBasisCode Basis;
    int32_t Dimensions;
    uint32_t Variant;
    WaveProfileCode Profile;
} NoiseSourceTerms;

typedef struct NoiseTerms {
    NoiseSourceTerms Source;
    packed_float3x2 Frame;
    SeedTerms Seed;
} NoiseTerms;

typedef struct NormalsTerms {
    SeedTerms Seed;
    uint32_t HasLines;
    int32_t Lines;
} NormalsTerms;

typedef struct TiledTerms {
    TableTexture Tile;
    packed_float3x2 Frame;
    uint32_t HasSeed;
    SeedTerms Seed;
} TiledTerms;
