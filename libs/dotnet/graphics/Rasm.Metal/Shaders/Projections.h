#pragma once

#include <Distortion.h>
#include <Sampling.h>
#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum ProjectionCode {
    ProjectionCodeRectilinear,
    ProjectionCodeFitted,
    ProjectionCodeOrthographic,
    ProjectionCodeEquirectangular,
    ProjectionCodeCylindrical,
    ProjectionCodeEquidistant,
    ProjectionCodeEquisolid,
    ProjectionCodeStereographic,
    ProjectionCodePanini,
} ProjectionCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct ProjectionTerms {
    ProjectionCode Kind;
    uint32_t Upright;
    uint32_t Width;
    uint32_t Height;
    WrapModeCode Across;
    WrapModeCode Down;
    packed_float2 Center;
    packed_float2 Size;
    uint32_t HasDistortion;
    LensDistortionTerms Distortion;
    float Sweep;
    float FocalRatio;
    packed_float2 Panini;
    float Alpha;
} ProjectionTerms;

typedef struct CameraTerms {
    packed_float4x4 ViewToWorld;
    ProjectionTerms Lens;
} CameraTerms;
