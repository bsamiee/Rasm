#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Jpeg_limit : uint32_t { jpeg_limit_generations = 8U, jpeg_limit_tile_width = 32U, jpeg_limit_tile_height = 16U } Jpeg_limit;

typedef enum Jpeg_color_code : uint32_t {
    jpeg_color_code_luminance = 0x01U,
    jpeg_color_code_rgb = 0x03U,
    jpeg_color_code_cmyk = 0x04U,
    jpeg_color_code_ratio444 = 0x13U,
    jpeg_color_code_ycck = 0x14U,
    jpeg_color_code_ratio422 = 0x113U,
    jpeg_color_code_ratio411 = 0x213U,
    jpeg_color_code_ratio420 = 0x1113U,
    jpeg_color_code_ratio410 = 0x1213U
} Jpeg_color_code;

typedef struct Jpeg_parameters {
    int32_t quality PARAMETER(parameter_unit_one, 1, 100, "Quality on the scale of the Independent JPEG Group") USUAL(5, 95);
    Jpeg_color_code color MEANING("Planes from the lowest digit, then 1 for color differences, then halvings of their width and of their height");
} Jpeg_parameters;

static_assert(sizeof(Jpeg_parameters) == 8U && alignof(Jpeg_parameters) == 4U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

namespace jpeg {

constexpr constant uint side = 8U;
constexpr constant float level = 128.0F;
constexpr constant float white = 255.0F;
constexpr constant float2 weights(0.299F, 0.114F);

constexpr constant uchar quantization[2][side][side] = {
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

constexpr auto cosine(const uint sixteenths) -> float {
    constexpr float first = 0.98078528F;
    return sixteenths > 16U  ? cosine(sixteenths % 32U > 16U ? 32U - sixteenths % 32U : sixteenths % 32U)
           : sixteenths > 8U ? -cosine(16U - sixteenths)
           : sixteenths > 1U ? 2.0F * first * cosine(sixteenths - 1U) - cosine(sixteenths - 2U)
           : sixteenths > 0U ? first
                             : 1.0F;
}

template <uint... Index>
constexpr auto waves_of(const metal::integer_sequence<uint, Index...>) -> metal::array<float, side * side> {
    return {{(Index < side ? 0.5F * M_SQRT1_2_F : 0.5F * cosine((2U * (Index % side) + 1U) * (Index / side)))...}};
}

constexpr constant metal::array<float, side * side> waves = waves_of(metal::make_integer_sequence<uint, side * side>{});

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COLOR]

static inline auto split(const float3 rgb, const float2 shares = weights) -> float3 {
    const float luma = rgb.g + metal::dot(rgb.rb - rgb.g, shares);
    return float3(luma, 0.5F * (rgb.br - luma) / (1.0F - shares.yx));
}

static inline auto joined(const float3 signal, const float2 shares = weights) -> float3 {
    const float2 span = 2.0F * signal.zy * (1.0F - shares);
    return signal.x + float3(span.x, -metal::dot(shares, span) / (1.0F - shares.x - shares.y), span.y);
}

struct Coding {
    uint planes;
    bool differences;
    uint2 shift;
    int scale;

    explicit Coding(const Jpeg_parameters parameters)
        : planes(uint(parameters.color) & 7U),
          differences((uint(parameters.color) >> 4U & 1U) != 0U),
          shift(uint2(uint(parameters.color)) >> uint2(8U, 12U) & 3U),
          scale(parameters.quality < 50 ? 5000 / metal::max(parameters.quality, 1) : 2 * (100 - metal::min(parameters.quality, 100))) {}

    auto encoded(const float3 straight) const -> float4 {
        const float3 rgb = metal::round(metal::saturate(straight) * white);
        const float black = metal::max3(rgb.r, rgb.g, rgb.b);
        const float3 ink = planes == 4U ? safe_div(rgb * white, float3(black), float3(white)) : rgb;
        const float3 signal = split(planes == 4U ? white - ink : rgb) + float3(0.0F, level, level);
        return metal::clamp(metal::round(float4(differences || planes == 1U ? signal : ink, black)), 0.0F, white);
    }

    auto decoded(const float4 samples) const -> float3 {
        const float3 light = differences ? metal::rint(joined(samples.xyz - float3(0.0F, level, level))) : planes == 1U ? samples.xxx : samples.rgb;
        const float3 shown = planes == 4U ? (differences ? white - light : light) * (samples.a / white) : light;
        return metal::clamp(metal::round(shown), 0.0F, white) / white;
    }

    template <typename Read>
    auto pooled(const uint2 sample, const Read read) const -> float3 {
        const float4 sum = fold(Steps<side>(1U << (shift.x + shift.y)), float4(0.0F), [&](const uint tap, const float4 held) {
            const float4 codes = read((sample << shift) + uint2(tap & ((1U << shift.x) - 1U), tap >> shift.x));
            return metal::isnan(codes.x) ? held : held + float4(codes.yzw, 1.0F);
        });
        return sum.w > 0.0F ? sum.xyz / sum.w : float3(NAN);
    }

    // --- [BLOCKS]

    template <typename Block>
    static auto mended(const uint index, const Block block) -> float4 {
        const auto mean = [&] {
            const metal::float2x4 sum = fold(Steps<side * side>(), metal::float2x4(0.0F), [&](const uint at, const metal::float2x4 held) {
                const float4 codes = block(at);
                const bool4 absent = metal::isnan(codes);
                return held + metal::float2x4(metal::select(codes, 0.0F, absent), float4(!absent));
            });
            return sum[0] / metal::max(sum[1], 1.0F);
        };
        const float4 own = block(index);
        return (metal::any(metal::isnan(own)) ? metal::select(own, mean(), metal::isnan(own)) : own) - level;
    }

    template <uint Stride, bool Forward, typename Block>
    static auto transformed(const uint index, const Block block) -> float4 {
        const uint place = index / Stride % side;
        return fold(
            Steps<side>(), float4(0.0F), [&](const uint tap, const float4 held) { return held + waves[Forward ? place * side + tap : tap * side + place] * block(index + (tap - place) * Stride); });
    }

    auto quantized(const uint index, const float4 coefficient) const -> float4 {
        const auto step = [&](const uint table) { return metal::clamp((int(quantization[table][index / side][index % side]) * scale + 50) / 100, 1, 255); };
        const int fine = step(0U);
        const int coarse = differences ? step(1U) : fine;
        const float4 steps = float4(int4(fine, coarse, coarse, fine));
        return metal::rint(coefficient / steps) * steps;
    }
};

// --- [TILES]

struct Tile {
    threadgroup float4* planes;
    threadgroup float4* spectra;
    uint2 local;
    uint own;

    auto recoded(const Coding coding, const float4 codes) const -> float4 {
        const uint2 inside = local % side;
        const uint corner = own - inside.y * jpeg_limit_tile_width - inside.x;
        const uint place = inside.y * side + inside.x;
        const auto at = [&](const threadgroup float4* const held) { return [=](const uint2 sample) { return held[sample.y * jpeg_limit_tile_width + sample.x]; }; };
        const auto block = [&](const threadgroup float4* const held) { return [=](const uint index) { return held[corner + index / side * jpeg_limit_tile_width + index % side]; }; };
        const auto stage = [&](threadgroup float4* const held, const float4 value) {
            held[own] = value;
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        };
        const bool pools = metal::all(local << coding.shift < uint2(jpeg_limit_tile_width, jpeg_limit_tile_height));
        stage(planes, codes);
        stage(spectra, float4(planes[own].x, pools ? coding.pooled(local, at(planes)) : float3(0.0F)));
        stage(planes, coding.mended(place, block(spectra)));
        stage(spectra, coding.transformed<1U, true>(place, block(planes)));
        stage(planes, coding.quantized(place, coding.transformed<side, true>(place, block(spectra))));
        stage(spectra, coding.transformed<side, false>(place, block(planes)));
        stage(planes, coding.transformed<1U, false>(place, block(spectra)) + level);
        return float4(planes[own].x, at(planes)(local >> coding.shift).yzw);
    }
};

}

#endif
