#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct LensDistortionTerms {
    float K1;
    float K2;
    float P1;
    float P2;
    float K3;
    float Fold;
} LensDistortionTerms;

#ifdef __METAL_VERSION__
template <typename T>
struct Optional {
    T Value;
    bool HasValue;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto radial(const LensDistortionTerms lens, const float squared) -> float { return 1.0f + squared * (lens.K1 + squared * (lens.K2 + squared * lens.K3)); }

inline auto radial_slope(const LensDistortionTerms lens, const float squared) -> float { return lens.K1 + squared * (2.0f * lens.K2 + squared * 3.0f * lens.K3); }

inline auto applied(const LensDistortionTerms lens, const float2 point) -> float2 {
    const float squared = metal::length_squared(point);
    const float scale = radial(lens, squared);
    return float2(point.x * scale + 2.0f * lens.P1 * point.x * point.y + lens.P2 * (squared + 2.0f * point.x * point.x),
                  point.y * scale + lens.P1 * (squared + 2.0f * point.y * point.y) + 2.0f * lens.P2 * point.x * point.y);
}

inline auto distorted(const LensDistortionTerms lens, const float2 ideal) -> Optional<float2> { return {applied(lens, ideal), metal::length_squared(ideal) <= lens.Fold}; }

inline auto excess(const LensDistortionTerms lens, const float radius, const float reach) -> float { return radius * radial(lens, radius * radius) - reach; }

inline auto unbent(const LensDistortionTerms lens, const float reach) -> Optional<float> {
    const bool folded = metal::isfinite(lens.Fold);
    float high = folded ? metal::sqrt(lens.Fold) : metal::max(2.0f * reach, FLT_MIN);
    for (int expansion = 0; !folded && expansion < 50 && excess(lens, high, reach) < 0.0f; ++expansion) {
        high *= 2.6f;
    }
    if (reach == 0.0f || excess(lens, high, reach) < 0.0f) {
        return {0.0f, reach == 0.0f};
    }
    float low = 0.0f;
    float radius = metal::min(reach, high);
    for (int step = 0; step < 64; ++step) {
        const float value = excess(lens, radius, reach);
        low = value < 0.0f ? radius : low;
        high = value > 0.0f ? radius : high;
        const float squared = radius * radius;
        const float newton = radius - value / (radial(lens, squared) + 2.0f * squared * radial_slope(lens, squared));
        const float next = newton > low && newton < high ? newton : 0.5f * (low + high);
        const bool settled = value == 0.0f || metal::abs(next - radius) <= FLT_EPSILON * radius;
        radius = value == 0.0f ? radius : next;
        if (settled) {
            break;
        }
    }
    return {radius, true};
}

inline auto ideal(const LensDistortionTerms lens, const float2 distorted) -> Optional<float2> {
    const float reach = metal::length(distorted);
    const Optional<float> radius = unbent(lens, reach);
    const float2 seed = reach > 0.0f ? distorted * (radius.Value / reach) : distorted;
    if (!radius.HasValue || (lens.P1 == 0.0f && lens.P2 == 0.0f)) {
        return {seed, radius.HasValue};
    }
    const float tolerance = 8.0f * FLT_EPSILON * metal::max(1.0f, reach);
    float2 guess = seed;
    for (int step = 0; step < 32 && metal::length(applied(lens, guess) - distorted) > tolerance; ++step) {
        const float squared = metal::length_squared(guess);
        const float scale = radial(lens, squared);
        const float rise = 2.0f * radial_slope(lens, squared);
        const float mixed = rise * guess.x * guess.y + 2.0f * lens.P1 * guess.x + 2.0f * lens.P2 * guess.y;
        const metal::float2x2 jacobian = metal::float2x2(float2(scale + rise * guess.x * guess.x + 2.0f * lens.P1 * guess.y + 6.0f * lens.P2 * guess.x, mixed),
                                                         float2(mixed, scale + rise * guess.y * guess.y + 6.0f * lens.P1 * guess.y + 2.0f * lens.P2 * guess.x));
        guess -= (metal::float2x2(float2(jacobian[1][1], -jacobian[0][1]), float2(-jacobian[1][0], jacobian[0][0])) / metal::determinant(jacobian)) * (applied(lens, guess) - distorted);
    }
    return {guess, metal::length(applied(lens, guess) - distorted) <= tolerance && metal::length_squared(guess) <= lens.Fold};
}
#endif
