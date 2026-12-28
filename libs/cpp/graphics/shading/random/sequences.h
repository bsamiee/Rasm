#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/geometry.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Sample_point {
    float2 square;

    auto scalar() const -> float { return square.y; }

    auto around(const float radius) const -> float2 { return radius * bearing(math_tau * square.x); }

    auto disc() const -> float2 { return around(metal::sqrt(square.y)); }

    auto gaussian() const -> float2 { return around(metal::sqrt(-2.0F * metal::log(1.0F - square.y))); }

    auto cap(const float height) const -> float3 { return shading::cap_direction(around(1.0F), height * square.y); }

    auto sphere() const -> float3 { return cap(2.0F); }

    auto hemisphere() const -> float3 { return float3(disc(), metal::sqrt(1.0F - square.y)); }
};

struct Sample_sequence {
    uint pixel;
    uint frame;
    uint key;
    uint depth;

    static auto order(const uint index) -> uint {
        const uint halves = index ^ (index >> 16U);
        const uint bytes = halves ^ ((halves & 0xFF00FF00U) >> 8U);
        const uint nibbles = bytes ^ ((bytes & 0xF0F0F0F0U) >> 4U);
        const uint pairs = nibbles ^ ((nibbles & 0xCCCCCCCCU) >> 2U);
        return pairs ^ ((pairs & 0xAAAAAAAAU) >> 1U);
    }

    static auto time(const uint moment, const uint2 seed) -> uint2 { return metal::reverse_bits(nested_scramble(uint2(order(moment), moment), seed)); }

    auto operator()(const uint index, const uint dimension = 0U) const -> Sample_point {
        const uint4 fields = pcg(uint4(key, dimension, 0U, 1U));
        const uint4 seeds = pcg(fields);
        const uint place = metal::reverse_bits(nested_scramble(metal::reverse_bits((pixel << depth) | index), fields.x));
        const uint even = metal::insert_bits(place, nested_scramble(place >> depth, fields.y), depth, uint(sizeof(uint) * CHAR_BIT) - depth);
        const uint2 filled = metal::reverse_bits(uint2(even, nested_scramble(order(place), fields.z)));
        return {unit_draws(filled ^ time(frame << depth, seeds.xy))};
    }

    auto triple(const uint index, const uint dimension = 0U) const -> float3 { return float3((*this)(index, 2U * dimension).square, (*this)(index, 2U * dimension + 1U).scalar()); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto golden_sequence(const uint index, const float offset = 0.0F) -> float {
    constexpr uint inverse_square = 0x61C88647U;
    return metal::fract(offset + float(index * inverse_square) * 0x1p-32F);
}

static inline auto fibonacci_point(const uint index, const uint count, const float2 offset = float2(0.0F, 0.5F)) -> Sample_point {
    return {float2(golden_sequence(index, offset.x), (float(index) + offset.y) / float(count))};
}

static inline auto every_second(const uint width) -> uint { return UINT_MAX / ((1U << width) + 1U); }

static inline auto morton_code(const uint2 cell) -> uint {
    const uint2 spread = fold(Steps<4U>(), cell & uint(USHRT_MAX), [](const uint halving, const uint2 held) {
        const uint width = 8U >> halving;
        return (held | (held << width)) & every_second(width);
    });
    return spread.x | (spread.y << 1U);
}

static inline auto morton_cell(const uint code) -> uint2 {
    return fold(Steps<4U>(), uint2(code, code >> 1U) & every_second(1U), [](const uint doubling, const uint2 held) {
        const uint width = 1U << doubling;
        return (held | (held >> width)) & every_second(2U * width);
    });
}

static inline auto sequence_depth(const uint count) -> uint { return uint(sizeof(uint) * CHAR_BIT) - metal::clz(metal::subsat(count, 1U)); }

static inline auto sample_sequence(const uint2 pixel, const uint frame, const uint key, const uint count = 1U) -> Sample_sequence { return {morton_code(pixel), frame, key, sequence_depth(count)}; }

static inline auto blue_noise(const metal_table_texture masks, const uint frames, const uint2 pixel, const uint frame, const uint key) -> float4 {
    const uint4 seeds = pcg(uint4(key, 0U, 0U, 1U));
    const uint2 extent(masks.get_width(), masks.get_height() / frames);
    const float4 stored = masks.read((pixel + (seeds.xy >> 16U)) % extent + uint2(0U, extent.y * (frame % frames)));
    return metal::fract(stored + unit_draws(uint4(Sample_sequence::time(frame / frames, seeds.xy), Sample_sequence::time(frame / frames, seeds.zw))));
}

static inline auto bayer_threshold(const uint2 pixel, const uint doublings) -> float {
    const uint depth = metal::min(doublings, uint((FLT_MANT_DIG - 1) / 2));
    const uint order = metal::reverse_bits(morton_code(uint2(pixel.x ^ pixel.y, pixel.y)));
    return metal::ldexp(float(metal::extract_bits(order, uint(sizeof(uint) * CHAR_BIT) - 2U * depth, 2U * depth)) + 0.5F, -2 * int(depth));
}
#endif
