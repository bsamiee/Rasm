#pragma once

#include "primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_seed_parameters {
    int32_t seed;
    uint32_t period;
    uint32_t stream;
} rasm_metal_seed_parameters;

static_assert(sizeof(rasm_metal_seed_parameters) == 12U, "rasm_metal_seed_parameters size");
static_assert(alignof(rasm_metal_seed_parameters) == 4U, "rasm_metal_seed_parameters alignment");
static_assert(__builtin_offsetof(rasm_metal_seed_parameters, period) == 4U, "rasm_metal_seed_parameters.period offset");
static_assert(__builtin_offsetof(rasm_metal_seed_parameters, stream) == 8U, "rasm_metal_seed_parameters.stream offset");

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [PCG]

static inline auto pcg_round(const uint4 words) -> uint4 {
    const uint x = words.x + words.y * words.w;
    const uint y = words.y + words.z * x;
    const uint z = words.z + x * y;
    return uint4(x, y, z, words.w + y * z);
}

static inline auto pcg_round(const uint3 words) -> uint3 { return pcg_round(words.xyzz).xyz; }

template <int Lanes>
static inline auto pcg(const metal::vec<uint, Lanes> words) -> metal::vec<uint, Lanes> {
    const metal::vec<uint, Lanes> mixed = pcg_round(words * 1664525U + 1013904223U);
    return pcg_round(mixed ^ (mixed >> 16U));
}

static inline auto seeded(const rasm_metal_seed_parameters seed) -> uint { return pcg(uint3(as_type<uint>(seed.seed), seed.period, seed.stream)).x; }

static inline auto branch(const uint field, const uint index) -> uint { return pcg(uint3(field, index, 0U)).x; }

static inline auto hashed(const int4 cell, const uint field) -> uint4 {
    const uint3 words = pcg(uint3(as_type<uint2>(cell.xy), pcg(uint3(as_type<uint2>(cell.zw), field)).x));
    return uint4(words, pcg(words).x);
}

// --- [QUANTILES]

static inline auto horner(const float, const float sum) -> float { return sum; }

template <typename... Coefficients>
static inline auto horner(const float x, const float sum, const float next, const Coefficients... rest) -> float {
    return horner(x, metal::fma(sum, x, next), rest...);
}

[[gnu::always_inline]] static inline auto erfinv(const float x, const float w) -> float {
    return x
           * (w < 5.0F ? horner(w - 2.5F, 2.81022636e-08F, 3.43273939e-07F, -3.5233877e-06F, -4.39150654e-06F, 0.00021858087F, -0.00125372503F, -0.00417768164F, 0.246640727F, 1.50140941F)
               : w == INFINITY
                   ? w
                   : horner(metal::fast::sqrt(w) - 3.0F, -0.000200214257F, 0.000100950558F, 0.00134934322F, -0.00367342844F, 0.00573950773F, -0.0076224613F, 0.00943887047F, 1.00167406F, 2.83297682F));
}

[[gnu::always_inline]] static inline auto erfinv(const float x) -> float { return erfinv(x, -metal::precise::log(metal::fma(-x, x, 1.0F))); }

[[gnu::always_inline]] static inline auto normal_quantile_from_tail(const float tail) -> float {
    const float twice = 2.0F * metal::abs(tail);
    return M_SQRT2_F * metal::copysign(erfinv(1.0F - twice, -metal::precise::log(twice * (2.0F - twice))), tail);
}

[[gnu::always_inline]] static inline auto normal_quantile(const float p) -> float { return p >= 0.0F && p <= 1.0F ? normal_quantile_from_tail(p <= 0.5F ? -p : 1.0F - p) : NAN; }

[[gnu::always_inline]] static inline auto normal_quantile(const float4 p) -> float4 { return float4(normal_quantile(p.x), normal_quantile(p.y), normal_quantile(p.z), normal_quantile(p.w)); }

// --- [DRAWS]

template <int Lanes>
static inline auto unit_draws(const metal::vec<uint, Lanes> words) -> metal::vec<float, Lanes> {
    return metal::fma(metal::vec<float, Lanes>(words >> 9U), 0x1p-23F, 0x1p-24F);
}

static inline auto unit_draws(const int4 cell, const uint field) -> float4 { return unit_draws(hashed(cell, field)); }

[[gnu::always_inline]] static inline auto normal_draws(const int4 cell, const uint field) -> float4 { return normal_quantile(unit_draws(cell, field)); }
#endif
