#pragma once

#ifdef __METAL_VERSION__
#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#include "iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_gamma_terms = 64U };

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::array<float2, 9> erfinv_coefficients{
    {{2.81022636e-08F, -0.000200214257F},
        {3.43273939e-07F, 0.000100950558F},
        {-3.5233877e-06F, 0.00134934322F},
        {-4.39150654e-06F, -0.00367342844F},
        {0.00021858087F, 0.00573950773F},
        {-0.00125372503F, -0.0076224613F},
        {-0.00417768164F, 0.00943887047F},
        {0.246640727F, 1.00167406F},
        {1.50140941F, 2.83297682F}}
};

constexpr constant float triangular_reach MEANING("Farthest a triangular draw strays, in standard deviations") = 2.4494897F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Monomial {
    float factor;
    uchar3 powers;
};

template <uint Above, uint Below>
struct Rational {
    Monomial above[Above];
    Monomial below[Below];
};

struct Quadratic_roots {
    float discriminant MEANING("Below 0 where there is no root");
    float2 at MEANING("The root that takes the square root away, then the one that adds it. Both are the one root of a straight line");
};

struct Normal_excess {
    float share MEANING("Share of a normal value that lies above 0");
    float mean MEANING("Mean of what lies above, 0 counted for the rest");
    float bend MEANING("Change of the share with the mean of the value");

    static auto of(const float level, const float deviation) -> Normal_excess;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EXPONENTIALS]

template <typename T>
static inline auto exprel(const T x, const T exponential) -> T {
    const T near = 1.0F + x * (0.5F + x * (1.0F / 6.0F + x * (1.0F / 24.0F + x * (1.0F / 120.0F + x * (1.0F / 720.0F + x * (1.0F / 5040.0F + x * (1.0F / 40320.0F)))))));
    const auto close = metal::abs(x) < 0.5F;
    return metal::select((exponential - 1.0F) / metal::select(x, T(1.0F), close), near, close);
}

template <typename T>
static inline auto exprel(const T x) -> T {
    return exprel(x, metal::exp(x));
}

template <typename T>
static inline auto expm1(const T x, const T exponential) -> T {
    return metal::select(exponential - 1.0F, x * exprel(x, exponential), metal::abs(x) < 0.5F);
}

template <typename T>
static inline auto expm1(const T x) -> T {
    return expm1(x, metal::exp(x));
}

template <typename T>
static inline auto log1p(const T x) -> T {
#pragma METAL fp math_mode(safe)
    const T sum = 1.0F + x;
    const T added = sum - 1.0F;
    const auto rounded = added == 0.0F || x == INFINITY;
    return metal::select(metal::log(sum) * (x / metal::select(added, T(1.0F), rounded)), x, rounded);
}

static inline auto inverse_box_cox(const float value, const float power) -> float { return metal::exp(power == 0.0F ? value : log1p(power * value) / power); }

// --- [WAVES]

template <typename T>
static inline auto sinc(const T periods) -> T {
#pragma METAL fp math_mode(safe)
    const auto finite = metal::isfinite(periods);
    return metal::select(T(finite), M_1_PI_F * metal::sinpi(periods) / periods, finite && periods != 0.0F);
}

template <uint Order>
static inline auto bessel(const float argument) -> float {
    constexpr int terms = 16;
    constexpr int waves = terms / 2;
    constexpr float rank = float(Order);
    const float squared = 0.25F * argument * argument;
    const auto near = [&] {
        const float leading = unrolled<0, int(Order)>(1.0F, [&](const int index, const float held) { return held * argument * (0.5F / float(index + 1)); });
        return leading * unrolled<0, terms>(1.0F, [&](const int index, const float held) {
            const float power = float(terms - index);
            return 1.0F - squared * held * (1.0F / (power * (power + rank)));
        });
    };
    const auto far = [&] {
        const float inverse = 1.0F / metal::abs(argument);
        const float2 wave = unrolled<0, waves>(float2(1.0F, 0.0F), [&](const int index, const float2 held) {
            const float power = float(waves - index);
            const float odd = 2.0F * power - 1.0F;
            return float2(1.0F, 0.0F) + inverse * ((4.0F * rank * rank - odd * odd) / (8.0F * power)) * float2(-held.y, held.x);
        });
        const float2 turn = bearing(metal::abs(argument) - (0.5F * rank + 0.25F) * M_PI_F);
        return (Order % 2U == 1U ? metal::copysign(1.0F, argument) : 1.0F) * metal::sqrt(M_2_PI_F * inverse) * (wave.x * turn.x - wave.y * turn.y);
    };
    return metal::abs(argument) < 0.5F * float(terms) ? near() : far();
}

// --- [NORMAL_DISTRIBUTION]

template <typename T>
static inline auto normal_density(const T standard) -> T {
    return 0.5F * M_2_SQRTPI_F * M_SQRT1_2_F * metal::exp(-0.5F * standard * standard);
}

template <typename T>
static inline auto normal_survival(const T standard) -> T {
    constexpr float coefficient = 0.147F;
    const T squared = 0.5F * standard * standard;
    const T exponent = squared * (1.0F + (4.0F * M_1_PI_F - 1.0F) / (1.0F + coefficient * squared));
    const T window = metal::fast::exp(-exponent);
    const T root = metal::select(metal::sqrt(1.0F - window), metal::sqrt(exponent) * (1.0F - 0.25F * exponent), exponent < metal::sqrt(FLT_EPSILON));
    const T tail = 0.5F * window / (1.0F + root);
    return metal::select(tail, 1.0F - tail, standard < 0.0F);
}

template <typename T>
static inline auto normal_mean_between(const T low, const T high) -> T {
    const auto mirrored = low + high < 0.0F;
    const T near = metal::select(low, -high, mirrored);
    const T far = metal::select(high, -low, mirrored);
    const T mean = safe_div(normal_density(near) - normal_density(far), normal_survival(near) - normal_survival(far));
    return metal::clamp(metal::select(mean, -mean, mirrored), low, high);
}

inline auto Normal_excess::of(const float level, const float deviation) -> Normal_excess {
    const float standard = level / deviation;
    const float share = normal_survival(-standard);
    const float density = normal_density(standard);
    return {share, metal::max(level * share + deviation * density, 0.0F), density / deviation};
}

template <typename T>
[[gnu::always_inline]] static inline auto erfinv(const T x, const T w) -> T {
#pragma METAL fp math_mode(safe)
    const auto central = w < 5.0F;
    const T argument = metal::select(metal::fast::sqrt(metal::select(w, T(0.0F), w == INFINITY)) - 3.0F, w - 2.5F, central);
    const auto coefficient = [&](const float2 row) { return metal::select(T(row.y), T(row.x), central); };
    const T value = fold(Steps<uint(erfinv_coefficients.size()) - 1U>(), coefficient(erfinv_coefficients[0]), [&](const uint term, const T total) __attribute__((always_inline)) {
        return metal::fma(total, argument, coefficient(erfinv_coefficients[term + 1U]));
    });
    return x * metal::select(value, w, w == INFINITY);
}

static inline auto erfinv(const float x) -> float {
#pragma METAL fp math_mode(safe)
    return erfinv(x, -metal::precise::log(metal::fma(-x, x, 1.0F)));
}

template <typename T>
[[gnu::always_inline]] static inline auto normal_quantile_from_tail(const T tail) -> T {
#pragma METAL fp math_mode(safe)
    const T twice = 2.0F * metal::abs(tail);
    return M_SQRT2_F * metal::copysign(erfinv(1.0F - twice, -metal::precise::log(twice * (2.0F - twice))), tail);
}

template <typename T>
[[gnu::always_inline]] static inline auto normal_quantile(const T p) -> T {
#pragma METAL fp math_mode(safe)
    const T tail = metal::select(1.0F - p, -p, p <= 0.5F);
    return normal_quantile_from_tail(metal::select(T(NAN), tail, p >= 0.0F && p <= 1.0F));
}

// --- [TRIANGULAR_DISTRIBUTION]

template <typename T>
static inline auto triangular_quantile(const T p) -> T {
    const T centered = 2.0F * p - 1.0F;
    return metal::copysign(1.0F - metal::sqrt(metal::max(1.0F - metal::abs(centered), 0.0F)), centered);
}

MEANING("Draw with a deviation of 1 that has a largest and a smallest, for a search that must end") template <typename T>
static inline auto triangular_draw(const T rank) -> T {
    return triangular_reach * triangular_quantile(rank);
}

static inline auto log_triangular_mean(const float deviation) -> float {
    const float half_reach = 0.5F * triangular_reach * deviation;
    const float root = safe_div(metal::sinh(half_reach), half_reach, 1.0F);
    return root * root;
}

MEANING("Factor with a mean of 1 whose logarithm is such a draw") static inline auto log_triangular(const float deviation, const float rank) -> float {
    return metal::exp(deviation * triangular_draw(rank)) / log_triangular_mean(deviation);
}

// --- [GAMMA_DISTRIBUTION]

static inline auto log_gamma(const float shape) -> float {
    constexpr float lift = 4.0F;
    constexpr float2 stirling(1.0F / 12.0F, -1.0F / 360.0F);
    const float x = shape + lift;
    const float inverse = 1.0F / x;
    const float rising = shape * (shape + 1.0F) * (shape + 2.0F) * (shape + 3.0F);
    return (x - 0.5F) * metal::log(x) - x + 0.5F * metal::log(math_tau) + inverse * (stirling.x + inverse * inverse * stirling.y) - metal::log(rising);
}

static inline auto poisson_mass(const float count, const float mean) -> float { return metal::exp(count * metal::log(mean) - mean - log_gamma(count + 1.0F)); }

static inline auto poisson_reach(const float mean, const float tail) -> float {
    const float folds = -metal::log(tail);
    return 2.0F / 3.0F * folds + metal::sqrt(2.0F * folds * mean);
}

[[gnu::noinline]] static inline auto gamma_tails(const float shape, const float value) -> float2 {
    const float x = metal::clamp(value, 0.0F, FLT_MAX);
    const auto series = [&] {
        constexpr uint together = 4U;
        const Steps<shading_gamma_terms / together> steps(1.0F + (1.0F + poisson_reach(x, FLT_EPSILON)) / float(together));
        return fold(steps, 1.0F, [&](const uint index, const float held) {
            const float last = shape + float(together * (steps.count - index));
            return unrolled<0, int(together)>(held, [&](const int term, const float sum) { return 1.0F + sum * x / (last - float(term)); });
        });
    };
    const auto fraction = [&] {
        constexpr uint depth = FLT_MANT_DIG;
        const float first = x + 1.0F - shape;
        return fold(Steps<depth>(), first + 2.0F * float(depth), [&](const uint index, const float held) {
            const float order = float(depth - index);
            return first + 2.0F * (order - 1.0F) + order * (shape - order) / held;
        });
    };
    const auto summed = [&] {
        const float mass = poisson_mass(shape, x);
        const bool lower = x < shape + 1.0F;
        const float share = lower ? mass * series() : shape * mass / fraction();
        return lower ? float2(share, 1.0F - share) : float2(1.0F - share, share);
    };
    const auto peaked = [&] {
        const float ninth = 1.0F / (9.0F * shape);
        const float standard = (metal::powr(x / shape, 1.0F / 3.0F) - 1.0F + ninth) / metal::sqrt(ninth);
        return normal_survival(float2(-standard, standard));
    };
    return metal::saturate(shape < float(shading_gamma_terms) ? summed() : peaked());
}

[[gnu::noinline]] static inline auto gamma_quantile(const float shape, const float tail) -> float {
    const float below = metal::max(1.0F - tail, 0.5F * FLT_EPSILON);
    const auto peaked = [&] {
        const float ninth = 1.0F / (9.0F * shape);
        const float root = 1.0F - ninth - normal_quantile(tail) * metal::sqrt(ninth);
        return shape * metal::max(root * root * root, FLT_EPSILON);
    };
    const auto refined = [&] {
        const float whole = log_gamma(shape + 1.0F);
        const auto shallow = [&] {
            const float lift = metal::exp((metal::log(below) + whole) / shape) / (shape + 1.0F);
            return lift * (shape + 1.0F) * (1.0F + lift * (1.0F + 0.5F * lift * (3.0F * shape + 5.0F) / (shape + 2.0F)));
        };
        const auto deep = [&] {
            const float decay = metal::log(shape / tail) - whole;
            return decay - (1.0F - shape) * metal::log(metal::max(decay + 1.0F - shape, FLT_EPSILON));
        };
        const bool central = shape > 1.0F && (below > 0.1F || shape > 4.0F);
        const float held = central ? peaked() : shape > 1.0F || metal::log(tail / shape) + whole > metal::log(0.35F) ? shallow() : deep();
        const float x = metal::max(held, FLT_MIN);
        const float2 tails = metal::max(gamma_tails(shape, x), FLT_MIN);
        const float rate = shape * poisson_mass(shape, x);
        const float2 steep = metal::max(rate, FLT_MIN) / tails;
        const float2 missed = metal::log(float2(below / tails.x, tails.y / tail)) / steep;
        const float2 step = missed / metal::max(1.0F + 0.5F * missed * float2(shape - x - steep.x, shape - 1.0F - x + steep.y), 0.25F);
        return tail < 0.5F ? x + x * step.y : x * metal::exp(step.x);
    };
    return shape < float(shading_gamma_terms) ? refined() : peaked();
}

[[gnu::noinline]] static inline auto poisson_quantile(const float mean, const float tail) -> float {
    constexpr uint below = 9U;
    constexpr uint above = 3U;

    struct Count {
        float at;
        float mass;
        float next;

        static auto of(const float at, const float mass, const float beyond) -> Count { return {at, mass, beyond + metal::exp(mass)}; }
    };

    const float deviate = -normal_quantile(tail);
    const float expected = mean + deviate * metal::sqrt(mean) + (deviate * deviate - 1.0F) / 6.0F;
    const float last = metal::floor(metal::max(expected, 0.0F)) + float(above);
    const float rate = metal::log(mean);
    const Count top = Count::of(last, last * rate - mean - log_gamma(last + 1.0F), gamma_tails(last + 1.0F, mean).x);
    const auto lower = [&](const uint, const Count held) { return Count::of(held.at - 1.0F, held.mass + metal::log(held.at) - rate, held.next); };
    return fold(Steps<below + above>(last), top, lower, [&](const Count held) { return held.next <= tail; }).at;
}

// --- [POLYNOMIALS]

static inline auto determinant(const float2 a, const float2 b) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float product = a.y * b.x;
    return metal::fma(a.x, b.y, -product) + metal::fma(-a.y, b.x, product);
}

MEANING("Roots of a t² + 2 b t + c, from a, b and c") static inline auto quadratic_roots(const float3 equation) -> Quadratic_roots {
#pragma METAL fp math_mode(safe)
    const float discriminant = determinant(equation.yx, equation.zy);
    const float q = -equation.y - metal::copysign(metal::precise::sqrt(metal::max(discriminant, 0.0F)), equation.y);
    const float root = q / equation.x;
    const float conjugate = discriminant > 0.0F && q != 0.0F ? equation.z / q : root;
    const float2 curved = metal::copysign(1.0F, equation.y) > 0.0F ? float2(root, conjugate) : float2(conjugate, root);
    return {discriminant, equation.x == 0.0F ? float2(-0.5F * (equation.z / equation.y)) : curved};
}

template <uint Terms>
static inline auto polynomial(const constant Monomial (&terms)[Terms], const float3 at) -> float {
    const float3 squared = at * at;
    const float3 fourth = squared * squared;
    return fold(Steps<Terms>(), 0.0F, [&](const uint index, const float sum) {
        const uchar3 powers = terms[index].powers;
        const float3 raised = metal::select(1.0F, at, (powers & 1U) != 0U) * metal::select(1.0F, squared, (powers & 2U) != 0U) * metal::select(1.0F, fourth, (powers & 4U) != 0U);
        return metal::fma(terms[index].factor, raised.x * raised.y * raised.z, sum);
    });
}

template <uint Above, uint Below>
static inline auto rational(const constant Rational<Above, Below>& fit, const float3 at) -> float {
    return metal::saturate(polynomial(fit.above, at) / (polynomial(fit.below, at) + FLT_MIN));
}

#endif
