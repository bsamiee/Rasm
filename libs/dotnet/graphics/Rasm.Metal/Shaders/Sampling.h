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
