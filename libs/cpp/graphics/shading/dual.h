#pragma once

#include "primitives.h"

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

template <int N>
struct Dual {
    float value;
    metal::vec<float, N> slope;
    metal::matrix<float, N, N> curvature;
    float variance;
    float slope_variance;

    Dual(const float level = 0.0F, const metal::vec<float, N> rate = 0.0F, const metal::matrix<float, N, N> bend = metal::matrix<float, N, N>(0.0F), const float lost = 0.0F, const float lost_slope = 0.0F)
        : value(level), slope(rate), curvature(bend), variance(lost), slope_variance(lost_slope) {}

    static auto variable(const float level, const int axis) -> Dual {
        metal::vec<float, N> rate = 0.0F;
        rate[axis] = 1.0F;
        return {level, rate};
    }

    static auto outer(const metal::vec<float, N> a, const metal::vec<float, N> b) -> metal::matrix<float, N, N> { return outer(a, b, metal::make_integer_sequence<int, N>{}); }

    template <int... Axis>
    static auto outer(const metal::vec<float, N> a, const metal::vec<float, N> b, metal::integer_sequence<int, Axis...>) -> metal::matrix<float, N, N> {
#pragma METAL fp math_mode(fast)
        return metal::matrix<float, N, N>((a * b[Axis])...);
    }

    auto mapped(const float level, const float rate, const float bend = 0.0F) const -> Dual {
#pragma METAL fp math_mode(fast)
        return {level, slope * rate, curvature * rate + outer(slope, slope * bend), variance * (rate * rate), slope_variance * (rate * rate)};
    }

    friend auto operator-(const Dual a) -> Dual { return a.mapped(-a.value, -1.0F); }

    friend auto operator+(const Dual a, const Dual b) -> Dual {
#pragma METAL fp math_mode(fast)
        return {a.value + b.value, a.slope + b.slope, a.curvature + b.curvature, a.variance + b.variance, a.slope_variance + b.slope_variance};
    }

    friend auto operator-(const Dual a, const Dual b) -> Dual { return a + -b; }

    friend auto operator*(const Dual a, const Dual b) -> Dual {
#pragma METAL fp math_mode(fast)
        const float2 squared(a.value * a.value, b.value * b.value);
        return {a.value * b.value,
            a.slope * b.value + b.slope * a.value,
            a.curvature * b.value + b.curvature * a.value + outer(a.slope, b.slope) + outer(b.slope, a.slope),
            a.variance * squared.y + b.variance * (squared.x + a.variance),
            a.slope_variance * squared.y + b.slope_variance * squared.x};
    }

    friend auto operator/(const Dual a, const Dual b) -> Dual {
        const float inverse = 1.0F / b.value;
        return a * b.mapped(inverse, -inverse * inverse, 2.0F * inverse * inverse * inverse);
    }

    friend auto mix(const Dual a, const Dual b, const Dual t) -> Dual { return a + t * (b - a); }

    friend auto select(const Dual a, const Dual b, const bool second) -> Dual { return second ? b : a; }

    friend auto max(const Dual a, const Dual b) -> Dual { return select(a, b, b.value > a.value); }

    friend auto min(const Dual a, const Dual b) -> Dual { return select(a, b, b.value < a.value); }

    friend auto abs(const Dual a) -> Dual { return a.mapped(metal::abs(a.value), metal::copysign(1.0F, a.value)); }

    friend auto sqrt(const Dual a) -> Dual {
        const float root = metal::sqrt(a.value);
        const float rate = safe_div(0.5F, root);
        return a.mapped(root, rate, -safe_div(rate, 2.0F * a.value));
    }

    friend auto exp(const Dual a) -> Dual {
        const float level = metal::exp(a.value);
        return a.mapped(level, level, level);
    }

    friend auto saturate(const Dual a) -> Dual { return min(max(a, 0.0F), 1.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int N>
static inline auto length(const Dual<N> a, const Dual<N> b) -> Dual<N> {
    return sqrt(a * a + b * b);
}

template <int N>
static inline auto coverage(const Dual<N> distance, const float blend = 0.0F) -> Dual<N> {
    const float width = metal::max(metal::length(float2(blend, metal::length(distance.slope))), FLT_MIN);
    const float t = metal::saturate(0.5F - distance.value / width);
    return distance.mapped(t * t * (3.0F - 2.0F * t), -6.0F * t * (1.0F - t) / width, (6.0F - 12.0F * t) * float(t > 0.0F && t < 1.0F) / (width * width));
}

static inline auto along(const Dual<3> field, const float3 dx, const float3 dy) -> Dual<2> {
    const metal::float2x3 steps(dx, dy);
    return {field.value, field.slope * steps, metal::transpose(steps) * field.curvature * steps, field.variance, field.slope_variance * 0.5F * (metal::length_squared(dx) + metal::length_squared(dy))};
}

#endif
