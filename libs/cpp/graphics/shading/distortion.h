#pragma once

#ifdef __METAL_VERSION__
#include "noise.h"
#include "primitives.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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
    constexpr float most_stops = 16.0F;
    const float2 radial = point - center;
    const float inside = radius > 0.0F ? metal::max(1.0F - metal::length_squared(radial / radius), 0.0F) : 0.0F;
    const auto warped = [&] {
        const float weight = metal::powr(inside, falloff);
        const float2 moved = rotation(-turn * weight) * radial * metal::exp2(metal::clamp(pressure * weight, -most_stops, most_stops));
        return metal::fma(-travel, float2(weight), point + (moved - radial));
    };
    return inside > 0.0F ? warped() : point;
}

// --- [LENSES]

template <typename Number>
static inline auto lens_mapped(const metal_lens_distortion_parameters lens, const Number x, const Number y) -> metal::array<Number, 2> {
    const Number squared = x * x + y * y;
    const Number scale = 1.0F + squared * (lens.k1 + squared * (lens.k2 + squared * lens.k3)) + 2.0F * (x * lens.p2 + y * lens.p1);
    return {{x * scale + squared * lens.p2, y * scale + squared * lens.p1}};
}

static inline auto distorted(const metal_lens_distortion_parameters lens, const float2 point) -> float2 {
#pragma METAL fp math_mode(safe)
    const auto mapped = lens_mapped(lens, point.x, point.y);
    const float2 onto(mapped[0], mapped[1]);
    return present(onto, metal::length_squared(point) <= lens.fold && present(onto));
}

static inline auto undistorted(const metal_lens_distortion_parameters lens, const float2 point) -> float2 {
#pragma METAL fp math_mode(safe)
    constexpr uint halvings = uint(FLT_MANT_DIG);
    const float reach = metal::precise::length(point);
    const float tolerance = 2.0F * FLT_EPSILON * metal::max(1.0F, reach);
    const bool radial = lens.p1 == 0.0F && lens.p2 == 0.0F && metal::isfinite(lens.fold);
    const auto reachable = [&] { return reach <= lens_mapped(lens, metal::sqrt(lens.fold), 0.0F)[0] + tolerance; };

    struct Inverse {
        float2 guess;
        float2 step;
        float error;
    };

    const auto evaluate = [&](const float2 guess) {
        const auto at = placed(guess).at;
        const auto mapped = lens_mapped(lens, at[0], at[1]);
        const float2 across = mapped[0].slope;
        const float2 down = mapped[1].slope;
        const float2 residual = float2(mapped[0].value, mapped[1].value) - point;
        const float determinant = across.x * down.y - across.y * down.x;
        const bool regular = metal::length_squared(guess) <= lens.fold && across.x > 0.0F && determinant > 0.0F;
        const float2 step = float2(down.y * residual.x - across.y * residual.y, across.x * residual.y - down.x * residual.x) / determinant;
        return regular ? Inverse{guess, step, metal::precise::length(residual)} : Inverse{guess, float2(0.0F), INFINITY};
    };
    const auto descended = [&](const uint, const Inverse held) {
        const auto trial = [&](const uint index, const Inverse) { return evaluate(metal::fma(-held.step, float2(metal::ldexp(1.0F, -int(index))), held.guess)); };
        const Inverse found = fold(Steps<halvings>(), held, trial, [&](const Inverse next) { return !(next.error < held.error); });
        return found.error < held.error ? found : Inverse{held.guess, float2(0.0F), held.error};
    };
    const auto solved = [&] {
        const float squared = metal::length_squared(point);
        const Inverse origin{float2(0.0F), -point, reach};
        const Inverse nearest = evaluate(squared > lens.fold ? point * (metal::sqrt(lens.fold / squared) * (1.0F - FLT_EPSILON)) : point);
        const auto unsettled = [&](const Inverse held) { return held.error > tolerance && metal::any(held.step != 0.0F) && present(held.step); };
        const Inverse found = fold(Steps<2U * halvings>(), nearest.error < origin.error ? nearest : origin, descended, unsettled);
        return present(found.guess, found.error <= tolerance);
    };
    return metal::isfinite(reach) && (!radial || reachable()) ? solved() : float2(NAN);
}
#endif
