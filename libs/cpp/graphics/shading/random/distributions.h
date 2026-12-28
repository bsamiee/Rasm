#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#include "hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) metal_distribution_code : uint32_t {
    metal_distribution_code_fixed,
    metal_distribution_code_uniform,
    metal_distribution_code_normal,
    metal_distribution_code_log_normal,
    metal_distribution_code_power,
    metal_distribution_code_gamma,
    metal_distribution_code_poisson,
    metal_distribution_code_marshall_palmer,
    metal_distribution_code_tabulated,
    metal_distribution_code_weibull MEANING("Sizes of crushed and sieved grains by mass, after Rosin and Rammler")
} metal_distribution_code;

typedef struct metal_distribution_parameters {
    metal_table_texture table MEANING("Rows of a histogram, each a value and the share of draws below it, ascending");
    metal_distribution_code law MEANING("Fixed draws are all 1");
    float location PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Mean of a normal or Poisson law, median of a log-normal, scale of a gamma or Weibull, rain in mm/h of a Marshall-Palmer");
    float spread PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Deviation of a normal law, of the logarithm of a log-normal, exponent of N(>x) of a power, shape of a gamma or Weibull, draw units in a meter of a Marshall-Palmer");
    float least PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Smallest draw");
    float most PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Largest draw. A law without an end stops at the rarest rank a draw can have");
    uint32_t reserved;
} metal_distribution_parameters;

static_assert(sizeof(metal_distribution_parameters) == 32U && alignof(metal_distribution_parameters) == 8U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float farthest_deviation = 3.0F;

// --- [TYPES] ---------------------------------------------------------------------------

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

// --- [LAWS]

template <typename Value>
static inline auto tail_mean(const float2 band, const Value value) {
    constexpr metal::array<float2, 5> rule{{{0.0469100770F, 0.1184634425F}, {0.2307653449F, 0.2393143352F}, {0.5F, 0.2844444444F}, {0.7692346551F, 0.2393143352F}, {0.9530899230F, 0.1184634425F}}};
    return fold(Steps<5>(), decltype(value(0.0F))(0.0F), [&](const uint index, const auto held) {
        const float at = rule[index].x;
        return held + value(metal::mix(band.x, band.y, at * at * at)) * (3.0F * at * at * rule[index].y);
    });
}

struct Distribution {
    metal_distribution_parameters law;
    float2 tails;

    Distribution(const metal_distribution_parameters given)
        : law(given), tails(beyond(given, given.most), beyond(given, given.least)) {}

    [[gnu::noinline]] static auto table_interpolated(const metal_table_texture table, const float at, const bool swapped) -> float {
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
    static auto apply_law(const metal_distribution_parameters law, const Use use) -> float {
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
        case metal_distribution_code_weibull:
            return use([&](const float x) { return metal::exp(-metal::powr(metal::max(x, 0.0F) / law.location, law.spread)); },
                [&](const float tail) { return law.location * metal::powr(-metal::log(tail), 1.0F / law.spread); });
        case metal_distribution_code_tabulated:
            return use([&](const float x) { return 1.0F - table_interpolated(law.table, x, false); }, [&](const float tail) { return table_interpolated(law.table, 1.0F - tail, true); });
        }
    }

    static auto beyond(const metal_distribution_parameters law, const float end) -> float {
        constexpr float rarest = 0x1p-64F;
        return metal::max(apply_law(law, [&](const auto survival, const auto) { return survival(end); }), rarest);
    }

    static auto drawn(const metal_distribution_parameters law, const float tail) -> float {
        return apply_law(law, [&](const auto, const auto quantile) { return metal::clamp(quantile(tail), law.least, law.most); });
    }

    template <typename Value>
    auto mean(const Value value) const {
        return tail_mean(float2(0.0F, 1.0F), [&](const float rank) { return value((*this)(rank)); });
    }

    auto operator()(const float rank) const -> float { return drawn(law, metal::mix(tails.x, tails.y, rank)); }
};

struct Number_distribution {
    static constexpr constant uint classes = 16U;
    float most;
    float step;
    metal::array<float, classes> pieces;

    static auto of(const metal_distribution_parameters mass, const float dimensions) -> Number_distribution {
        struct Graded {
            Number_distribution counted;
            float retained;
            float total;
        };

        const float step = metal::log(mass.most / mass.least) / float(classes);
        const Graded start{{mass.most, step, {}}, Distribution::beyond(mass, mass.most), 0.0F};
        const auto sieved = [&](const uint index, const Graded held) {
            const float retained = Distribution::beyond(mass, mass.most * metal::exp(-step * float(index + 1U)));
            const float total = held.total + metal::max(retained - held.retained, 0.0F) * metal::exp(dimensions * step * (float(index) + 0.5F));
            Graded next{held.counted, retained, total};
            next.counted.pieces[index] = total;
            return next;
        };
        return fold(Steps<classes>(), start, sieved).counted;
    }

    auto operator()(const float rank) const -> float {
        const float sought = rank * pieces[classes - 1U];
        const uint at = partition_point<5U>(0U, classes - 1U, [&](const uint index) { return pieces[index] <= sought; });
        const float larger = at > 0U ? pieces[at - 1U] : 0.0F;
        return most * metal::exp(-step * (float(at) + safe_div(sought - larger, pieces[at] - larger)));
    }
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

// --- [NORMAL_SCORES]

struct Normal_scores {
    static constexpr constant float reach = 4.0F;
    metal_table_texture table MEANING("Values at even steps of the score. Row n holds the values that scores averaged to level n stand for, row 0 those of the picture itself");

    static auto score_at(const float place, const uint width) -> float { return reach * (2.0F * place / float(width - 1U) - 1.0F); }

    auto scored(const float4 value) const -> float4 {
        const uint width = table.get_width();
        return lanes_of<4, float>([&](const int lane) {
            const float own = value[lane];
            const auto held = [&](const uint index) { return table.read(uint2(index, 0U))[lane]; };
            const uint first = partition_point(0U, width, [&](const uint index) { return held(index) < own; });
            const auto between = [&] {
                const uint upper = metal::clamp(first, 1U, width - 1U);
                const float2 ends(held(upper - 1U), held(upper));
                return score_at(float(upper - 1U) + metal::saturate(safe_div(own - ends.x, ends.y - ends.x)), width);
            };
            const auto shared = [&] {
                const uint next = partition_point(first + 1U, width, [&](const uint index) { return held(index) <= own; });
                return normal_mean_between(score_at(float(first), width), score_at(float(next - 1U), width));
            };
            return first < width && held(first) == own ? shared() : between();
        });
    }

    auto restored(const float4 score, const float level = 0.0F) const -> float4 {
        const uint last = table.get_width() - 1U;
        const float row = metal::clamp(level, 0.0F, float(table.get_height() - 1U));
        const uint finer = uint(row);
        const float apart = row - float(finer);
        const float share = apart * (2.0F - apart);
        const auto held = [&](const uint at) {
            return lanes_of<4, float>([&](const int lane) {
                const float place = metal::saturate(0.5F + 0.5F * score[lane] / reach) * float(last);
                const uint lower = metal::min(uint(place), last - 1U);
                return metal::mix(table.read(uint2(lower, at))[lane], table.read(uint2(lower + 1U, at))[lane], place - float(lower));
            });
        };
        return share > 0.0F ? metal::mix(held(finer), held(finer + 1U), share) : held(finer);
    }

    auto restored(const float4 score, const float4 hidden) const -> float4 {
        const float4 apart = metal::sqrt(3.0F * hidden);
        return metal::any(hidden > 0.0F) ? (4.0F * restored(score) + restored(score - apart) + restored(score + apart)) / 6.0F : restored(score);
    }
};

#endif
