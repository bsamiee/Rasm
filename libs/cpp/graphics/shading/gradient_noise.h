#pragma once

#ifdef __METAL_VERSION__
#include "procedural.h"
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
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int Rank>
[[gnu::always_inline]] static inline auto gradient_noise_slope(const Lattice<Rank> lattice, const uint field) -> float4 {
    const auto noise = lattice_gradient(lattice, field);
    return lanes_of<4, float>([&](const int axis) { return axis == 3 ? noise.value : axis < Rank ? noise.slope[axis] : 0.0F; });
}

template <typename Point>
[[gnu::always_inline]] static inline auto gradient_noise_slope(const Point point, const uint field) -> decltype(gradient_noise_slope(lattice_at(point), field)) { return gradient_noise_slope(lattice_at(point), field); }

template <int Rank>
[[gnu::always_inline]] static inline auto gradient_noise(const Lattice<Rank> lattice, const uint field) -> float { return lattice_gradient(lattice, field).value; }

template <typename Point>
[[gnu::always_inline]] static inline auto gradient_noise(const Point point, const uint field) -> decltype(gradient_noise(lattice_at(point), field)) { return gradient_noise(lattice_at(point), field); }

static inline auto noise_visibility(const float span) -> float { return 1.0F - metal::smoothstep(0.5F, 1.0F, span); }

// --- [RECORDS]

static inline auto lattice_translated(const Lattice_point point, const float4 shift) -> Lattice_point {
    const auto next = Lattice<4>{point.cell, point.origin, point.local, int4(0)}.shifted(shift);
    return {next.cell, next.origin, next.local};
}

static inline auto lattice_split(const Noise_point point) -> Lattice_point {
    const auto ranked = [&](const float4 lanes) { return metal::select(float4(0.0F), lanes, int4(0, 1, 2, 3) < point.rank); };
    const auto whole = lattice_at(ranked(point.at));
    return lattice_translated({whole.cell, whole.origin, whole.local}, ranked(point.displacement));
}

static inline auto lattice_neighbor(const int4 cell, const float4 offset) -> int4 { return as_type<int4>(as_type<uint4>(cell) + as_type<uint4>(int4(offset))); }

[[gnu::always_inline]] static inline auto gradient_differential(const Noise_point point, const uint field, const float4 phase = float4(0.0F)) -> Gradient_sample {
    const auto at = lattice_translated(lattice_split(point), phase);
    const auto drawn = [&](const auto known) {
        constexpr int Rank = decltype(known)::value;
        const auto lanes = [](const float4 wide) { return lanes_of<Lattice<Rank>::lanes, float>([&](const int axis) { return axis < Rank ? wide[axis] : 0.0F; }); };
        const auto noise = lattice_gradient(Lattice<Rank>{lanes_of<Lattice<Rank>::lanes, int>([&](const int axis) { return axis < Rank ? at.cell[axis] : 0; }), lanes(at.origin), lanes(at.local), metal::vec<int, Lattice<Rank>::lanes>(0)}, field);
        return Gradient_sample{noise.value, lanes_of<4, float>([&](const int axis) { return axis < Rank ? noise.slope[axis] : 0.0F; })};
    };
    return point.rank == 1 ? drawn(metal::integral_constant<int, 1>{}) : point.rank == 2 ? drawn(metal::integral_constant<int, 2>{}) : point.rank == 3 ? drawn(metal::integral_constant<int, 3>{}) : drawn(metal::integral_constant<int, 4>{});
}

[[gnu::always_inline]] static inline auto gradient_noise(const Noise_point point, const uint field, const float4 phase = float4(0.0F)) -> float { return gradient_differential(point, field, phase).value; }

[[gnu::always_inline]] static inline auto gradient_noise_slope(const Noise_point point, const uint field) -> float4 {
    const auto sample = gradient_differential(point, field);
    return float4(sample.derivative.xyz, sample.value);
}

#endif
