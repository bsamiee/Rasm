#pragma once

#ifdef __METAL_VERSION__
#include "metal/shaders/shared/shader_types.h"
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

#ifdef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto radial(const rasm_metal_lens_distortion_parameters lens, const float squared) -> float { return 1.0F + squared * (lens.k1 + squared * (lens.k2 + squared * lens.k3)); }

inline auto radial_slope(const rasm_metal_lens_distortion_parameters lens, const float squared) -> float { return lens.k1 + squared * (2.0F * lens.k2 + squared * 3.0F * lens.k3); }

inline auto applied(const rasm_metal_lens_distortion_parameters lens, const float2 point) -> float2 {
    const float squared = metal::length_squared(point);
    const float scale = radial(lens, squared);
    return float2(point.x * scale + 2.0F * lens.p1 * point.x * point.y + lens.p2 * (squared + 2.0F * point.x * point.x),
                  point.y * scale + lens.p1 * (squared + 2.0F * point.y * point.y) + 2.0F * lens.p2 * point.x * point.y);
}

inline auto distorted(const rasm_metal_lens_distortion_parameters lens, const float2 ideal) -> Optional<float2> { return {applied(lens, ideal), metal::length_squared(ideal) <= lens.fold}; }

inline auto excess(const rasm_metal_lens_distortion_parameters lens, const float radius, const float reach) -> float { return radius * radial(lens, radius * radius) - reach; }

inline auto unbent(const rasm_metal_lens_distortion_parameters lens, const float reach) -> Optional<float> {
    if (reach == 0.0F) {
        return {0.0F, true};
    }
    const bool folded = metal::isfinite(lens.fold);
    float high = folded ? metal::sqrt(lens.fold) : metal::max(2.0F * reach, FLT_MIN);
    for (int expansion = 0; !folded && expansion < 50 && excess(lens, high, reach) < 0.0F; ++expansion) {
        high *= 2.6F;
    }
    if (excess(lens, high, reach) < 0.0F) {
        return {0.0F, false};
    }
    float low = 0.0F;
    float radius = metal::min(reach, high);
    for (int step = 0; step < 64; ++step) {
        const float value = excess(lens, radius, reach);
        if (value == 0.0F) {
            break;
        }
        low = value < 0.0F ? radius : low;
        high = value > 0.0F ? radius : high;
        const float squared = radius * radius;
        const float newton = radius - value / (radial(lens, squared) + 2.0F * squared * radial_slope(lens, squared));
        const float next = newton > low && newton < high ? newton : 0.5F * (low + high);
        const bool settled = metal::abs(next - radius) <= FLT_EPSILON * radius;
        radius = next;
        if (settled) {
            break;
        }
    }
    return {radius, true};
}

inline auto ideal(const rasm_metal_lens_distortion_parameters lens, const float2 distorted) -> Optional<float2> {
    const float reach = metal::length(distorted);
    const Optional<float> radius = unbent(lens, reach);
    const float2 seed = reach > 0.0F ? distorted * (radius.value / reach) : distorted;
    if (lens.p1 == 0.0F && lens.p2 == 0.0F) {
        return {seed, radius.has_value};
    }
    const float tolerance = 8.0F * FLT_EPSILON * metal::max(1.0F, reach);
    float2 guess = radius.has_value ? seed : distorted * metal::min(1.0F, metal::sqrt(lens.fold) / reach);
    float2 residual = applied(lens, guess) - distorted;
    float error = metal::length(residual);
    for (int step = 0; step < 32 && error > tolerance; ++step) {
        const float squared = metal::length_squared(guess);
        const float scale = radial(lens, squared);
        const float rise = 2.0F * radial_slope(lens, squared);
        const float mixed = rise * guess.x * guess.y + 2.0F * lens.p1 * guess.x + 2.0F * lens.p2 * guess.y;
        const metal::float2x2 jacobian = metal::float2x2(float2(scale + rise * guess.x * guess.x + 2.0F * lens.p1 * guess.y + 6.0F * lens.p2 * guess.x, mixed),
                                                         float2(mixed, scale + rise * guess.y * guess.y + 6.0F * lens.p1 * guess.y + 2.0F * lens.p2 * guess.x));
        const float determinant = metal::determinant(jacobian);
        if (determinant == 0.0F || !metal::isfinite(determinant)) {
            return {guess, false};
        }
        guess -= (metal::float2x2(float2(jacobian[1][1], -jacobian[0][1]), float2(-jacobian[1][0], jacobian[0][0])) / determinant) * residual;
        residual = applied(lens, guess) - distorted;
        error = metal::length(residual);
    }
    return {guess, error <= tolerance && metal::length_squared(guess) <= lens.fold};
}
#endif
