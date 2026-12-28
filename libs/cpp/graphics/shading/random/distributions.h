#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum metal_distribution_code : uint32_t {
    metal_distribution_code_fixed,
    metal_distribution_code_uniform,
    metal_distribution_code_normal,
    metal_distribution_code_log_normal,
    metal_distribution_code_power,
    metal_distribution_code_gamma,
    metal_distribution_code_poisson,
    metal_distribution_code_marshall_palmer,
    metal_distribution_code_tabulated
} metal_distribution_code;

typedef struct metal_distribution_parameters {
    metal_table_texture table MEANING("Rows of a histogram, each a value and the share of draws below it, ascending");
    metal_distribution_code law MEANING("Fixed draws are all 1");
    float location MEANING("Mean of a normal or Poisson law, median of a log-normal, scale of a gamma, rain in mm/h of a Marshall-Palmer");
    float spread MEANING("Deviation of a normal law, of the logarithm of a log-normal, exponent of N(>x) of a power, shape of a gamma, draw units in a meter of a Marshall-Palmer");
    float least MEANING("Smallest draw");
    float most MEANING("Largest draw. A law without an end stops at the rarest rank a draw can have");
    uint32_t reserved;
} metal_distribution_parameters;

static_assert(sizeof(metal_distribution_parameters) == 32U && alignof(metal_distribution_parameters) == 8U);

#ifdef __METAL_VERSION__

template <typename Value>
struct Unevenness {
    Value standard = 0.0F;
    float seen = 1.0F;

    auto operator()(const float deviation) const -> Value {
        using metal::exp;
        return exp(deviation * (standard - 0.5F * deviation * seen));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GAMMA]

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

constexpr constant uint gamma_terms = 64U;

[[gnu::noinline]] static inline auto gamma_tails(const float shape, const float value) -> float2 {
    const float x = metal::clamp(value, 0.0F, FLT_MAX);
    const auto series = [&] {
        constexpr uint together = 4U;
        const Steps<gamma_terms / together> steps(1.0F + (1.0F + poisson_reach(x, FLT_EPSILON)) / float(together));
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
        return float2(normal_survival(-standard), normal_survival(standard));
    };
    return metal::saturate(shape < float(gamma_terms) ? summed() : peaked());
}

[[gnu::noinline]] static inline auto gamma_quantile(const float shape, const float tail) -> float {
    const float below = metal::max(1.0F - tail, 0.5F * FLT_EPSILON);
    const auto peaked = [&] {
        const float ninth = 1.0F / (9.0F * shape);
        const float root = 1.0F - ninth - normal_quantile(tail) * metal::sqrt(ninth);
        return shape * metal::max(root * root * root, FLT_EPSILON);
    };
    const float whole = log_gamma(shape + 1.0F);
    const auto shallow = [&] {
        const float lift = metal::exp((metal::log(below) + whole) / shape) / (shape + 1.0F);
        return lift * (shape + 1.0F) * (1.0F + lift * (1.0F + 0.5F * lift * (3.0F * shape + 5.0F) / (shape + 2.0F)));
    };
    const auto deep = [&] {
        const float decay = metal::log(shape / tail) - whole;
        return decay - (1.0F - shape) * metal::log(metal::max(decay + 1.0F - shape, FLT_EPSILON));
    };
    const auto refined = [&](const float held) {
        const float x = metal::max(held, FLT_MIN);
        const float2 tails = metal::max(gamma_tails(shape, x), FLT_MIN);
        const float rate = shape * poisson_mass(shape, x);
        const float2 steep = metal::max(rate, FLT_MIN) / tails;
        const float2 missed = metal::log(float2(below / tails.x, tails.y / tail)) / steep;
        const float2 step = missed / metal::max(1.0F + 0.5F * missed * float2(shape - x - steep.x, shape - 1.0F - x + steep.y), 0.25F);
        return tail < 0.5F ? x + x * step.y : x * metal::exp(step.x);
    };
    const float start = shape > 1.0F ? (below > 0.1F || shape > 4.0F ? peaked() : shallow()) : metal::log(tail / shape) + whole > metal::log(0.35F) ? shallow() : deep();
    return shape < float(gamma_terms) ? refined(start) : peaked();
}

[[gnu::noinline]] static inline auto poisson_quantile(const float mean, const float tail) -> float {
    constexpr uint below = 9U;
    constexpr uint above = 3U;

    struct Count {
        float at;
        float mass;
        float beyond;
        float next;

        static auto of(const float at, const float mass, const float beyond) -> Count { return {at, mass, beyond, beyond + metal::exp(mass)}; }
    };

    const float deviate = -normal_quantile(tail);
    const uint expected = uint(metal::max(mean + deviate * metal::sqrt(mean) + (deviate * deviate - 1.0F) / 6.0F, 0.0F));
    const float last = float(expected + above);
    const float rate = metal::log(mean);
    const Count top = Count::of(last, last * rate - mean - log_gamma(last + 1.0F), gamma_tails(last + 1.0F, mean).x);
    const auto lower = [&](const uint, const Count held) { return Count::of(held.at - 1.0F, held.mass + metal::log(held.at) - rate, held.next); };
    return fold(Steps<below + above>(expected + above), top, lower, [&](const Count held) { return held.next <= tail; }).at;
}

// --- [POWERS]

static inline auto power_extent(const float integral, const float exponent) -> float {
    return metal::exp(metal::abs(exponent * integral) < metal::sqrt(FLT_EPSILON) ? integral : -metal::log(1.0F - exponent * integral) / exponent);
}

// --- [LAWS]

[[gnu::noinline]] static inline auto table_interpolated(const metal_table_texture table, const float at, const bool swapped) -> float {
    constexpr uint doublings = 20U;
    const auto row = [&](const uint index) {
        const float2 held = table_entry(table, index).xy;
        return swapped ? held.yx : held;
    };
    const uint last = metal::min(table_size(table), 1U << doublings) - 1U;
    const uint upper = metal::clamp(partition_point<doublings>(0U, last, [&](const uint index) { return row(index).x < at; }), 1U, last);
    const float2 low = row(upper - 1U);
    const float2 high = row(upper);
    return metal::mix(low.y, high.y, metal::saturate(safe_div(at - low.x, high.x - low.x)));
}

template <typename Use>
static inline auto apply_law(const metal_distribution_parameters law, const Use use) -> float {
    switch (law.law) {
    case metal_distribution_code_fixed:
        return 1.0F;
    case metal_distribution_code_uniform:
        return use([&](const float x) { return safe_div(law.most - x, law.most - law.least); }, [&](const float tail) { return metal::mix(law.most, law.least, tail); });
    case metal_distribution_code_normal:
        return use([&](const float x) { return normal_survival((x - law.location) / law.spread); }, [&](const float tail) { return law.location - law.spread * normal_quantile(tail); });
    case metal_distribution_code_log_normal:
        return use([&](const float x) { return normal_survival(metal::log(metal::max(x, FLT_MIN) / law.location) / law.spread); },
            [&](const float tail) { return law.location * metal::exp(-law.spread * normal_quantile(tail)); });
    case metal_distribution_code_power: {
        const float span = metal::log(law.most / law.least);
        const float unit = law.spread > 0.0F ? law.least : law.most;
        return metal::abs(law.spread * span) < metal::sqrt(FLT_EPSILON)
                   ? use([&](const float x) { return safe_div(metal::log(law.most / x), span); }, [&](const float tail) { return law.most * metal::exp(-span * tail); })
                   : use([&](const float x) { return metal::powr(x / unit, -law.spread); }, [&](const float tail) { return unit * metal::powr(tail, -1.0F / law.spread); });
    }
    case metal_distribution_code_gamma:
        return use([&](const float x) { return gamma_tails(law.spread, x / law.location).y; }, [&](const float tail) { return law.location * gamma_quantile(law.spread, tail); });
    case metal_distribution_code_poisson:
        return use([&](const float x) { return gamma_tails(x < law.most ? metal::ceil(metal::max(x, 0.0F)) : metal::floor(x) + 1.0F, law.location).x; },
            [&](const float tail) { return poisson_quantile(law.location, tail); });
    case metal_distribution_code_marshall_palmer: {
        constexpr float slope_per_meter = 4.1e3F;
        constexpr float rain_exponent = 0.21F;
        const float scale = law.spread * metal::powr(law.location, rain_exponent) / slope_per_meter;
        return use([&](const float x) { return metal::exp(-metal::max(x, 0.0F) / scale); }, [&](const float tail) { return -scale * metal::log(tail); });
    }
    case metal_distribution_code_tabulated:
        return use([&](const float x) { return 1.0F - table_interpolated(law.table, x, false); }, [&](const float tail) { return table_interpolated(law.table, 1.0F - tail, true); });
    }
}

constexpr constant metal::array<float2, 5> tail_rule{
    {{0.0469100770F, 0.1184634425F}, {0.2307653449F, 0.2393143352F}, {0.5F, 0.2844444444F}, {0.7692346551F, 0.2393143352F}, {0.9530899230F, 0.1184634425F}}
};

template <typename Value>
static inline auto tail_mean(const float2 band, const Value value) {
    return fold(Steps<5>(), decltype(value(0.0F))(0.0F), [&](const uint index, const auto held) {
        const float at = tail_rule[index].x;
        return held + value(metal::mix(band.x, band.y, at * at * at)) * (3.0F * at * at * tail_rule[index].y);
    });
}

struct Distribution {
    metal_distribution_parameters law;
    float2 tails;

    Distribution(const metal_distribution_parameters given)
        : law(given), tails(beyond(given, given.most), beyond(given, given.least)) {}

    static inline auto beyond(const metal_distribution_parameters law, const float end) -> float {
        constexpr float rarest = 0x1p-64F;
        return metal::max(apply_law(law, [&](const auto survival, const auto) { return survival(end); }), rarest);
    }

    static inline auto drawn(const metal_distribution_parameters law, const float tail) -> float {
        return apply_law(law, [&](const auto, const auto quantile) { return metal::clamp(quantile(tail), law.least, law.most); });
    }

    template <typename Value>
    auto mean(const Value value) const {
        return tail_mean(float2(0.0F, 1.0F), [&](const float rank) { return value((*this)(rank)); });
    }

    auto operator()(const float rank) const -> float { return drawn(law, metal::mix(tails.x, tails.y, rank)); }
};

template <typename T>
static inline auto correlated(const float tail, const T own, const T correlation) -> T {
    const auto blended = [&] {
        const T between = metal::sqrt(metal::max(metal::fma(-correlation, correlation, T(1.0F)), 0.0F));
        return normal_survival(-metal::fma(correlation, T(normal_quantile(tail)), between * normal_quantile(own)));
    };
    const T kept = metal::select(own, metal::select(T(1.0F - tail), T(tail), correlation > 0.0F), metal::abs(correlation) >= 1.0F);
    const auto partial = correlation != 0.0F && metal::abs(correlation) < 1.0F;
    return metal::any(partial) ? metal::select(kept, blended(), partial) : kept;
}

static inline auto lognormal(const float deviation, const float standard) -> float { return Unevenness<float>{standard}(deviation); }

#endif
