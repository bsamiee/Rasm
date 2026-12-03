#pragma once

#include <Hash.h>
#include <Noise.h>
#include <ShaderTypes.h>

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

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RampBins {
    uint32_t HasProfile;
    WaveProfileCode Profile;
    float Offset;
} RampBins;

typedef struct RampGradient {
    packed_float3x2 Frame;
    packed_float2 Extent;
    GradientKindCode Kind;
} RampGradient;

typedef struct StripeLayer {
    packed_float3x2 Frame;
    float Bend;
    float Wavelength;
    float Start;
} StripeLayer;

typedef struct GridLayer {
    packed_float3x2 Frame;
    SeedParameters Seed;
    GridPatternCode Pattern;
    float RowHeight;
    float BrickWidth;
    float Offset;
    int32_t OffsetFrequency;
    float Squash;
    int32_t SquashFrequency;
    float MortarSize;
    float Band;
} GridLayer;

#ifdef __METAL_VERSION__
struct BrickCell {
    int2 Cell;
    float Side;
    int2 Across;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto brick_span(const int row, const float width, const float squash, const int squash_frequency) -> float {
    return squash_frequency > 0 && row % squash_frequency == 0 ? width * squash : width;
}

inline auto brick_shift(const int row, const float offset, const int offset_frequency) -> float { return offset_frequency > 0 && row % offset_frequency == 0 ? offset : 0.0F; }

inline auto brick_column(const float x, const int row, const float width, const float offset, const int offset_frequency, const float squash, const int squash_frequency) -> int {
    return int(metal::floor(x / brick_span(row, width, squash, squash_frequency) + brick_shift(row, offset, offset_frequency)));
}

inline auto brick_cell(const float2 point, const float row_height, const float width, const float offset, const int offset_frequency, const float squash, const int squash_frequency) -> BrickCell {
    const float down = point.y / row_height;
    const int row = int(metal::floor(down));
    const float span = brick_span(row, width, squash, squash_frequency);
    const float along = point.x / span + brick_shift(row, offset, offset_frequency);
    const int column = int(metal::floor(along));
    const float horizontal = along - float(column);
    const float vertical = down - float(row);
    const float left = horizontal * span;
    const float top = vertical * row_height;
    const float right = (1.0F - horizontal) * span;
    const float bottom = (1.0F - vertical) * row_height;
    const float side = metal::min(metal::min(left, right), metal::min(top, bottom));
    const int2 across = side == left    ? int2(column - 1, row)
                        : side == right ? int2(column + 1, row)
                        : side == top   ? int2(brick_column(point.x, row - 1, width, offset, offset_frequency, squash, squash_frequency), row - 1)
                                        : int2(brick_column(point.x, row + 1, width, offset, offset_frequency, squash, squash_frequency), row + 1);
    return BrickCell{int2(column, row), side, across};
}
#endif
