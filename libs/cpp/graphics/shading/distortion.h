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

#ifdef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto radial(const rasm_metal_lens_distortion_parameters lens, const float squared) -> float2 {
    const float2 inner = metal::fma(metal::fma(float2(lens.k3, 3.0F * lens.k3), float2(squared), float2(lens.k2, 2.0F * lens.k2)), float2(squared), float2(lens.k1));
    return float2(metal::fma(inner.x, squared, 1.0F), inner.y);
}

static inline auto distorted(const rasm_metal_lens_distortion_parameters lens, const float2 point) -> Optional<float2> {
    const float squared = metal::length_squared(point);
    const float2 tangential = float2(lens.p2, lens.p1);
    return {point * (radial(lens, squared).x + 2.0F * metal::dot(point, tangential)) + squared * tangential, squared <= lens.fold};
}

[[gnu::flatten]] static inline auto undistorted(const rasm_metal_lens_distortion_parameters lens, const float2 point) -> Optional<float2> {
    const float2 tangential = float2(lens.p2, lens.p1);
    const float reach = metal::fast::length(point);
    const float edge = metal::sqrt(lens.fold);
    const bool unfolded = !(edge * radial(lens, lens.fold).x < reach);
    const auto unbent = [&](const auto& self, const float radius, const float2 bracket, const uint left) -> float {
        const float squared = radius * radius;
        const auto [scale, slope] = radial(lens, squared);
        const float excess = radius * scale - reach;
        const float2 narrowed = metal::select(bracket, float2(radius), bool2(excess < 0.0F, excess > 0.0F));
        const float high = metal::min(narrowed.y, 2.6F * radius);
        const float newton = radius - excess / (scale + 2.0F * squared * slope);
        const float next = newton >= narrowed.x && newton <= high ? newton : 0.5F * (narrowed.x + high);
        return left > 0U && metal::abs(next - radius) > FLT_EPSILON * radius ? self(self, next, narrowed, left - 1U) : next;
    };
    const auto solved = [&](const auto& self, const float2 guess, const uint left) -> float3 {
        const float squared = metal::length_squared(guess);
        const auto [scale, slope] = radial(lens, squared);
        const float2 residual = distorted(lens, guess).value - point;
        const float2 diagonal = scale + 2.0F * metal::dot(guess, tangential) + guess * (2.0F * slope * guess + 4.0F * tangential);
        const float mixed = 2.0F * (slope * guess.x * guess.y + metal::dot(guess, tangential.yx));
        const float2 next = guess - (diagonal.yx * residual - mixed * residual.yx) * (1.0F / (diagonal.x * diagonal.y - mixed * mixed));
        const float error = metal::fast::length(residual);
        return error > 8.0F * FLT_EPSILON * metal::max(1.0F, reach) && left > 0U && metal::all(metal::isfinite(next)) ? self(self, next, left - 1U) : float3(guess, error);
    };
    const float start = metal::min(reach, edge);
    const float2 seed = point * safe_div(unfolded ? unbent(unbent, start, float2(0.0F, edge), 63U) : start, reach, 1.0F);
    const bool centered = metal::all(tangential == 0.0F);
    const float3 end = centered ? float3(seed, 0.0F) : solved(solved, seed, 32U);
    return {end.xy, centered ? unfolded : end.z <= 8.0F * FLT_EPSILON * metal::max(1.0F, reach) && metal::length_squared(end.xy) <= lens.fold};
}
#endif
