#pragma once

#ifdef __METAL_VERSION__
#include "primitives.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct metal_lens_distortion_parameters {
    float k1;
    float k2;
    float p1;
    float p2;
    float k3;
    float fold;
} metal_lens_distortion_parameters;

static_assert(sizeof(metal_lens_distortion_parameters) == 24U && alignof(metal_lens_distortion_parameters) == 4U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto radial(const metal_lens_distortion_parameters lens, const float squared) -> float2 {
    const float2 inner = metal::fma(metal::fma(float2(lens.k3, 3.0F * lens.k3), float2(squared), float2(lens.k2, 2.0F * lens.k2)), float2(squared), float2(lens.k1));
    return float2(metal::fma(inner.x, squared, 1.0F), inner.y);
}

static inline auto tangential_of(const metal_lens_distortion_parameters lens) -> float2 { return float2(lens.p2, lens.p1); }

static inline auto bent(const float2 tangential, const float2 point, const float squared, const float scale) -> float2 {
    return point * (scale + 2.0F * metal::dot(point, tangential)) + squared * tangential;
}

static inline auto distorted(const metal_lens_distortion_parameters lens, const float2 point) -> float2 {
    const float squared = metal::length_squared(point);
    return present(bent(tangential_of(lens), point, squared, radial(lens, squared).x), squared <= lens.fold);
}

[[gnu::flatten]] static inline auto undistorted(const metal_lens_distortion_parameters lens, const float2 point) -> float2 {
#pragma METAL fp math_mode(safe)
    const float2 tangential = tangential_of(lens);
    const float reach = metal::precise::length(point);
    const float tolerance = 8.0F * FLT_EPSILON * metal::max(1.0F, reach);
    const auto radial_error = [&](const float radius) -> float2 {
        const float squared = radius * radius;
        const auto [scale, slope] = radial(lens, squared);
        return float2(radius * scale - reach, scale + 2.0F * squared * slope);
    };
    const auto bracketed = [&](const auto& self, const float high, const uint left) -> float2 {
        const float excess = radial_error(high).x;
        return left > 0U && excess < 0.0F ? self(self, high * 2.0F, left - 1U) : float2(high, excess);
    };
    const auto unbent = [&](const auto& self, const float radius, const float2 bracket, const uint left) -> float {
        const auto [excess, rate] = radial_error(radius);
        const float2 narrowed = metal::select(bracket, float2(radius), bool2(excess < 0.0F, excess > 0.0F));
        const float middle = metal::mix(narrowed.x, narrowed.y, 0.5F);
        const float newton = rate > 0.0F ? radius - excess / rate : middle;
        const float next = newton >= narrowed.x && newton <= narrowed.y ? newton : middle;
        return excess == 0.0F ? radius : left > 0U && metal::abs(next - radius) > FLT_EPSILON * radius ? self(self, next, narrowed, left - 1U) : next;
    };
    const auto solved = [&](const auto& self, const float2 guess, const uint left) -> float3 {
        const float squared = metal::length_squared(guess);
        const auto [scale, slope] = radial(lens, squared);
        const float2 residual = bent(tangential, guess, squared, scale) - point;
        const float2 diagonal = scale + 2.0F * metal::dot(guess, tangential) + guess * (2.0F * slope * guess + 4.0F * tangential);
        const float mixed = 2.0F * (slope * guess.x * guess.y + metal::dot(guess, tangential.yx));
        const float determinant = metal::fma(diagonal.x, diagonal.y, -mixed * mixed);
        const float2 next = determinant != 0.0F ? guess - (diagonal.yx * residual - mixed * residual.yx) / determinant : guess;
        const float error = metal::precise::length(residual);
        return error > tolerance && left > 0U && metal::any(next != guess) && metal::all(metal::isfinite(next)) ? self(self, next, left - 1U) : float3(guess, error);
    };
    const bool bounded = metal::isfinite(lens.fold);
    const float upper = bounded ? metal::precise::sqrt(lens.fold) : metal::max(reach, FLT_MIN);
    const auto [high, excess] = bracketed(bracketed, upper, bounded ? 0U : 63U);
    const bool unfolded = metal::isfinite(reach) && excess >= 0.0F;
    const float start = metal::min(reach, high);
    const float radius = unfolded ? unbent(unbent, start, float2(0.0F, high), 63U) : start;
    const float2 seed = point * safe_div(radius, reach, 1.0F);
    return metal::all(tangential == 0.0F) ? present(seed, unfolded && metal::abs(radial_error(radius).x) <= tolerance) : [&] {
        const float3 end = solved(solved, seed, 32U);
        return present(end.xy, metal::isfinite(reach) && end.z <= tolerance && metal::length_squared(end.xy) <= lens.fold);
    }();
}
#endif
