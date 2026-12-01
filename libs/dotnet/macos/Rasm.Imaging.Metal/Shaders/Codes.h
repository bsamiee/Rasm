#pragma once

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum WrapModeCode {
    WrapModeCodeBlack,
    WrapModeCodeClamp,
    WrapModeCodePeriodic,
    WrapModeCodeMirror,
} WrapModeCode;

typedef enum SamplingCode {
    SamplingCodeNearest,
    SamplingCodeLinear,
    SamplingCodeCubic,
    SamplingCodeLanczos,
} SamplingCode;

typedef enum JpegColorCode {
    JpegColorCodeLuminance,
    JpegColorCodeRatio444,
    JpegColorCodeRatio422,
    JpegColorCodeRatio420,
    JpegColorCodeRatio411,
    JpegColorCodeRatio410,
    JpegColorCodeRgb,
    JpegColorCodeCmyk,
    JpegColorCodeYcck,
} JpegColorCode;

typedef enum MaskOperationCode {
    MaskOperationCodeAdd,
    MaskOperationCodeSubtract,
    MaskOperationCodeMultiply,
} MaskOperationCode;

typedef enum MaskKeyCode {
    MaskKeyCodeAlpha,
    MaskKeyCodeLightness,
    MaskKeyCodeLuminance,
    MaskKeyCodeClipping,
} MaskKeyCode;

typedef enum ZoneCurveCode {
    ZoneCurveCodeKept,
    ZoneCurveCodeForward,
    ZoneCurveCodeInverse,
    ZoneCurveCodeTailed,
} ZoneCurveCode;

typedef enum LowerSegmentCode {
    LowerSegmentCodeLogarithmic,
    LowerSegmentCodePower,
} LowerSegmentCode;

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
