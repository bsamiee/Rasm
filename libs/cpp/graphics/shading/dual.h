#pragma once

#ifdef __METAL_VERSION__
#include "primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LANES]

template <int From, int To, typename T, typename Step>
[[gnu::always_inline]] static inline auto unrolled(const T held, const Step step) -> T {
    if constexpr (From < To) {
        return unrolled<From + 1, To>(step(From, held), step);
    } else {
        return held;
    }
}

template <typename T, typename Lane, int... Axis>
[[gnu::always_inline]] static inline auto lanes_of(const Lane lane, metal::integer_sequence<int, Axis...>) -> metal::vec<T, sizeof...(Axis)> {
    return {T(lane(Axis))...};
}

template <int L, typename T, typename Lane>
[[gnu::always_inline]] static inline auto lanes_of(const Lane lane) -> metal::vec<T, L> {
    return lanes_of<T>(lane, metal::make_integer_sequence<int, L>{});
}

template <int L>
[[gnu::always_inline]] static inline auto highest_lane(const metal::vec<float, L> held) -> int {
    return unrolled<1, L>(0, [&](const int axis, const int peak) { return held[axis] > held[peak] ? axis : peak; });
}

// --- [NUMBERS]

template <int N>
struct Dual {
    metal::vec<float, N> slope;
    metal::matrix<float, N, N> curvature;
    float value;
    float variance;
    float slope_variance;

    Dual(const float level = 0.0F,
        const metal::vec<float, N> rate = 0.0F,
        const metal::matrix<float, N, N> bend = metal::matrix<float, N, N>(0.0F),
        const float lost = 0.0F,
        const float lost_slope = 0.0F)
        : slope(rate), curvature(bend), value(level), variance(lost), slope_variance(lost_slope) {}

    static auto variable(const float level, const int axis) -> Dual {
        return {level, lanes_of<N, float>([&](const int lane) { return lane == axis; })};
    }

    static auto outer(const metal::vec<float, N> a, const metal::vec<float, N> b) -> metal::matrix<float, N, N> { return outer(a, b, metal::make_integer_sequence<int, N>{}); }

    static auto diagonal(const metal::vec<float, N> held) -> metal::matrix<float, N, N> { return diagonal(held, metal::make_integer_sequence<int, N>{}); }

    template <int... Axis>
    static auto diagonal(const metal::vec<float, N> held, metal::integer_sequence<int, Axis...>) -> metal::matrix<float, N, N> {
        return metal::matrix<float, N, N>(lanes_of<N, float>([&](const int lane) { return lane == Axis ? held[lane] : 0.0F; })...);
    }

    template <int... Axis>
    static auto outer(const metal::vec<float, N> a, const metal::vec<float, N> b, metal::integer_sequence<int, Axis...>) -> metal::matrix<float, N, N> {
#pragma METAL fp math_mode(fast)
        return metal::matrix<float, N, N>((a * b[Axis])...);
    }

    static auto rooted(const metal::vec<float, N> at, const metal::matrix<float, N, N> form) -> Dual {
        const metal::vec<float, N> pulled = form * at;
        const float root = metal::sqrt(metal::dot(at, pulled));
        const float inverse = safe_div(1.0F, root);
        const metal::vec<float, N> rate = inverse * pulled;
        return {root, rate, inverse * (form - outer(rate, rate))};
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
        const float2 energy = float2(a.value * a.value, b.value * b.value) + float2(a.variance, b.variance);
        return {
            a.value * b.value,
            a.slope * b.value + b.slope * a.value,
            a.curvature * b.value + b.curvature * a.value + outer(a.slope, b.slope) + outer(b.slope, a.slope),
            a.variance * energy.y + b.variance * a.value * a.value,
            a.slope_variance * energy.y + b.slope_variance * energy.x + a.variance * metal::length_squared(b.slope) + b.variance * metal::length_squared(a.slope)
        };
    }

    friend auto operator/(const Dual a, const Dual b) -> Dual {
        const float inverse = 1.0F / b.value;
        const float rate = metal::isfinite(inverse) ? inverse : 0.0F;
        const Dual finite = a * b.mapped(rate, -rate * rate, 2.0F * rate * rate * rate);
        return {a.value * inverse, finite.slope, finite.curvature, finite.variance, finite.slope_variance};
    }

    friend auto mix(const Dual a, const Dual b, const Dual t) -> Dual {
#pragma METAL fp math_mode(fast)
        const Dual step = Dual(b.value, b.slope, b.curvature) - Dual(a.value, a.slope, a.curvature);
        const Dual held = Dual(a.value, a.slope, a.curvature) + Dual(t.value, t.slope, t.curvature) * step;
        const float2 share = float2((1.0F - t.value) * (1.0F - t.value), t.value * t.value) + t.variance;
        const float2 lost(a.variance, b.variance);
        return {
            held.value,
            held.slope,
            held.curvature,
            metal::dot(share, lost) + t.variance * step.value * step.value,
            metal::dot(share, float2(a.slope_variance, b.slope_variance)) + t.slope_variance * (step.value * step.value + lost.x + lost.y) + t.variance * metal::length_squared(step.slope)
                + (lost.x + lost.y) * metal::length_squared(t.slope)
        };
    }

    friend auto select(const Dual a, const Dual b, const bool second) -> Dual { return second ? b : a; }

    friend auto max(const Dual a, const Dual b) -> Dual { return select(a, b, b.value > a.value); }

    friend auto min(const Dual a, const Dual b) -> Dual { return select(a, b, b.value < a.value); }

    friend auto abs(const Dual a) -> Dual { return a.mapped(metal::abs(a.value), metal::copysign(1.0F, a.value)); }

    friend auto squared(const Dual a) -> Dual {
        const Dual level = a.mapped(a.value * a.value, 2.0F * a.value, 2.0F);
        return {
            level.value + a.variance,
            level.slope,
            level.curvature,
            level.variance + 2.0F * a.variance * a.variance,
            level.slope_variance + 4.0F * a.variance * (a.slope_variance + metal::length_squared(a.slope))
        };
    }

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

template <int L, int N>
struct Dual_vector {
    metal::array<Dual<N>, L> lanes;

    auto operator[](const int axis) const -> Dual<N> { return lanes[uint(axis)]; }

    template <typename Lane, int... Axis>
    [[gnu::always_inline]] static auto made(const Lane lane, metal::integer_sequence<int, Axis...>) -> Dual_vector {
        return {{{lane(Axis)...}}};
    }

    template <typename Lane>
    [[gnu::always_inline]] static auto made(const Lane lane) -> Dual_vector {
        return made(lane, metal::make_integer_sequence<int, L>{});
    }

    static auto variables(const metal::vec<float, L> at) -> Dual_vector {
        return made([&](const int axis) { return Dual<N>::variable(at[axis], axis); });
    }

    auto value() const -> metal::vec<float, L> {
        return lanes_of<L, float>([&](const int axis) { return lanes[uint(axis)].value; });
    }

    template <int Rank>
    [[gnu::always_inline]] auto turned(const float2 heading) const -> Dual_vector {
        return unrolled<0, Rank - 1>(*this, [&](const int plane, const Dual_vector held) {
            return made([&](const int axis) {
                return axis == plane ? held[plane] * heading.x - held[plane + 1] * heading.y : axis == plane + 1 ? held[plane] * heading.y + held[plane + 1] * heading.x : held[axis];
            });
        });
    }

    friend auto operator+(const Dual_vector a, const Dual_vector b) -> Dual_vector {
        return made([&](const int axis) { return a[axis] + b[axis]; });
    }

    friend auto operator+(const Dual_vector a, const metal::vec<float, L> b) -> Dual_vector {
        return made([&](const int axis) { return a[axis] + b[axis]; });
    }

    friend auto operator-(const Dual_vector a, const metal::vec<float, L> b) -> Dual_vector { return a + -b; }

    friend auto operator*(const Dual_vector a, const Dual<N> b) -> Dual_vector {
        return made([&](const int axis) { return a[axis] * b; });
    }

    friend auto operator*(const Dual_vector a, const float b) -> Dual_vector {
        return made([&](const int axis) { return a[axis] * b; });
    }

    friend auto operator*(const Dual_vector a, const metal::vec<float, L> b) -> Dual_vector {
        return made([&](const int axis) { return a[axis] * b[axis]; });
    }

    [[gnu::always_inline]] friend auto operator*(const metal::matrix<float, L, L> turn, const Dual_vector a) -> Dual_vector {
        return made([&](const int row) { return dot(a, lanes_of<L, float>([&](const int axis) { return turn[axis][row]; })); });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto dot(const Dual_vector a, const Other b) -> Dual<N> {
        return unrolled<0, L>(Dual<N>(), [&](const int axis, const Dual<N> sum) { return sum + a[axis] * b[axis]; });
    }

    [[gnu::always_inline]] friend auto length_squared(const Dual_vector a) -> Dual<N> {
        return unrolled<0, L>(Dual<N>(), [&](const int axis, const Dual<N> sum) { return sum + squared(a[axis]); });
    }

    [[gnu::always_inline]] friend auto length(const Dual_vector a) -> Dual<N> {
        return sqrt(unrolled<0, L>(Dual<N>(), [&](const int axis, const Dual<N> sum) { return sum + a[axis].mapped(a[axis].value * a[axis].value, 2.0F * a[axis].value, 2.0F); }));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FUNCTIONS]

template <int N>
static inline auto length(const Dual<N> a, const Dual<N> b) -> Dual<N> {
    return length(Dual_vector<2, N>{{{a, b}}});
}

template <int N>
static inline auto log(const Dual<N> a) -> Dual<N> {
    const float inverse = 1.0F / a.value;
    return a.mapped(metal::log(a.value), inverse, -inverse * inverse);
}

template <int N>
static inline auto powr(const Dual<N> a, const float exponent) -> Dual<N> {
    const float level = metal::powr(a.value, exponent);
    const float rate = safe_div(exponent * level, a.value);
    return a.mapped(level, rate, safe_div((exponent - 1.0F) * rate, a.value));
}

template <int N>
static inline auto cospi(const Dual<N> a) -> Dual<N> {
    const float level = metal::cospi(a.value);
    return a.mapped(level, -M_PI_F * metal::sinpi(a.value), -M_PI_F * M_PI_F * level);
}

template <int N>
static inline auto smootherstep(const Dual<N> a) -> Dual<N> {
    const float t = a.value;
    const float bump = t * (1.0F - t);
    return a.mapped(smootherstep(t), 30.0F * bump * bump, 60.0F * bump * (1.0F - 2.0F * t));
}

template <int N>
static inline auto turn(const Dual<N> x, const Dual<N> y) -> Dual<N> {
    constexpr float unwound = 0.408F;
    constexpr float knee = 0.27F;
    constexpr float blind = 0x1p30F;
    const float2 at(x.value, y.value);
    const float reach = metal::max(metal::length_squared(at), FLT_MIN);
    const float2 inverse = at / reach;
    const float2 rate = float2(-inverse.y, inverse.x) / math_tau;
    const float2 bend = float2(2.0F * inverse.x * inverse.y, inverse.y * inverse.y - inverse.x * inverse.x) / math_tau;
    const metal::vec<float, N> slope = rate.x * x.slope + rate.y * y.slope;
    const float hidden = 0.5F * (x.variance + y.variance);
    const float whole = reach + hidden;
    const float2 share = (at.yx * at.yx + 0.5F * hidden) / whole;
    const float scatter = metal::min(metal::dot(share, float2(x.variance, y.variance)) / reach, blind);
    return {
        metal::precise::atan2(y.value, x.value) / math_tau,
        slope,
        rate.x * x.curvature + rate.y * y.curvature + Dual<N>::outer(x.slope, bend.x * x.slope + bend.y * y.slope) + Dual<N>::outer(y.slope, bend.y * x.slope - bend.x * y.slope),
        metal::min(metal::log(1.0F + scatter + (8.0F * M_1_PI_F - 1.0F) * scatter * scatter / (scatter + knee)) / (math_tau * math_tau), unwound),
        metal::max(metal::dot(share, float2(x.slope_variance, y.slope_variance)) / (whole * math_tau * math_tau) - hidden / whole * metal::length_squared(slope), 0.0F)
    };
}

template <int N>
static inline auto coverage(const Dual<N> distance, const float blend = 0.0F) -> Dual<N> {
    constexpr float narrowest = 0x1p-60F;
    const float width = metal::max(metal::length(float2(blend, metal::length(distance.slope))), narrowest);
    const float t = metal::saturate(0.5F - distance.value / width);
    return distance.mapped(t * t * (3.0F - 2.0F * t), -6.0F * t * (1.0F - t) / width, (6.0F - 12.0F * t) * float(t > 0.0F && t < 1.0F) / width / width);
}

// --- [DERIVATIVES]

template <int N>
static inline auto gradient(const Dual<N> level) -> Dual_vector<N, N> {
    return Dual_vector<N, N>::made([&](const int axis) { return Dual<N>(level.slope[axis], level.curvature[axis], metal::matrix<float, N, N>(0.0F), level.slope_variance / float(N)); });
}

template <int Rank, int L, int N>
[[gnu::always_inline]] static inline auto composed(const Dual<L> outer, const Dual_vector<L, N> inner) -> Dual<N> {
#pragma METAL fp math_mode(fast)
    const auto pulled = [&](const metal::vec<float, L> rate) {
        return unrolled<0, Rank>(metal::vec<float, N>(0.0F), [&](const int axis, const metal::vec<float, N> held) { return held + rate[axis] * inner[axis].slope; });
    };
    const auto bent = unrolled<0, Rank>(metal::matrix<float, N, N>(0.0F),
        [&](const int axis, const metal::matrix<float, N, N> held) { return held + outer.slope[axis] * inner[axis].curvature + Dual<N>::outer(inner[axis].slope, pulled(outer.curvature[axis])); });
    const float3 lost = unrolled<0, Rank>(float3(0.0F), [&](const int axis, const float3 held) {
        return held
               + float3(outer.slope[axis] * outer.slope[axis] * float2(inner[axis].variance, inner[axis].slope_variance),
                   (metal::length_squared(inner[axis].slope) + inner[axis].slope_variance) / float(Rank));
    });
    return {outer.value, pulled(outer.slope), bent, outer.variance + lost.x, outer.slope_variance * lost.z + lost.y};
}

static inline auto along(const Dual<3> field, const float3 dx, const float3 dy) -> Dual<2> {
    const metal::float2x3 steps(dx, dy);
    return {field.value, field.slope * steps, metal::transpose(steps) * field.curvature * steps, field.variance, field.slope_variance / 3.0F * (metal::length_squared(dx) + metal::length_squared(dy))};
}

#endif
