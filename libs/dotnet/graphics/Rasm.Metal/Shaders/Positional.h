#pragma once

#include <Fields.h>
#include <Hash.h>
#include <Projections.h>
#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum ChannelSourceCode {
    ChannelSourceCodeInputRed,
    ChannelSourceCodeInputGreen,
    ChannelSourceCodeInputBlue,
    ChannelSourceCodeInputAlpha,
    ChannelSourceCodeSourceRed,
    ChannelSourceCodeSourceGreen,
    ChannelSourceCodeSourceBlue,
    ChannelSourceCodeSourceAlpha,
} ChannelSourceCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct PullTerms {
    TableTexture Color;
    float Alpha;
} PullTerms;

typedef struct PullIlluminationTerms {
    PullTerms Pull;
    ProjectionTerms Lens;
} PullIlluminationTerms;

typedef struct PullCoverageTerms {
    PullTerms Pull;
    FieldProgramTerms Program;
    float Band;
} PullCoverageTerms;

typedef struct MatteTerms {
    TableTexture Table;
} MatteTerms;

typedef struct WorldPositionTerms {
    CameraTerms Camera;
    packed_float4x4 Axes;
} WorldPositionTerms;

typedef struct PhotonNoiseTerms {
    float Shot;
    float Read;
    packed_float4 Mix;
    packed_float3 Luminance;
    SeedTerms Seed;
} PhotonNoiseTerms;

typedef struct GrainTerms {
    TableTexture Draws;
    packed_float4 Mix;
    float Bias;
    packed_float3 Luminance;
    float Shadows;
    float Midtones;
    float Highlights;
    float Edge;
    float Span;
    float Width;
    float Exposure;
} GrainTerms;

typedef struct SharpenTerms {
    TableTexture Laplacian;
    TableTexture Rise;
    float Amount;
    float Scale;
} SharpenTerms;

typedef struct BrightPassTerms {
    float Threshold;
    float Knee;
} BrightPassTerms;

typedef struct ChannelsTerms {
    TableTexture Source;
    ChannelSourceCode Red;
    ChannelSourceCode Green;
    ChannelSourceCode Blue;
    ChannelSourceCode Alpha;
} ChannelsTerms;

typedef struct EdgeSourceLumaTerms {
    packed_float3 Luminance;
} EdgeSourceLumaTerms;

typedef struct BokehDepthTerms {
    ProjectionTerms Lens;
    float FocalLength;
    float FocusDistance;
    float FNumber;
    float Cap;
} BokehDepthTerms;
