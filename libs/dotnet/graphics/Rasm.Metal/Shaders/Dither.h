#pragma once

#include <ShaderTypes.h>

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [MODELS] --------------------------------------------------------------------------

typedef struct DitherTerms {
    TableTexture Thresholds;
    TableTexture Weights;
    int32_t Offset;
} DitherTerms;

typedef struct UniformTerms {
    float MaxCode;
    float Amount;
    DitherTerms Dither;
} UniformTerms;

typedef struct PosterizedTerms {
    float MaxCode;
    float Amount;
    float PreserveHue;
    float Cell;
    TableTexture Thresholds;
} PosterizedTerms;

typedef struct PaletteTerms {
    float Strength;
    DitherTerms Dither;
} PaletteTerms;

typedef struct JpegTerms {
    int32_t Quality;
    JpegColorCode Color;
    int32_t Generations;
    uint32_t HasCoded;
    uint32_t Width;
    uint32_t Height;
} JpegTerms;
