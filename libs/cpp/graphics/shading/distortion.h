#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/random/hash.h"
#include "primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

static inline auto turbulent(const float2 offset, const metal_noise_source_parameters source, const metal_seed_parameters seed, const float2 amount) -> float2 {
    const bool uniform = source.basis == metal_noise_basis_code_magic || (source.basis == metal_noise_basis_code_wave && source.distortion == 0.0F);
    const auto moved = [&] {
        const float4 point(offset.x, -offset.y, 0.0F, 0.0F);
        const uint field = seeded(seed);
        const auto pair = [&](const uint lane) { return noise_pair(source, point, uint2(branch(field, lane), branch(field, lane + 2U))); };
        const float2 positive = pair(0U);
        const bool centered = source.basis == metal_noise_basis_code_perlin && source.perlin.fractal == metal_fractal_code_fbm;
        return metal::fma(amount, centered ? 2.0F * positive - 1.0F : positive - pair(1U), offset);
    };
    return uniform || metal::all(amount == 0.0F) ? offset : moved();
}

static inline auto polar_point(const float2 at, const float2 extent, const float2 origin, const bool inverse) -> float2 {
    const float side = metal::min(extent.x, extent.y);
    const float2 center = origin * extent;
    const float2 offset = (at - center) / side;
    const auto unrolled = [&] {
        const float angle = metal::any(offset != 0.0F) ? metal::precise::atan2(-offset.x, offset.y) : 0.0F;
        return float2(0.5F + angle / math_tau, 2.0F * metal::length(offset)) * extent;
    };
    const auto rolled = [&] {
        const float phase = 2.0F * coordinate_remainder(at.x, extent.x) / extent.x;
        return center + float2(metal::sinpi(phase), -metal::cospi(phase)) * side * at.y / (2.0F * extent.y);
    };
    return inverse ? unrolled() : rolled();
}

template <typename Sample>
[[gnu::always_inline]] static inline auto polar_sample(const float2 position, const float width, const float feather, const Sample sample) -> float4 {
    const float band = metal::saturate(feather);
    const float span = width / (1.0F + band);
    const float turn = coordinate_remainder(position.x, width);
    const float across = turn < 0.0F ? turn + width : turn;
    const bool left = across < 0.5F * width;
    const float x = metal::fma(across - 0.5F * width, span / width, 0.5F * width);
    const float4 color = float4(sample(float2(x, position.y)));
    const float offset = left ? across : width - across;
    const float overlap = width * band * 0.5F;
    const auto joined = [&] {
        const float4 other = float4(sample(float2(x + (left ? span : -span), position.y)));
        return metal::mix(other, color, metal::smoothstep(-overlap, overlap, offset));
    };
    return offset < overlap ? joined() : color;
}
#endif
