#pragma once

#include <ShaderTypes.h>

// --- [MODELS] --------------------------------------------------------------------------

typedef struct SeedParameters {
    int32_t Seed;
    uint32_t Period;
    uint32_t Stream;
} SeedParameters;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
// --- [PCG]

inline auto pcg_rounds(const uint3 words) -> uint3 {
    const uint x = words.x + words.y * words.z;
    const uint y = words.y + words.z * x;
    return uint3(x, y, words.z + x * y);
}

inline auto pcg3d(const uint3 words) -> uint3 {
    const uint3 mixed = pcg_rounds(words * 1664525u + 1013904223u);
    return pcg_rounds(mixed ^ (mixed >> 16u));
}

inline auto seeded(const SeedParameters seed) -> uint { return pcg3d(uint3(as_type<uint>(seed.Seed), seed.Period, seed.Stream)).x; }

inline auto branch(const uint field, const uint index) -> uint { return pcg3d(uint3(field, index, 0u)).x; }

inline auto hashed(const int4 cell, const uint field) -> uint3 {
    const uint4 words = as_type<uint4>(cell);
    return pcg3d(uint3(words.xy, pcg3d(uint3(words.zw, field)).x));
}

inline auto uniforms(const int4 cell, const uint field) -> float4 {
    const uint3 words = hashed(cell, field);
    return (float4(uint4(words, pcg3d(words).x) >> 9u) + 0.5f) / 8388608.0f;
}

// --- [QUANTILES]

inline auto horner(const float x, const metal::array<float, 9> coefficients) -> float {
    float sum = coefficients[0];
    for (size_t index = 1; index < coefficients.size(); ++index) {
        sum = metal::fma(sum, x, coefficients[index]);
    }
    return sum;
}

inline auto erfinv(const float x) -> float {
    const float w = -metal::log((1.0f - x) * (1.0f + x));
    return x
           * (w < 5.0f ? horner(w - 2.5f, {2.81022636e-08f, 3.43273939e-07f, -3.5233877e-06f, -4.39150654e-06f, 0.00021858087f, -0.00125372503f, -0.00417768164f, 0.246640727f, 1.50140941f})
                       : horner(metal::sqrt(w) - 3.0f, {-0.000200214257f, 0.000100950558f, 0.00134934322f, -0.00367342844f, 0.00573950773f, -0.0076224613f, 0.00943887047f, 1.00167406f, 2.83297682f}));
}

inline auto normal_quantile(const float p) -> float { return M_SQRT2_F * erfinv(2.0f * p - 1.0f); }

inline auto normal_draws(const int4 cell, const uint field) -> float4 {
    const float4 draws = uniforms(cell, field);
    return float4(normal_quantile(draws.x), normal_quantile(draws.y), normal_quantile(draws.z), normal_quantile(draws.w));
}
#endif
