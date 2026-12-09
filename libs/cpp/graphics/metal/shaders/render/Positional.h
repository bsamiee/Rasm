#pragma once

#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/shader_types.h"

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

typedef struct PullParameters {
    TableTexture Color;
    float Alpha;
} PullParameters;

typedef struct PullIlluminationParameters {
    PullParameters Pull;
    ProjectionParameters Lens;
} PullIlluminationParameters;

typedef struct PullCoverageParameters {
    PullParameters Pull;
    FieldProgramParameters Program;
    float Band;
} PullCoverageParameters;

typedef struct MatteParameters {
    TableTexture Table;
} MatteParameters;

typedef struct WorldPositionParameters {
    CameraParameters Camera;
    packed_float4x4 Axes;
} WorldPositionParameters;

typedef struct PhotonNoiseParameters {
    float Shot;
    float Read;
    packed_float4 Mix;
    packed_float3 Luminance;
    SeedParameters Seed;
} PhotonNoiseParameters;

typedef struct GrainParameters {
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
} GrainParameters;

typedef struct SharpenParameters {
    TableTexture Laplacian;
    TableTexture Rise;
    float Amount;
    float Scale;
} SharpenParameters;

typedef struct BrightPassParameters {
    float Threshold;
    float Knee;
} BrightPassParameters;

typedef struct ChannelsParameters {
    TableTexture Source;
    ChannelSourceCode Red;
    ChannelSourceCode Green;
    ChannelSourceCode Blue;
    ChannelSourceCode Alpha;
} ChannelsParameters;

typedef struct EdgeSourceLumaParameters {
    packed_float3 Luminance;
} EdgeSourceLumaParameters;

typedef struct BokehDepthParameters {
    float FocusDistance;
    float FocusDistanceResidual;
    float RadiusScale;
    float Cap;
} BokehDepthParameters;
