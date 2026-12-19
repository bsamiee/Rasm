#pragma once

#ifdef __METAL_VERSION__
#include "noise.h"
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

// --- [FIELDS]

static inline auto turbulent(const float2 offset, const metal_noise_source_parameters source, const metal_seed_parameters seed, const float2 amount) -> float2 {
    const float4 point = float4(offset.x, -offset.y, 0.0F, 0.0F);
    const uint field = seeded(seed);
    const auto sample = [&](const uint lane) __attribute__((always_inline)) { return noise_sample(source, point, branch(field, lane)).value; };
    const float2 motion = source.basis == metal_noise_basis_code_perlin && source.perlin.fractal == metal_fractal_code_fbm ? 2.0F * float2(sample(0U), sample(2U)) - 1.0F
                                                                                                                           : float2(sample(0U) - sample(1U), sample(2U) - sample(3U));
    return metal::fma(amount, motion, offset);
}

static inline auto polar_point(const float2 at, const float2 extent, const float2 origin, const bool inverse) -> float2 {
    const float side = metal::min(extent.x, extent.y);
    const float2 center = origin * extent;
    const float2 offset = (at - center) / side;
    const float phase = 2.0F * at.x / extent.x;
    return inverse ? float2((M_PI_F + metal::precise::atan2(-offset.x, offset.y)) / math_tau, 2.0F * metal::fast::length(offset)) * extent
                   : center + float2(metal::sinpi(phase), -metal::cospi(phase)) * side * at.y / (2.0F * extent.y);
}

template <typename Sample>
[[gnu::always_inline]] static inline auto polar_sample(const float2 position, const float width, const float feather, const Sample sample) -> float4 {
    const float band = metal::saturate(feather);
    const float span = width / (1.0F + band);
    const float x = metal::fma(position.x - 0.5F * width, span / width, 0.5F * width);
    const float4 color = float4(sample(float2(x, position.y)));
    const float offset = position.x < 0.5F * width ? position.x : position.x - width;
    const float overlap = width * band * 0.5F;
    const auto joined = [&] {
        const float4 other = float4(sample(float2(x + metal::copysign(span, offset), position.y)));
        return metal::mix(other, color, metal::smoothstep(-overlap, overlap, metal::abs(offset)));
    };
    return metal::abs(offset) < overlap ? joined() : color;
}

static inline auto brushed(const float2 point, const float2 center, const float2 travel, const float radius, const float pressure, const float turn, const float falloff) -> float2 {
    const float2 radial = point - center;
    const float inside = metal::saturate(1.0F - metal::length_squared(radial / radius));
    const float weight = metal::fast::powr(inside, falloff);
    return center + rotation(-turn * weight) * radial * metal::fast::exp2(metal::clamp(pressure * weight, -16.0F, 16.0F)) - travel * weight;
}

// --- [LENSES]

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
    const auto bracketed = [&](const uint, const float2 held) {
        const float high = held.x * 2.0F;
        return float2(high, radial_error(high).x);
    };
    const auto unbent = [&](const uint, const float4 held) {
        const float radius = held.x;
        const auto [excess, rate] = radial_error(radius);
        const float2 narrowed = metal::select(held.yz, float2(radius), bool2(excess < 0.0F, excess > 0.0F));
        const float middle = metal::mix(narrowed.x, narrowed.y, 0.5F);
        const float newton = rate > 0.0F ? radius - excess / rate : middle;
        const float next = newton >= narrowed.x && newton <= narrowed.y ? newton : middle;
        const bool converged = metal::abs(excess) <= tolerance;
        return float4(converged ? radius : next, narrowed, float(!converged && metal::abs(next - radius) > FLT_EPSILON * radius));
    };

    struct Solve {
        float2 guess;
        float2 next;
        float error;
    };

    const auto solved = [&](const float2 guess) {
        const float squared = metal::length_squared(guess);
        const auto [scale, slope] = radial(lens, squared);
        const float2 residual = bent(tangential, guess, squared, scale) - point;
        const float2 diagonal = scale + 2.0F * metal::dot(guess, tangential) + guess * (2.0F * slope * guess + 4.0F * tangential);
        const float mixed = 2.0F * (slope * guess.x * guess.y + metal::dot(guess, tangential.yx));
        const float determinant = metal::fma(diagonal.x, diagonal.y, -mixed * mixed);
        const float2 next = determinant != 0.0F ? guess - (diagonal.yx * residual - mixed * residual.yx) / determinant : guess;
        return Solve{guess, next, metal::precise::length(residual)};
    };
    const bool bounded = metal::isfinite(lens.fold);
    const float upper = bounded ? metal::precise::sqrt(lens.fold) : metal::max(reach, FLT_MIN);
    const auto [high, excess] = fold(0U, bounded ? 0U : 63U, 1U, float2(upper, radial_error(upper).x), bracketed, [](const float2 held) { return held.y < 0.0F; });
    const bool unfolded = metal::isfinite(reach) && excess >= 0.0F;
    const float start = metal::min(reach, high);
    const float radius = unfolded ? fold(0U, 64U, 1U, float4(start, 0.0F, high, 1.0F), unbent, [](const float4 held) { return held.w != 0.0F; }).x : start;
    const float2 seed = point * safe_div(radius, reach, 1.0F);
    return metal::all(tangential == 0.0F) ? present(seed, unfolded && metal::abs(radial_error(radius).x) <= tolerance) : [&] {
        const Solve end = fold(
            0U,
            32U,
            1U,
            solved(seed),
            [&](const uint, const Solve held) { return solved(held.next); },
            [&](const Solve held) { return held.error > tolerance && metal::any(held.next != held.guess) && metal::all(metal::isfinite(held.next)); });
        return present(end.guess, metal::isfinite(reach) && end.error <= tolerance && metal::length_squared(end.guess) <= lens.fold);
    }();
}
#endif
