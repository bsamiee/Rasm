#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"

#include "hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shading_random_law : uint32_t {
    shading_random_law_fixed,
    shading_random_law_uniform,
    shading_random_law_normal,
    shading_random_law_log_normal,
    shading_random_law_power,
    shading_random_law_gamma,
    shading_random_law_poisson,
    shading_random_law_marshall_palmer,
    shading_random_law_tabulated,
    shading_random_law_weibull MEANING("Sizes of crushed and sieved grains by mass, after Rosin and Rammler")
} shading_random_law;

typedef struct shading_random_distribution {
    shading_texture_table table MEANING("Rows of a histogram, each a value and the share of draws below it, ascending");
    shading_random_law law MEANING("Fixed draws are all 1");
    float location PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Mean of a normal or Poisson law, median of a log-normal, scale of a gamma or Weibull, rain in mm/h of a Marshall-Palmer");
    float spread PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Deviation of a normal law, of the logarithm of a log-normal, exponent of N(>x) of a power, shape of a gamma or Weibull, draw units in a meter of a Marshall-Palmer");
    float least PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Smallest draw");
    float most PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Largest draw, the last value for a table. A law without an end stops at the rarest rank a draw can have");
    uint32_t reserved;
} shading_random_distribution;

static_assert(sizeof(shading_random_distribution) == 32U && alignof(shading_random_distribution) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Scale of the sizes of raindrops after Marshall and Palmer, in the units of a draw") static inline float shading_distribution_drop_scale(const shading_random_distribution law) {
    return law.spread * PRECISE(pow)(law.location, 0.21F) / 4.1e3F;
}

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

struct Distribution {
    shading_random_distribution law;
    float2 tails;

    Distribution(const shading_random_distribution given)
        : law(given), tails(beyond(given, given.most), beyond(given, given.least)) {}

    auto operator()(const float rank) const -> float { return drawn(law, metal::mix(tails.x, tails.y, rank)); }

    template <typename Value>
    auto mean(const Value& value) const -> decltype(value(0.0F));

private:
    [[gnu::noinline]] static auto interpolated(const shading_texture_table table, const float at, const bool swapped) -> float {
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
    static auto applied(const shading_random_distribution law, const Use use) -> float {
        switch (law.law) {
        case shading_random_law_fixed:
            return 1.0F;
        case shading_random_law_uniform:
            return use([&](const float x) { return safe_div(law.most - x, law.most - law.least); }, [&](const float tail) { return metal::mix(law.most, law.least, tail); });
        case shading_random_law_normal:
            return use([&](const float x) { return normal_survival((x - law.location) / law.spread); }, [&](const float tail) { return law.location - law.spread * normal_quantile(tail); });
        case shading_random_law_log_normal:
            return use([&](const float x) { return normal_survival(metal::log(metal::max(x, FLT_MIN) / law.location) / law.spread); },
                [&](const float tail) { return law.location * metal::exp(-law.spread * normal_quantile(tail)); });
        case shading_random_law_power: {
            const float span = metal::log(law.most / law.least);
            const float unit = law.spread > 0.0F ? law.least : law.most;
            return metal::abs(law.spread * span) < metal::sqrt(FLT_EPSILON)
                       ? use([&](const float x) { return safe_div(metal::log(law.most / x), span); }, [&](const float tail) { return law.most * metal::exp(-span * tail); })
                       : use([&](const float x) { return metal::powr(x / unit, -law.spread); }, [&](const float tail) { return unit * metal::powr(tail, -1.0F / law.spread); });
        }
        case shading_random_law_gamma:
            return use([&](const float x) { return gamma_tails(law.spread, x / law.location).y; }, [&](const float tail) { return law.location * gamma_quantile(law.spread, tail); });
        case shading_random_law_poisson:
            return use([&](const float x) { return gamma_tails(x < law.most ? metal::ceil(metal::max(x, 0.0F)) : metal::floor(x) + 1.0F, law.location).x; },
                [&](const float tail) { return poisson_quantile(law.location, tail); });
        case shading_random_law_marshall_palmer: {
            const float scale = shading_distribution_drop_scale(law);
            return use([&](const float x) { return metal::exp(-metal::max(x, 0.0F) / scale); }, [&](const float tail) { return -scale * metal::log(tail); });
        }
        case shading_random_law_weibull:
            return use([&](const float x) { return metal::exp(-metal::powr(metal::max(x, 0.0F) / law.location, law.spread)); },
                [&](const float tail) { return law.location * metal::powr(-metal::log(tail), 1.0F / law.spread); });
        case shading_random_law_tabulated:
            return use([&](const float x) { return 1.0F - interpolated(law.table, x, false); }, [&](const float tail) { return interpolated(law.table, 1.0F - tail, true); });
        }
    }

    [[gnu::noinline]] static auto beyond(const shading_random_distribution law, const float end) -> float {
        constexpr float rarest = 0x1p-64F;
        return metal::max(applied(law, [&](const auto survival, const auto) { return survival(end); }), rarest);
    }

    [[gnu::noinline]] static auto drawn(const shading_random_distribution law, const float tail) -> float {
        return applied(law, [&](const auto, const auto quantile) { return metal::clamp(quantile(tail), law.least, law.most); });
    }
};

struct Normal_scores {
    static constexpr constant float reach = 4.0F;
    shading_texture_table table MEANING("Values at even steps of the score. Row n holds the values that scores averaged to level n stand for, row 0 those of the picture itself");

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

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
static inline auto tail_mean(const float2 band, const Value& value) {
    constexpr metal::array<float2, 5> rule{{{0.0469100770F, 0.1184634425F}, {0.2307653449F, 0.2393143352F}, {0.5F, 0.2844444444F}, {0.7692346551F, 0.2393143352F}, {0.9530899230F, 0.1184634425F}}};
    return fold(Steps<5>(), decltype(value(0.0F))(0.0F), [&](const uint index, const auto held) {
        const float at = rule[index].x;
        return held + value(metal::mix(band.x, band.y, at * at * at)) * (3.0F * at * at * rule[index].y);
    });
}

template <typename Value>
inline auto Distribution::mean(const Value& value) const -> decltype(value(0.0F)) {
    return tail_mean(float2(0.0F, 1.0F), [&](const float rank) { return value((*this)(rank)); });
}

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

static inline auto lognormal_deviation(const float spread) -> float { return metal::sqrt(metal::log(1.0F + spread * spread)); }

#endif
