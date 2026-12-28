#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Jpeg_limit : uint32_t {
    jpeg_limit_generations = 8U,
    jpeg_limit_tile_width = 32U,
    jpeg_limit_tile_height = 16U,
    jpeg_limit_steps = 128U
} Jpeg_limit;

typedef enum __attribute__((enum_extensibility(closed))) Jpeg_color_code : uint32_t {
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
    int32_t quality PARAMETER(parameter_unit_one, 0, 100, "Quality on the scale of the Independent JPEG Group, 0 to take the steps below") USUAL(5, 95);
    Jpeg_color_code color MEANING("Planes from the lowest digit, then 1 for color differences, then halvings of their width and of their height");
    uint8_t steps MEANING("Quantization steps a file names, 64 for luma row by row from the lowest frequencies and 64 for color")[jpeg_limit_steps];
} Jpeg_parameters;

static_assert(sizeof(Jpeg_parameters) == 136U && alignof(Jpeg_parameters) == 4U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

namespace jpeg {

constexpr constant uint side = 8U;
constexpr constant uint block_samples = side * side;
constexpr constant uint tile_texels = uint(jpeg_limit_tile_width) * uint(jpeg_limit_tile_height);
constexpr constant uint tile_blocks = tile_texels / block_samples;
constexpr constant uint tile_samples = 4U * tile_texels;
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
    Jpeg_parameters record;
    uint planes;
    bool differences;
    uint2 shift;

    explicit Coding(const Jpeg_parameters parameters)
        : record(parameters), planes(uint(parameters.color) & 7U), differences((uint(parameters.color) >> 4U & 1U) != 0U), shift(uint2(uint(parameters.color)) >> uint2(8U, 12U) & 3U) {}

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

    // --- [PLANES]

    auto halvings(const uint plane) const -> uint2 { return plane == 1U || plane == 2U ? shift : uint2(0U); }

    auto color_blocks() const -> uint { return tile_blocks >> (shift.x + shift.y); }

    auto blocks() const -> uint { return tile_blocks * (planes == 4U ? 2U : 1U) + (planes > 1U ? 2U * color_blocks() : 0U); }

    auto plane_of(const uint block) const -> uint { return block < tile_blocks ? 0U : metal::min(1U + (block - tile_blocks) / color_blocks(), 3U); }

    auto first_block(const uint plane) const -> uint { return plane == 0U ? 0U : tile_blocks + (plane - 1U) * color_blocks(); }

    auto columns(const uint plane) const -> uint { return (uint(jpeg_limit_tile_width) / side) >> halvings(plane).x; }

    auto slot(const uint plane, const uint2 sample) const -> uint {
        const uint2 block = sample / side;
        const uint2 inside = sample % side;
        return (first_block(plane) + block.y * columns(plane) + block.x) * block_samples + inside.y * side + inside.x;
    }

    template <typename Read>
    auto pooled(const uint at, const Read read) const -> float {
        const uint block = at / block_samples;
        const uint plane = plane_of(block);
        const uint inside = at % block_samples;
        const uint within = block - first_block(plane);
        const uint2 halved = halvings(plane);
        const uint2 corner = (uint2(within % columns(plane), within / columns(plane)) * side + uint2(inside % side, inside / side)) << halved;
        const float2 sum = fold(Steps<side>(1U << (halved.x + halved.y)), float2(0.0F), [&](const uint tap, const float2 held) {
            const float code = read(corner + uint2(tap & ((1U << halved.x) - 1U), tap >> halved.x))[plane];
            return metal::isnan(code) ? held : held + float2(code, 1.0F);
        });
        return sum.y > 0.0F ? sum.x / sum.y : NAN;
    }

    // --- [BLOCKS]

    auto step(const uint plane, const uint at) const -> float {
        const uint table = uint(differences && (plane == 1U || plane == 2U));
        const int scale = record.quality < 50 ? 5000 / metal::max(record.quality, 1) : 2 * (100 - metal::min(record.quality, 100));
        const int standard = metal::clamp((int(quantization[table][at / side][at % side]) * scale + 50) / 100, 1, 255);
        return float(record.quality > 0 ? standard : metal::max(int(record.steps[table * block_samples + at]), 1));
    }

    [[gnu::always_inline]] auto recode(const threadgroup float* const basis, threadgroup float* const block, const uint plane, const Worker lane) const -> void {
        const auto loaded = [](const threadgroup float* const from, const bool turned) __attribute__((always_inline)) {
            metal::simdgroup_float8x8 matrix(0.0F);
            metal::simdgroup_load(matrix, from, side, ulong2(0UL), turned);
            return matrix;
        };
        const auto transformed = [&](const auto first, const auto last) __attribute__((always_inline)) {
            metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
            metal::simdgroup_store(first * loaded(block, false) * last, block, side);
            metal::simdgroup_barrier(metal::mem_flags::mem_threadgroup);
        };
        const float2 seen = metal::simd_sum(
            fold_share<block_samples>(block_samples, lane, float2(0.0F), [&](const uint at, const float2 held) { return metal::isnan(block[at]) ? held : held + float2(block[at], 1.0F); }));
        const float mean = seen.x / metal::max(seen.y, 1.0F);
        const auto forward = loaded(basis, false);
        const auto inverse = loaded(basis, true);
        each_share<block_samples>(block_samples, lane, [&](const uint at) { block[at] = (metal::isnan(block[at]) ? mean : block[at]) - level; });
        transformed(forward, inverse);
        each_share<block_samples>(block_samples, lane, [&](const uint at) { block[at] = metal::rint(block[at] / step(plane, at)) * step(plane, at); });
        transformed(inverse, forward);
    }
};

[[gnu::always_inline]] static inline auto recoded(
    const Coding coding, const float4 codes, threadgroup float4* const texels, threadgroup float* const samples, const uint2 local, const uint own, const Worker lane, const Worker wave) -> float4 {
    texels[own] = codes;
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each_share<tile_samples>(coding.blocks() * block_samples, {own, tile_texels}, [&](const uint at) {
        samples[at] = coding.pooled(at, [&](const uint2 texel) { return texels[texel.y * uint(jpeg_limit_tile_width) + texel.x]; });
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    threadgroup float* const basis = reinterpret_cast<threadgroup float*>(texels);
    static_cast<void>(own < block_samples ? (basis[own] = waves[own]) : 0.0F);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each_share<tile_samples / block_samples>(coding.blocks(), wave, [&](const uint block) { coding.recode(basis, samples + block * block_samples, coding.plane_of(block), lane); });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto plane = [&](const uint index) { return index < coding.planes ? samples[coding.slot(index, local >> coding.halvings(index))] : 0.0F; };
    return level + float4(plane(0U), plane(1U), plane(2U), plane(3U));
}

}

#endif
