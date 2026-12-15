#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint jpeg_order = 3U;
constexpr constant uint jpeg_side = 1U << jpeg_order;
constexpr constant uint jpeg_block_samples = jpeg_side * jpeg_side;

constexpr constant uchar jpeg_quantization[2][jpeg_side][jpeg_side] = {{{16, 11, 10, 16, 24, 40, 51, 61},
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
        {99, 99, 99, 99, 99, 99, 99, 99}}};

constexpr constant float jpeg_basis[jpeg_side][jpeg_side] = {{0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F},
    {0.490392625F, 0.415734798F, 0.277785122F, 0.0975451618F, -0.0975451618F, -0.277785122F, -0.415734798F, -0.490392625F},
    {0.461939752F, 0.191341713F, -0.191341713F, -0.461939752F, -0.461939752F, -0.191341713F, 0.191341713F, 0.461939752F},
    {0.415734798F, -0.0975451618F, -0.490392625F, -0.277785122F, 0.277785122F, 0.490392625F, 0.0975451618F, -0.415734798F},
    {0.353553385F, -0.353553385F, -0.353553385F, 0.353553385F, 0.353553385F, -0.353553385F, -0.353553385F, 0.353553385F},
    {0.277785122F, -0.490392625F, 0.0975451618F, 0.415734798F, -0.415734798F, -0.0975451618F, 0.490392625F, -0.277785122F},
    {0.191341713F, -0.461939752F, 0.461939752F, -0.191341713F, -0.191341713F, 0.461939752F, -0.461939752F, 0.191341713F},
    {0.0975451618F, -0.277785122F, 0.415734798F, -0.490392625F, 0.490392625F, -0.415734798F, 0.277785122F, -0.0975451618F}};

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

template <typename T, typename Sample, uint... Index, uint... Tap>
[[gnu::always_inline]] inline auto jpeg_block_value(
    const Sample sample, const int quality, const uint table, const uint2 local, const metal::integer_sequence<uint, Index...>, const metal::integer_sequence<uint, Tap...>) -> T {
    const metal::array<T, sizeof...(Index)> samples = {sample(uint2(Index % jpeg_side, Index / jpeg_side))...};
    const auto across = [&](const uint index) { return (... + (jpeg_basis[index % jpeg_side][Tap] * samples[index - index % jpeg_side + Tap])); };
    const metal::array<T, sizeof...(Index)> rows = {across(Index)...};
    const auto quantized = [&](const uint index) {
        const float step = jpeg_step(quality, table, index);
        return metal::rint((... + (jpeg_basis[index / jpeg_side][Tap] * rows[Tap * jpeg_side + index % jpeg_side])) / step) * step;
    };
    return (... + (quantized(Index) * (jpeg_basis[Index / jpeg_side][local.y] * jpeg_basis[Index % jpeg_side][local.x])));
}

template <typename T, typename Sample>
[[gnu::always_inline]] inline auto jpeg_block_value(const Sample sample, const int quality, const uint table, const uint2 local) -> T {
    return jpeg_block_value<T>(sample, quality, table, local, metal::make_integer_sequence<uint, jpeg_block_samples>{}, metal::make_integer_sequence<uint, jpeg_side>{});
}
#endif
