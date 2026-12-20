#pragma once

#include "primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_seed_stream : uint32_t {
    metal_seed_stream_film_grain,
    metal_seed_stream_sensor_noise,
    metal_seed_stream_video_sync,
    metal_seed_stream_glitch,
    metal_seed_stream_mosaic,
    metal_seed_stream_glyph_cells,
    metal_seed_stream_film_marks,
    metal_seed_stream_film_flicker,
    metal_seed_stream_wave_warp,
    metal_seed_stream_turbulence,
    metal_seed_stream_glass,
    metal_seed_stream_camera_shake,
    metal_seed_stream_noise_texture,
    metal_seed_stream_fog,
    metal_seed_stream_starfield,
    metal_seed_stream_particle_field,
    metal_seed_stream_shapes,
    metal_seed_stream_lightning,
    metal_seed_stream_grid,
    metal_seed_stream_lens_flare,
    metal_seed_stream_light_rays,
    metal_seed_stream_star_glare,
    metal_seed_stream_film_weave,
    metal_seed_stream_video_noise,
    metal_seed_stream_video_snow,
    metal_seed_stream_coverage
} metal_seed_stream;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct metal_seed_parameters {
    int32_t seed;
    uint32_t period;
    uint32_t stream;
} metal_seed_parameters;

static_assert(sizeof(metal_seed_parameters) == 12U && alignof(metal_seed_parameters) == 4U);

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

static inline auto seeded(const metal_seed_parameters seed) -> uint { return pcg(uint3(as_type<uint>(seed.seed), seed.period, seed.stream)).x; }

static inline auto branch(const uint field, const uint index) -> uint { return pcg(uint3(field, index, 0U)).x; }

template <typename Words, typename Coordinate>
static inline auto wrap_hash_cell(const Coordinate whole) -> Words {
#pragma METAL fp math_mode(safe)
    constexpr float period = 0x1p32F;
    const Coordinate finite = metal::select(Coordinate(0.0F), whole, metal::isfinite(whole));
    const Words residue = Words(metal::fract(metal::abs(finite) / period) * period);
    return metal::select(residue, Words(0U) - residue, finite < 0.0F);
}

static inline auto hashed(const int4 cell, const uint field) -> uint4 {
    const uint3 words = pcg(uint3(as_type<uint2>(cell.xy), pcg(uint3(as_type<uint2>(cell.zw), field)).x));
    return uint4(words, pcg(words).x);
}

// --- [DISTRIBUTIONS]

static inline auto uniform_cdf(const float level, const float2 widths) -> float {
    const float end = widths.x + widths.y;
    const float wide = metal::max(widths.x, widths.y);
    const float narrow = metal::min(widths.x, widths.y);
    const float tail = metal::max(metal::min(level, end - level), 0.0F);
    const float fraction = wide <= 0.0F ? 0.0F : tail < narrow ? (0.5F * tail / wide) * (tail / narrow) : (tail - 0.5F * narrow) / wide;
    return level < 0.5F * end ? fraction : 1.0F - fraction;
}

static inline auto normal_survival(const float standard) -> float {
    constexpr float coefficient = 0.147F;
    const float squared = 0.5F * standard * standard;
    const float exponent = squared * (1.0F + (4.0F * M_1_PI_F - 1.0F) / (1.0F + coefficient * squared));
    const float window = metal::fast::exp(-exponent);
    const float root = exponent < metal::sqrt(FLT_EPSILON) ? metal::sqrt(exponent) * (1.0F - 0.25F * exponent) : metal::sqrt(1.0F - window);
    const float tail = 0.5F * window / (1.0F + root);
    return standard < 0.0F ? 1.0F - tail : tail;
}

// --- [QUANTILES]

template <typename T>
[[gnu::always_inline]] static inline auto erfinv(const T x, const T w) -> T {
#pragma METAL fp math_mode(safe)
    constexpr metal::array<float2, 9> coefficients{
        {{2.81022636e-08F, -0.000200214257F},
            {3.43273939e-07F, 0.000100950558F},
            {-3.5233877e-06F, 0.00134934322F},
            {-4.39150654e-06F, -0.00367342844F},
            {0.00021858087F, 0.00573950773F},
            {-0.00125372503F, -0.0076224613F},
            {-0.00417768164F, 0.00943887047F},
            {0.246640727F, 1.00167406F},
            {1.50140941F, 2.83297682F}}
    };
    const auto central = w < 5.0F;
    const T argument = metal::select(metal::fast::sqrt(metal::select(w, T(0.0F), w == INFINITY)) - 3.0F, w - 2.5F, central);
    const auto coefficient = [&](const float2 row) { return metal::select(T(row.y), T(row.x), central); };
    const T value = fold(1U, uint(coefficients.size()), 1U, coefficient(coefficients[0]), [&](const uint term, const T total) { return metal::fma(total, argument, coefficient(coefficients[term])); });
    return x * metal::select(value, w, w == INFINITY);
}

[[gnu::always_inline]] static inline auto erfinv(const float x) -> float {
#pragma METAL fp math_mode(safe)
    return erfinv(x, -metal::precise::log(metal::fma(-x, x, 1.0F)));
}

template <typename T>
[[gnu::always_inline]] static inline auto normal_quantile_from_tail(const T tail) -> T {
#pragma METAL fp math_mode(safe)
    const T twice = 2.0F * metal::abs(tail);
    return M_SQRT2_F * metal::copysign(erfinv(1.0F - twice, -metal::precise::log(twice * (2.0F - twice))), tail);
}

template <typename T>
[[gnu::always_inline]] static inline auto normal_quantile(const T p) -> T {
#pragma METAL fp math_mode(safe)
    const T tail = metal::select(1.0F - p, -p, p <= 0.5F);
    return normal_quantile_from_tail(metal::select(T(NAN), tail, p >= 0.0F && p <= 1.0F));
}

// --- [DRAWS]

template <int Lanes>
static inline auto unit_draws(const metal::vec<uint, Lanes> words) -> metal::vec<float, Lanes> {
    return metal::fma(metal::vec<float, Lanes>(words >> 9U), 0x1p-23F, 0x1p-24F);
}

static inline auto unit_draws(const int4 cell, const uint field) -> float4 { return unit_draws(hashed(cell, field)); }

static inline auto r2_sample(const uint index, const uint2 rotation = uint2(1U << 31U)) -> float2 {
    constexpr uint2 step(3242174889U, 2447445414U);
    return unit_draws(rotation + index * step);
}

[[gnu::always_inline]] static inline auto normal_draws(const int4 cell, const uint field) -> float4 { return normal_quantile(unit_draws(cell, field)); }
#endif
