#pragma once

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum GradientKindCode {
    GradientKindCodeLinear,
    GradientKindCodeRadial,
    GradientKindCodeAngular,
    GradientKindCodeBox,
} GradientKindCode;

typedef enum GridPatternCode {
    GridPatternCodeLines,
    GridPatternCodeChecker,
    GridPatternCodeBrick,
} GridPatternCode;

typedef enum SpotFunctionCode {
    SpotFunctionCodeRound,
    SpotFunctionCodeEllipse,
    SpotFunctionCodeDiamond,
    SpotFunctionCodeSquare,
    SpotFunctionCodeLine,
    SpotFunctionCodeWavyLine,
    SpotFunctionCodeCross,
} SpotFunctionCode;

typedef enum SeparationCode {
    SeparationCodeMono,
    SeparationCodeProcess,
} SeparationCode;

typedef enum GlyphColoringCode {
    GlyphColoringCodeInput,
    GlyphColoringCodeText,
    GlyphColoringCodePerCell,
} GlyphColoringCode;
