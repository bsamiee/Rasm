#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_lens_distortion_parameters {
    float k1;
    float k2;
    float p1;
    float p2;
    float k3;
    float fold;
} rasm_metal_lens_distortion_parameters;

static_assert(sizeof(rasm_metal_lens_distortion_parameters) == 24U);
static_assert(alignof(rasm_metal_lens_distortion_parameters) == 4U);
static_assert(__builtin_offsetof(rasm_metal_lens_distortion_parameters, k2) == 4U);
static_assert(__builtin_offsetof(rasm_metal_lens_distortion_parameters, p1) == 8U);
static_assert(__builtin_offsetof(rasm_metal_lens_distortion_parameters, p2) == 12U);
static_assert(__builtin_offsetof(rasm_metal_lens_distortion_parameters, k3) == 16U);
static_assert(__builtin_offsetof(rasm_metal_lens_distortion_parameters, fold) == 20U);

#ifdef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto radial(const rasm_metal_lens_distortion_parameters lens, const float squared) -> float2 {
    const float2 inner = metal::fma(metal::fma(float2(lens.k3, 3.0F * lens.k3), float2(squared), float2(lens.k2, 2.0F * lens.k2)), float2(squared), float2(lens.k1));
    return float2(metal::fma(inner.x, squared, 1.0F), inner.y);
}

static inline auto applied(const rasm_metal_lens_distortion_parameters lens, const float2 point) -> float2 {
    const float squared = metal::length_squared(point);
    const float2 swapped = float2(lens.p2, lens.p1);
    return point * (radial(lens, squared).x + 2.0F * metal::dot(point, swapped)) + squared * swapped;
}

static inline auto distorted(const rasm_metal_lens_distortion_parameters lens, const float2 ideal) -> Optional<float2> { return {applied(lens, ideal), metal::length_squared(ideal) <= lens.fold}; }

[[gnu::flatten]] static inline auto ideal(const rasm_metal_lens_distortion_parameters lens, const float2 distorted) -> Optional<float2> {
    const float reach = metal::length(distorted);
    const float edge = metal::sqrt(lens.fold);
    const bool folded = metal::isfinite(lens.fold);
    const auto excess = [&](const float radius) -> float2 {
        const float squared = radius * radius;
        const auto [scale, slope] = radial(lens, squared);
        return float2(radius * scale - reach, scale + 2.0F * squared * slope);
    };
    const auto widened = [&](const auto& self, const float high, const uint left) -> float2 {
        const float below = excess(high).x;
        return left > 0U && below < 0.0F ? self(self, high * 2.6F, left - 1U) : float2(high, below);
    };
    const auto unbent = [&](const auto& self, const float radius, const float2 bracket, const uint left) -> float {
        const auto [value, rate] = excess(radius);
        const float2 narrowed = metal::select(bracket, float2(radius), bool2(value < 0.0F, value > 0.0F));
        const float newton = radius - value / rate;
        const float next = newton > narrowed.x && newton < narrowed.y ? newton : 0.5F * (narrowed.x + narrowed.y);
        return value == 0.0F ? radius : left == 0U || metal::abs(next - radius) <= FLT_EPSILON * radius ? next : self(self, next, narrowed, left - 1U);
    };
    const auto [high, below] = widened(widened, folded ? edge : metal::max(2.0F * reach, FLT_MIN), folded ? 0U : 50U);
    const bool bent = reach == 0.0F || !(below < 0.0F);
    const float2 seed = reach > 0.0F ? distorted * ((bent ? unbent(unbent, metal::min(reach, high), float2(0.0F, high), 63U) : 0.0F) / reach) : distorted;
    const float tolerance = 8.0F * FLT_EPSILON * metal::max(1.0F, reach);
    const auto solved = [&](const auto& self, const float2 guess, const uint left) -> float3 {
        const float squared = metal::length_squared(guess);
        const auto [scale, slope] = radial(lens, squared);
        const float rise = 2.0F * slope;
        const float2 diagonal = scale + rise * guess * guess + float2(2.0F, 6.0F) * lens.p1 * guess.y + float2(6.0F, 2.0F) * lens.p2 * guess.x;
        const float mixed = rise * guess.x * guess.y + 2.0F * lens.p1 * guess.x + 2.0F * lens.p2 * guess.y;
        const float determinant = diagonal.x * diagonal.y - mixed * mixed;
        const float2 residual = applied(lens, guess) - distorted;
        const float error = metal::length(residual);
        return !(error > tolerance) || left == 0U || determinant == 0.0F || !metal::isfinite(determinant)
                   ? float3(guess, error)
                   : self(self, guess - (diagonal.yx * residual - mixed * residual.yx) * (1.0F / determinant), left - 1U);
    };
    const bool centered = metal::all(float2(lens.p1, lens.p2) == 0.0F);
    const float3 end = centered ? float3(seed, 0.0F) : solved(solved, bent ? seed : distorted * metal::min(1.0F, edge / reach), 32U);
    return {end.xy, centered ? bent : end.z <= tolerance && metal::length_squared(end.xy) <= lens.fold};
}
#endif
