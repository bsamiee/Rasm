#pragma once

#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum DistanceFieldCode {
    DistanceFieldCodeEmpty,
    DistanceFieldCodeEllipse,
    DistanceFieldCodeBox,
    DistanceFieldCodePolygon,
    DistanceFieldCodeRing,
    DistanceFieldCodeCross,
    DistanceFieldCodeHeart,
    DistanceFieldCodeTriangle,
    DistanceFieldCodeCapsule,
    DistanceFieldCodePlaced,
    DistanceFieldCodeInverted,
    DistanceFieldCodeUnion,
    DistanceFieldCodeDifference,
    DistanceFieldCodeIntersection,
    DistanceFieldCodeMorph,
} DistanceFieldCode;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct FieldProgramTerms {
    uint32_t Count;
    uint32_t Depth;
} FieldProgramTerms;

typedef struct FieldInstructionTerms {
    DistanceFieldCode Code;
    packed_float3x2 Frame;
    packed_float4 First;
    packed_float4 Second;
} FieldInstructionTerms;

typedef struct FocusTerms {
    FieldProgramTerms Program;
    float Feather;
    int32_t Power;
    float Cap;
} FocusTerms;
