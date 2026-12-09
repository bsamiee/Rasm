#pragma once

#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct LensDistortionParameters {
    float K1;
    float K2;
    float P1;
    float P2;
    float K3;
    float Fold;
} LensDistortionParameters;

#ifdef __METAL_VERSION__
// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto radial(const LensDistortionParameters lens, const float squared) -> float { return 1.0F + squared * (lens.K1 + squared * (lens.K2 + squared * lens.K3)); }

inline auto radial_slope(const LensDistortionParameters lens, const float squared) -> float { return lens.K1 + squared * (2.0F * lens.K2 + squared * 3.0F * lens.K3); }

inline auto applied(const LensDistortionParameters lens, const float2 point) -> float2 {
    const float squared = metal::length_squared(point);
    const float scale = radial(lens, squared);
    return float2(point.x * scale + 2.0F * lens.P1 * point.x * point.y + lens.P2 * (squared + 2.0F * point.x * point.x),
                  point.y * scale + lens.P1 * (squared + 2.0F * point.y * point.y) + 2.0F * lens.P2 * point.x * point.y);
}

inline auto distorted(const LensDistortionParameters lens, const float2 ideal) -> Optional<float2> { return {applied(lens, ideal), metal::length_squared(ideal) <= lens.Fold}; }

inline auto excess(const LensDistortionParameters lens, const float radius, const float reach) -> float { return radius * radial(lens, radius * radius) - reach; }

inline auto unbent(const LensDistortionParameters lens, const float reach) -> Optional<float> {
    if (reach == 0.0F) {
        return {0.0F, true};
    }
    const bool folded = metal::isfinite(lens.Fold);
    float high = folded ? metal::sqrt(lens.Fold) : metal::max(2.0F * reach, FLT_MIN);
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

inline auto ideal(const LensDistortionParameters lens, const float2 distorted) -> Optional<float2> {
    const float reach = metal::length(distorted);
    const Optional<float> radius = unbent(lens, reach);
    const float2 seed = reach > 0.0F ? distorted * (radius.Value / reach) : distorted;
    if (lens.P1 == 0.0F && lens.P2 == 0.0F) {
        return {seed, radius.HasValue};
    }
    const float tolerance = 8.0F * FLT_EPSILON * metal::max(1.0F, reach);
    float2 guess = radius.HasValue ? seed : distorted * metal::min(1.0F, metal::sqrt(lens.Fold) / reach);
    float2 residual = applied(lens, guess) - distorted;
    float error = metal::length(residual);
    for (int step = 0; step < 32 && error > tolerance; ++step) {
        const float squared = metal::length_squared(guess);
        const float scale = radial(lens, squared);
        const float rise = 2.0F * radial_slope(lens, squared);
        const float mixed = rise * guess.x * guess.y + 2.0F * lens.P1 * guess.x + 2.0F * lens.P2 * guess.y;
        const metal::float2x2 jacobian = metal::float2x2(float2(scale + rise * guess.x * guess.x + 2.0F * lens.P1 * guess.y + 6.0F * lens.P2 * guess.x, mixed),
                                                         float2(mixed, scale + rise * guess.y * guess.y + 6.0F * lens.P1 * guess.y + 2.0F * lens.P2 * guess.x));
        guess -= (metal::float2x2(float2(jacobian[1][1], -jacobian[0][1]), float2(-jacobian[1][0], jacobian[0][0])) / metal::determinant(jacobian)) * residual;
        residual = applied(lens, guess) - distorted;
        error = metal::length(residual);
    }
    return {guess, error <= tolerance && metal::length_squared(guess) <= lens.Fold};
}
#endif
