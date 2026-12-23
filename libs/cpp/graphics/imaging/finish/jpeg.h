#pragma once

#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant uint jpeg_order = 3U;
constexpr constant uint jpeg_side = 1U << jpeg_order;
constexpr constant uint jpeg_block_samples = jpeg_side * jpeg_side;
constexpr constant float jpeg_level = 128.0F;
constexpr constant float jpeg_code = 2.0F * jpeg_level - 1.0F;
constexpr constant float2 jpeg_luma(0.299F, 0.114F);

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
#endif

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

typedef struct Jpeg_parameters {
    int32_t quality;
    Jpeg_color_code color;
    int32_t generations;
    uint32_t has_coded;
    uint32_t width;
    uint32_t height;
} Jpeg_parameters;

static_assert(sizeof(Jpeg_parameters) == 24U && alignof(Jpeg_parameters) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [COLOR]

inline auto jpeg_ycbcr(const float3 rgb) -> float3 {
    const float y = rgb.g + metal::dot(rgb.rb - rgb.g, jpeg_luma);
    return float3(y, jpeg_level + (rgb.br - y) / (2.0F * (1.0F - jpeg_luma.yx)));
}

inline auto jpeg_rgb(const float3 ycbcr) -> float3 {
    const float2 difference = (ycbcr.zy - jpeg_level) * (2.0F * (1.0F - jpeg_luma));
    const float green = ycbcr.x - metal::dot(jpeg_luma, difference) / (1.0F - jpeg_luma.x - jpeg_luma.y);
    return metal::rint(float3(ycbcr.x + difference.x, green, ycbcr.x + difference.y));
}

static inline constexpr auto jpeg_layout(const Jpeg_color_code color) -> uint4 {
    const uint4 full = uint4(0U, 0U, 3U, 1U);
    switch (color) {
    case jpeg_color_code_luminance:
        return uint4(0U, 0U, 1U, 1U);
    case jpeg_color_code_ratio444:
        return full;
    case jpeg_color_code_ratio422:
        return uint4(1U, 0U, 3U, 1U);
    case jpeg_color_code_ratio420:
        return uint4(1U, 1U, 3U, 1U);
    case jpeg_color_code_ratio411:
        return uint4(2U, 0U, 3U, 1U);
    case jpeg_color_code_ratio410:
        return uint4(2U, 1U, 3U, 1U);
    case jpeg_color_code_rgb:
        return uint4(0U, 0U, 3U, 0U);
    case jpeg_color_code_cmyk:
        return uint4(0U, 0U, 4U, 0U);
    case jpeg_color_code_ycck:
        return uint4(0U, 0U, 4U, 1U);
    }
    return full;
}

inline auto jpeg_shift(const uint4 layout, const uint component) -> uint2 { return metal::select(layout.xy, uint2(0U), bool2(component == 0U)); }

inline auto jpeg_cmyk(const float3 rgb) -> float4 {
    const float white = metal::max3(rgb.r, rgb.g, rgb.b);
    return float4(safe_div(rgb * jpeg_code, float3(white), float3(jpeg_code)), white);
}

inline auto jpeg_encoded(const uint4 layout, const float3 straight) -> float4 {
    const float3 rgb = metal::round(metal::saturate(straight) * jpeg_code);
    const float4 ink = layout.z == 4U ? jpeg_cmyk(rgb) : float4(rgb, 0.0F);
    const float3 light = layout.z == 4U ? jpeg_code - ink.rgb : rgb;
    return float4(metal::clamp(metal::round(layout.w != 0U ? jpeg_ycbcr(light) : ink.rgb), 0.0F, jpeg_code), ink.a);
}

inline auto jpeg_decoded(const uint4 layout, const float4 samples) -> float3 {
    const float3 light = layout.w == 1U && layout.z > 1U ? jpeg_rgb(samples.xyz) : samples.rgb;
    const float3 shown = layout.z == 4U ? metal::select(light, jpeg_code - light, bool3(layout.w)) * (samples.a / jpeg_code) : light;
    return metal::clamp(metal::round(shown), 0.0F, jpeg_code);
}

// --- [BLOCKS]

inline auto jpeg_quality_scale(const int quality) -> int { return quality < 50 ? 5000 / metal::max(quality, 1) : 2 * (100 - metal::min(quality, 100)); }

inline auto jpeg_step(const int scale, const uint table, const uint coefficient) -> float {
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
    const int scale = jpeg_quality_scale(quality);
    const auto quantized = [&](const uint index) {
        const float step = jpeg_step(scale, table, index);
        return metal::rint(jpeg_transform<jpeg_side, true>(index, [&](const uint at) { return rows[at]; }, axis) / step) * step;
    };
    return (... + (quantized(Index) * (jpeg_basis[Index / jpeg_side][local.y] * jpeg_basis[Index % jpeg_side][local.x])));
}

template <typename T, typename Sample>
[[gnu::always_inline]] inline auto jpeg_block_value(const Sample sample, const int quality, const uint table, const uint2 local) -> T {
    return jpeg_block_value<T>(sample, quality, table, local, metal::make_integer_sequence<uint, jpeg_block_samples>{}, metal::make_integer_sequence<uint, jpeg_side>{});
}

#endif
