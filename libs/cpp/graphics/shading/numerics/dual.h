#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#include "iteration.h"
#include "special_functions.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <int N>
struct Dual {
    metal::vec<float, N> slope;
    metal::matrix<float, N, N> curvature;
    metal::matrix<float, N, N> slope_covariance;
    float value;
    float variance;

    Dual(const float level = 0.0F,
        const metal::vec<float, N> rate = 0.0F,
        const metal::matrix<float, N, N> bend = metal::matrix<float, N, N>(0.0F),
        const float lost = 0.0F,
        const float lost_slope = 0.0F)
        : Dual(level, rate, bend, lost, metal::matrix<float, N, N>(lost_slope / float(N))) {}

    [[gnu::always_inline]] Dual(const float level, const metal::vec<float, N> rate, const metal::matrix<float, N, N> bend, const float lost, const metal::matrix<float, N, N> lost_slope)
        : slope(rate), curvature(bend), slope_covariance(lost_slope), value(level), variance(lost) {}

    auto slope_variance() const -> float {
        return unrolled<0, N>(0.0F, [&](const int axis, const float sum) { return sum + slope_covariance[axis][axis]; });
    }

    [[gnu::always_inline]] auto slope_energy() const -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
            const float power = unrolled<0, N>(0.0F, [&](const int axis, const float sum) { return sum + metal::length_squared(slope_covariance[axis]); });
            return {
                metal::length_squared(slope) + slope_variance(),
                2.0F * (curvature * slope),
                2.0F * (curvature * curvature),
                4.0F * metal::dot(slope, slope_covariance * slope) + 2.0F * power,
                4.0F * (curvature * slope_covariance * curvature)
            };
        });
    }

    [[gnu::always_inline]] auto without_unresolved_variance() const -> Dual { return {value, slope, curvature}; }

    template <int M>
    [[gnu::always_inline]] auto pulled_back(const metal::matrix<float, M, N> jacobian) const -> Dual<M> {
        return by_reference([&]() __attribute__((always_inline)) -> Dual<M> {
            const auto pulled = metal::transpose(jacobian);
            return {value, slope * jacobian, pulled * curvature * jacobian, variance, pulled * slope_covariance * jacobian};
        });
    }

    [[gnu::always_inline]] static auto variable(const float level, const int axis) -> Dual {
        return {level, lanes_of<N, float>([&](const int lane) { return lane == axis; })};
    }

    template <typename Column>
    [[gnu::always_inline]] static auto columns(const Column column) -> metal::matrix<float, N, N> {
        return [&]<int... Axis>(metal::integer_sequence<int, Axis...>) { return metal::matrix<float, N, N>(column(Axis)...); }(metal::make_integer_sequence<int, N>{});
    }

    static auto outer(const metal::vec<float, N> a, const metal::vec<float, N> b) -> metal::matrix<float, N, N> {
        return columns([&](const int axis) {
#pragma METAL fp math_mode(fast)
            return a * b[axis];
        });
    }

    static auto diagonal(const metal::vec<float, N> held) -> metal::matrix<float, N, N> {
        return columns([&](const int axis) { return metal::matrix<float, N, N>(1.0F)[axis] * held; });
    }

    static auto covariance(const Dual& a, const Dual& b, const float correlation) -> float { return correlation * metal::sqrt(a.variance * b.variance); }

    static auto crossed_slopes(const Dual& a, const Dual& b, const float correlation) -> metal::matrix<float, N, N> {
        const float2 power(a.slope_variance(), b.slope_variance());
        const float ratio = metal::sqrt(safe_div(power.y, power.x));
        return (a.slope_covariance * ratio + b.slope_covariance * safe_div(1.0F, ratio)) * correlation;
    }

    [[gnu::always_inline]] static auto rooted(const metal::vec<float, N> at, const metal::matrix<float, N, N> form) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
            const metal::vec<float, N> pulled = form * at;
            const float root = metal::sqrt(metal::dot(at, pulled));
            const float inverse = safe_div(1.0F, root);
            const metal::vec<float, N> rate = inverse * pulled;
            return {root, rate, inverse * (form - outer(rate, rate))};
        });
    }

    [[gnu::always_inline]] auto mapped(const float level, const float rate, const float bend = 0.0F) const -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
#pragma METAL fp math_mode(fast)
            const auto turning = outer(slope, slope * bend);
            const float variation = variance * bend;
            const auto hidden = slope_covariance * rate * rate + (slope_covariance * bend + turning) * variation;
            return {level, slope * rate, curvature * rate + turning, variance * rate * rate, hidden};
        });
    }

    [[gnu::always_inline]] friend auto operator-(const Dual& a) -> Dual { return a * -1.0F; }

    [[gnu::always_inline]] friend auto operator+(const Dual& a, const float level) -> Dual { return with<&Dual::value>(a, a.value + level); }

    [[gnu::always_inline]] friend auto operator+(const float level, const Dual& a) -> Dual { return a + level; }

    [[gnu::always_inline]] friend auto operator-(const Dual& a, const float level) -> Dual { return a + -level; }

    [[gnu::always_inline]] friend auto operator-(const float level, const Dual& a) -> Dual { return -a + level; }

    [[gnu::always_inline]] friend auto operator*(const Dual& a, const float scale) -> Dual {
        return by_reference(
            [&]() __attribute__((always_inline)) -> Dual { return {a.value * scale, a.slope * scale, a.curvature * scale, a.variance * (scale * scale), a.slope_covariance * (scale * scale)}; });
    }

    [[gnu::always_inline]] friend auto operator*(const float scale, const Dual& a) -> Dual { return a * scale; }

    [[gnu::always_inline]] friend auto operator/(const Dual& a, const float divisor) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
#pragma METAL fp math_mode(safe)
            const float inverse = 1.0F / divisor;
            const float rate = metal::select(0.0F, inverse, metal::isfinite(inverse));
            return {a.value * inverse, a.slope * rate, a.curvature * rate, a.variance * (rate * rate), a.slope_covariance * (rate * rate)};
        });
    }

    [[gnu::always_inline]] friend auto operator+(const Dual& a, const Dual& b) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
#pragma METAL fp math_mode(fast)
            const float scale = 1.0F + float(&a == &b);
            return {a.value + b.value, a.slope + b.slope, a.curvature + b.curvature, scale * (a.variance + b.variance), scale * (a.slope_covariance + b.slope_covariance)};
        });
    }

    [[gnu::always_inline]] friend auto operator-(const Dual& a, const Dual& b) -> Dual { return &a == &b ? Dual() : a + -b; }

    [[gnu::always_inline]] friend auto operator*(const Dual& a, const Dual& b) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
#pragma METAL fp math_mode(fast)
            const float2 energy = float2(a.value * a.value, b.value * b.value) + float2(a.variance, b.variance);
            return &a == &b ? squared(a)
                            : Dual{
                                  a.value * b.value,
                                  a.slope * b.value + b.slope * a.value,
                                  a.curvature * b.value + b.curvature * a.value + outer(a.slope, b.slope) + outer(b.slope, a.slope),
                                  a.variance * energy.y + b.variance * a.value * a.value,
                                  a.slope_covariance * energy.y + b.slope_covariance * energy.x + outer(b.slope, b.slope) * a.variance + outer(a.slope, a.slope) * b.variance
                              };
        });
    }

    [[gnu::always_inline]] friend auto operator/(const Dual& a, const Dual& b) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
#pragma METAL fp math_mode(safe)
            const float inverse = 1.0F / b.value;
            const float rate = metal::select(0.0F, inverse, metal::isfinite(inverse));
            const Dual denominator = b.mapped(1.0F, rate);
            const Dual finite = a.mapped(a.value * rate, rate) * denominator.mapped(1.0F, -1.0F, 2.0F);
            return &a == &b && b.value != 0.0F ? Dual(1.0F) : Dual{a.value * inverse, finite.slope, finite.curvature, finite.variance, finite.slope_covariance};
        });
    }

    [[gnu::always_inline]] friend auto added(const Dual& a, const Dual& b, const float correlation) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
#pragma METAL fp math_mode(fast)
            return {
                a.value + b.value,
                a.slope + b.slope,
                a.curvature + b.curvature,
                a.variance + b.variance + 2.0F * covariance(a, b, correlation),
                a.slope_covariance + b.slope_covariance + crossed_slopes(a, b, correlation)
            };
        });
    }

    [[gnu::always_inline]] friend auto multiplied(const Dual& a, const Dual& b, const float correlation) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
#pragma METAL fp math_mode(fast)
            const float shared = covariance(a, b, correlation);
            const float product = a.value * b.value;
            const float2 energy = float2(a.value * a.value, b.value * b.value) + float2(a.variance, b.variance);
            const auto turning = outer(a.slope, b.slope) + outer(b.slope, a.slope);
            const auto hidden = outer(a.slope, a.slope * b.variance) + outer(b.slope, b.slope * a.variance) + turning * shared;
            return {
                product + shared,
                a.slope * b.value + b.slope * a.value,
                a.curvature * b.value + b.curvature * a.value + turning,
                a.variance * energy.y + b.variance * a.value * a.value + shared * (2.0F * product + shared),
                a.slope_covariance * energy.y + b.slope_covariance * energy.x + crossed_slopes(a, b, correlation) * (product + shared) + hidden
            };
        });
    }

    [[gnu::always_inline]] friend auto mix(const Dual& a, const Dual& b, const Dual& t, const float carried = 0.0F) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
#pragma METAL fp math_mode(fast)
            const Dual step = b.without_unresolved_variance() - a.without_unresolved_variance();
            const Dual held = a.without_unresolved_variance() + t.without_unresolved_variance() * step;
            const auto linked = [&]() __attribute__((always_inline)) {
                const bool second = &b == &t;
                const Dual other = select(b, a, second);
                const float amount = metal::select(t.value, 1.0F - t.value, second);
                const float rate = 1.0F - amount + step.value;
                const auto varying = other.slope - 2.0F * t.slope;
                const float power = rate * rate + other.variance;
                return Dual{
                    held.value + metal::select(-t.variance, t.variance, second),
                    held.slope,
                    held.curvature,
                    (power + 2.0F * t.variance) * t.variance + amount * amount * other.variance,
                    t.slope_covariance * (power + 4.0F * t.variance) + other.slope_covariance * (amount * amount + t.variance) + outer(varying, varying * t.variance)
                        + outer(t.slope, t.slope * other.variance)
                };
            };
            const auto combined = [&]() __attribute__((always_inline)) {
                const float shared = 2.0F * carried * (t.value * (1.0F - t.value) - t.variance);
                const float2 share = float2((1.0F - t.value) * (1.0F - t.value) + shared, t.value * t.value) + t.variance;
                const float change = metal::fdim(a.variance + b.variance, 2.0F * carried * a.variance);
                const auto blurred = a.slope_covariance * share.x + b.slope_covariance * share.y;
                const auto crossing = t.slope_covariance * (step.value * step.value + change);
                return Dual{
                    held.value,
                    held.slope,
                    held.curvature,
                    metal::dot(share, float2(a.variance, b.variance)) + t.variance * step.value * step.value,
                    blurred + crossing + outer(step.slope, step.slope * t.variance) + outer(t.slope, t.slope * change)
                };
            };
            const auto blended = [&]() __attribute__((always_inline)) { return &a == &t || &b == &t ? linked() : combined(); };
            return &a == &b ? a : blended();
        });
    }

    [[gnu::always_inline]] friend auto select(const Dual& a, const Dual& b, const bool second) -> Dual { return second ? b : a; }

    [[gnu::always_inline]] friend auto max(const Dual& a, const Dual& b) -> Dual { return select(a, b, b.value > a.value); }

    [[gnu::always_inline]] friend auto min(const Dual& a, const Dual& b) -> Dual { return select(a, b, b.value < a.value); }

    [[gnu::always_inline]] friend auto abs(const Dual& a) -> Dual { return a.mapped(metal::abs(a.value), metal::sign(a.value)); }

    [[gnu::always_inline]] friend auto squared(const Dual& a) -> Dual {
        return by_reference([&]() __attribute__((always_inline)) -> Dual {
            const Dual level = a.mapped(a.value * a.value, 2.0F * a.value, 2.0F);
            return {level.value + a.variance, level.slope, level.curvature, level.variance + 2.0F * a.variance * a.variance, level.slope_covariance};
        });
    }

    [[gnu::always_inline]] friend auto safe_div(const Dual& a, const Dual& b, const Dual& fallback = Dual()) -> Dual { return metal::abs(b.value) > FLT_MIN ? a / b : fallback; }

    [[gnu::always_inline]] friend auto sqrt(const Dual& a) -> Dual {
        const float root = metal::sqrt(a.value);
        const float rate = safe_div(0.5F, root);
        return a.mapped(root, rate, -safe_div(rate, 2.0F * a.value));
    }

    [[gnu::always_inline]] friend auto exp(const Dual& a) -> Dual {
        const float level = metal::exp(a.value);
        return a.mapped(level, level, level);
    }

    [[gnu::always_inline]] friend auto saturate(const Dual& a) -> Dual { return a.value > 0.0F && a.value < 1.0F ? a : Dual(metal::saturate(a.value)); }
};

template <int L, int N>
struct Dual_vector {
    metal::array<Dual<N>, L> lanes;

    auto operator[](const int axis) const -> const Dual<N>& { return lanes[uint(axis)]; }

    template <typename Lane>
    [[gnu::always_inline]] static auto made(const Lane lane) -> Dual_vector {
        return [&]<int... Axis>(metal::integer_sequence<int, Axis...>) __attribute__((always_inline)) { return Dual_vector{{{lane(Axis)...}}}; }(metal::make_integer_sequence<int, L>{});
    }

    [[gnu::always_inline]] static auto variables(const metal::vec<float, L> at) -> Dual_vector {
        return made([&](const int axis) __attribute__((always_inline)) { return Dual<N>::variable(at[axis], axis); });
    }

    auto value() const -> metal::vec<float, L> {
        return lanes_of<L, float>([&](const int axis) { return lanes[uint(axis)].value; });
    }

    template <int Rank>
    [[gnu::always_inline]] auto turned(const float2 heading) const -> Dual_vector {
        return by_reference([&]() __attribute__((always_inline)) -> Dual_vector {
            return unrolled<0, Rank - 1>(*this, [&](const int plane, const Dual_vector& held) __attribute__((always_inline)) {
                return made([&](const int axis) __attribute__((always_inline)) {
                    const float2 row = metal::select(float2(heading.x, -heading.y), heading.yx, bool2(axis == plane + 1));
                    return axis == plane || axis == plane + 1 ? held[plane] * row.x + held[plane + 1] * row.y : held[axis];
                });
            });
        });
    }

    [[gnu::always_inline]] friend auto operator+(const Dual_vector& a, const Dual_vector& b) -> Dual_vector {
        return made([&](const int axis) __attribute__((always_inline)) { return a[axis] + b[axis]; });
    }

    [[gnu::always_inline]] friend auto operator-(const Dual_vector& a, const Dual_vector& b) -> Dual_vector {
        return made([&](const int axis) __attribute__((always_inline)) { return a[axis] - b[axis]; });
    }

    [[gnu::always_inline]] friend auto operator+(const Dual_vector& a, const metal::vec<float, L> b) -> Dual_vector {
        return made([&](const int axis) __attribute__((always_inline)) { return a[axis] + b[axis]; });
    }

    [[gnu::always_inline]] friend auto operator-(const Dual_vector& a, const metal::vec<float, L> b) -> Dual_vector { return a + -b; }

    [[gnu::always_inline]] friend auto operator*(const Dual_vector& a, const Dual<N>& b) -> Dual_vector {
        return made([&](const int axis) __attribute__((always_inline)) { return a[axis] * b; });
    }

    [[gnu::always_inline]] friend auto operator*(const Dual_vector& a, const float b) -> Dual_vector {
        return made([&](const int axis) __attribute__((always_inline)) { return a[axis] * b; });
    }

    [[gnu::always_inline]] friend auto operator*(const Dual_vector& a, const metal::vec<float, L> b) -> Dual_vector {
        return made([&](const int axis) __attribute__((always_inline)) { return a[axis] * b[axis]; });
    }

    [[gnu::always_inline]] friend auto operator*(const metal::matrix<float, L, L> turn, const Dual_vector& a) -> Dual_vector {
        return made([&](const int row) __attribute__((always_inline)) { return dot(a, lanes_of<L, float>([&](const int axis) { return turn[axis][row]; })); });
    }

    template <typename Other>
    [[gnu::always_inline]] friend auto dot(const Dual_vector& a, const Other& b) -> Dual<N> {
        return unrolled<0, L>(Dual<N>(), [&](const int axis, const Dual<N>& sum) __attribute__((always_inline)) { return sum + a[axis] * b[axis]; });
    }

    [[gnu::always_inline]] friend auto length_squared(const Dual_vector& a) -> Dual<N> { return dot(a, a); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTARY_FUNCTIONS]

template <int N>
[[gnu::always_inline]] static inline auto expm1(const Dual<N>& a) -> Dual<N> {
    const float level = metal::exp(a.value);
    return a.mapped(expm1(a.value, level), level, level);
}

template <int N>
[[gnu::always_inline]] static inline auto log(const Dual<N>& a) -> Dual<N> {
    return a.mapped(1.0F, safe_div(1.0F, a.value)).mapped(metal::log(a.value), 1.0F, -1.0F);
}

template <int N>
[[gnu::always_inline]] static inline auto powr(const Dual<N>& a, const float exponent) -> Dual<N> {
    const float level = metal::powr(a.value, exponent);
    const float rate = safe_div(exponent * level, a.value, float(exponent == 1.0F));
    return a.mapped(level, rate, safe_div((exponent - 1.0F) * rate, a.value, 2.0F * float(exponent == 2.0F)));
}

template <int N>
[[gnu::always_inline]] static inline auto bearing(const Dual<N>& angle) -> Dual_vector<2, N> {
    const float2 turn = bearing(angle.value);
    return {{{angle.mapped(turn.x, -turn.y, -turn.x), angle.mapped(turn.y, turn.x, -turn.y)}}};
}

template <int N>
[[gnu::always_inline]] static inline auto cos(const Dual<N>& a) -> Dual<N> {
    const float2 turn = bearing(a.value);
    return a.mapped(turn.x, -turn.y, -turn.x);
}

template <int N>
[[gnu::always_inline]] static inline auto sin(const Dual<N>& a) -> Dual<N> {
    const float2 turn = bearing(a.value);
    return a.mapped(turn.y, turn.x, -turn.y);
}

template <int N>
[[gnu::always_inline]] static inline auto cospi(const Dual<N>& a) -> Dual<N> {
    const float level = metal::cospi(a.value);
    return a.mapped(level, -M_PI_F * metal::sinpi(a.value), -M_PI_F * M_PI_F * level);
}

template <int N>
[[gnu::always_inline]] static inline auto asin(const Dual<N>& a) -> Dual<N> {
    const float rate = metal::rsqrt((1.0F - a.value) * (1.0F + a.value));
    return a.mapped(metal::asin(a.value), rate, a.value * rate * rate * rate);
}

template <int N>
[[gnu::always_inline]] static inline auto normal_survival(const Dual<N>& standard) -> Dual<N> {
    const float density = normal_density(standard.value);
    return standard.mapped(normal_survival(standard.value), -density, standard.value * density);
}

template <int N>
[[gnu::always_inline]] static inline auto normal_quantile(const Dual<N>& p) -> Dual<N> {
    const float level = normal_quantile(p.value);
    const float rate = safe_div(1.0F, normal_density(level));
    return p.mapped(level, rate, level * rate * rate);
}

template <int N>
[[gnu::always_inline]] static inline auto smoothstep(const float low, const float high, const Dual<N>& a) -> Dual<N> {
    const float inverse = 1.0F / (high - low);
    const float t = metal::saturate((a.value - low) * inverse);
    const float bend = t > 0.0F && t < 1.0F ? (6.0F - 12.0F * t) * inverse * inverse : 0.0F;
    return a.mapped(t * t * (3.0F - 2.0F * t), 6.0F * t * (1.0F - t) * inverse, bend);
}

template <int N>
[[gnu::always_inline]] static inline auto smootherstep(const Dual<N>& a) -> Dual<N> {
    const float t = a.value;
    const float bump = t * (1.0F - t);
    return a.mapped(smootherstep(t), 30.0F * bump * bump, 60.0F * bump * (1.0F - 2.0F * t));
}

template <int N>
[[gnu::always_inline]] static inline auto turn(const Dual<N>& x, const Dual<N>& y) -> Dual<N> {
    return by_reference([&]() __attribute__((always_inline)) -> Dual<N> {
        constexpr float unwound = 0.408F;
        constexpr float knee = 0.27F;
        constexpr float blind = 0x1p30F;
        const float2 at(x.value, y.value);
        const float reach = metal::max(metal::length_squared(at), FLT_MIN);
        const float2 inverse = at / reach;
        const float2 rate = float2(-inverse.y, inverse.x) / math_tau;
        const float2 bend = float2(2.0F * inverse.x * inverse.y, inverse.y * inverse.y - inverse.x * inverse.x) / math_tau;
        const auto along_x = bend.x * x.slope + bend.y * y.slope;
        const auto along_y = bend.y * x.slope - bend.x * y.slope;
        const float hidden = 0.5F * (x.variance + y.variance);
        const float whole = reach + hidden;
        const float2 share = (at.yx * at.yx + 0.5F * hidden) / whole;
        const float scatter = metal::min(metal::dot(share, float2(x.variance, y.variance)) / reach, blind);
        const float angle = metal::precise::atan2(y.value, x.value) / math_tau;
        const float retained = reach / whole;
        const auto turning = Dual<N>::outer(along_x * retained, along_x * (retained * x.variance)) + Dual<N>::outer(along_y * retained, along_y * (retained * y.variance));
        return &x == &y ? Dual<N>(angle)
                        : Dual<N>{
                              angle,
                              rate.x * x.slope + rate.y * y.slope,
                              rate.x * x.curvature + rate.y * y.curvature + Dual<N>::outer(x.slope, along_x) + Dual<N>::outer(y.slope, along_y),
                              metal::min(metal::log(1.0F + scatter + (8.0F * M_1_PI_F - 1.0F) * scatter * scatter / (scatter + knee)) / (math_tau * math_tau), unwound),
                              (x.slope_covariance * share.x + y.slope_covariance * share.y) / (whole * math_tau * math_tau) + turning
                          };
    });
}

// --- [COORDINATE_TRANSFORMS]

template <int N>
[[gnu::always_inline]] static inline auto gradient(const Dual<N>& level) -> Dual_vector<N, N> {
    return Dual_vector<N, N>::made(
        [&](const int axis) __attribute__((always_inline)) { return Dual<N>(level.slope[axis], level.curvature[axis], metal::matrix<float, N, N>(0.0F), level.slope_covariance[axis][axis]); });
}

template <int Rank, int L, int N>
[[gnu::always_inline]] static inline auto composed(const Dual<L>& outer, const Dual_vector<L, N>& inner) -> Dual<N> {
    return by_reference([&]() __attribute__((always_inline)) -> Dual<N> {
#pragma METAL fp math_mode(fast)
        const metal::matrix<float, N, L> jacobian = [&]<int... Axis>(metal::integer_sequence<int, Axis...>) __attribute__((always_inline)) {
            return metal::transpose(metal::matrix<float, L, N>((Axis < Rank ? inner[Axis].slope : metal::vec<float, N>(0.0F))...));
        }(metal::make_integer_sequence<int, L>{});
        const auto variance = lanes_of<L, float>([&](const int axis) { return axis < Rank ? inner[axis].variance : 0.0F; });
        const auto base = outer.pulled_back(jacobian);
        return unrolled<0, Rank>(base, [&](const int axis, const Dual<N>& held) __attribute__((always_inline)) {
            const auto& coordinate = inner[axis];
            const float rate = outer.slope[axis];
            const float power = rate * rate + outer.slope_covariance[axis][axis] + metal::dot(variance * outer.curvature[axis], outer.curvature[axis]);
            const auto varying = outer.curvature[axis] * jacobian;
            return Dual<N>{
                held.value,
                held.slope,
                held.curvature + coordinate.curvature * rate,
                held.variance + rate * rate * coordinate.variance,
                held.slope_covariance + coordinate.slope_covariance * power + Dual<N>::outer(varying, varying * coordinate.variance)
            };
        });
    });
}

static inline auto along(const Dual<3>& field, const float3 dx, const float3 dy) -> Dual<2> { return field.pulled_back(metal::float2x3(dx, dy)); }

template <int L, int N>
[[gnu::always_inline]] static inline auto length(const Dual_vector<L, N>& at) -> Dual<N> {
    return composed<L>(Dual<L>::rooted(at.value(), metal::matrix<float, L, L>(1.0F)), at);
}

template <int N>
[[gnu::always_inline]] static inline auto length(const Dual<N>& a, const Dual<N>& b) -> Dual<N> {
    return &a == &b ? M_SQRT2_F * abs(a) : length(Dual_vector<2, N>{{{a, b}}});
}

#endif
