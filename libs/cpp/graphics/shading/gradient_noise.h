#pragma once

#ifdef __METAL_VERSION__
#include "hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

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

// --- [TYPES] ---------------------------------------------------------------------------

struct Noise_point {
    float4 at;
    int rank;
    float4 displacement;

    Noise_point(const float point)
        : Noise_point(float4(point, 0.0F, 0.0F, 0.0F), 1) {}

    Noise_point(const float2 point)
        : Noise_point(float4(point, 0.0F, 0.0F), 2) {}

    Noise_point(const float3 point)
        : Noise_point(float4(point, 0.0F), 3) {}

    Noise_point(const float4 point, const int dimensions = 4, const float4 offset = float4(0.0F))
        : at(point), rank(metal::clamp(dimensions, 1, 4)), displacement(offset) {}

    auto operator*(const float scale) const -> Noise_point {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float4 product = at * scale;
        return {product, rank, metal::fma(displacement, float4(scale), metal::fma(at, float4(scale), -product))};
    }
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

    auto operator*(const float factor) const -> Gradient_sample { return {value * factor, derivative * factor}; }

    auto operator*(const Gradient_sample other) const -> Gradient_sample { return {value * other.value, derivative * other.value + other.derivative * value}; }

    auto saturated() const -> Gradient_sample { return {metal::saturate(value), value > 0.0F && value < 1.0F ? derivative : float4(0.0F)}; }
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

static inline auto lattice_address(const float4 whole) -> uint4 { return metal::all(whole >= -0x1p31F && whole < 0x1p31F) ? as_type<uint4>(int4(whole)) : wrap_hash_cell<uint4>(whole); }

static inline auto lattice_translated(const Lattice_point point, const float4 shift) -> Lattice_point {
#pragma METAL fp math_mode(safe)
    const float4 finite = metal::select(float4(0.0F), shift, metal::isfinite(shift));
    const float4 whole = metal::floor(finite);
    const float4 local = point.local + (finite - whole);
    const float4 carry = metal::floor(local);
    return {as_type<int4>(as_type<uint4>(point.cell) + lattice_address(whole) + uint4(carry)), (point.origin + whole) + carry, local - carry};
}

static inline auto lattice_split(const Noise_point point) -> Lattice_point {
#pragma METAL fp math_mode(safe)
    const float4 finite = ranked(metal::select(float4(0.0F), point.at, metal::isfinite(point.at)), point.rank);
    const float4 whole = metal::floor(finite);
    const Lattice_point sample{as_type<int4>(lattice_address(whole)), whole, finite - whole};
    return metal::any(point.displacement != 0.0F) ? lattice_translated(sample, ranked(point.displacement, point.rank)) : sample;
}

static inline auto lattice_neighbor(const int4 cell, const float4 offset) -> int4 { return as_type<int4>(as_type<uint4>(cell) + as_type<uint4>(int4(offset))); }

// --- [GRADIENTS]

[[gnu::always_inline]] static inline auto gradient_direction(const uint word, const int rank) -> float4 {
    const uint h = word >> uint4(28U, 29U, 28U, 27U)[rank - 1];
    constexpr uint4 axes(0U, 1U, 2U, 3U);
    const float3 signs = metal::select(float3(1.0F), float3(-1.0F), (h & uint3(rank == 1 ? 8U : 1U, 2U, 4U)) != 0U);
    const auto plane = [&] {
        const float2 axis = signs.xy * float2(1.0F, 2.0F);
        return float4(h < 4U ? axis : axis.yx, 0.0F, 0.0F);
    };
    const auto volume = [&] {
        const uint first = h < 8U ? 0U : 1U;
        const uint second = h < 4U ? 1U : h == 12U || h == 14U ? 0U : 2U;
        return float4(axes == first) * signs.x + float4(axes == second) * signs.y;
    };
    const uint omitted = 3U - (h >> 3U);
    const uint4 component = axes - uint4(axes > omitted);
    const float4 direction = metal::select(float4(1.0F), float4(-1.0F), ((uint4(h) >> component) & 1U) != 0U);
    return rank == 1 ? float4(signs.x * float(1U + (h & 7U)), 0.0F, 0.0F, 0.0F) : rank == 2 ? plane() : rank == 3 ? volume() : metal::select(direction, float4(0.0F), axes == omitted);
}

template <bool Differentiate = true>
[[gnu::always_inline]] static inline auto gradient_differential(const Noise_point point, const uint field, const float4 phase = float4(0.0F)) -> Gradient_sample {
#pragma METAL fp math_mode(safe)
    const auto sample = lattice_translated(lattice_split(point), ranked(100.0F * (1.0F + unit_draws(int4(0), field)) + phase, point.rank));
    const float4 local = sample.local;
    const float4 edge = metal::min(local, 1.0F - local);
    const float4 near = smootherstep(edge);
    const bool4 lower = local < 0.5F;
    const float4 local_rate = local * (1.0F - local);
    const float4 rate = 30.0F * local_rate * local_rate;
    const auto summed = [&](const Gradient_sample held, const float4 corner) {
        const float4 heading = gradient_direction(hashed(lattice_neighbor(sample.cell, corner), field).x, point.rank);
        const bool4 upper = corner > 0.0F;
        const float4 weights = metal::select(1.0F - near, near, upper == lower);
        const float weight = weights.x * weights.y * weights.z * weights.w;
        const float along = metal::dot(heading, local - corner);
        const float4 slope = metal::select(-rate, rate, upper) * weights.yxwz * weights.zzxx * weights.wwyy;
        return Gradient_sample{metal::fma(weight, along, held.value), Differentiate ? held.derivative + slope * along + weight * heading : float4(0.0F)};
    };
    const float scale = float4(metal_gradient_scale_one, metal_gradient_scale_two, metal_gradient_scale_three, metal_gradient_scale_four)[point.rank - 1];
    return lattice_fold<2>(Gradient_sample{}, point.rank, summed) * scale;
}

[[gnu::always_inline]] static inline auto gradient_noise(const Noise_point point, const uint field, const float4 phase = float4(0.0F)) -> float {
    return gradient_differential<false>(point, field, phase).value;
}

[[gnu::always_inline]] static inline auto gradient_noise_slope(const Noise_point point, const uint field) -> float4 {
    const auto sample = gradient_differential(point, field);
    return float4(sample.derivative.xyz, sample.value);
}

static inline auto noise_visibility(const float span) -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, span); }

#endif
