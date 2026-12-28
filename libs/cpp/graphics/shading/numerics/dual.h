#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#include "special_functions.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [COMPONENT_TRAITS]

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

// --- [DUAL_NUMBERS]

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
        const float power = unrolled<0, N>(0.0F, [&](const int axis, const float sum) { return sum + metal::length_squared(slope_covariance[axis]); });
        return {
            metal::length_squared(slope) + slope_variance(),
            2.0F * (curvature * slope),
            2.0F * (curvature * curvature),
            4.0F * metal::dot(slope, slope_covariance * slope) + 2.0F * power,
            4.0F * (curvature * slope_covariance * curvature)
        };
    }

    [[gnu::always_inline]] auto without_unresolved_variance() const -> Dual { return {value, slope, curvature}; }

    template <int M>
    [[gnu::always_inline]] auto pulled_back(const metal::matrix<float, M, N> jacobian) const -> Dual<M> {
        const auto pulled = metal::transpose(jacobian);
        return {value, slope * jacobian, pulled * curvature * jacobian, variance, pulled * slope_covariance * jacobian};
    }

    [[gnu::always_inline]] static auto variable(const float level, const int axis) -> Dual {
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

    [[gnu::always_inline]] static auto rooted(const metal::vec<float, N> at, const metal::matrix<float, N, N> form) -> Dual {
        const metal::vec<float, N> pulled = form * at;
        const float root = metal::sqrt(metal::dot(at, pulled));
        const float inverse = safe_div(1.0F, root);
        const metal::vec<float, N> rate = inverse * pulled;
        return {root, rate, inverse * (form - outer(rate, rate))};
    }

    [[gnu::always_inline]] auto mapped(const float level, const float rate, const float bend = 0.0F) const -> Dual {
#pragma METAL fp math_mode(fast)
        const auto turning = outer(slope, slope * bend);
        const float variation = variance * bend;
        const auto hidden = slope_covariance * rate * rate + (slope_covariance * bend + turning) * variation;
        return {level, slope * rate, curvature * rate + turning, variance * rate * rate, hidden};
    }

    [[gnu::always_inline]] friend auto operator-(const Dual& a) -> Dual { return a.mapped(-a.value, -1.0F); }

    [[gnu::always_inline]] friend auto operator+(const Dual& a, const Dual& b) -> Dual {
#pragma METAL fp math_mode(fast)
        const float scale = 1.0F + float(&a == &b);
        return {a.value + b.value, a.slope + b.slope, a.curvature + b.curvature, scale * (a.variance + b.variance), scale * (a.slope_covariance + b.slope_covariance)};
    }

    [[gnu::always_inline]] friend auto operator-(const Dual& a, const Dual& b) -> Dual { return &a == &b ? Dual() : a + -b; }

    [[gnu::always_inline]] friend auto operator*(const Dual& a, const Dual& b) -> Dual {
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
    }

    [[gnu::always_inline]] friend auto operator/(const Dual& a, const Dual& b) -> Dual {
#pragma METAL fp math_mode(safe)
        const float inverse = 1.0F / b.value;
        const float rate = metal::select(0.0F, inverse, metal::isfinite(inverse));
        const Dual denominator = b.mapped(1.0F, rate);
        const Dual finite = a.mapped(a.value * rate, rate) * denominator.mapped(1.0F, -1.0F, 2.0F);
        return &a == &b && b.value != 0.0F ? Dual(1.0F) : Dual{a.value * inverse, finite.slope, finite.curvature, finite.variance, finite.slope_covariance};
    }

    [[gnu::always_inline]] friend auto mix(const Dual& a, const Dual& b, const Dual& t, const float carried = 0.0F) -> Dual {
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
    }

    [[gnu::always_inline]] friend auto select(const Dual& a, const Dual& b, const bool second) -> Dual { return second ? b : a; }

    [[gnu::always_inline]] friend auto max(const Dual& a, const Dual& b) -> Dual { return select(a, b, b.value > a.value); }

    [[gnu::always_inline]] friend auto min(const Dual& a, const Dual& b) -> Dual { return select(a, b, b.value < a.value); }

    [[gnu::always_inline]] friend auto abs(const Dual& a) -> Dual { return a.mapped(metal::abs(a.value), metal::sign(a.value)); }

    [[gnu::always_inline]] friend auto squared(const Dual& a) -> Dual {
        const Dual level = a.mapped(a.value * a.value, 2.0F * a.value, 2.0F);
        return {level.value + a.variance, level.slope, level.curvature, level.variance + 2.0F * a.variance * a.variance, level.slope_covariance};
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

    [[gnu::always_inline]] friend auto saturate(const Dual& a) -> Dual { return min(1.0F, max(0.0F, a)); }
};

template <int L, int N>
struct Dual_vector {
    metal::array<Dual<N>, L> lanes;

    auto operator[](const int axis) const -> const Dual<N>& { return lanes[uint(axis)]; }

    template <typename Lane, int... Axis>
    [[gnu::always_inline]] static auto made(const Lane lane, metal::integer_sequence<int, Axis...>) -> Dual_vector {
        return {{{lane(Axis)...}}};
    }

    template <typename Lane>
    [[gnu::always_inline]] static auto made(const Lane lane) -> Dual_vector {
        return made(lane, metal::make_integer_sequence<int, L>{});
    }

    [[gnu::always_inline]] static auto variables(const metal::vec<float, L> at) -> Dual_vector {
        return made([&](const int axis) __attribute__((always_inline)) { return Dual<N>::variable(at[axis], axis); });
    }

    auto value() const -> metal::vec<float, L> {
        return lanes_of<L, float>([&](const int axis) { return lanes[uint(axis)].value; });
    }

    template <int Rank>
    [[gnu::always_inline]] auto turned(const float2 heading) const -> Dual_vector {
        return unrolled<0, Rank - 1>(*this, [&](const int plane, const Dual_vector& held) __attribute__((always_inline)) {
            return made([&](const int axis) __attribute__((always_inline)) {
                const float2 row = metal::select(float2(heading.x, -heading.y), heading.yx, bool2(axis == plane + 1));
                return axis == plane || axis == plane + 1 ? held[plane] * row.x + held[plane + 1] * row.y : held[axis];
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
[[gnu::always_inline]] static inline auto cospi(const Dual<N>& a) -> Dual<N> {
    const float level = metal::cospi(a.value);
    return a.mapped(level, -M_PI_F * metal::sinpi(a.value), -M_PI_F * M_PI_F * level);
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
}

// --- [COORDINATE_TRANSFORMS]

template <int N>
[[gnu::always_inline]] static inline auto gradient(const Dual<N>& level) -> Dual_vector<N, N> {
    return Dual_vector<N, N>::made(
        [&](const int axis) __attribute__((always_inline)) { return Dual<N>(level.slope[axis], level.curvature[axis], metal::matrix<float, N, N>(0.0F), level.slope_covariance[axis][axis]); });
}

template <int Rank, int L, int N, int... Axis>
[[gnu::always_inline]] static inline auto composed(const Dual<L>& outer, const Dual_vector<L, N>& inner, metal::integer_sequence<int, Axis...>) -> Dual<N> {
#pragma METAL fp math_mode(fast)
    const metal::matrix<float, N, L> jacobian = metal::transpose(metal::matrix<float, L, N>((Axis < Rank ? inner[Axis].slope : metal::vec<float, N>(0.0F))...));
    const metal::vec<float, L> variance((Axis < Rank ? inner[Axis].variance : 0.0F)...);
    const auto base = outer.pulled_back(jacobian);
    return unrolled<0, Rank>(base, [&](const int axis, const Dual<N>& held) __attribute__((always_inline)) {
        const auto& coordinate = inner[axis];
        const float rate = outer.slope[axis];
        const float power = rate * rate + outer.slope_covariance[axis][axis] + metal::dot(variance, outer.curvature[axis] * outer.curvature[axis]);
        const auto varying = outer.curvature[axis] * jacobian;
        return Dual<N>{
            held.value,
            held.slope,
            held.curvature + coordinate.curvature * rate,
            held.variance + rate * rate * coordinate.variance,
            held.slope_covariance + coordinate.slope_covariance * power + Dual<N>::outer(varying, varying * coordinate.variance)
        };
    });
}

template <int Rank, int L, int N>
[[gnu::always_inline]] static inline auto composed(const Dual<L>& outer, const Dual_vector<L, N>& inner) -> Dual<N> {
    return composed<Rank>(outer, inner, metal::make_integer_sequence<int, L>{});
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

template <int N, typename Blend = float>
[[gnu::always_inline]] static inline auto coverage(const Dual<N>& distance, const Blend blend = 0.0F) -> Dual<N> {
    const auto width = length(length(gradient(distance.without_unresolved_variance())), Dual<N>(blend));
    const auto edge = [&] { return smoothstep(-0.5F, 0.5F, -distance / max(width, 0x1p-60F)); };
    return metal::abs(distance.value) > 0.5F * width.value ? Dual<N>(float(distance.value < 0.0F)) : edge();
}

template <int N, typename Width, typename Blend = float>
[[gnu::always_inline]] static inline auto band_coverage(const Dual<N>& center, const Width half_width, const Blend blend = 0.0F) -> Dual<N> {
    const Dual<N> radius(half_width);
    const auto projected = [](const Dual<N>& field) { return length(gradient(field.without_unresolved_variance())); };
    const auto width = length(Dual_vector<3, N>{{{projected(center), projected(radius), Dual<N>(blend)}}});
    const float distance = metal::abs(center.value);
    const float edge = distance - radius.value;
    const auto partial = [&] {
        const Dual<N> span = max(width, 0x1p-60F);
        const auto narrow = [&] {
            const auto coordinates = Dual_vector<3, N>{{{center, radius, span}}} * (1.0F / span.value);
            const float2 at = coordinates.value().xy;
            const float area = metal::saturate(at.y * (3.0F - 12.0F * at.x * at.x - 4.0F * at.y * at.y));
            const float2 rate(-24.0F * at.x * at.y, 3.0F - 12.0F * metal::length_squared(at));
            const auto bend = -24.0F * metal::float2x2(at.yx, at);
            const float2 varying = -rate - bend * at;
            const metal::float3x3 curvature(float3(bend[0], varying.x), float3(bend[1], varying.y), float3(varying, metal::dot(at, rate - varying)));
            return composed<3>(Dual<3>(area, float3(rate, -metal::dot(at, rate)), curvature), coordinates);
        };
        return distance + radius.value < 0.5F * width.value ? narrow() : smoothstep(-0.5F, 0.5F, (radius - abs(center)) / span);
    };
    return radius.value <= 0.0F || edge > 0.5F * width.value ? Dual<N>() : edge < -0.5F * width.value ? Dual<N>(1.0F) : partial();
}

#endif
