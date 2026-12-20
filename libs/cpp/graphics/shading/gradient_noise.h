#pragma once

#ifdef __METAL_VERSION__
#include "hash.h"
#endif

// --- [CONSTANTS] -----------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define GRADIENT_CONSTANT constexpr constant
#else
#define GRADIENT_CONSTANT static const
#endif

GRADIENT_CONSTANT float metal_gradient_scale_one = 0.25F;
GRADIENT_CONSTANT float metal_gradient_scale_two = 0.6616F;
GRADIENT_CONSTANT float metal_gradient_scale_three = 0.982F;
GRADIENT_CONSTANT float metal_gradient_scale_four = 0.8344F;

GRADIENT_CONSTANT float metal_largest_slope_one = 8.0F;
GRADIENT_CONSTANT float metal_largest_slope_two = 3.0F;
GRADIENT_CONSTANT float metal_largest_slope_three = 2.0F;
GRADIENT_CONSTANT float metal_largest_slope_four = 3.0F;

#undef GRADIENT_CONSTANT

#ifdef __METAL_VERSION__

// --- [MODELS] --------------------------------------------------------------------------

struct Noise_point {
    float4 at;
    int rank;

    Noise_point(const float point)
        : at(point, 0.0F, 0.0F, 0.0F), rank(1) {}

    Noise_point(const float2 point)
        : at(point, 0.0F, 0.0F), rank(2) {}

    Noise_point(const float3 point)
        : at(point, 0.0F), rank(3) {}

    Noise_point(const float4 point, const int dimensions = 4)
        : at(point), rank(metal::clamp(dimensions, 1, 4)) {}

    auto operator*(const float scale) const -> Noise_point { return {at * scale, rank}; }
};

struct Lattice_point {
    int4 cell;
    float4 origin;
    float4 local;
};

struct Gradient_sample {
    float value;
    float4 derivative;

    auto operator+(const Gradient_sample other) const -> Gradient_sample { return {value + other.value, derivative + other.derivative}; }

    auto operator*(const float scale) const -> Gradient_sample { return {value * scale, derivative * scale}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LATTICES]

static inline auto ranked(const float4 value, const int rank) -> float4 { return metal::select(float4(0.0F), value, int4(0, 1, 2, 3) < rank); }

template <int Span, typename T, typename Step>
[[gnu::always_inline]] static inline auto lattice_fold(const T initial, const int rank, const Step step) -> T {
    constexpr int4 stride(1, Span, Span * Span, Span * Span * Span);
    return fold(0U, uint(stride[rank - 1] * Span), 1U, initial, [&](const uint index, const T state) {
        const int4 offset = int4(int(index)) / stride % Span + (1 - Span) / 2;
        return step(state, ranked(float4(offset), rank));
    });
}

static inline auto lattice_split(const Noise_point point) -> Lattice_point {
#pragma METAL fp math_mode(safe)
    const float4 finite = ranked(metal::select(float4(0.0F), point.at, metal::isfinite(point.at)), point.rank);
    const float4 whole = metal::floor(finite);
    const bool inside = metal::all(whole >= -0x1p31F && whole < 0x1p31F);
    return {inside ? int4(whole) : as_type<int4>(wrap_hash_cell<uint4>(whole)), whole, finite - whole};
}

static inline auto lattice_neighbor(const int4 cell, const float4 offset) -> int4 { return as_type<int4>(as_type<uint4>(cell) + as_type<uint4>(int4(offset))); }

// --- [GRADIENTS]

[[gnu::always_inline]] static inline auto gradient_direction(const uint word, const int rank) -> float4 {
    const uint h = word >> uint4(28U, 29U, 28U, 27U)[rank - 1];
    const float3 signs = metal::select(float3(1.0F), float3(-1.0F), (h & uint3(rank == 1 ? 8U : 1U, 2U, 4U)) != 0U);
    const auto plane = [&] {
        const float2 axis = signs.xy * float2(1.0F, 2.0F);
        return float4(h < 4U ? axis : axis.yx, 0.0F, 0.0F);
    };
    const auto volume = [&] {
        const float3 first = h < 8U ? float3(signs.x, 0.0F, 0.0F) : float3(0.0F, signs.x, 0.0F);
        const float3 second = h < 4U ? float3(0.0F, signs.y, 0.0F) : h == 12U || h == 14U ? float3(signs.y, 0.0F, 0.0F) : float3(0.0F, 0.0F, signs.y);
        return float4(first + second, 0.0F);
    };
    return rank == 1   ? float4(signs.x * float(1U + (h & 7U)), 0.0F, 0.0F, 0.0F)
           : rank == 2 ? plane()
           : rank == 3 ? volume()
           : h < 8U    ? float4(signs, 0.0F)
           : h < 16U   ? float4(signs.xy, 0.0F, signs.z)
           : h < 24U   ? float4(signs.x, 0.0F, signs.yz)
                       : float4(0.0F, signs);
}

template <typename T, typename Term>
[[gnu::always_inline]] static inline auto gradient_sum(const Noise_point point, const uint field, const float4 phase, const T initial, const Term term) -> T {
#pragma METAL fp math_mode(safe)
    const auto sample = lattice_split(point);
    const auto shift = lattice_split({100.0F * (1.0F + unit_draws(int4(0), field)) + phase, point.rank});
    const float4 fraction = sample.local + shift.local;
    const float4 carry = metal::floor(fraction);
    const float4 local = fraction - carry;
    const int4 cell = as_type<int4>(as_type<uint4>(sample.cell) + as_type<uint4>(shift.cell) + uint4(carry));
    const float4 edge = metal::min(local, 1.0F - local);
    const float4 near = smootherstep(edge);
    const bool4 lower = local < 0.5F;
    const float4 local_rate = local * (1.0F - local);
    const float4 rate = 30.0F * local_rate * local_rate;
    const auto summed = [&](const T sum, const float4 corner) {
        const float4 heading = gradient_direction(hashed(lattice_neighbor(cell, corner), field).x, point.rank);
        const bool4 upper = corner > 0.0F;
        const float4 weights = metal::select(1.0F - near, near, upper == lower);
        const float4 sides = weights.yxwz;
        const float4 opposite = weights.zzxx * weights.wwyy;
        return sum + term(weights.x * weights.y * weights.z * weights.w, metal::dot(heading, local - corner), heading, metal::select(-rate, rate, upper) * sides * opposite);
    };
    const float scale = float4(metal_gradient_scale_one, metal_gradient_scale_two, metal_gradient_scale_three, metal_gradient_scale_four)[point.rank - 1];
    return lattice_fold<2>(initial, point.rank, summed) * scale;
}

[[gnu::always_inline]] static inline auto gradient_noise(const Noise_point point, const uint field, const float4 phase = float4(0.0F)) -> float {
    return gradient_sum(point, field, phase, 0.0F, [](const float weight, const float along, const float4, const float4) { return weight * along; });
}

[[gnu::always_inline]] static inline auto gradient_differential(const Noise_point point, const uint field) -> Gradient_sample {
    return gradient_sum(point, field, float4(0.0F), Gradient_sample{}, [](const float weight, const float along, const float4 heading, const float4 slopes) {
        return Gradient_sample{weight * along, slopes * along + weight * heading};
    });
}

[[gnu::always_inline]] static inline auto gradient_noise_slope(const Noise_point point, const uint field) -> float4 {
    const auto sample = gradient_differential(point, field);
    return float4(sample.derivative.xyz, sample.value);
}

static inline auto noise_visibility(const float span) -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, span); }

#endif
