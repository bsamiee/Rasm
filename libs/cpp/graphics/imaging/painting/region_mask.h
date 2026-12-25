#pragma once

#include "../../shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { region_constant_numbers, region_constant_labels };

#ifdef __METAL_VERSION__
constant uint region_numbers [[function_constant(region_constant_numbers)]];
constant uint region_labels [[function_constant(region_constant_labels)]];

struct Region_mask {
    metal::texture2d<float, metal::access::read> numbers;
    metal::texture2d<uint, metal::access::read> labels;

    static auto bound() -> bool { return (region_numbers | region_labels) != 0U; }

    auto operator()(const int2 at) const -> uint { return region_labels != 0U ? clamped(labels, at).r : region_numbers != 0U ? uint(clamped(numbers, at).r) : 0U; }

    auto sampled(const metal::texture2d<float> image, const uint owner, const float2 position, const float4 otherwise) const -> float4 {
        constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const auto inside = [&] {
            const float2 texel = metal::clamp(position, 0.5F, float2(texture_extent(image)) - 0.5F) - 0.5F;
            const int2 base = int2(metal::floor(texel));
            const float2 phase = metal::fract(texel);
            const metal::float2x4 sum = fold(Steps<4U>(), metal::float2x4(0.0F), [&](const uint tap, const metal::float2x4 held) {
                const int2 step(tap & 1U, tap >> 1U);
                const float2 share = metal::mix(1.0F - phase, phase, float2(step));
                const float weight = (*this)(base + step) == owner ? share.x * share.y : 0.0F;
                return weight > 0.0F ? held + weight * metal::float2x4(image.read(linear, base + step), float4(1.0F)) : held;
            });
            return sum[1].x > 0.0F ? sum[0] / sum[1].x : otherwise;
        };
        return bound() ? inside() : image.sample(linear, position);
    }
};
#endif
