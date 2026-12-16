#pragma once

#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Jpeg_color_code {
    jpeg_color_code_luminance,
    jpeg_color_code_ratio444,
    jpeg_color_code_ratio422,
    jpeg_color_code_ratio420,
    jpeg_color_code_ratio411,
    jpeg_color_code_ratio410,
    jpeg_color_code_rgb,
    jpeg_color_code_cmyk,
    jpeg_color_code_ycck
} Jpeg_color_code;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Jpeg_parameters {
    int32_t quality;
    Jpeg_color_code color;
    int32_t generations;
    uint32_t has_coded;
    uint32_t width;
    uint32_t height;
} Jpeg_parameters;

static_assert(sizeof(Jpeg_parameters) == 24U && alignof(Jpeg_parameters) == 4U);

#ifdef __METAL_VERSION__

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint jpeg_order = 3U;
constexpr constant uint jpeg_side = 1U << jpeg_order;
constexpr constant uint jpeg_block_samples = jpeg_side * jpeg_side;

constexpr constant uchar jpeg_quantization[2][jpeg_side][jpeg_side] = {
    {{16, 11, 10, 16, 24, 40, 51, 61},
        {12, 12, 14, 19, 26, 58, 60, 55},
        {14, 13, 16, 24, 40, 57, 69, 56},
        {14, 17, 22, 29, 51, 87, 80, 62},
        {18, 22, 37, 56, 68, 109, 103, 77},
        {24, 35, 55, 64, 81, 104, 113, 92},
        {49, 64, 78, 87, 103, 121, 120, 101},
        {72, 92, 95, 98, 112, 100, 103, 99}},
    {{17, 18, 24, 47, 99, 99, 99, 99},
        {18, 21, 26, 66, 99, 99, 99, 99},
        {24, 26, 56, 99, 99, 99, 99, 99},
        {47, 66, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99}}
};

constexpr constant float jpeg_basis[jpeg_side][jpeg_side] = {
    {0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F},
    {0.490392625F, 0.415734798F, 0.277785122F, 0.0975451618F, -0.0975451618F, -0.277785122F, -0.415734798F, -0.490392625F},
    {0.461939752F, 0.191341713F, -0.191341713F, -0.461939752F, -0.461939752F, -0.191341713F, 0.191341713F, 0.461939752F},
    {0.415734798F, -0.0975451618F, -0.490392625F, -0.277785122F, 0.277785122F, 0.490392625F, 0.0975451618F, -0.415734798F},
    {0.353553385F, -0.353553385F, -0.353553385F, 0.353553385F, 0.353553385F, -0.353553385F, -0.353553385F, 0.353553385F},
    {0.277785122F, -0.490392625F, 0.0975451618F, 0.415734798F, -0.415734798F, -0.0975451618F, 0.490392625F, -0.277785122F},
    {0.191341713F, -0.461939752F, 0.461939752F, -0.191341713F, -0.191341713F, 0.461939752F, -0.461939752F, 0.191341713F},
    {0.0975451618F, -0.277785122F, 0.415734798F, -0.490392625F, 0.490392625F, -0.415734798F, 0.277785122F, -0.0975451618F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto jpeg_ycbcr(const float3 rgb) -> float3 {
    return float3(0.299F * rgb.r + 0.587F * rgb.g + 0.114F * rgb.b, 128.0F - 0.168736F * rgb.r - 0.331264F * rgb.g + 0.5F * rgb.b, 128.0F + 0.5F * rgb.r - 0.418688F * rgb.g - 0.081312F * rgb.b);
}

inline auto jpeg_rgb(const float3 ycbcr) -> float3 {
    const float2 chroma = ycbcr.yz - 128.0F;
    return metal::rint(float3(ycbcr.x + 1.402F * chroma.y, ycbcr.x - 0.3441363F * chroma.x - 0.7141363F * chroma.y, ycbcr.x + 1.772F * chroma.x));
}

inline auto jpeg_step(const int quality, const uint table, const uint coefficient) -> float {
    const int scale = quality < 50 ? 5000 / metal::max(quality, 1) : 200 - 2 * quality;
    const int weight = jpeg_quantization[table][coefficient / jpeg_side][coefficient % jpeg_side];
    return float(metal::clamp((weight * scale + 50) / 100, 1, 255));
}

template <uint Axis, bool Forward, typename Sample, uint... Tap>
[[gnu::always_inline]] static inline auto jpeg_transform(const uint item, const Sample sample, const metal::integer_sequence<uint, Tap...>) {
    const uint coord = item / Axis % jpeg_side;
    const uint first = item - coord * Axis;
    return (... + ((Forward ? jpeg_basis[coord][Tap] : jpeg_basis[Tap][coord]) * sample(first + Tap * Axis)));
}

template <typename T, typename Sample, uint... Index, uint... Tap>
[[gnu::always_inline]] inline auto jpeg_block_value(
    const Sample sample, const int quality, const uint table, const uint2 local, const metal::integer_sequence<uint, Index...>, const metal::integer_sequence<uint, Tap...> axis) -> T {
    const metal::array<T, sizeof...(Index)> samples = {sample(uint2(Index % jpeg_side, Index / jpeg_side))...};
    const auto across = [&](const uint index) { return jpeg_transform<1U, true>(index, [&](const uint at) { return samples[at]; }, axis); };
    const metal::array<T, sizeof...(Index)> rows = {across(Index)...};
    const auto quantized = [&](const uint index) {
        const float step = jpeg_step(quality, table, index);
        return metal::rint(jpeg_transform<jpeg_side, true>(index, [&](const uint at) { return rows[at]; }, axis) / step) * step;
    };
    return (... + (quantized(Index) * (jpeg_basis[Index / jpeg_side][local.y] * jpeg_basis[Index % jpeg_side][local.x])));
}

template <typename T, typename Sample>
[[gnu::always_inline]] inline auto jpeg_block_value(const Sample sample, const int quality, const uint table, const uint2 local) -> T {
    return jpeg_block_value<T>(sample, quality, table, local, metal::make_integer_sequence<uint, jpeg_block_samples>{}, metal::make_integer_sequence<uint, jpeg_side>{});
}
#endif
