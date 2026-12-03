#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#endif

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

#ifdef __METAL_VERSION__

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float cubic_a = -0.75F;

}

// --- [MODELS] --------------------------------------------------------------------------

struct Folded {
    float Point;
    float Weight;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto folded(const WrapModeCode wrap, const float point, const float size, const float offset) -> Folded {
    switch (wrap) {
    case WrapModeCodeBlack:
        return {metal::clamp(point + offset, 0.5F, size - 0.5F), metal::saturate(point + offset + 0.5F) * metal::saturate(size + 0.5F - point - offset)};
    case WrapModeCodeClamp:
        return {metal::clamp(point + offset, 0.5F, size - 0.5F), 1.0F};
    case WrapModeCodePeriodic: {
        const float turn = metal::fmod(metal::fmod(point, size) + metal::fmod(offset, size), size);
        return {turn < 0.0F ? turn + size : turn, 1.0F};
    }
    case WrapModeCodeMirror: {
        const float turn = metal::abs(metal::fmod(metal::fmod(point, 2.0F * size) + metal::fmod(offset, 2.0F * size), 2.0F * size));
        return {metal::min(turn, 2.0F * size - turn), 1.0F};
    }
    }
}

inline auto bounded(const WrapModeCode wrap, const SamplingCode sampling, const float point, const float size) -> Folded {
    const float unwrapped = wrap == WrapModeCodePeriodic || wrap == WrapModeCodeMirror ? folded(wrap, point, size, 0.0F).Point : point;
    return folded(wrap, sampling == SamplingCodeNearest ? metal::floor(unwrapped) + 0.5F : unwrapped, size, 0.0F);
}

template <typename Texture>
inline auto texel(const Texture texture, const int2 index, const WrapModeCode across, const WrapModeCode down) -> float4 {
    const Folded column = folded(across, float(index.x), float(texture.get_width()), 0.5F);
    const Folded row = folded(down, float(index.y), float(texture.get_height()), 0.5F);
    return column.Weight > 0.0F && row.Weight > 0.0F ? texture.read(uint2(uint(column.Point), uint(row.Point))) : float4(0.0F);
}

template <typename Texture>
inline auto bilinear(const Texture texture, const float2 point, const WrapModeCode across, const WrapModeCode down) -> float4 {
    const Folded column = folded(across, point.x, float(texture.get_width()), 0.0F);
    const Folded row = folded(down, point.y, float(texture.get_height()), 0.0F);
    const float2 left = metal::floor(float2(column.Point, row.Point) - 0.5F);
    const float2 share = float2(column.Point, row.Point) - 0.5F - left;
    float4 sum = float4(0.0F);
    for (int tap = 0; tap < 4; ++tap) {
        const int2 step = int2(tap & 1, tap >> 1);
        const float weight = column.Weight * row.Weight * (step.y == 0 ? 1.0F - share.y : share.y) * (step.x == 0 ? 1.0F - share.x : share.x);
        sum += weight > 0.0F ? texel(texture, int2(left) + step, across, down) * weight : float4(0.0F);
    }
    return sum;
}

inline auto tap_weight(const SamplingCode sampling, const int reach, const float distance) -> float {
    const float span = metal::abs(distance);
    switch (sampling) {
    case SamplingCodeNearest:
        return span < 0.5F ? 1.0F : 0.0F;
    case SamplingCodeLinear:
        return metal::max(1.0F - span, 0.0F);
    case SamplingCodeCubic:
        return span < 1.0F   ? ((cubic_a + 2.0F) * span - (cubic_a + 3.0F)) * span * span + 1.0F
               : span < 2.0F ? ((cubic_a * span - 5.0F * cubic_a) * span + 8.0F * cubic_a) * span - 4.0F * cubic_a
                             : 0.0F;
    case SamplingCodeLanczos:
        return span == 0.0F ? 1.0F : span < float(reach) ? float(reach) * metal::sinpi(span) * metal::sinpi(span / float(reach)) / (M_PI_F * M_PI_F * span * span) : 0.0F;
    }
}

template <typename Texture>
inline auto sampled(const Texture texture, const float2 point, const SamplingCode sampling, const int reach, const WrapModeCode across, const WrapModeCode down) -> float4 {
    if (sampling == SamplingCodeNearest) {
        return texel(texture, int2(metal::floor(point)), across, down);
    }
    const float2 origin = metal::floor(point - 0.5F);
    const float2 share = point - 0.5F - origin;
    float4 sum = float4(0.0F);
    float2 total = float2(0.0F);
    for (int step = 1 - reach; step <= reach; ++step) {
        total += float2(tap_weight(sampling, reach, share.x - float(step)), tap_weight(sampling, reach, share.y - float(step)));
    }
    for (int row = 1 - reach; row <= reach; ++row) {
        const float down_weight = tap_weight(sampling, reach, share.y - float(row));
        for (int column = 1 - reach; column <= reach; ++column) {
            const float weight = down_weight * tap_weight(sampling, reach, share.x - float(column));
            sum += weight != 0.0F ? texel(texture, int2(origin) + int2(column, row), across, down) * weight : float4(0.0F);
        }
    }
    return sum / (total.x * total.y);
}

template <typename Texture>
inline auto ramp_sample(const Texture table, const uint first, const uint count, const float offset, const float position) -> float4 {
    const float texel = metal::clamp(position * (float(count) - 1.0F + 2.0F * offset) - offset, 0.0F, float(count - 1U));
    const uint at = metal::min(uint(texel), metal::max(count, 2U) - 2U);
    const uint next = metal::min(at + 1U, count - 1U);
    return metal::mix(table.read(uint2(first + at, 0U)), table.read(uint2(first + next, 0U)), texel - float(at));
}
#endif
