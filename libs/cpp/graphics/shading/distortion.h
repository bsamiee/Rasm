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
    const auto unrolled = [&] {
        const float angle = metal::any(offset != 0.0F) ? metal::precise::atan2(-offset.x, offset.y) : 0.0F;
        return float2(0.5F + angle / math_tau, 2.0F * metal::length(offset)) * extent;
    };
    const auto rolled = [&] {
        const float phase = 2.0F * coordinate_remainder(at.x, extent.x) / extent.x;
        return center + float2(metal::sinpi(phase), -metal::cospi(phase)) * side * at.y / (2.0F * extent.y);
    };
    return inverse ? unrolled() : rolled();
}

template <typename Sample>
[[gnu::always_inline]] static inline auto polar_sample(const float2 position, const float width, const float feather, const Sample sample) -> float4 {
    const float band = metal::saturate(feather);
    const float span = width / (1.0F + band);
    const float turn = coordinate_remainder(position.x, width);
    const float across = turn < 0.0F ? turn + width : turn;
    const bool left = across < 0.5F * width;
    const float x = metal::fma(across - 0.5F * width, span / width, 0.5F * width);
    const float4 color = float4(sample(float2(x, position.y)));
    const float offset = left ? across : width - across;
    const float overlap = width * band * 0.5F;
    const auto joined = [&] {
        const float4 other = float4(sample(float2(x + (left ? span : -span), position.y)));
        return metal::mix(other, color, metal::smoothstep(-overlap, overlap, offset));
    };
    return offset < overlap ? joined() : color;
}

static inline auto brushed(const float2 point, const float2 center, const float2 travel, const float radius, const float pressure, const float turn, const float falloff) -> float2 {
    const float2 radial = point - center;
    const auto warped = [&] {
        const float inside = metal::max(1.0F - metal::length_squared(radial / radius), 0.0F);
        const float weight = inside > 0.0F ? metal::powr(inside, falloff) : 0.0F;
        const float2 transformed = rotation(-turn * weight) * radial * metal::exp2(metal::clamp(pressure * weight, -16.0F, 16.0F));
        return weight > 0.0F ? metal::fma(-travel, float2(weight), point + (transformed - radial)) : point;
    };
    return radius > 0.0F ? warped() : point;
}

// --- [LENSES]

struct Lens_mapping {
    float2 point;
    float2 diagonal;
    float mixed;
};

static inline auto lens_mapping(const metal_lens_distortion_parameters lens, const float2 point, const float squared) -> Lens_mapping {
    const float2 tangential(lens.p2, lens.p1);
    const float2 cubic(lens.k3, 3.0F * lens.k3);
    const float2 quadratic(lens.k2, 2.0F * lens.k2);
    const float2 radial = metal::fma(metal::fma(cubic, float2(squared), quadratic), float2(squared), float2(lens.k1));
    const float scale = metal::fma(radial.x, squared, 1.0F + 2.0F * metal::dot(point, tangential));
    return {
        metal::fma(point, float2(scale), squared * tangential), scale + point * (2.0F * radial.y * point + 4.0F * tangential), 2.0F * (radial.y * point.x * point.y + metal::dot(point, tangential.yx))
    };
}

static inline auto distorted(const metal_lens_distortion_parameters lens, const float2 point) -> float2 {
#pragma METAL fp math_mode(safe)
    const float squared = metal::length_squared(point);
    const float2 mapped = lens_mapping(lens, point, squared).point;
    return present(mapped, squared <= lens.fold && present(mapped));
}

static inline auto undistorted(const metal_lens_distortion_parameters lens, const float2 point) -> float2 {
#pragma METAL fp math_mode(safe)
    const float reach = metal::precise::length(point);
    const float tolerance = 2.0F * FLT_EPSILON * metal::max(1.0F, reach);
    const auto reachable = [&] {
        const float radius = metal::sqrt(lens.fold);
        return reach <= lens_mapping(lens, float2(radius, 0.0F), lens.fold).point.x + tolerance;
    };

    struct Inverse {
        float2 guess;
        float2 step;
        float error;
    };

    const auto evaluate = [&](const float2 guess) {
        const float squared = metal::length_squared(guess);
        const Lens_mapping mapping = lens_mapping(lens, guess, squared);
        const float2 residual = mapping.point - point;
        const float determinant = metal::fma(mapping.diagonal.x, mapping.diagonal.y, -mapping.mixed * mapping.mixed);
        const auto regular = [&] {
            const float2 step = (mapping.diagonal.yx * residual - mapping.mixed * residual.yx) / determinant;
            return Inverse{guess, step, metal::precise::length(residual)};
        };
        return squared <= lens.fold && mapping.diagonal.x > 0.0F && determinant > 0.0F ? regular() : Inverse{guess, float2(0.0F), INFINITY};
    };
    const auto solve = [&] {
        const Inverse origin{float2(0.0F), -point, reach};
        const float squared = metal::length_squared(point);
        const float ratio = squared > lens.fold ? metal::sqrt(lens.fold / squared) * (1.0F - FLT_EPSILON) : 1.0F;
        const Inverse initial = evaluate(point * ratio);
        const auto descend = [&](const uint, const Inverse held) {
            const auto trial = [&](const uint index, const Inverse) { return evaluate(metal::fma(-held.step, float2(metal::ldexp(1.0F, -int(index))), held.guess)); };
            const Inverse candidate = fold(0U, uint(FLT_MANT_DIG), 1U, held, trial, [&](const Inverse next) { return !(next.error < held.error); });
            return candidate.error < held.error ? candidate : Inverse{held.guess, float2(0.0F), held.error};
        };
        const Inverse solved = fold(0U, 2U * FLT_MANT_DIG, 1U, initial.error < origin.error ? initial : origin, descend, [&](const Inverse held) {
            return held.error > tolerance && metal::any(held.step != 0.0F) && present(held.step);
        });
        return present(solved.guess, solved.error <= tolerance);
    };
    const bool radial_limit = lens.p1 == 0.0F && lens.p2 == 0.0F && metal::isfinite(lens.fold);
    return metal::isfinite(reach) && (!radial_limit || reachable()) ? solve() : float2(NAN);
}
#endif
