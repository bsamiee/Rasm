#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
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
