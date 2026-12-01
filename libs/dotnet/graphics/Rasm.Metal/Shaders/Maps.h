#pragma once

#include <Hash.h>
#include <Noise.h>
#include <Projections.h>
#include <Sampling.h>
#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum CoordinateMapCode {
    CoordinateMapCodeSTMap,
    CoordinateMapCodeOffsets,
    CoordinateMapCodeGradient,
    CoordinateMapCodeComposed,
    CoordinateMapCodePlanar,
    CoordinateMapCodeReprojection,
    CoordinateMapCodeDisplacement,
    CoordinateMapCodePolar,
    CoordinateMapCodeShaken,
} CoordinateMapCode;

typedef enum DisplacementCode {
    DisplacementCodeTwirl,
    DisplacementCodeBulge,
    DisplacementCodeWave,
    DisplacementCodeTurbulence,
    DisplacementCodeKaleidoscope,
} DisplacementCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct WarpedTerms {
    uint32_t Samples;
} WarpedTerms;

typedef struct WarpSampleTerms {
    packed_float4 Gains;
} WarpSampleTerms;

typedef struct MapTerms {
    CoordinateMapCode Kind;
    SamplingCode Sampling;
    WrapModeCode Across;
    WrapModeCode Down;
} MapTerms;

typedef struct STMapMapTerms {
    MapTerms Map;
    TableTexture Coordinates;
} STMapMapTerms;

typedef struct OffsetsMapTerms {
    MapTerms Map;
    TableTexture Plane;
    packed_float4x4 Gain;
} OffsetsMapTerms;

typedef struct GradientMapTerms {
    MapTerms Map;
    TableTexture Height;
    packed_float3x2 Gain;
    TableTexture Plane;
} GradientMapTerms;

typedef struct PlanarMapTerms {
    MapTerms Map;
    packed_float4x4 Homography;
} PlanarMapTerms;

typedef struct ReprojectionMapTerms {
    MapTerms Map;
    ProjectionTerms Output;
    ProjectionTerms Input;
    packed_quaternion Turn;
} ReprojectionMapTerms;

typedef struct DisplacementMapTerms {
    MapTerms Map;
    packed_float2 Center;
    DisplacementCode Field;
} DisplacementMapTerms;

typedef struct PolarMapTerms {
    MapTerms Map;
    uint32_t Inverse;
    packed_float2 Center;
} PolarMapTerms;

typedef struct PoseShakeTerms {
    float Rate;
    packed_float2 Amplitude;
    float Rotation;
    float Zoom;
    OctavesTerms Octaves;
    SeedTerms Seed;
} PoseShakeTerms;

typedef struct ShakenMapTerms {
    MapTerms Map;
    PoseShakeTerms Shake;
    float Time;
    packed_float3x2 Motion;
    packed_float3x2 Placed;
} ShakenMapTerms;

typedef struct TwirlTerms {
    float Angle;
    float Radius;
    float Falloff;
    int32_t Arms;
    float ArmOffset;
} TwirlTerms;

typedef struct BulgeTerms {
    float Amount;
    packed_float2 Axes;
    float Radius;
} BulgeTerms;

typedef struct WaveTerms {
    WaveProfileCode Profile;
    int32_t Count;
    packed_float2 Wavelength;
    packed_float2 Amplitude;
    packed_float2 Amount;
    float Direction;
    float Spread;
    float Shift;
    uint32_t HasRings;
    float Turn;
    float Radius;
    SeedTerms Seed;
} WaveTerms;

typedef struct TurbulenceTerms {
    NoiseSourceTerms Source;
    packed_float2 Amount;
    SeedTerms Seed;
} TurbulenceTerms;

typedef struct KaleidoscopeTerms {
    int32_t Count;
    float Rotation;
    float Zoom;
} KaleidoscopeTerms;

typedef struct STMapTerms {
    uint32_t Width;
    uint32_t Height;
} STMapTerms;

typedef struct SurfaceTerms {
    float Scale;
    float Held;
    SeedTerms Seed;
} SurfaceTerms;

typedef struct SurfaceRaindropsTerms {
    SurfaceTerms Surface;
    float Density;
    float Size;
    float Variation;
    float Softness;
    float Lens;
    float Trails;
    float Direction;
    float Fall;
} SurfaceRaindropsTerms;

typedef struct SurfaceFrostedTerms {
    SurfaceTerms Surface;
    OctavesTerms Octaves;
} SurfaceFrostedTerms;
